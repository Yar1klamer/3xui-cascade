#!/usr/bin/env bash
# Backup and restore 3x-ui DB, nginx configs, Let's Encrypt certs, cover site, UFW, and sysctl.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

ACTION="${1:-}"
TARGET="${2:-}"
BACKUP_DIR="/root/cascade-backups"

require_root

case "$ACTION" in
  backup)
    mkdir -p "$BACKUP_DIR"
    out="${TARGET:-${BACKUP_DIR}/cascade-$(hostname)-$(date +%Y%m%d_%H%M%S).tar.gz}"
    paths=()
    for p in /etc/x-ui/x-ui.db /etc/nginx /etc/letsencrypt /var/www/html /etc/sysctl.d/99-cascade.conf /etc/ufw; do
      [[ -e "$p" ]] && paths+=("${p#/}")
    done
    (( ${#paths[@]} > 0 )) || die "No target files found to back up."
    tar -czf "$out" -C / "${paths[@]}"
    chmod 600 "$out"
    log_ok "Archive created: ${out}"
    ;;
  restore)
    [[ -f "$TARGET" ]] || die "Usage: sudo $0 restore /path/to/archive.tar.gz"
    systemctl stop x-ui nginx >/dev/null 2>&1 || true
    tar -xzf "$TARGET" -C /
    nginx -t
    systemctl start x-ui nginx
    log_ok "Restored from ${TARGET} and restarted services."
    ;;
  list)
    ls -lh "$BACKUP_DIR" 2>/dev/null || echo "No backups in ${BACKUP_DIR}"
    ;;
  *)
    echo "Usage: sudo $0 {backup [out.tar.gz]|restore <archive.tar.gz>|list}"
    exit 1
    ;;
esac
