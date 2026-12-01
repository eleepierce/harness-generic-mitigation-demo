#!/bin/bash
# Turn a stock AL2023 instance into a host the twilio-ec2-run-docker-image document can run on.
set -euxo pipefail

dnf install -y docker
systemctl enable --now docker

# The document reads these two keys from /etc/environment (single-quoted values).
echo "ENVIRONMENT='dev'" >> /etc/environment
echo "ROLES='ec2-ssm-harness-test'" >> /etc/environment

# The document mounts root's ~/.docker/config.json read-only into the admin-verifier container,
# so the credentials must be plain `docker login` auths: a credential-helper binary on the host
# would not exist inside that container. ECR tokens last 12h, so refresh every 6h.
cat > /usr/local/bin/ecr-login-refresh <<'EOF'
#!/bin/bash
set -euo pipefail
aws ecr get-login-password --region us-east-1 \
  | HOME=/root docker login --username AWS --password-stdin 018537234677.dkr.ecr.us-east-1.amazonaws.com
EOF
chmod 0755 /usr/local/bin/ecr-login-refresh

cat > /etc/systemd/system/ecr-login-refresh.service <<'EOF'
[Unit]
Description=Refresh root docker login for the OTK ECR
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ecr-login-refresh
EOF

cat > /etc/systemd/system/ecr-login-refresh.timer <<'EOF'
[Unit]
Description=Refresh root docker login for the OTK ECR every 6h

[Timer]
OnBootSec=30s
OnUnitActiveSec=6h

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now ecr-login-refresh.timer
/usr/local/bin/ecr-login-refresh
