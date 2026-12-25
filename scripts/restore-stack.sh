#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <path/to/copiet-backup-YYYYMMDD-HHMMSS.tar.gz> [--deploy-dir <path>] [--yes]" >&2
    exit 1
fi

ARCHIVE="$1"
shift

DEPLOY_DIR=""
AUTO_CONFIRM="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --deploy-dir)
            DEPLOY_DIR="${2:-}"
            shift 2
            ;;
        --yes)
            AUTO_CONFIRM="true"
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

if [[ ! -f "${ARCHIVE}" ]]; then
    echo "Error: Backup archive not found: ${ARCHIVE}" >&2
    exit 1
fi

DEPLOY_DIR="${DEPLOY_DIR:-$(cd "$(dirname "${ARCHIVE}")/.." && pwd)}"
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

POSTGRES_USER="${POSTGRES_USER:-copiet}"
POSTGRES_DB="${POSTGRES_DB:-copiet_cloud}"

if [[ "${AUTO_CONFIRM}" != "true" ]]; then
    read -r -p "This will overwrite database '${POSTGRES_DB}', volumes, and env config in ${DEPLOY_DIR}. Continue? [y/N] " reply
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

echo "[restore] Extracting ${ARCHIVE}..."
tar -xzf "${ARCHIVE}" -C "${WORK_DIR}"

if [[ ! -f "${WORK_DIR}/database.dump" ]]; then
    echo "Error: Archive does not contain database.dump" >&2
    exit 1
fi

echo "[restore] Stopping application containers..."
docker compose -f "${COMPOSE_FILE}" stop server web whatsapp || true

if [[ -f "${WORK_DIR}/stack.env" ]]; then
    cp "${WORK_DIR}/stack.env" "${DEPLOY_DIR}/stack.env"
elif [[ -f "${WORK_DIR}/.env" ]]; then
    cp "${WORK_DIR}/.env" "${DEPLOY_DIR}/.env"
fi

echo "[restore] Ensuring database container is running..."
docker compose -f "${COMPOSE_FILE}" up -d database
until docker compose -f "${COMPOSE_FILE}" exec -T database pg_isready -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" >/dev/null 2>&1; do
    sleep 2
done

echo "[restore] Restoring PostgreSQL database '${POSTGRES_DB}'..."
docker compose -f "${COMPOSE_FILE}" exec -T database \
    pg_restore -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --clean --if-exists --no-owner < "${WORK_DIR}/database.dump"

if [[ -d "${WORK_DIR}/volumes" ]]; then
    echo "[restore] Restoring Docker volumes..."
    PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(basename "${DEPLOY_DIR}" | tr '[:upper:]' '[:lower:]')}"
    for entry in "${WORK_DIR}/volumes"/*; do
        [[ -e "${entry}" ]] || continue
        logical_name="$(basename "${entry}" .tar.gz)"
        vol_name="$(docker volume ls --filter "label=com.docker.compose.volume=${logical_name}" --format '{{.Name}}' | head -n 1)"
        if [[ -z "${vol_name}" ]] && docker volume inspect "${PROJECT_NAME}_${logical_name}" >/dev/null 2>&1; then
            vol_name="${PROJECT_NAME}_${logical_name}"
        elif [[ -z "${vol_name}" ]] && docker volume inspect "${logical_name}" >/dev/null 2>&1; then
            vol_name="${logical_name}"
        fi
        if [[ -n "${vol_name}" ]]; then
            if [[ -f "${entry}" && "${entry}" == *.tar.gz ]]; then
                docker run --rm -v "${vol_name}:/dst" -v "${WORK_DIR}/volumes:/src:ro" alpine:3.20 \
                    sh -c "rm -rf /dst/* /dst/.[!.]* 2>/dev/null || true; tar -xzf \"/src/${logical_name}.tar.gz\" -C /dst"
            elif [[ -d "${entry}" ]]; then
                docker run --rm -v "${vol_name}:/dst" -v "${entry}:/src:ro" alpine:3.20 \
                    sh -c 'rm -rf /dst/* /dst/.[!.]* 2>/dev/null || true; cp -a /src/. /dst/ 2>/dev/null || true'
            fi
        fi
    done
fi

echo "[restore] Restarting stack..."
docker compose -f "${COMPOSE_FILE}" up -d --remove-orphans
echo "[restore] Done."
