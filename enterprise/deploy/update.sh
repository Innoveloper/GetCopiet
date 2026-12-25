#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <target-version> [--status-file <path>] [--skip-backup] [--auto-restore-db] [--server-version <v>] [--web-version <v>] [--whatsapp-version <v>]" >&2
    exit 1
fi

TARGET_VERSION="$1"
shift

STATUS_FILE=""
SKIP_BACKUP="false"
AUTO_RESTORE_DB="false"
SERVER_VERSION=""
WEB_VERSION=""
WHATSAPP_VERSION=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --status-file)
            STATUS_FILE="${2:-}"
            shift 2
            ;;
        --skip-backup)
            SKIP_BACKUP="true"
            shift
            ;;
        --auto-restore-db)
            AUTO_RESTORE_DB="true"
            shift
            ;;
        --server-version)
            SERVER_VERSION="${2:-}"
            shift 2
            ;;
        --web-version)
            WEB_VERSION="${2:-}"
            shift 2
            ;;
        --whatsapp-version)
            WHATSAPP_VERSION="${2:-}"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

VERSION_REGEX='^([0-9]{4}\.[0-9]{1,2}\.[0-9]+(-dev)?|dev|release)$'
if [[ ! "${TARGET_VERSION}" =~ ${VERSION_REGEX} ]]; then
    echo "Invalid target version '${TARGET_VERSION}'." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPOSE_FILE="${MODULE_DIR}/docker-compose.yaml"
ENV_FILE="${MODULE_DIR}/.env"

if [[ ! -f "${ENV_FILE}" ]]; then
    echo "Error: ${ENV_FILE} not found. Copy example.env to .env first." >&2
    exit 1
fi

write_status() {
    local state="$1"
    local message="$2"
    if [[ -z "${STATUS_FILE}" ]]; then
        return 0
    fi
    local now_ms
    now_ms="$(($(date +%s) * 1000))"
    local escaped_msg
    escaped_msg="${message//\"/\\\"}"
    cat > "${STATUS_FILE}" <<EOF
{"state":"${state}","targetVersion":"${TARGET_VERSION}","message":"${escaped_msg}","updatedAt":${now_ms}}
EOF
}

set_env_var() {
    local key="$1"
    local new_value="$2"
    if grep -q "^${key}=" "${ENV_FILE}"; then
        sed -i.bak "s|^${key}=.*|${key}=${new_value}|" "${ENV_FILE}"
        rm -f "${ENV_FILE}.bak"
    else
        printf "\n%s=%s\n" "${key}" "${new_value}" >> "${ENV_FILE}"
    fi
}

PREVIOUS_VERSION="$(grep -E '^COPIET_VERSION=' "${ENV_FILE}" | head -n 1 | cut -d'=' -f2- || true)"
PREVIOUS_VERSION="${PREVIOUS_VERSION:-dev}"
ENV_SNAPSHOT="$(mktemp)"
cp "${ENV_FILE}" "${ENV_SNAPSHOT}"
trap 'rm -f "${ENV_SNAPSHOT}"' EXIT
LATEST_BACKUP=""

rollback() {
    local reason="$1"
    local db_failed="${2:-false}"
    echo "[update] Rolling back to '${PREVIOUS_VERSION}' (${reason})..." >&2
    cp "${ENV_SNAPSHOT}" "${ENV_FILE}"
    if [[ "${AUTO_RESTORE_DB}" == "true" || "${db_failed}" == "true" ]] && [[ -n "${LATEST_BACKUP}" ]]; then
        "${SCRIPT_DIR}/restore.sh" "${LATEST_BACKUP}" --yes >/dev/null 2>&1 || true
        write_status "RolledBack" "${reason}. Automatically restored .env, containers, database, and volumes from backup."
        return 0
    fi
    docker compose -f "${COMPOSE_FILE}" up -d server web whatsapp caddy >/dev/null 2>&1 || true
    local backup_hint=""
    if [[ -n "${LATEST_BACKUP}" ]]; then
        backup_hint=" If database rollback is needed, run: ./server/enterprise/deploy/restore.sh ${LATEST_BACKUP}"
    fi
    write_status "RolledBack" "${reason}. Reverted containers and .env to ${PREVIOUS_VERSION}.${backup_hint}"
}

if [[ "${SKIP_BACKUP}" != "true" ]]; then
    write_status "BackingUp" "Creating pre-update backup..."
    if ! "${SCRIPT_DIR}/backup.sh"; then
        write_status "Failed" "Pre-update backup failed; update aborted."
        exit 1
    fi
    LATEST_BACKUP="$(ls -1t "${MODULE_DIR}/backups"/copiet-backup-*.tar.gz 2>/dev/null | head -n 1 || true)"
fi

write_status "Pulling" "Pulling images for version ${TARGET_VERSION}..."
set_env_var "COPIET_VERSION" "${TARGET_VERSION}"
set_env_var "COPIET_SERVER_VERSION" "${SERVER_VERSION:-${TARGET_VERSION}}"
set_env_var "COPIET_WEB_VERSION" "${WEB_VERSION:-${TARGET_VERSION}}"
set_env_var "COPIET_WHATSAPP_VERSION" "${WHATSAPP_VERSION:-${TARGET_VERSION}}"
if ! docker compose -f "${COMPOSE_FILE}" pull server web whatsapp; then
    rollback "Failed to pull images for ${TARGET_VERSION}" "false"
    exit 1
fi

write_status "Restarting" "Restarting containers with version ${TARGET_VERSION}..."
if ! docker compose -f "${COMPOSE_FILE}" up -d server web whatsapp caddy; then
    rollback "Failed to restart containers for ${TARGET_VERSION}" "true"
    exit 1
fi

write_status "Verifying" "Running post-update health diagnostics..."
HEALTHY="false"
DB_FAILED="false"
for _ in $(seq 1 18); do
    DB_STATUS="$(docker inspect -f '{{.State.Health.Status}}' "$(docker compose -f "${COMPOSE_FILE}" ps -q database)" 2>/dev/null || echo "missing")"
    if [[ "${DB_STATUS}" == "unhealthy" ]]; then
        DB_FAILED="true"
        break
    fi
    if "${SCRIPT_DIR}/doctor.sh" >/dev/null 2>&1; then
        HEALTHY="true"
        break
    fi
    sleep 5
done

if [[ "${HEALTHY}" != "true" ]]; then
    rollback "Post-update health checks failed" "${DB_FAILED}"
    exit 1
fi

write_status "Succeeded" "Successfully updated Enterprise stack to ${TARGET_VERSION}."
echo "[update] Successfully updated to ${TARGET_VERSION}."
