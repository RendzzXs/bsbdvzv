
#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================
# RENCLOUDS PRO MAX - REDROID 12 INSTALLER
# Ubuntu 22.04 | Existing Pterodactyl protected
# ============================================

DOMAIN="andoird.keselekbijiwowo.web.id"
EXPECTED_IP="159.65.2.35"

ANDROID_NAME="ren-android"
WEB_NAME="ren-scrcpy-web"
NETWORK="renclouds_net"

REDROID_IMAGE="redroid/redroid:12.0.0_64only-latest"
WEB_IMAGE="ghcr.io/crunkazcanbe/scrcpy-web:4.0"

BASE="/opt/renclouds"
DATA="$BASE/android-data"
ADB_HOME="$BASE/adb"
WEBROOT="/var/www/letsencrypt"
NGINX_FILE="/etc/nginx/sites-available/renclouds-android.conf"
NGINX_LINK="/etc/nginx/sites-enabled/renclouds-android.conf"
AUTH_FILE="/etc/nginx/.renclouds-android.htpasswd"

ADB_PORT="5555"
WEB_PORT="18080"

REDROID_RAM="1536m"
REDROID_CPU="2"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

info() { echo -e "${GREEN}[REN]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARNING]${NC} $*"; }
die()  { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root!"

source /etc/os-release
[[ "$ID" == "ubuntu" ]] || die "Ubuntu required!"

echo "=========================================="
echo "       RENCLOUDS PRO MAX INSTALLER"
echo "=========================================="

# 1. SAFETY CHECKS

info "Checking existing services..."

command -v docker >/dev/null || die "Docker not installed!"
command -v nginx >/dev/null || die "Nginx not installed!"
command -v certbot >/dev/null || die "Certbot not installed!"

[[ -d /etc/nginx/sites-enabled ]] || die "Nginx sites-enabled missing!"

[[ ! -e "$NGINX_FILE" ]] || die "$NGINX_FILE already exists. Aborting."
[[ ! -e "$NGINX_LINK" ]] || die "$NGINX_LINK already exists. Aborting."
[[ ! -e "$AUTH_FILE" ]] || die "RENClouds auth file already exists. Aborting."

for c in "$ANDROID_NAME" "$WEB_NAME"; do
    if docker inspect "$c" >/dev/null 2>&1; then
        die "Container $c already exists. Nothing was changed."
    fi
done

if grep -RqsE "server_name[[:space:]]+${DOMAIN}([[:space:];]|$)" \
    /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null; then
    die "Domain already exists in Nginx. Aborting."
fi

DNS_IP=$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u || true)

echo "Domain: $DOMAIN"
echo "DNS: ${DNS_IP:-NOT FOUND}"

echo "$DNS_IP" | grep -qx "$EXPECTED_IP" || \
    die "DNS must point to $EXPECTED_IP before installation."

# 2. BINDERFS

info "Checking BinderFS..."

modprobe binder_linux devices="binder,hwbinder,vndbinder" || true

mkdir -p /dev/binderfs

mountpoint -q /dev/binderfs || \
    mount -t binder binder /dev/binderfs

for d in binder hwbinder vndbinder; do
    [[ -c "/dev/binderfs/$d" ]] || die "Missing Binder device: $d"
    chmod 666 "/dev/binderfs/$d"
done

# Persistent BinderFS service
mkdir -p /etc/systemd/system/docker.service.d

cat > /etc/systemd/system/renclouds-binderfs.service <<'EOF'
[Unit]
Description=RENClouds BinderFS
After=systemd-modules-load.service
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/modprobe binder_linux devices=binder,hwbinder,vndbinder
ExecStart=/bin/bash -c 'mkdir -p /dev/binderfs; mountpoint -q /dev/binderfs || mount -t binder binder /dev/binderfs; chmod 666 /dev/binderfs/binder /dev/binderfs/hwbinder /dev/binderfs/vndbinder'

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/docker.service.d/renclouds-binderfs.conf <<'EOF'
[Unit]
Requires=renclouds-binderfs.service
After=renclouds-binderfs.service
EOF

systemctl daemon-reload
systemctl enable renclouds-binderfs.service

# 3. DOCKER

info "Preparing Docker..."

systemctl enable --now docker

mkdir -p "$DATA" "$ADB_HOME" "$WEBROOT"

if ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
    docker network create "$NETWORK"
fi

# 4. DOWNLOAD IMAGES

info "Pulling Android 12..."

docker pull "$REDROID_IMAGE"

info "Pulling Scrcpy Web..."

docker pull "$WEB_IMAGE"

# 5. START ANDROID

info "Starting ReDroid Android 12..."

docker run -d \
    --name "$ANDROID_NAME" \
    --hostname "$ANDROID_NAME" \
    --privileged \
    --restart unless-stopped \
    --network "$NETWORK" \
    --network-alias "$ANDROID_NAME" \
    --memory="$REDROID_RAM" \
    --cpus="$REDROID_CPU" \
    --device=/dev/binderfs/binder:/dev/binder \
    --device=/dev/binderfs/hwbinder:/dev/hwbinder \
    --device=/dev/binderfs/vndbinder:/dev/vndbinder \
    -v "$DATA:/data" \
    -p "127.0.0.1:${ADB_PORT}:5555" \
    "$REDROID_IMAGE" \
    androidboot.redroid_width=720 \
    androidboot.redroid_height=1280 \
    androidboot.redroid_dpi=320 \
    androidboot.redroid_fps=30 \
    androidboot.use_memfd=true

info "Waiting for Android boot..."

BOOT_OK=0

for i in $(seq 1 90); do
    if [[ "$(docker exec "$ANDROID_NAME" getprop sys.boot_completed 2>/dev/null || true)" == "1" ]]; then
        BOOT_OK=1
        break
    fi
    sleep 2
done

if [[ "$BOOT_OK" != "1" ]]; then
    docker logs --tail 80 "$ANDROID_NAME"
    die "Android boot timeout. Container preserved for debugging."
fi

# 6. START SCRCPY WEB

info "Starting Scrcpy Web..."

docker run -d \
    --name "$WEB_NAME" \
    --hostname "$WEB_NAME" \
    --restart unless-stopped \
    --network "$NETWORK" \
    --memory=768m \
    --cpus=1 \
    -e PHONE="${ANDROID_NAME}:5555" \
    -e RES="720x1280x24" \
    -v "$ADB_HOME:/root/.android" \
    -p "127.0.0.1:${WEB_PORT}:8080" \
    "$WEB_IMAGE"

sleep 5

docker ps --filter "name=$ANDROID_NAME"
docker ps --filter "name=$WEB_NAME"

# 7. NGINX TEMPORARY HTTP CONFIG

info "Preparing isolated Nginx virtual host..."

cat > "$NGINX_FILE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location /.well-known/acme-challenge/ {
        root $WEBROOT;
    }

    location / {
        proxy_pass http://127.0.0.1:$WEB_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \\$host;
        proxy_set_header Upgrade \\$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Real-IP \\$remote_addr;
        proxy_set_header X-Forwarded-For \\$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \\$scheme;
    }
}
EOF

ln -s "$NGINX_FILE" "$NGINX_LINK"

nginx -t || die "Nginx validation failed. Pterodactyl config was not edited."

systemctl reload nginx

# 8. SSL CERTIFICATE

info "Preparing Let's Encrypt certificate..."

read -rp "Email for SSL renewal notices: " SSL_EMAIL

[[ "$SSL_EMAIL" == *@*.* ]] || die "Invalid email address."

certbot certonly \
    --webroot \
    -w "$WEBROOT" \
    -d "$DOMAIN" \
    --email "$SSL_EMAIL" \
    --agree-tos \
    --non-interactive \
    --keep-until-expiring

# 9. WEB AUTHENTICATION

info "Creating web login..."

read -rp "Web username: " WEB_USER

[[ "$WEB_USER" =~ ^[a-zA-Z0-9_-]{3,32}$ ]] || \
    die "Username must be 3-32 characters (letters, numbers, _ or -)."

htpasswd -B -c "$AUTH_FILE" "$WEB_USER"
chmod 640 "$AUTH_FILE"
chown root:www-data "$AUTH_FILE"

# 10. FINAL HTTPS CONFIG

info "Enabling HTTPS..."

cat > "$NGINX_FILE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location /.well-known/acme-challenge/ {
        root $WEBROOT;
    }

    location / {
        return 301 https://\\$host\\$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN;

    ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;

    client_max_body_size 50m;

    location / {
        auth_basic "RENClouds PRO MAX";
        auth_basic_user_file $AUTH_FILE;

        proxy_pass http://127.0.0.1:$WEB_PORT;
        proxy_http_version 1.1;

        proxy_set_header Host \\$host;
        proxy_set_header Upgrade \\$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Real-IP \\$remote_addr;
        proxy_set_header X-Forwarded-For \\$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;

        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
EOF

nginx -t || die "Final Nginx validation failed. Check $NGINX_FILE"

systemctl reload nginx

# 11. AUTO RENEW HOOK

mkdir -p /etc/letsencrypt/renewal-hooks/deploy

cat > /etc/letsencrypt/renewal-hooks/deploy/renclouds-reload-nginx <<'EOF'
#!/bin/sh
nginx -t && systemctl reload nginx
EOF

chmod +x /etc/letsencrypt/renewal-hooks/deploy/renclouds-reload-nginx

systemctl enable --now certbot.timer || true

# 12. FINISH

echo ""
echo "=========================================="
echo "       RENCLOUDS INSTALLATION DONE"
echo "=========================================="

echo "DOMAIN: https://$DOMAIN"
echo "ANDROID: $ANDROID_NAME"
echo "WEB: $WEB_NAME"
echo "ADB: 127.0.0.1:$ADB_PORT"
echo "RAM: $REDROID_RAM"
echo "CPU: $REDROID_CPU"
echo "DATA: $DATA"

echo ""
echo "=== ANDROID VERSION ==="
docker exec "$ANDROID_NAME" getprop ro.build.version.release

echo ""
echo "=== CONTAINERS ==="
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'

echo ""
echo "PTERODACTYL CONFIGURATION WAS NOT EDITED."
echo "=========================================="
