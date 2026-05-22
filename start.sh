rm -f start.sh nana.sh

cat > start.sh <<'EOF'
#!/usr/bin/env bash
set -u
set -o pipefail

die() {
    echo
    echo "[FAIL] $*"
    exit 1
}

ok() {
    echo "[OK] $*"
}

[ "$(id -u)" -eq 0 ] || die "Run as root"

echo "===> Installer Xray + Cloudflare Tunnel"

read -r -p "Masukkan nama instance [xray-1]: " INST_NAME
INST_NAME=${INST_NAME:-xray-1}
INST_NAME=$(printf '%s' "$INST_NAME" | tr -cd 'a-zA-Z0-9_.-')
[ -n "$INST_NAME" ] || INST_NAME="xray-1"

read -r -p "Masukkan Port untuk $INST_NAME [10000]: " XRAY_PORT
XRAY_PORT=${XRAY_PORT:-10000}

case "$XRAY_PORT" in
    ''|*[!0-9]*)
        die "Port harus angka"
        ;;
esac

read -r -p "Masukkan Token CF Tunnel, kosongkan jika skip: " CF_TOKEN

CONF_DIR="/opt/${INST_NAME}"
CF_NAME="cloud-${INST_NAME}"

echo
echo "===> Cleanup total"

docker rm -f "$INST_NAME" "$CF_NAME" xray cloud cimori cloud-cimori xray-1 cloud-xray-1 >/dev/null 2>&1 || true
docker network rm edge >/dev/null 2>&1 || true

rm -rf "$CONF_DIR"
mkdir -p "$CONF_DIR"

ok "Cleanup done"

echo
echo "===> Detect OS"

OS_ID="unknown"
if [ -r /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
fi

echo "OS_ID=$OS_ID"

echo
echo "===> Install dependency + Docker"

if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y || die "apt update failed"
    apt-get install -y curl ca-certificates ufw || die "apt install base failed"

    ufw allow 22/tcp || true
    ufw allow "${XRAY_PORT}/tcp" || true
    yes | ufw enable || true

    if ! command -v docker >/dev/null 2>&1; then
        curl -fsSL https://get.docker.com -o /tmp/get-docker.sh || die "download docker installer failed"
        sh /tmp/get-docker.sh || die "docker install failed"
    fi

    ok "Debian/Ubuntu dependency done"

elif command -v yum >/dev/null 2>&1; then
    yum install -y ca-certificates firewalld --allowerasing --nobest || true

    systemctl enable --now firewalld >/dev/null 2>&1 || true

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-service=ssh >/dev/null 2>&1 || true
        firewall-cmd --permanent --add-port="${XRAY_PORT}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        ok "firewalld active, port opened"
    else
        ok "firewalld skipped"
    fi

    REL="$(rpm -E '%rhel' 2>/dev/null | tr -cd '0-9')"
    [ -n "$REL" ] || REL="9"

    rm -f /etc/yum.repos.d/docker-ce.repo

    cat > /etc/yum.repos.d/docker-ce.repo <<REPO
[docker-ce-stable]
name=Docker CE Stable
baseurl=https://download.docker.com/linux/centos/${REL}/\$basearch/stable
enabled=1
gpgcheck=0
repo_gpgcheck=0
REPO

    yum clean metadata >/dev/null 2>&1 || true
    yum makecache --disablerepo='*' --enablerepo=docker-ce-stable -y || true

    yum install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin --allowerasing --nobest || die "Docker yum install failed"

    ok "RHEL/Alma/Rocky dependency done"

else
    die "OS/package manager tidak didukung"
fi

echo
echo "===> Start Docker"

systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable --now docker >/dev/null 2>&1 || die "docker.service gagal start"
docker version >/dev/null 2>&1 || die "docker command tidak jalan"

ok "Docker ready"

echo
echo "===> Write Xray config"

cat > "${CONF_DIR}/config.json" <<JSON
{
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${XRAY_PORT},
      "protocol": "trojan",
      "settings": {
        "clients": [
          {
            "password": "qodrat"
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "/ws"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom"
    }
  ]
}
JSON

test -s "${CONF_DIR}/config.json" || die "config.json gagal dibuat"

ok "Xray config ready"

echo
echo "===> Run containers"

docker network create edge >/dev/null 2>&1 || true

docker run -d --name "$INST_NAME" --restart always --network edge -p "${XRAY_PORT}:${XRAY_PORT}" -v "${CONF_DIR}:/etc/xray:ro,Z" teddysun/xray:latest || {
    docker logs "$INST_NAME" 2>/dev/null || true
    die "Xray container failed"
}

ok "Xray container started"

if [ -n "$CF_TOKEN" ]; then
    docker run -d --name "$CF_NAME" --restart always --network edge cloudflare/cloudflared:latest tunnel --no-autoupdate run --token "$CF_TOKEN" || {
        docker logs "$CF_NAME" 2>/dev/null || true
        die "Cloudflare Tunnel container failed"
    }

    ok "Cloudflare Tunnel started"
else
    ok "Cloudflare Tunnel skipped"
fi

echo
echo "==================== SUMMARY ===================="
echo "Instance : $INST_NAME"
echo "Port     : $XRAY_PORT"
echo "Config   : $CONF_DIR/config.json"
echo "WS Path  : /ws"
echo "Password : qodrat"
echo "Network  : edge"
echo "================================================="
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
EOF

chmod +x start.sh
bash -n start.sh && ./start.sh
