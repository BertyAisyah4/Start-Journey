cat > nana.sh <<'EOF'
#!/usr/bin/env bash
set -o pipefail

OK_STEPS=()
FAIL_STEPS=()

step_ok(){ OK_STEPS+=("✔ $1"); }
step_fail(){ FAIL_STEPS+=("✘ $1"); }

[ "$(id -u)" -eq 0 ] || { echo "Jalankan sebagai root!"; exit 1; }

echo "===> Memulai Instalasi Bersih..."

PKG=""
FW="none"

if command -v apt-get >/dev/null 2>&1; then
    PKG="apt"
    apt-get update -y
    apt-get install -y curl ca-certificates ufw
    FW="ufw"
    step_ok "Base Tools Debian/Ubuntu"
elif command -v dnf >/dev/null 2>&1; then
    PKG="dnf"
    dnf install -y epel-release || true
    dnf install -y curl ca-certificates firewalld dnf-plugins-core --allowerasing
    systemctl enable --now firewalld >/dev/null 2>&1 || true
    FW="firewalld"
    step_ok "Base Tools RHEL/Alma/Rocky"
elif command -v yum >/dev/null 2>&1; then
    PKG="yum"
    yum install -y epel-release || true
    yum install -y curl ca-certificates firewalld yum-utils --skip-broken
    systemctl enable --now firewalld >/dev/null 2>&1 || true
    FW="firewalld"
    step_ok "Base Tools CentOS Legacy"
else
    echo "OS/Package manager tidak didukung!"
    exit 1
fi

read -r -p "Masukkan nama instance (tanpa spasi, misal: xray-1): " INST_NAME
INST_NAME=${INST_NAME:-xray-1}
INST_NAME=$(echo "$INST_NAME" | tr -cd 'a-zA-Z0-9_.-')

CONF_DIR="/opt/${INST_NAME}"

read -r -p "Masukkan Port untuk $INST_NAME [Default: 10000]: " XRAY_PORT
XRAY_PORT=${XRAY_PORT:-10000}

case "$FW" in
    ufw)
        ufw allow 22/tcp || true
        ufw allow "$XRAY_PORT"/tcp || true
        yes | ufw enable || true
        ;;
    firewalld)
        firewall-cmd --permanent --add-service=ssh || true
        firewall-cmd --permanent --add-port="${XRAY_PORT}/tcp" || true
        firewall-cmd --reload || true
        ;;
esac

step_ok "Firewall Config Port $XRAY_PORT via $FW"

if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh
    systemctl enable --now docker
    step_ok "Docker Installed"
else
    systemctl enable --now docker >/dev/null 2>&1 || true
    step_ok "Docker sudah terinstall"
fi

mkdir -p "$CONF_DIR"

cat > "${CONF_DIR}/config.json" <<INNER_EOF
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
INNER_EOF

step_ok "Xray Configuration $INST_NAME"

docker network inspect edge >/dev/null 2>&1 || docker network create edge
docker rm -f "$INST_NAME" >/dev/null 2>&1 || true

docker run -d \
  --name "$INST_NAME" \
  --restart always \
  --network edge \
  -p "$XRAY_PORT:$XRAY_PORT" \
  -v "${CONF_DIR}:/etc/xray:ro,Z" \
  teddysun/xray:latest

step_ok "Xray Container Started $INST_NAME"

echo "-------------------------------------------------------"
read -r -p "Pasang Cloudflare Tunnel untuk $INST_NAME? [y/N]: " ASK_CF

if [[ "$ASK_CF" =~ ^[Yy]$ ]]; then
    read -r -p "Masukkan Token CF Tunnel: " CF_TOKEN
    if [ -n "$CF_TOKEN" ]; then
        CF_CONT_NAME="cloud-${INST_NAME}"
        docker rm -f "$CF_CONT_NAME" >/dev/null 2>&1 || true

        docker run -d \
          --name "$CF_CONT_NAME" \
          --restart always \
          --network edge \
          cloudflare/cloudflared:latest \
          tunnel --no-autoupdate run --token "$CF_TOKEN"

        step_ok "Cloudflare Tunnel Started $CF_CONT_NAME"
    fi
fi

echo
echo "==================== SUMMARY ===================="
printf '%s\n' "${OK_STEPS[@]}"
echo "================================================="
echo "Instance : $INST_NAME"
echo "Port     : $XRAY_PORT"
echo "Config   : $CONF_DIR/config.json"
echo "WS Path  : /ws"
echo "Password : qodrat"
EOF

chmod +x nana.sh
./nana.sh
