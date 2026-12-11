#!/usr/bin/env bash
# OS package setup, kernel tuning (BBR), UFW firewall, 3x-ui installation, geodata, and Let's Encrypt TLS.

set -Eeuo pipefail

install_base_packages() {
  log_info "Installing base system packages..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq \
    curl wget git jq sqlite3 unzip ca-certificates gnupg \
    python3 nginx certbot ufw uuid-runtime dnsutils openssl
  log_ok "Base packages ready."
}

configure_sysctl_bbr() {
  log_info "Applying BBR and network sysctl tuning..."
  cat > /etc/sysctl.d/99-cascade.conf <<'EOF'
# 3xui-cascade network & BBR tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_mtu_probing = 1
EOF
  sysctl --system >/dev/null 2>&1 || log_warn "sysctl apply returned warnings (ignored on some virtualized kernels)."
  log_ok "Sysctl tuned (BBR if supported by kernel)."
}

configure_firewall() {
  local ssh_port="${1:-$(detect_ssh_port)}"
  local sub_port="${2:-45220}"
  local panel_port="${3:-38107}"

  log_info "Configuring UFW firewall (public: ${ssh_port}/tcp, 80/tcp, 443/tcp)..."
  ufw --force enable >/dev/null 2>&1 || true
  ufw default deny incoming >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true

  ufw allow "${ssh_port}/tcp" >/dev/null 2>&1 || true
  ufw allow 80/tcp >/dev/null 2>&1 || true
  ufw allow 443/tcp >/dev/null 2>&1 || true

  # Ensure internal/legacy ports are never exposed externally
  for p in "$sub_port" "$panel_port" 2053 8443 7443 9443; do
    ufw delete allow "${p}/tcp" >/dev/null 2>&1 || true
    ufw delete allow "${p}" >/dev/null 2>&1 || true
  done
  ufw delete allow 443/udp >/dev/null 2>&1 || true
  ufw reload >/dev/null 2>&1 || true
  log_ok "UFW configured cleanly."
}

install_or_verify_3xui() {
  local panel_port="$1"
  local panel_path="$2"
  local admin_user="${3:-}"
  local admin_pass="${4:-}"

  if [[ -x "$XUI_BIN" && -f "$XUIDB" ]]; then
    log_ok "3x-ui already installed ($($XUI_BIN -v 2>/dev/null || echo 'present'))."
    return 0
  fi

  log_info "Installing latest MHSanaei/3x-ui non-interactively..."
  local tmp_inst
  tmp_inst=$(mktemp /tmp/3xui-install.XXXXXX.sh)
  curl -fsSL "https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh" -o "$tmp_inst"
  chmod +x "$tmp_inst"

  export XUI_NONINTERACTIVE=1
  export XUI_DB_TYPE=sqlite
  export XUI_SSL_MODE=none
  export XUI_PANEL_PORT="$panel_port"
  export XUI_WEB_BASE_PATH="${panel_path#/}"
  XUI_WEB_BASE_PATH="${XUI_WEB_BASE_PATH%/}"
  if [[ -n "$admin_user" ]]; then
    export XUI_USERNAME="$admin_user"
  fi
  if [[ -n "$admin_pass" ]]; then
    export XUI_PASSWORD="$admin_pass"
  fi

  bash "$tmp_inst"
  rm -f "$tmp_inst"

  [[ -x "$XUI_BIN" ]] || die "3x-ui installation failed (${XUI_BIN} missing)."
  log_ok "3x-ui installed successfully."
}

ensure_geodata() {
  local bin_dir="/usr/local/x-ui/bin"
  mkdir -p "$bin_dir"
  if [[ ! -s "${bin_dir}/geoip.dat" ]]; then
    log_info "Downloading geoip.dat..."
    curl -fsSL "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" -o "${bin_dir}/geoip.dat" || true
  fi
  if [[ ! -s "${bin_dir}/geosite.dat" ]]; then
    log_info "Downloading geosite.dat..."
    curl -fsSL "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" -o "${bin_dir}/geosite.dat" || true
  fi
  if [[ ! -s "${bin_dir}/geosite_RU.dat" ]]; then
    log_info "Downloading Russia geosite_RU.dat..."
    curl -fsSL "https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geosite.dat" -o "${bin_dir}/geosite_RU.dat" 2>/dev/null || true
  fi
  if [[ ! -s "${bin_dir}/geoip_RU.dat" ]]; then
    log_info "Downloading Russia geoip_RU.dat..."
    curl -fsSL "https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geoip.dat" -o "${bin_dir}/geoip_RU.dat" 2>/dev/null || true
  fi
}

issue_tls_certificate() {
  local domain="$1"
  local email="$2"
  local skip_certbot="${3:-false}"
  local force_renew="${4:-false}"

  local live_dir="/etc/letsencrypt/live/${domain}"
  if [[ "$skip_certbot" == "true" ]]; then
    [[ -f "${live_dir}/fullchain.pem" && -f "${live_dir}/privkey.pem" ]] \
      || die "--skip-certbot set, but certificates missing in ${live_dir}"
    log_ok "Using existing certificates in ${live_dir}"
    return 0
  fi

  if [[ -f "${live_dir}/fullchain.pem" && -f "${live_dir}/privkey.pem" && "$force_renew" != "true" ]]; then
    log_ok "Valid Let's Encrypt certificate already exists for ${domain}."
    return 0
  fi

  log_info "Obtaining Let's Encrypt certificate for ${domain} via standalone HTTP-01..."
  systemctl stop nginx >/dev/null 2>&1 || true

  local cert_args=(
    certonly --standalone --non-interactive --agree-tos
    --email "$email" -d "$domain" --key-type ecdsa --elliptic-curve secp256r1
  )
  if ! certbot "${cert_args[@]}"; then
    systemctl start nginx >/dev/null 2>&1 || true
    die "Certbot failed for ${domain}. Ensure port 80/tcp is reachable and DNS A-record points to this server."
  fi

  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh <<'EOF'
#!/usr/bin/env bash
nginx -t && systemctl reload nginx
EOF
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
  log_ok "Certificate issued for ${domain}"
}
