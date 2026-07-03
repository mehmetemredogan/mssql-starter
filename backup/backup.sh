#!/usr/bin/env bash

set -Eeuo pipefail

export PATH="/opt/mssql-tools18/bin:/usr/local/bin:/usr/bin:/bin:${PATH}"

TIMESTAMP="$(date '+%Y-%m-%d_%H-%M-%S')"
DATE_PATH="$(date '+%Y/%m/%d')"

BACKUP_ROOT="/backup"
RUN_DIRECTORY="${BACKUP_ROOT}/${DATE_PATH}"

mkdir -p "${RUN_DIRECTORY}"
mkdir -p "${BACKUP_ROOT}/logs"

LOG_FILE="${BACKUP_ROOT}/logs/backup-${TIMESTAMP}.log"

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "=================================================="
echo "SQL Server backup başladı: $(date '+%Y-%m-%d %H:%M:%S')"
echo "=================================================="

required_variables=(
    MSSQL_HOST
    MSSQL_USER
    MSSQL_PASSWORD
    S3_BUCKET
    AWS_ACCESS_KEY_ID
    AWS_SECRET_ACCESS_KEY
)

for variable_name in "${required_variables[@]}"; do
    if [ -z "${!variable_name:-}" ]; then
        echo "HATA: ${variable_name} tanımlanmamış."
        exit 1
    fi
done

MSSQL_PORT="${MSSQL_PORT:-1433}"
LOCAL_RETENTION_DAYS="${LOCAL_RETENTION_DAYS:-2}"
S3_RETENTION_DAYS="${S3_RETENTION_DAYS:-30}"
ENABLE_S3_CLEANUP="${ENABLE_S3_CLEANUP:-0}"
S3_PREFIX="${S3_PREFIX:-sqlserver}"

SQLCMD_OPTIONS=(
    -S "${MSSQL_HOST},${MSSQL_PORT}"
    -U "${MSSQL_USER}"
    -P "${MSSQL_PASSWORD}"
    -C
    -b
    -r 1
)

AWS_OPTIONS=()

if [ -n "${S3_ENDPOINT:-}" ]; then
    AWS_OPTIONS+=(--endpoint-url "${S3_ENDPOINT}")
fi

echo "SQL Server bağlantısı kontrol ediliyor..."

sqlcmd "${SQLCMD_OPTIONS[@]}" \
    -Q "SET NOCOUNT ON; SELECT @@SERVERNAME;" \
    >/dev/null

echo "SQL Server bağlantısı başarılı."

declare -a DATABASE_LIST=()

if [ -n "${MSSQL_DATABASES:-}" ]; then
    IFS=',' read -ra RAW_DATABASES <<< "${MSSQL_DATABASES}"

    for database_name in "${RAW_DATABASES[@]}"; do
        database_name="$(echo "${database_name}" | xargs)"

        if [ -n "${database_name}" ]; then
            DATABASE_LIST+=("${database_name}")
        fi
    done
else
    while IFS= read -r database_name; do
        database_name="$(echo "${database_name}" | xargs)"

        if [ -n "${database_name}" ]; then
            DATABASE_LIST+=("${database_name}")
        fi
    done < <(
        sqlcmd "${SQLCMD_OPTIONS[@]}" \
            -h -1 \
            -W \
            -Q "
                SET NOCOUNT ON;

                SELECT name
                FROM sys.databases
                WHERE database_id > 4
                  AND state_desc = 'ONLINE'
                  AND source_database_id IS NULL
                ORDER BY name;
            "
    )
fi

if [ "${#DATABASE_LIST[@]}" -eq 0 ]; then
    echo "Yedeklenecek kullanıcı veritabanı bulunamadı."
    exit 0
fi

echo "Yedeklenecek veritabanları: ${DATABASE_LIST[*]}"

FAILED_COUNT=0
SUCCESS_COUNT=0

for DATABASE_NAME in "${DATABASE_LIST[@]}"; do
    SAFE_DATABASE_NAME="$(echo "${DATABASE_NAME}" | tr -cs '[:alnum:]_.-' '_')"

    BACKUP_FILENAME="${SAFE_DATABASE_NAME}_${TIMESTAMP}.bak"

    # SQL Server container içerisindeki yol
    SQL_BACKUP_PATH="/var/opt/mssql/backup/${DATE_PATH}/${BACKUP_FILENAME}"

    # Backup container içerisindeki aynı volume yolu
    LOCAL_BACKUP_PATH="${RUN_DIRECTORY}/${BACKUP_FILENAME}"

    S3_DESTINATION="s3://${S3_BUCKET}/${S3_PREFIX}/${DATE_PATH}/${BACKUP_FILENAME}"

    echo
    echo "--------------------------------------------------"
    echo "Veritabanı: ${DATABASE_NAME}"
    echo "Dosya: ${BACKUP_FILENAME}"
    echo "--------------------------------------------------"

    # SQL Server'ın tarih klasörünü oluşturabilmesi için ortak volume
    # üzerinde klasör zaten backup container tarafından oluşturuldu.

    ESCAPED_DATABASE_NAME="${DATABASE_NAME//]/]]}"
    ESCAPED_BACKUP_PATH="${SQL_BACKUP_PATH//\'/\'\'}"

    BACKUP_SQL="
        BACKUP DATABASE [${ESCAPED_DATABASE_NAME}]
        TO DISK = N'${ESCAPED_BACKUP_PATH}'
        WITH
            COPY_ONLY,
            INIT,
            COMPRESSION,
            CHECKSUM,
            STATS = 10;
    "

    if ! sqlcmd "${SQLCMD_OPTIONS[@]}" -Q "${BACKUP_SQL}"; then
        echo "HATA: ${DATABASE_NAME} backup işlemi başarısız."
        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi

    if [ ! -f "${LOCAL_BACKUP_PATH}" ]; then
        echo "HATA: Backup tamamlandı fakat dosya bulunamadı:"
        echo "${LOCAL_BACKUP_PATH}"

        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi

    echo "Backup doğrulanıyor..."

    VERIFY_SQL="
        RESTORE VERIFYONLY
        FROM DISK = N'${ESCAPED_BACKUP_PATH}'
        WITH CHECKSUM;
    "

    if ! sqlcmd "${SQLCMD_OPTIONS[@]}" -Q "${VERIFY_SQL}"; then
        echo "HATA: ${DATABASE_NAME} backup doğrulaması başarısız."

        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi

    FILE_SIZE="$(du -h "${LOCAL_BACKUP_PATH}" | awk '{print $1}')"

    echo "Backup doğrulandı. Boyut: ${FILE_SIZE}"
    echo "S3 yüklemesi başlıyor: ${S3_DESTINATION}"

    if ! aws "${AWS_OPTIONS[@]}" s3 cp \
        "${LOCAL_BACKUP_PATH}" \
        "${S3_DESTINATION}" \
        --only-show-errors; then

        echo "HATA: ${DATABASE_NAME} S3 yüklemesi başarısız."

        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi

    echo "S3 yüklemesi başarılı."
    SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
done

echo
echo "Yerel eski backup dosyaları temizleniyor..."

find "${BACKUP_ROOT}" \
    -type f \
    -name "*.bak" \
    -mtime "+${LOCAL_RETENTION_DAYS}" \
    -print \
    -delete

find "${BACKUP_ROOT}" \
    -type d \
    -empty \
    -delete 2>/dev/null || true

if [ "${ENABLE_S3_CLEANUP}" = "1" ]; then
    echo "S3 üzerindeki ${S3_RETENTION_DAYS} günden eski dosyalar temizleniyor..."

    CUTOFF_DATE="$(
        date -u \
            -d "${S3_RETENTION_DAYS} days ago" \
            '+%Y-%m-%dT%H:%M:%S.000Z'
    )"

    aws "${AWS_OPTIONS[@]}" s3api list-objects-v2 \
        --bucket "${S3_BUCKET}" \
        --prefix "${S3_PREFIX}/" \
        --query "Contents[?LastModified<=\`${CUTOFF_DATE}\`].Key" \
        --output text |
    tr '\t' '\n' |
    while IFS= read -r object_key; do
        if [ -n "${object_key}" ] && [ "${object_key}" != "None" ]; then
            echo "S3 siliniyor: ${object_key}"

            aws "${AWS_OPTIONS[@]}" s3 rm \
                "s3://${S3_BUCKET}/${object_key}" \
                --only-show-errors
        fi
    done
fi

echo
echo "=================================================="
echo "Backup tamamlandı: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Başarılı: ${SUCCESS_COUNT}"
echo "Başarısız: ${FAILED_COUNT}"
echo "=================================================="

if [ "${FAILED_COUNT}" -gt 0 ]; then
    exit 1
fi