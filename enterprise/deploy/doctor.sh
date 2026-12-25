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

POSTGRES_USER="${POSTGRES_USER:-copiet}"
POSTGRES_DB="${POSTGRES_DB:-copiet_enterprise}"
FAILURES=0

echo "=== Copiet Enterprise Diagnostics ==="

echo ""
echo "[1/5] Container Status"
docker compose -f "${COMPOSE_FILE}" ps || FAILURES=$((FAILURES + 1))

echo ""
echo "[2/5] Host & Uploads Disk Space"
df -h "${MODULE_DIR}" | tail -n 1
if docker compose -f "${COMPOSE_FILE}" exec -T server df -h /uploads 2>/dev/null; then
    true
else
    echo "WARN: Unable to inspect /uploads inside server"
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "[3/5] PostgreSQL Connectivity"
if docker compose -f "${COMPOSE_FILE}" exec -T database pg_isready -U "${POSTGRES_USER}" -d "${POSTGRES_DB}"; then
    echo "OK: PostgreSQL is accepting connections."
else
    echo "FAIL: PostgreSQL is not ready."
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "[4/5] Enterprise License Status (/api/v1/license/status)"
LICENSE_JSON="$(docker compose -f "${COMPOSE_FILE}" exec -T server \
    wget -qO- http://localhost:8080/api/v1/license/status 2>/dev/null || true)"
if [[ -n "${LICENSE_JSON}" ]]; then
    echo "${LICENSE_JSON}"
else
    echo "FAIL: Could not reach /api/v1/license/status on server:8080"
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "[5/5] WhatsApp Daemon Health (/health)"
if docker compose -f "${COMPOSE_FILE}" exec -T whatsapp \
    wget -qO- http://localhost:8081/health 2>/dev/null; then
    echo ""
else
    echo "FAIL: WhatsApp daemon /health check failed."
    FAILURES=$((FAILURES + 1))
fi

echo ""
if [[ "${FAILURES}" -gt 0 ]]; then
    echo "Diagnostics completed with ${FAILURES} issue(s)."
    exit 1
fi
echo "All enterprise health checks passed."
