#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPOSE_FILE="${MODULE_DIR}/docker-compose.yaml"
ENV_FILE="${MODULE_DIR}/.env"

if [[ -f "${ENV_FILE}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
fi

BACKUP_DIR="${BACKUP_DIR:-${MODULE_DIR}/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
POSTGRES_USER="${POSTGRES_USER:-copiet}"
POSTGRES_DB="${POSTGRES_DB:-copiet_enterprise}"

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
WORK_DIR="$(mktemp -d)"
ARCHIVE="${BACKUP_DIR}/copiet-backup-${TIMESTAMP}.tar.gz"

cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

resolve_volume() {
    local logical_name="$1"
    docker volume ls --filter "label=com.docker.compose.volume=${logical_name}" --format '{{.Name}}' | head -n 1
}

backup_volume() {
    local logical_name="$1"
    local target_dir="$2"
    local vol_name
    vol_name="$(resolve_volume "${logical_name}")"
    mkdir -p "${target_dir}"
    if [[ -n "${vol_name}" ]]; then
        docker run --rm -v "${vol_name}:/src:ro" -v "${target_dir}:/dst" alpine:3.20 \
            sh -c 'cp -a /src/. /dst/ 2>/dev/null || true'
    else
        echo "Warning: volume '${logical_name}' not found; skipping." >&2
    fi
}

mkdir -p "${BACKUP_DIR}"

echo "[backup] Snapshotting .env, compose config, and image digests..."
if [[ -f "${ENV_FILE}" ]]; then
    cp "${ENV_FILE}" "${WORK_DIR}/.env"
fi
cp "${COMPOSE_FILE}" "${WORK_DIR}/docker-compose.yaml"
docker compose -f "${COMPOSE_FILE}" images --format json > "${WORK_DIR}/images.lock" 2>/dev/null || true

echo "[backup] Dumping PostgreSQL database '${POSTGRES_DB}'..."
docker compose -f "${COMPOSE_FILE}" exec -T database \
    pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -Fc > "${WORK_DIR}/database.dump"

echo "[backup] Archiving uploads, WhatsApp sessions, and Caddy state..."
backup_volume "copietStorage" "${WORK_DIR}/uploads"
backup_volume "copietWhatsapp" "${WORK_DIR}/whatsapp-sessions"
backup_volume "copietCaddyData" "${WORK_DIR}/caddy-data"
backup_volume "copietCaddyConfig" "${WORK_DIR}/caddy-config"

cat > "${WORK_DIR}/manifest.txt" <<EOF
timestamp=${TIMESTAMP}
database=${POSTGRES_DB}
components=database,env,compose,images-lock,uploads,whatsapp-sessions,caddy-data,caddy-config
EOF

tar -czf "${ARCHIVE}" -C "${WORK_DIR}" .
echo "[backup] Created archive: ${ARCHIVE}"

if [[ "${RETENTION_DAYS}" =~ ^[0-9]+$ ]]; then
    find "${BACKUP_DIR}" -name 'copiet-backup-*.tar.gz' -type f -mtime +"${RETENTION_DAYS}" -delete
fi
echo "[backup] Done."
