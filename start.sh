cat > nana.sh <<'EOF'
#!/usr/bin/env bash
set -u
set -o pipefail

OK_STEPS=()
FAIL_STEPS=()

step_ok(){ OK_STEPS+=("OK - $1"); }
step_fail(){ FAIL_STEPS+=("FAIL - $1"); echo "[!] $1"; }

[ "$(id -u)" -eq 0 ] || { echo "Jalankan sebagai root!"; exit 1; }

echo "===> Installer Xray + Cloudflare Tunnel"

OS_ID="unknown"
if [ -r /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
fi

read -r -p "Masukkan nama instance [xray-1]: " INST_NAME
INST_NAME=${INST_NAME:-xray-1}
INST_NAME=$(printf '%s' "$INST_NAME" | tr -cd 'a-zA-Z0-9_.-')
[ -n "$INST_NAME" ] || INST_NAME="xray-1"

read -r -p "Masukkan Port untuk $INST_NAME [10000]: " XRAY_PORT
XRAY_PORT=${XRAY_PORT:-10000}

case "$XRAY_PORT" in
    ''|*[!0-9]*)
        echo "Port harus angka."
        exit 1
        ;;
esac

read -r -p "Masukkan Token CF Tunnel, kosongkan jika skip: " CF_TOKEN

CONF_DIR="/opt/${INST_NAME}"
CF_CONT_NAME="cloud-${INST_NAME}"

echo
echo "===> Cleanup sisa lama..."
docker rm -f "$INST_NAME" "$CF_CONT_NAME" xray cloud cimori cloud-cimori cloud-xray >/dev/null 2>&1 || true
docker network rm edge >/dev/null 2>&1 || true
rm -rf "$CONF_DIR"
mkdir -p "$CONF_DIR"
step_ok "Cleanup done"

echo
echo "===> Install base tools..."

if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y curl ca-certificates ufw

    ufw allow 22/tcp || true
    ufw allow "${XRAY_PORT}/tcp" || true
    yes | ufw enable || true

    if ! command -v docker >/dev/null 2>&1; then
        curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
        sh /tmp/get-docker.sh || { step_fail "Docker install failed via get.docker.com"; exit 1; }
    fi

    step_ok "Base Tools Debian/Ubuntu"

elif [[ "$OS_ID" =~ ^(almalinux|rocky|rhel|centos|ol)$ ]] && command -v yum >/dev/null 2>&1; then
    yum install -y epel-release yum-utils curl ca-certificates firewalld || true

    systemctl enable --now firewalld >/dev/null 2>&1 || true

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-service=ssh >/dev/null 2>&1 || true
        firewall-cmd --permanent --add-port="${XRAY_PORT}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        step_ok "firewalld active, port opened"
    else
        step_ok "firewalld not running, skipped"
    fi

    rm -f /etc/yum.repos.d/docker-ce.repo
    yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo

    yum install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin --allowerasing --nobest || {
        step_fail "Docker yum install failed"
        exit 1
    }

    step_ok "Base Tools Alma/RHEL/Rocky via yum"

elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl ca-certificates firewalld dnf-plugins-core || true

    systemctl enable --now firewalld >/dev/null 2>&1 || true

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-service=ssh >/dev/null 2>&1 || true
        firewall-cmd --permanent --add-port="${XRAY_PORT}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        step_ok "firewalld active, port opened"
    else
        step_ok "firewalld not running, skipped"
    fi

    dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
    dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin --allowerasing --nobest || {
        step_fail "Docker dnf install failed"
        exit 1
    }

    step_ok "Base Tools DNF fallback"

else
    echo "OS/Package manager tidak didukung!"
    exit 1
fi

echo
echo "===> Start Docker..."
systemctl enable --now docker >/dev/null 2>&1 || {
    step_fail "docker.service gagal start"
    exit 1
}

docker version >/dev/null 2>&1 || {
    step_fail "docker command tidak jalan"
    exit 1
}

step_ok "Docker ready"

echo
echo "===> Write Xray config..."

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

echo
echo "===> Run Docker containers..."

docker network create edge >/dev/null 2>&1 || true

docker run -d --name "$INST_NAME" --restart always --network edge -p "${XRAY_PORT}:${XRAY_PORT}" -v "${CONF_DIR}:/etc/xray:ro,Z" teddysun/xray:latest || {
    step_fail "Xray container failed"
    docker logs "$INST_NAME" 2>/dev/null || true
    exit 1
}

step_ok "Xray Container Started $INST_NAME"

if [ -n "$CF_TOKEN" ]; then
    docker run -d --name "$CF_CONT_NAME" --restart always --network edge cloudflare/cloudflared:latest tunnel --no-autoupdate run --token "$CF_TOKEN" || {
        step_fail "Cloudflare Tunnel container failed"
        docker logs "$CF_CONT_NAME" 2>/dev/null || true
        exit 1
    }

    step_ok "Cloudflare Tunnel Started $CF_CONT_NAME"
else
    step_ok "Cloudflare Tunnel skipped"
fi

echo
echo "==================== SUMMARY ===================="
printf '%s\n' "${OK_STEPS[@]}"
if [ "${#FAIL_STEPS[@]}" -gt 0 ]; then
    printf '%s\n' "${FAIL_STEPS[@]}"
fi
echo "================================================="
echo "Instance : $INST_NAME"
echo "Port     : $XRAY_PORT"
echo "Config   : $CONF_DIR/config.json"
echo "WS Path  : /ws"
echo "Password : qodrat"
echo "Docker Network : edge"
echo "================================================="
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
EOF

chmod +x nana.sh
bash -n nana.sh && ./nana.sh
