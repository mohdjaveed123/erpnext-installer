#!/usr/bin/env bash
#
# Update the Cloudflare Origin Certificate used by ERPNext's Nginx origin.
# Usage:
#   sudo cloudflare-erpnext-ssl-update /path/to/origin-cert.pem /path/to/origin-key.pem
#
set -Eeuo pipefail
umask 077

DOMAIN="erp.javeed.in"
SSL_DIR="/etc/ssl/erpnext"
LIVE_CERT="${SSL_DIR}/${DOMAIN}.crt"
LIVE_KEY="${SSL_DIR}/${DOMAIN}.key"
CA_FILE="${SSL_DIR}/cloudflare-origin-rsa-root.pem"
BACKUP_ROOT="${SSL_DIR}/backups"
CA_URL="https://developers.cloudflare.com/ssl/static/origin_ca_rsa_root.pem"

log() { printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run with sudo/root."
[[ $# -eq 2 ]] || die "Usage: $0 /path/to/origin-cert.pem /path/to/origin-key.pem"
SRC_CERT="$(readlink -f -- "$1")"
SRC_KEY="$(readlink -f -- "$2")"
[[ -r "$SRC_CERT" && -f "$SRC_CERT" ]] || die "Certificate file is not readable: $SRC_CERT"
[[ -r "$SRC_KEY" && -f "$SRC_KEY" ]] || die "Private key file is not readable: $SRC_KEY"
command -v openssl >/dev/null || die "openssl is required."
command -v nginx >/dev/null || die "nginx is required."
command -v systemctl >/dev/null || die "systemctl is required."
command -v curl >/dev/null || die "curl is required."

install -d -o root -g root -m 750 "$SSL_DIR" "$BACKUP_ROOT"

log "Checking certificate hostname and validity"
openssl x509 -in "$SRC_CERT" -noout >/dev/null || die "Invalid certificate PEM."
openssl x509 -in "$SRC_CERT" -checkhost "$DOMAIN" >/dev/null 2>&1 || die "Certificate does not cover $DOMAIN."
openssl x509 -in "$SRC_CERT" -checkend 0 >/dev/null || die "Certificate is expired."

log "Checking that the private key matches the certificate"
CERT_PUB="$(openssl x509 -in "$SRC_CERT" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}')"
KEY_PUB="$(openssl pkey -in "$SRC_KEY" -pubout -outform DER | sha256sum | awk '{print $1}')"
[[ "$CERT_PUB" == "$KEY_PUB" ]] || die "Certificate and private key do not match."

log "Checking Cloudflare Origin CA trust chain"
if [[ ! -s "$CA_FILE" ]]; then
  tmp_ca="$(mktemp)"
  trap 'rm -f "${tmp_ca:-}"' EXIT
  curl --fail --silent --show-error --location "$CA_URL" -o "$tmp_ca" || die "Could not download Cloudflare Origin RSA root CA."
  openssl x509 -in "$tmp_ca" -noout >/dev/null || die "Downloaded CA file is not a valid certificate."
  install -o root -g root -m 644 "$tmp_ca" "$CA_FILE"
fi
openssl verify -CAfile "$CA_FILE" "$SRC_CERT" || die "Certificate chain verification failed."

STAMP="$(date '+%Y%m%d-%H%M%S')"
BACKUP_DIR="${BACKUP_ROOT}/${STAMP}"
install -d -o root -g root -m 700 "$BACKUP_DIR"
[[ ! -e "$LIVE_CERT" ]] || cp -a "$LIVE_CERT" "$BACKUP_DIR/"
[[ ! -e "$LIVE_KEY" ]] || cp -a "$LIVE_KEY" "$BACKUP_DIR/"
log "Backup saved to $BACKUP_DIR"

STAGE_CERT="$(mktemp "${SSL_DIR}/.origin-cert.XXXXXX")"
STAGE_KEY="$(mktemp "${SSL_DIR}/.origin-key.XXXXXX")"
cleanup() { rm -f "${STAGE_CERT:-}" "${STAGE_KEY:-}" "${tmp_ca:-}"; }
trap cleanup EXIT
install -o root -g root -m 644 "$SRC_CERT" "$STAGE_CERT"
install -o root -g root -m 600 "$SRC_KEY" "$STAGE_KEY"

restore_old() {
  log "Restoring previous certificate and key"
  if [[ -f "$BACKUP_DIR/$(basename "$LIVE_CERT")" ]]; then
    cp -a "$BACKUP_DIR/$(basename "$LIVE_CERT")" "$LIVE_CERT"
  else
    rm -f "$LIVE_CERT"
  fi
  if [[ -f "$BACKUP_DIR/$(basename "$LIVE_KEY")" ]]; then
    cp -a "$BACKUP_DIR/$(basename "$LIVE_KEY")" "$LIVE_KEY"
  else
    rm -f "$LIVE_KEY"
  fi
}

log "Installing new certificate and private key"
install -o root -g root -m 644 "$STAGE_CERT" "$LIVE_CERT"
install -o root -g root -m 600 "$STAGE_KEY" "$LIVE_KEY"

log "Validating Nginx configuration"
if ! nginx -t; then
  restore_old
  nginx -t || true
  die "Nginx validation failed. Previous files were restored."
fi

log "Reloading Nginx"
if ! systemctl reload nginx; then
  restore_old
  nginx -t && systemctl reload nginx || true
  die "Nginx reload failed. Previous files were restored."
fi

log "Certificate update completed successfully"
openssl x509 -in "$LIVE_CERT" -noout -subject -issuer -dates
systemctl --no-pager --full status nginx | sed -n '1,8p'
printf '\nBackup: %s\n' "$BACKUP_DIR"
printf 'Note: This script does not change Cloudflare Tunnel settings or reboot the server.\n'
