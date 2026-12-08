#!/bin/bash
# Bootstraps Docker and starts the app. Rendered by Terraform's templatefile().
set -euxo pipefail

dnf install -y docker
systemctl enable --now docker

mkdir -p /etc/app /var/lib/app

cat >/etc/app/app.env <<'APPENV'
APP_ENV=${environment}
LOG_LEVEL=${log_level}
PORT=8080
APPENV

cat >/etc/app/deploy.env <<'DEPLOYENV'
AWS_REGION=${region}
LOG_GROUP=${log_group}
DEPLOYENV

cat >/usr/local/bin/deploy.sh <<'DEPLOYSCRIPT'
${deploy_script}
DEPLOYSCRIPT
chmod 0755 /usr/local/bin/deploy.sh

# A failed first deploy must not fail cloud-init; CI/CD redeploys later.
IMAGE='${image}' /usr/local/bin/deploy.sh || echo "initial deploy failed, see /var/log/cloud-init-output.log"
