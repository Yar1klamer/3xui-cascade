#!/usr/bin/env bash
# Clean HTTP/2 + TLS 1.2/1.3 nginx configuration without stream/ssl_preread/REALITY conflicts.

set -Eeuo pipefail

write_clean_nginx_main_conf() {
  local conf="/etc/nginx/nginx.conf"
  local workers="auto"

  cat > "$conf" <<EOF
user www-data;
worker_processes ${workers};
pid /run/nginx.pid;
error_log /var/log/nginx/error.log warn;
include /etc/nginx/modules-enabled/*.conf;

events {
    worker_connections 2048;
    multi_accept on;
}

http {
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65;
    types_hash_max_size 2048;
    server_tokens off;

    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    access_log /var/log/nginx/access.log;

    gzip on;
    gzip_vary on;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml text/javascript image/svg+xml;

    include /etc/nginx/conf.d/*.conf;
    include /etc/nginx/sites-enabled/*;
}
EOF
  if [[ -d /etc/nginx/stream-enabled ]]; then
    for f in /etc/nginx/stream-enabled/*.conf; do
      [[ -e "$f" ]] || continue
      mv "$f" "${f}.disabled"
    done
  fi
  rm -f /etc/nginx/sites-enabled/default
}

build_legacy_locations_block() {
  local legacy_json="${1:-[]}"
  python3 - "$legacy_json" <<'PY'
import json, sys

items = json.loads(sys.argv[1] or "[]")
blocks = []
for item in items:
    net = item.get("network")
    port = item.get("port")
    path = item.get("path") or ""
    if not port or not path:
        continue
    if net == "ws":
        blocks.append(f"""    # Preserved migration WS location
    location {path} {{
        access_log off;
        proxy_pass http://127.0.0.1:{port};
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
    }}""")
    elif net == "grpc":
        loc = path if path.startswith("/") else f"/{path}"
        blocks.append(f"""    # Preserved migration gRPC location
    location {loc} {{
        access_log off;
        grpc_pass grpc://127.0.0.1:{port};
        grpc_set_header Host $host;
        grpc_set_header X-Real-IP $remote_addr;
        grpc_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
    }}""")
print("\n\n".join(blocks))
PY
}

write_nginx_site_vhost() {
  local domain="$1"
  local xhttp_path="$2"
  local panel_port="$3"
  local panel_path="$4"
  local sub_port="$5"
  local sub_path="$6"
  local panel_access="${7:-path}"   # path|secret-path | ip|ip-allow | localhost
  local allow_ip="${8:-}"
  local uds_path="${9:-/dev/shm/uds2023.sock}"
  local web_root="${10:-/var/www/html}"
  local legacy_json="${11:-[]}"

  local cert_full="/etc/letsencrypt/live/${domain}/fullchain.pem"
  local cert_key="/etc/letsencrypt/live/${domain}/privkey.pem"
  local http2_mode
  http2_mode=$(detect_nginx_http2_mode)

  local listen_443="    listen 443 ssl;\n    listen [::]:443 ssl;\n    http2 on;"
  if [[ "$http2_mode" == "legacy" ]]; then
    listen_443="    listen 443 ssl http2;\n    listen [::]:443 ssl http2;"
  fi

  local panel_block=""
  case "$panel_access" in
    localhost)
      panel_block="    # Panel access disabled on public HTTPS (localhost access only: 127.0.0.1:${panel_port}${panel_path})"
      ;;
    ip|ip-allow)
      if ! validate_ipv4 "$allow_ip"; then
        die "--panel-access ${panel_access} requires a valid --admin-ip IPv4 address."
      fi
      panel_block=$(cat <<EOF
    # Panel accessible only from ${allow_ip}; all others receive 404
    location ^~ ${panel_path} {
        if (\$remote_addr != "${allow_ip}") { return 404; }
        proxy_pass https://127.0.0.1:${panel_port};
        proxy_ssl_verify off;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
    }
EOF
)
      ;;
    path|secret-path|*)
      panel_block=$(cat <<EOF
    # Panel behind secret base path (local TLS upstream)
    location ^~ ${panel_path} {
        proxy_pass https://127.0.0.1:${panel_port};
        proxy_ssl_verify off;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
    }
EOF
)
      ;;
  esac

  local legacy_block=""
  if [[ "$legacy_json" != "[]" && -n "$legacy_json" ]]; then
    legacy_block=$(build_legacy_locations_block "$legacy_json")
  fi

  local sub_no_trail="${sub_path%/}"

  mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
  local vhost="/etc/nginx/sites-available/${domain}.conf"

  {
    cat <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    location /.well-known/acme-challenge/ {
        root ${web_root};
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
EOF
    printf '%b\n' "$listen_443"
    cat <<EOF
    server_name ${domain};
    server_tokens off;

    ssl_certificate     ${cert_full};
    ssl_certificate_key ${cert_key};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    root ${web_root};
    index index.html;
    error_page 404 /404.html;

    # VLESS + XHTTP via Unix Domain Socket (gRPC over HTTP/2 upstream)
    location ${xhttp_path} {
        access_log off;
        grpc_pass unix:${uds_path};
        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
        grpc_socket_keepalive on;
        client_max_body_size 0;
    }

    # 3x-ui subscription endpoint (supports Base64, Clash/Mihomo autodetect, Xray JSON)
    location ^~ ${sub_no_trail} {
        proxy_pass http://127.0.0.1:${sub_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }

${panel_block}
EOF
    if [[ -n "$legacy_block" ]]; then
      printf '\n%s\n' "$legacy_block"
    fi
    cat <<EOF

    location = /404.html {
        internal;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  } > "$vhost"

  ln -sf "$vhost" "/etc/nginx/sites-enabled/${domain}.conf"
  nginx -t || die "nginx configuration syntax check failed."
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx
  log_ok "nginx configured cleanly on :443 for ${domain} (HTTP/2 ${http2_mode}, TLS 1.2/1.3)."
}
