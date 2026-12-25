#!/usr/bin/env bash
set -euo pipefail

DEPLOY_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --deploy-dir)
            DEPLOY_DIR="${2:-}"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

DEPLOY_DIR="${DEPLOY_DIR:-$(pwd)}"
COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yaml"
if [[ ! -f "${COMPOSE_FILE}" && -f "${DEPLOY_DIR}/docker-compose.yml" ]]; then
    COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yml"
fi

if [[ ! -f "${COMPOSE_FILE}" ]]; then
    echo "Error: docker-compose.yaml not found in ${DEPLOY_DIR}" >&2
    exit 1
fi

ENV_FILE=""
if [[ -f "${DEPLOY_DIR}/stack.env" ]]; then
    ENV_FILE="${DEPLOY_DIR}/stack.env"
elif [[ -f "${DEPLOY_DIR}/.env" ]]; then
    ENV_FILE="${DEPLOY_DIR}/.env"
fi

if [[ -n "${ENV_FILE}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
fi

BACKUP_DIR="${BACKUP_DIR:-${DEPLOY_DIR}/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
POSTGRES_USER="${POSTGRES_USER:-copiet}"
POSTGRES_DB="${POSTGRES_DB:-copiet_cloud}"

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
WORK_DIR="$(mktemp -d)"
ARCHIVE="${BACKUP_DIR}/copiet-backup-${TIMESTAMP}.tar.gz"

cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

mkdir -p "${BACKUP_DIR}" "${WORK_DIR}/volumes"

if [[ -n "${ENV_FILE}" ]]; then
    cp "${ENV_FILE}" "${WORK_DIR}/$(basename "${ENV_FILE}")"
fi
cp "${COMPOSE_FILE}" "${WORK_DIR}/$(basename "${COMPOSE_FILE}")"
docker compose -f "${COMPOSE_FILE}" images --format json > "${WORK_DIR}/images.lock" 2>/dev/null || true

echo "[backup] Dumping PostgreSQL database '${POSTGRES_DB}'..."
docker compose -f "${COMPOSE_FILE}" exec -T database \
    pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -Fc > "${WORK_DIR}/database.dump"

echo "[backup] Archiving Docker volumes..."
PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(basename "${DEPLOY_DIR}" | tr '[:upper:]' '[:lower:]')}"
for logical_name in $(docker compose -f "${COMPOSE_FILE}" config --volumes 2>/dev/null || true); do
    if [[ "${logical_name}" == *"Db"* || "${logical_name}" == *"Database"* || "${logical_name}" == *"dbVolumes"* ]]; then
        continue
    fi
    vol_name="$(docker volume ls --filter "label=com.docker.compose.volume=${logical_name}" --format '{{.Name}}' | head -n 1)"
    if [[ -z "${vol_name}" ]] && docker volume inspect "${PROJECT_NAME}_${logical_name}" >/dev/null 2>&1; then
        vol_name="${PROJECT_NAME}_${logical_name}"
    elif [[ -z "${vol_name}" ]] && docker volume inspect "${logical_name}" >/dev/null 2>&1; then
        vol_name="${logical_name}"
    fi
    if [[ -n "${vol_name}" ]]; then
        docker run --rm -v "${vol_name}:/src:ro" -v "${WORK_DIR}/volumes:/dst" alpine:3.20 \
            tar -czf "/dst/${logical_name}.tar.gz" -C /src .
    fi
done

cat > "${WORK_DIR}/manifest.txt" <<EOF
timestamp=${TIMESTAMP}
database=${POSTGRES_DB}
env_file=$(basename "${ENV_FILE:-none}")
compose_file=$(basename "${COMPOSE_FILE}")
EOF

tar -czf "${ARCHIVE}" -C "${WORK_DIR}" .
echo "[backup] Created archive: ${ARCHIVE}"

if [[ "${RETENTION_DAYS}" =~ ^[0-9]+$ ]]; then
    find "${BACKUP_DIR}" -name 'copiet-backup-*.tar.gz' -type f -mtime +"${RETENTION_DAYS}" -delete
fi
