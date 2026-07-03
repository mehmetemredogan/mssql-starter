FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y \
       curl \
       ca-certificates \
       gnupg \
       unixodbc \
       cron \
       unzip \
       jq \
       tzdata \
    && mkdir -p /usr/share/keyrings \
    && curl -fsSL https://packages.microsoft.com/keys/microsoft.asc \
       | gpg --dearmor -o /usr/share/keyrings/microsoft-prod.gpg \
    && echo "deb [arch=amd64,arm64 signed-by=/usr/share/keyrings/microsoft-prod.gpg] https://packages.microsoft.com/ubuntu/24.04/prod noble main" \
       > /etc/apt/sources.list.d/mssql-release.list \
    && apt-get update \
    && ACCEPT_EULA=Y apt-get install -y mssql-tools18 unixodbc-dev \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL \
      "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" \
      -o "/tmp/awscliv2.zip" \
    && unzip -q /tmp/awscliv2.zip -d /tmp \
    && /tmp/aws/install \
    && rm -rf /tmp/aws /tmp/awscliv2.zip

ENV PATH="/opt/mssql-tools18/bin:${PATH}"

COPY backup.sh /usr/local/bin/backup.sh
COPY crontab /etc/cron.d/mssql-backup

RUN sed -i 's/\r$//' /usr/local/bin/backup.sh \
    && sed -i 's/\r$//' /etc/cron.d/mssql-backup \
    && chmod +x /usr/local/bin/backup.sh \
    && chmod 0644 /etc/cron.d/mssql-backup \
    && mkdir -p /backup/logs

CMD ["cron", "-f"]