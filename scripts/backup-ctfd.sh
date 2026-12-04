#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CTFD_DIR="${CTFD_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/ctfd}"
RETENTION_HOURS="${RETENTION_HOURS:-72}"
UPLOADS_MODE="${UPLOADS_MODE:-archive}" # archive | mirror
REMOTE_SYNC_TARGET="${REMOTE_SYNC_TARGET:-}" # contoh: backupuser@10.0.0.5:/backups/arkav-ctfd/

TS="$(date +%F_%H%M%S)"
DEST="${BACKUP_ROOT}/${TS}"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

if [ ! -f "${CTFD_DIR}/docker-compose.yml" ]; then
  echo "ERROR: docker-compose.yml tidak ditemukan di CTFD_DIR=${CTFD_DIR}" >&2
  exit 1
fi

cd "${CTFD_DIR}"
mkdir -p "${DEST}"

# Load .env jika ada (CTFD_DB_USER, CTFD_DB_PASSWORD, CTFD_DB_NAME, dll.)
if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

DB_USER="${CTFD_DB_USER:-ctfd}"
DB_PASS="${CTFD_DB_PASSWORD:-ctfd}"
DB_NAME="${CTFD_DB_NAME:-ctfd}"

log "Memulai backup CTFd++ dari ${CTFD_DIR} ke ${DEST}"

# 1. Dump MariaDB secara konsisten tanpa lock panjang (-T wajib untuk non-interactive/cron)
docker compose exec -T db mariadb-dump \
  -u"${DB_USER}" -p"${DB_PASS}" \
  --single-transaction --quick --routines --triggers \
  "${DB_NAME}" | gzip -c > "${DEST}/db.sql.gz"

# Pastikan file dump tidak kosong / korup
gzip -t "${DEST}/db.sql.gz"

# 2. Backup uploads (attachment soal + solver/script peserta)
if [ -d "${CTFD_DIR}/.data/CTFd/uploads" ]; then
  if [ "${UPLOADS_MODE}" = "mirror" ]; then
    mkdir -p "${BACKUP_ROOT}/uploads-latest"
    rsync -a --delete "${CTFD_DIR}/.data/CTFd/uploads/" "${BACKUP_ROOT}/uploads-latest/"
  else
    tar -czf "${DEST}/uploads.tar.gz" -C "${CTFD_DIR}/.data/CTFd" uploads
  fi
else
  log "WARNING: ${CTFD_DIR}/.data/CTFd/uploads tidak ditemukan, dilewati."
fi

# 3. Backup logs
if [ -d "${CTFD_DIR}/.data/CTFd/logs" ]; then
  tar -czf "${DEST}/logs.tar.gz" -C "${CTFD_DIR}/.data/CTFd" logs
fi

# 4. Backup file konfigurasi & secrets penting
cp -f "${CTFD_DIR}/docker-compose.yml" "${DEST}/"
[ -f "${CTFD_DIR}/docker-compose.override.yml" ] && cp -f "${CTFD_DIR}/docker-compose.override.yml" "${DEST}/"
[ -f "${CTFD_DIR}/.env" ] && cp -f "${CTFD_DIR}/.env" "${DEST}/"
[ -f "${CTFD_DIR}/.ctfd_secret_key" ] && cp -f "${CTFD_DIR}/.ctfd_secret_key" "${DEST}/"

# 5. Rotasi snapshot lama (jaga disk tidak penuh)
if [ "${RETENTION_HOURS}" -gt 0 ]; then
  find "${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d \
    -regextype posix-extended -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}' \
    -mmin +"$((RETENTION_HOURS * 60))" -exec rm -rf {} +
fi

# 6. Optional: sync off-site ke server lain via rsync
if [ -n "${REMOTE_SYNC_TARGET}" ]; then
  log "Mengirim backup ke remote: ${REMOTE_SYNC_TARGET}"
  rsync -az --delete "${BACKUP_ROOT}/" "${REMOTE_SYNC_TARGET}"
fi

log "Backup selesai: ${DEST}"
