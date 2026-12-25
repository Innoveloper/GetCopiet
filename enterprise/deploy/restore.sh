#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <path/to/copiet-backup-YYYYMMDD-HHMMSS.tar.gz> [--yes]" >&2
    exit 1
fi

ARCHIVE="$1"
AUTO_CONFIRM="${2:-}"

if [[ ! -f "${ARCHIVE}" ]]; then
    echo "Error: Backup archive not found: ${ARCHIVE}" >&2
    exit 1
fi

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

POSTGRES_USER="${POSTGRES_USER:-copiet}"
POSTGRES_DB="${POSTGRES_DB:-copiet_enterprise}"

if [[ "${AUTO_CONFIRM}" != "--yes" ]]; then
    read -r -p "This will overwrite database '${POSTGRES_DB}', uploads, WhatsApp sessions, and Caddy state. Continue? [y/N] " reply
    if [[ ! "${reply}" =~ ^[Yy]$ ]]; then
        echo "Restore aborted."
        exit 0
    fi
fi

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

resolve_volume() {
    local logical_name="$1"
    docker volume ls --filter "label=com.docker.compose.volume=${logical_name}" --format '{{.Name}}' | head -n 1
}

restore_volume() {
    local logical_name="$1"
    local src_dir="$2"
    if [[ ! -d "${src_dir}" ]]; then
        return 0
    fi
    local vol_name
    vol_name="$(resolve_volume "${logical_name}")"
    if [[ -n "${vol_name}" ]]; then
        docker run --rm -v "${vol_name}:/dst" -v "${src_dir}:/src:ro" alpine:3.20 \
            sh -c 'rm -rf /dst/* /dst/.[!.]* 2>/dev/null || true; cp -a /src/. /dst/ 2>/dev/null || true'
    else
        echo "Warning: volume '${logical_name}' not found; skipping restore." >&2
    fi
}

echo "[restore] Extracting ${ARCHIVE}..."
tar -xzf "${ARCHIVE}" -C "${WORK_DIR}"

if [[ ! -f "${WORK_DIR}/database.dump" ]]; then
    echo "Error: Archive does not contain database.dump" >&2
    exit 1
fi

echo "[restore] Stopping server and whatsapp..."
docker compose -f "${COMPOSE_FILE}" stop server web whatsapp || true

if [[ -f "${WORK_DIR}/.env" ]]; then
    echo "[restore] Restoring .env configuration..."
    cp "${WORK_DIR}/.env" "${ENV_FILE}"
fi

echo "[restore] Ensuring database container is running..."
docker compose -f "${COMPOSE_FILE}" up -d database
until docker compose -f "${COMPOSE_FILE}" exec -T database pg_isready -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" >/dev/null 2>&1; do
    sleep 2
done

echo "[restore] Restoring PostgreSQL database '${POSTGRES_DB}'..."
docker compose -f "${COMPOSE_FILE}" exec -T database \
    pg_restore -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --clean --if-exists --no-owner < "${WORK_DIR}/database.dump"

echo "[restore] Restoring uploads, WhatsApp sessions, and Caddy state..."
restore_volume "copietStorage" "${WORK_DIR}/uploads"
restore_volume "copietWhatsapp" "${WORK_DIR}/whatsapp-sessions"
restore_volume "copietCaddyData" "${WORK_DIR}/caddy-data"
restore_volume "copietCaddyConfig" "${WORK_DIR}/caddy-config"

echo "[restore] Restarting enterprise stack..."
docker compose -f "${COMPOSE_FILE}" up -d

echo "[restore] Running diagnostics..."
"${SCRIPT_DIR}/doctor.sh" || true
echo "[restore] Done."
