#!/usr/bin/env bash
set -euo pipefail

DEPLOY_DIR=""
SERVER_VERSION=""
WEB_VERSION=""
CUSTOMER_WEB_VERSION=""
STORE_WEB_VERSION=""
ADMIN_WEB_VERSION=""
WEBSITE_VERSION=""
WHATSAPP_VERSION=""
AUTO_RESTORE_DB="false"
SKIP_BACKUP="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --deploy-dir)
            DEPLOY_DIR="${2:-}"
            shift 2
            ;;
        --server-version)
            SERVER_VERSION="${2:-}"
            shift 2
            ;;
        --web-version)
            WEB_VERSION="${2:-}"
            shift 2
            ;;
        --customer-web-version)
            CUSTOMER_WEB_VERSION="${2:-}"
            shift 2
            ;;
        --store-web-version)
            STORE_WEB_VERSION="${2:-}"
            shift 2
            ;;
        --admin-web-version)
            ADMIN_WEB_VERSION="${2:-}"
            shift 2
            ;;
        --website-version)
            WEBSITE_VERSION="${2:-}"
            shift 2
            ;;
        --whatsapp-version)
            WHATSAPP_VERSION="${2:-}"
            shift 2
            ;;
        --auto-restore-db)
            AUTO_RESTORE_DB="true"
            shift
            ;;
        --skip-backup)
            SKIP_BACKUP="true"
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="${DEPLOY_DIR:-$(pwd)}"
COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yaml"
if [[ ! -f "${COMPOSE_FILE}" && -f "${DEPLOY_DIR}/docker-compose.yml" ]]; then
    COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yml"
fi

if [[ ! -f "${COMPOSE_FILE}" ]]; then
    echo "Error: docker-compose.yaml not found in ${DEPLOY_DIR}" >&2
    exit 1
fi

ENV_FILE="${DEPLOY_DIR}/stack.env"
if [[ ! -f "${ENV_FILE}" && -f "${DEPLOY_DIR}/.env" ]]; then
    ENV_FILE="${DEPLOY_DIR}/.env"
fi

if [[ ! -f "${ENV_FILE}" ]]; then
    echo "Error: Neither stack.env nor .env found in ${DEPLOY_DIR}" >&2
    exit 1
fi

set_env_var() {
    local key="$1"
    local val="$2"
    [[ -n "${val}" ]] || return 0
    if grep -qE "^${key}=" "${ENV_FILE}"; then
        sed -i.bak "s|^${key}=.*|${key}=${val}|" "${ENV_FILE}"
        rm -f "${ENV_FILE}.bak"
    else
        printf "\n%s=%s\n" "${key}" "${val}" >> "${ENV_FILE}"
    fi
}

ENV_BACKUP_COPY="$(mktemp)"
cp "${ENV_FILE}" "${ENV_BACKUP_COPY}"
LATEST_BACKUP=""

cleanup() {
    rm -f "${ENV_BACKUP_COPY}"
}
trap cleanup EXIT

rollback() {
    local reason="$1"
    local db_failed="${2:-false}"
    echo "[deploy] Rolling back (${reason})..." >&2
    cp "${ENV_BACKUP_COPY}" "${ENV_FILE}"
    if [[ "${AUTO_RESTORE_DB}" == "true" || "${db_failed}" == "true" ]] && [[ -n "${LATEST_BACKUP}" ]]; then
        echo "[deploy] Restoring database, volumes, and env from ${LATEST_BACKUP}..." >&2
        bash "${SCRIPT_DIR}/restore-stack.sh" "${LATEST_BACKUP}" --deploy-dir "${DEPLOY_DIR}" --yes || true
    else
        docker compose -f "${COMPOSE_FILE}" up -d --remove-orphans || true
        if [[ -n "${LATEST_BACKUP}" ]]; then
            echo "[deploy] Containers & env reverted. To restore DB/volumes run: bash ${SCRIPT_DIR}/restore-stack.sh ${LATEST_BACKUP} --deploy-dir ${DEPLOY_DIR}" >&2
        fi
    fi
}

if [[ "${SKIP_BACKUP}" != "true" ]]; then
    echo "[deploy] Creating pre-update backup..."
    if ! bash "${SCRIPT_DIR}/backup-stack.sh" --deploy-dir "${DEPLOY_DIR}"; then
        echo "[deploy] Pre-update backup failed; aborting deploy." >&2
        exit 1
    fi
    LATEST_BACKUP="$(ls -1t "${DEPLOY_DIR}/backups"/copiet-backup-*.tar.gz 2>/dev/null | head -n 1 || true)"
fi

RESOLVED_CUSTOMER_WEB_VERSION="${CUSTOMER_WEB_VERSION:-${WEB_VERSION}}"
set_env_var "COPIET_SERVER_VERSION" "${SERVER_VERSION}"
set_env_var "COPIET_WEB_VERSION" "${RESOLVED_CUSTOMER_WEB_VERSION}"
set_env_var "COPIET_CUSTOMER_WEB_VERSION" "${RESOLVED_CUSTOMER_WEB_VERSION}"
set_env_var "COPIET_STORE_WEB_VERSION" "${STORE_WEB_VERSION}"
set_env_var "COPIET_ADMIN_WEB_VERSION" "${ADMIN_WEB_VERSION}"
set_env_var "COPIET_WEBSITE_VERSION" "${WEBSITE_VERSION}"
set_env_var "COPIET_WHATSAPP_VERSION" "${WHATSAPP_VERSION}"

echo "[deploy] Pulling updated images..."
if ! docker compose -f "${COMPOSE_FILE}" pull; then
    rollback "Failed to pull images" "false"
    exit 1
fi

echo "[deploy] Restarting stack..."
if ! docker compose -f "${COMPOSE_FILE}" up -d --remove-orphans; then
    rollback "Failed to start containers" "true"
    exit 1
fi

echo "[deploy] Waiting for services to become healthy..."
HEALTHY="false"
DB_FAILED="false"
FAIL_SUMMARY=""
for _ in $(seq 1 18); do
    ALL_OK="true"
    SUMMARY=""
    for cid in $(docker compose -f "${COMPOSE_FILE}" ps -q 2>/dev/null); do
        cname="$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's|^/||')"
        cstatus="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo "unknown")"
        SUMMARY="${SUMMARY} ${cname}=${cstatus}"
        if [[ "${cstatus}" == "unhealthy" || "${cstatus}" == "exited" || "${cstatus}" == "dead" ]]; then
            ALL_OK="false"
            if [[ "${cname}" == *"Db"* || "${cname}" == *"db"* || "${cname}" == *"database"* ]]; then
                DB_FAILED="true"
            fi
        elif [[ "${cstatus}" != "healthy" && "${cstatus}" != "running" ]]; then
            ALL_OK="false"
        fi
    done

    FAIL_SUMMARY="${SUMMARY# }"
    if [[ "${DB_FAILED}" == "true" ]]; then
        break
    fi
    if [[ "${ALL_OK}" == "true" && -n "${FAIL_SUMMARY}" ]]; then
        HEALTHY="true"
        break
    fi
    sleep 5
done

if [[ "${HEALTHY}" != "true" ]]; then
    rollback "Post-deploy healthchecks failed (${FAIL_SUMMARY:-no containers})" "${DB_FAILED}"
    exit 1
fi

echo "[deploy] Cleaning up dangling image layers..."
docker image prune -f >/dev/null 2>&1 || true
echo "[deploy] Deployment succeeded."
