#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Copiet Single-Command Cross-Platform Installer (Linux / macOS / WSL)
# Usage:
#   curl -fsSL https://get.copiet.com/install.sh | sh
#   curl -fsSL https://get.copiet.com/install.sh | sh -s -- --mode enterprise --license-key ...
# =============================================================================

BASE_URL="${COPIET_GET_BASE_URL:-https://get.copiet.com}"
MODE=""
DOMAIN=""
ROUTING_MODE=""
WITH_WEBSITE=""
WEBSITE_UPSTREAM=""
LICENSE_KEY=""
PRIMARY_URL="${COPIET_PRIMARY_URL:-https://copiet.innoveloper.com}"
REGISTRY_URL="${COPIET_REGISTRY:-docker.jdbarad.duckdns.org}"
REGISTRY_USER="${COPIET_REGISTRY_USER:-}"
REGISTRY_PASSWORD="${COPIET_REGISTRY_PASSWORD:-}"
VERSION_TAG=""
INSTALL_DIR=""
AUTO_BACKUP="false"
SKIP_LICENSE_CHECK="false"
AUTO_YES="false"
DRY_RUN="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode) MODE="${2:-}"; shift 2 ;;
        --domain) DOMAIN="${2:-}"; shift 2 ;;
        --routing-mode) ROUTING_MODE="${2:-}"; shift 2 ;;
        --with-website) WITH_WEBSITE="${2:-}"; shift 2 ;;
        --website-upstream) WEBSITE_UPSTREAM="${2:-}"; shift 2 ;;
        --license-key) LICENSE_KEY="${2:-}"; shift 2 ;;
        --primary-url) PRIMARY_URL="${2:-}"; shift 2 ;;
        --registry) REGISTRY_URL="${2:-}"; shift 2 ;;
        --registry-user) REGISTRY_USER="${2:-}"; shift 2 ;;
        --registry-password) REGISTRY_PASSWORD="${2:-}"; shift 2 ;;
        --version) VERSION_TAG="${2:-}"; shift 2 ;;
        --install-dir) INSTALL_DIR="${2:-}"; shift 2 ;;
        --base-url) BASE_URL="${2:-}"; shift 2 ;;
        --auto-backup) AUTO_BACKUP="true"; shift ;;
        --skip-license-check) SKIP_LICENSE_CHECK="true"; shift ;;
        --yes|-y) AUTO_YES="true"; shift ;;
        --dry-run) DRY_RUN="true"; shift ;;
        --help|-h)
            cat <<'EOF'
Copiet Installer

Options:
  --mode <cloud|enterprise>        Deployment mode (default: interactive prompt)
  --domain <host>                  Primary domain (e.g. copiet.example.com or :80)
  --routing-mode <subdomain|path>  Routing mode (default: subdomain for cloud, path for enterprise)
  --with-website <true|false>      Enable marketing website routing
  --website-upstream <url>         Upstream URL/container for marketing website
  --license-key <key>              Enterprise license key (verified pre-flight)
  --primary-url <url>              Cloud primary server URL for license verification
  --registry-user <user>           Docker registry username (optional)
  --registry-password <pass>       Docker registry password/token (optional)
  --version <tag>                  Image tag override (e.g. release, dev, 2026.12.2)
  --install-dir <path>             Target installation directory
  --auto-backup                    Enable auto-backup Compose profile
  --skip-license-check             Skip pre-flight license API check (air-gapped)
  --yes, -y                        Accept defaults without interactive prompts
  --dry-run                        Generate configs in target dir without Docker/system changes
EOF
            exit 0
            ;;
        *)
            echo "[copiet] Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_BLUE=$'\033[1;34m'
    C_CYAN=$'\033[1;36m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_RED=$'\033[1;31m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_BLUE=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

log()  { printf "%s[copiet]%s %s\n" "${C_BLUE}" "${C_RESET}" "$1"; }
ok()   { printf "%s[  ok  ]%s %s\n" "${C_GREEN}" "${C_RESET}" "$1"; }
warn() { printf "%s[ warn ]%s %s\n" "${C_YELLOW}" "${C_RESET}" "$1" >&2; }
err()  { printf "%s[error ]%s %s\n" "${C_RED}" "${C_RESET}" "$1" >&2; }
step() { printf "\n%s==> [%s] %s%s\n" "${C_CYAN}" "$1" "$2" "${C_RESET}"; }

print_banner() {
    printf "\n%s╭──────────────────────────────────────────────────────────╮%s\n" "${C_CYAN}" "${C_RESET}"
    printf "%s│%s  %sCopiet CLI%s  %s— Server Setup & Deployment%s                %s│%s\n" \
        "${C_CYAN}" "${C_RESET}" "${C_BOLD}" "${C_RESET}" "${C_DIM}" "${C_RESET}" "${C_CYAN}" "${C_RESET}"
    printf "%s│%s  %sTarget:%s %-47s%s│%s\n" \
        "${C_CYAN}" "${C_RESET}" "${C_DIM}" "${C_RESET}" "${OS_TYPE} -> ${INSTALL_DIR}" "${C_CYAN}" "${C_RESET}"
    printf "%s╰──────────────────────────────────────────────────────────╯%s\n" "${C_CYAN}" "${C_RESET}"
}

run_with_spinner() {
    local msg="$1"
    shift
    if [[ ! -t 1 || -n "${NO_COLOR:-}" ]]; then
        log "${msg}..."
        "$@"
        return $?
    fi
    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    "$@" >/tmp/copiet_spin_out.$$ 2>&1 &
    local pid=$!
    local idx=0
    while kill -0 "${pid}" 2>/dev/null; do
        printf "\r  %s%s%s %s" "${C_CYAN}" "${frames[$idx]}" "${C_RESET}" "${msg}"
        idx=$(( (idx + 1) % ${#frames[@]} ))
        sleep 0.08
    done
    local rc=0
    wait "${pid}" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        printf "\r  %s✔%s %s\n" "${C_GREEN}" "${C_RESET}" "${msg}"
    else
        printf "\r  %s✖%s %s\n" "${C_RED}" "${C_RESET}" "${msg}"
        cat /tmp/copiet_spin_out.$$ >&2 || true
    fi
    rm -f /tmp/copiet_spin_out.$$
    return "${rc}"
}

# select_menu "Title" default_index "opt1_value|opt1_label" "opt2_value|opt2_label" ...
# Supports Up/Down arrow keys + Enter on Bash, with numbered fallback on POSIX sh
select_menu() {
    local title="$1"
    local default_idx="$2"
    shift 2
    local options=("$@")
    local count="${#options[@]}"

    if [[ "${AUTO_YES}" == "true" || ! -r /dev/tty || ! -t 2 ]]; then
        echo "${options[$((default_idx - 1))]%%|*}"
        return 0
    fi

    local selected=$((default_idx - 1))
    printf "\n%s?%s %s%s %s(↑/↓ arrows + Enter, or 1-%d)%s\n" \
        "${C_CYAN}" "${C_RESET}" "${C_BOLD}${title}" "${C_RESET}" "${C_DIM}" "${count}" "${C_RESET}" > /dev/tty

    render_menu() {
        local idx=0
        for item in "${options[@]}"; do
            local label="${item#*|}"
            if [[ "$idx" -eq "$selected" ]]; then
                printf "\r\033[K  %s❯%s %s%s%s\n" "${C_CYAN}" "${C_RESET}" "${C_BOLD}" "${label}" "${C_RESET}" > /dev/tty
            else
                printf "\r\033[K    %s%s%s\n" "${C_DIM}" "${label}" "${C_RESET}" > /dev/tty
            fi
            idx=$((idx + 1))
        done
    }

    render_menu
    local key="" k1="" k2=""
    while true; do
        IFS= read -rsn1 key < /dev/tty || break
        if [[ "${key}" == $'\x1b' ]]; then
            IFS= read -rsn1 -t 1 k1 < /dev/tty || true
            if [[ "${k1}" == "[" || "${k1}" == "O" ]]; then
                IFS= read -rsn1 -t 1 k2 < /dev/tty || true
                case "${k2}" in
                    "A") selected=$(( (selected - 1 + count) % count )) ;;
                    "B") selected=$(( (selected + 1) % count )) ;;
                    *) continue ;;
                esac
            else
                continue
            fi
        elif [[ -z "${key}" || "${key}" == $'\n' || "${key}" == $'\r' ]]; then
            break
        elif [[ "${key}" =~ ^[1-9]$ ]] && [[ "${key}" -le "${count}" ]]; then
            selected=$((key - 1))
            printf "\033[%dA" "${count}" > /dev/tty
            render_menu
            break
        else
            continue
        fi
        printf "\033[%dA" "${count}" > /dev/tty
        render_menu
    done

    local chosen_item="${options[${selected}]}"
    local chosen_label="${chosen_item#*|}"
    printf "\033[%dA" "${count}" > /dev/tty
    for ((i=0; i<count; i++)); do
        printf "\r\033[K\n" > /dev/tty
    done
    printf "\033[%dA" "${count}" > /dev/tty
    printf "  %s✔%s %s\n" "${C_GREEN}" "${C_RESET}" "${chosen_label}" > /dev/tty

    echo "${chosen_item%%|*}"
}

prompt_input() {
    local prompt_text="$1"
    local default_val="${2:-}"
    local result=""
    if [[ "${AUTO_YES}" == "true" ]]; then
        echo "${default_val}"
        return 0
    fi
    if [[ -r /dev/tty ]]; then
        if [[ -n "${default_val}" ]]; then
            printf "%s [%s]: " "${prompt_text}" "${default_val}" > /dev/tty
        else
            printf "%s: " "${prompt_text}" > /dev/tty
        fi
        IFS= read -r result < /dev/tty || true
    fi
    echo "${result:-${default_val}}"
}

prompt_secret() {
    local prompt_text="$1"
    local result=""
    if [[ "${AUTO_YES}" == "true" ]]; then
        echo ""
        return 0
    fi
    if [[ -r /dev/tty ]]; then
        printf "%s: " "${prompt_text}" > /dev/tty
        stty -echo < /dev/tty 2>/dev/null || true
        IFS= read -r result < /dev/tty || true
        stty echo < /dev/tty 2>/dev/null || true
        printf "\n" > /dev/tty
    fi
    echo "${result}"
}

detect_os() {
    local uname_s
    uname_s="$(uname -s)"
    case "${uname_s}" in
        Linux*)
            if grep -qiE "microsoft|wsl" /proc/version 2>/dev/null; then
                echo "wsl"
            else
                echo "linux"
            fi
            ;;
        Darwin*) echo "darwin" ;;
        *)
            err "Unsupported OS '${uname_s}'. Use install.ps1 on Windows."
            exit 1
            ;;
    esac
}

OS_TYPE="$(detect_os)"
SUDO=""
if [[ "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
fi

if [[ -z "${INSTALL_DIR}" ]]; then
    if [[ "${OS_TYPE}" == "linux" ]] && [[ "$(id -u)" -eq 0 || -n "${SUDO}" ]]; then
        INSTALL_DIR="/opt/copiet"
    else
        INSTALL_DIR="${HOME}/copiet"
    fi
fi

ensure_prerequisites() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
        if [[ "${OS_TYPE}" == "linux" ]] && command -v apt-get >/dev/null 2>&1; then
            log "Installing curl and openssl..."
            ${SUDO} apt-get update -qq && ${SUDO} apt-get install -y -qq curl openssl ca-certificates
        elif [[ "${OS_TYPE}" == "linux" ]] && command -v dnf >/dev/null 2>&1; then
            ${SUDO} dnf install -y -q curl openssl ca-certificates
        else
            err "Please install 'curl' and 'openssl' first."
            exit 1
        fi
    fi

    if ! command -v docker >/dev/null 2>&1; then
        if [[ "${OS_TYPE}" == "linux" ]]; then
            log "Docker not found. Installing Docker via get.docker.com..."
            curl -fsSL https://get.docker.com | ${SUDO} sh
            ${SUDO} systemctl enable --now docker 2>/dev/null || true
        else
            err "Docker is required. Install Docker Desktop (or OrbStack) and re-run."
            exit 1
        fi
    fi

    if ! docker compose version >/dev/null 2>&1; then
        err "Docker Compose v2 ('docker compose') is required."
        exit 1
    fi
}

is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    elif command -v lsof >/dev/null 2>&1; then
        lsof -iTCP:"${port}" -sTCP:LISTEN -n -P >/dev/null 2>&1
    else
        return 1
    fi
}

find_free_port() {
    local candidate="$1"
    while is_port_in_use "${candidate}"; do
        candidate=$((candidate + 1))
    done
    echo "${candidate}"
}

resolve_port() {
    local label="$1"
    local desired="$2"
    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "${desired}"
        return 0
    fi
    if is_port_in_use "${desired}"; then
        local next_port
        next_port="$(find_free_port $((desired + 1)))"
        warn "Port ${desired} (${label}) is already in use."
        local chosen
        chosen="$(prompt_input "Use free port for ${label}" "${next_port}")"
        echo "${chosen}"
    else
        echo "${desired}"
    fi
}

detect_host_caddy() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        return 1
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet caddy 2>/dev/null; then
        return 0
    fi
    if pgrep -x caddy >/dev/null 2>&1; then
        return 0
    fi
    if docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -qi "caddy"; then
        return 0
    fi
    return 1
}

compute_machine_fingerprint() {
    local machine_id="container-only"
    if [[ -r /etc/machine-id ]]; then
        machine_id="$(tr -d '[:space:]' < /etc/machine-id)"
    elif [[ "${OS_TYPE}" == "darwin" ]] && command -v ioreg >/dev/null 2>&1; then
        machine_id="$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/{print $4; exit}')"
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        printf "host:%s" "${machine_id}" | sha256sum | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        printf "host:%s" "${machine_id}" | shasum -a 256 | awk '{print $1}'
    else
        printf "host:%s" "${machine_id}"
    fi
}

verify_enterprise_license() {
    local key="$1"
    local primary="$2"
    if [[ "${SKIP_LICENSE_CHECK}" == "true" || "${DRY_RUN}" == "true" ]]; then
        log "Skipping pre-flight license check."
        return 0
    fi
    local fp http_code resp_file
    fp="$(compute_machine_fingerprint)"
    resp_file="$(mktemp)"
    log "Verifying Enterprise license key against ${primary}..."
    http_code="$(curl -sS -o "${resp_file}" -w "%{http_code}" -X POST "${primary%/}/api/v1/licenses/verify" \
        -H "Content-Type: application/json" \
        -d "{\"licenseKey\":\"${key}\",\"hardwareFingerprint\":\"${fp}\"}" || echo "000")"
    if [[ "${http_code}" =~ ^2[0-9][0-9]$ ]]; then
        ok "Enterprise license verified successfully."
        rm -f "${resp_file}"
        return 0
    else
        err "License verification failed (HTTP ${http_code}): $(cat "${resp_file}" 2>/dev/null || true)"
        rm -f "${resp_file}"
        return 1
    fi
}

check_dns_and_firewall() {
    local domain="$1"
    if [[ -z "${domain}" || "${domain}" == ":80" || "${domain}" == "localhost" || "${domain}" == "127.0.0.1" ]]; then
        return 0
    fi
    if [[ "${DRY_RUN}" == "true" ]]; then
        return 0
    fi
    local public_ip resolved_ip
    public_ip="$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null || true)"
    if command -v getent >/dev/null 2>&1; then
        resolved_ip="$(getent ahosts "${domain}" 2>/dev/null | awk '{print $1; exit}' || true)"
    else
        resolved_ip=""
    fi
    if [[ -n "${public_ip}" && -n "${resolved_ip}" && "${public_ip}" != "${resolved_ip}" ]]; then
        warn "DNS for '${domain}' resolves to '${resolved_ip}', but this host's public IP is '${public_ip}'. TLS issuance may fail until DNS propagates."
    elif [[ -z "${resolved_ip}" ]]; then
        warn "Could not resolve DNS for '${domain}' yet. Ensure A/CNAME points to this server before expecting HTTPS."
    else
        log "DNS check passed (${domain} -> ${resolved_ip})."
    fi

    if command -v ufw >/dev/null 2>&1 && ${SUDO} ufw status 2>/dev/null | grep -qi "Status: active"; then
        if ! ${SUDO} ufw status 2>/dev/null | grep -qE "80(/tcp)?\s+ALLOW|443(/tcp)?\s+ALLOW"; then
            warn "UFW is active; ensure ports 80 and 443 are allowed ('sudo ufw allow 80,443/tcp')."
        fi
    fi
}

generate_rsa_keypair() {
    local tmp_priv tmp_pub
    tmp_priv="$(mktemp)"
    tmp_pub="$(mktemp)"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -outform DER -out "${tmp_priv}" 2>/dev/null
    openssl pkey -inform DER -in "${tmp_priv}" -pubout -outform DER -out "${tmp_pub}" 2>/dev/null
    JWT_PRIVATE_KEY="$(base64 < "${tmp_priv}" | tr -d '\n\r')"
    JWT_PUBLIC_KEY="$(base64 < "${tmp_pub}" | tr -d '\n\r')"
    rm -f "${tmp_priv}" "${tmp_pub}"
}

random_hex() {
    openssl rand -hex "${1:-24}"
}

fetch_file() {
    local remote_rel="$1"
    local local_dest="$2"
    mkdir -p "$(dirname "${local_dest}")"
    curl -fsSL "${BASE_URL%/}/${remote_rel}" -o "${local_dest}"
}

main() {
    print_banner
    step "1/5" "Checking system prerequisites (${OS_TYPE})"
    ensure_prerequisites

    step "2/5" "Selecting deployment mode & license"
    if [[ -z "${MODE}" ]]; then
        MODE="$(select_menu "Deployment Mode" 1 \
            "enterprise|Copiet Enterprise (Self-hosted single store + license key)" \
            "cloud|Copiet Cloud (Multi-tenant SaaS + Super Admin)")"
    fi
    MODE="$(echo "${MODE}" | tr '[:upper:]' '[:lower:]')"
    if [[ "${MODE}" != "cloud" && "${MODE}" != "enterprise" ]]; then
        err "Invalid mode '${MODE}'. Must be 'cloud' or 'enterprise'."
        exit 1
    fi

    if [[ "${MODE}" == "enterprise" ]]; then
        while true; do
            if [[ -z "${LICENSE_KEY}" ]]; then
                LICENSE_KEY="$(prompt_input "Enter Enterprise License Key (e.g. COPIET-ENT-...)" "")"
            fi
            if [[ -z "${LICENSE_KEY}" ]]; then
                err "Enterprise license key is required."
                if [[ "${AUTO_YES}" == "true" ]]; then exit 1; fi
                continue
            fi
            PRIMARY_URL="$(prompt_input "Primary Cloud URL for license sync" "${PRIMARY_URL}")"
            if verify_enterprise_license "${LICENSE_KEY}" "${PRIMARY_URL}"; then
                break
            fi
            if [[ "${AUTO_YES}" == "true" ]]; then
                exit 1
            fi
            local retry_action
            retry_action="$(select_menu "License verification failed. How would you like to proceed?" 1 \
                "retry|Re-enter license key / Primary URL" \
                "skip|Continue without pre-flight check (verify on first boot)" \
                "abort|Abort installation")"
            case "${retry_action}" in
                retry) LICENSE_KEY="" ;;
                skip) break ;;
                abort) exit 1 ;;
            esac
        done
    fi

    step "3/5" "Configuring domain, routing & marketing website"
    local default_domain=":80"
    local default_routing_idx=2
    local default_website_idx=2
    if [[ "${MODE}" == "cloud" ]]; then
        default_domain="copiet.innoveloper.com"
        default_routing_idx=1
        default_website_idx=1
    fi

    if [[ -z "${DOMAIN}" ]]; then
        DOMAIN="$(prompt_input "Domain (or ':80' for IP/LAN-only HTTP)" "${default_domain}")"
    fi
    if [[ -z "${ROUTING_MODE}" ]]; then
        ROUTING_MODE="$(select_menu "URL Routing Mode" "${default_routing_idx}" \
            "subdomain|Subdomain mode (*.domain.com: app., store., admin., api.)" \
            "path|Single-domain path mode (domain.com/app, /store, /admin)")"
    fi
    if [[ -z "${WITH_WEBSITE}" ]]; then
        WITH_WEBSITE="$(select_menu "Marketing Website" "${default_website_idx}" \
            "true|Enabled (serve marketing website at root /)" \
            "false|Disabled (serve Customer Portal directly at root /)")"
    fi
    if [[ "${WITH_WEBSITE}" == "true" && "${MODE}" == "enterprise" && -z "${WEBSITE_UPSTREAM}" ]]; then
        WEBSITE_UPSTREAM="$(prompt_input "Marketing website upstream (e.g. https://site.example.com or web:80)" "web:80")"
    fi

    check_dns_and_firewall "${DOMAIN}"

    step "4/5" "Checking ports & reverse proxy (Caddy)"
    local host_caddy_present="false"
    if detect_host_caddy; then
        host_caddy_present="true"
        log "Detected existing Caddy on host. Copiet will skip its bundled Caddy container and configure host Caddy."
    fi

    local http_port=80 https_port=443
    if [[ "${host_caddy_present}" == "false" ]]; then
        http_port="$(resolve_port "HTTP" 80)"
        https_port="$(resolve_port "HTTPS" 443)"
    fi
    local server_port web_port store_web_port whatsapp_port admin_web_port website_port
    server_port="$(resolve_port "API Server" 7001)"
    web_port="$(resolve_port "Customer Web" 7101)"
    store_web_port="$(resolve_port "Store Web" 7102)"
    whatsapp_port="$(resolve_port "WhatsApp Daemon" 7002)"
    admin_web_port="$(resolve_port "Admin Web" 7103)"
    website_port="$(resolve_port "Marketing Website" 7201)"

    mkdir -p "${INSTALL_DIR}"
    if [[ "${DRY_RUN}" == "false" ]]; then
        log "Downloading deploy manifests from ${BASE_URL}..."
        fetch_file "${MODE}/docker-compose.yaml" "${INSTALL_DIR}/docker-compose.yaml"
        fetch_file "${MODE}/example.env" "${INSTALL_DIR}/example.env"
        fetch_file "${MODE}/deploy/Caddyfile" "${INSTALL_DIR}/deploy/Caddyfile"
        for f in mode-subdomain-website-true.caddy mode-subdomain-website-false.caddy mode-path-website-true.caddy mode-path-website-false.caddy; do
            fetch_file "${MODE}/deploy/caddy/${f}" "${INSTALL_DIR}/deploy/caddy/${f}"
        done
        for s in backup-stack.sh deploy-stack.sh restore-stack.sh; do
            fetch_file "scripts/${s}" "${INSTALL_DIR}/scripts/${s}"
            chmod +x "${INSTALL_DIR}/scripts/${s}"
        done
    fi

    generate_rsa_keypair
    local pg_pass wa_secret updater_secret caddy_ask_secret resolved_version
    pg_pass="$(random_hex 16)"
    wa_secret="$(random_hex 24)"
    updater_secret="$(random_hex 24)"
    caddy_ask_secret="$(random_hex 24)"
    resolved_version="${VERSION_TAG:-$( [[ "${MODE}" == "cloud" ]] && echo "release" || echo "release" )}"

    local env_file="${INSTALL_DIR}/.env"
    if [[ "${MODE}" == "enterprise" ]]; then
        cat > "${env_file}" <<EOF
COPIET_REGISTRY=${REGISTRY_URL}
COPIET_VERSION=${resolved_version}
COPIET_API_BIND_HOST=127.0.0.1
COPIET_SERVER_PORT=${server_port}
COPIET_WEB_BIND_HOST=127.0.0.1
COPIET_WEB_PORT=${web_port}
COPIET_STORE_WEB_BIND_HOST=127.0.0.1
COPIET_STORE_WEB_PORT=${store_web_port}
COPIET_ENTERPRISE_SITE=${DOMAIN}
COPIET_ROUTING_MODE=${ROUTING_MODE}
COPIET_ENABLE_WEBSITE=${WITH_WEBSITE}
COPIET_WEBSITE_UPSTREAM=${WEBSITE_UPSTREAM:-web:80}
COPIET_PUBLIC_BASE_URL=$( [[ "${DOMAIN}" == ":80" ]] && echo "http://localhost" || echo "https://${DOMAIN}" )

POSTGRES_DB=copiet_enterprise
POSTGRES_USER=copiet
POSTGRES_PASSWORD=${pg_pass}
DB_URL=jdbc:postgresql://database:5432/copiet_enterprise
DB_USER=copiet
DB_PASSWORD=${pg_pass}

PORT=8080
JWT_PRIVATE_KEY=${JWT_PRIVATE_KEY}
JWT_PUBLIC_KEY=${JWT_PUBLIC_KEY}

COPIET_LICENSE_KEY=${LICENSE_KEY}
COPIET_PRIMARY_URL=${PRIMARY_URL}

WHATSAPP_PORT=8081
WHATSAPP_DAEMON_URL=http://whatsapp:8081
WHATSAPP_DAEMON_SECRET=${wa_secret}
WHATSAPP_WEBHOOK_URL=http://server:8080/webhook/v1/whatsapp

BACKUP_DIR=./backups
BACKUP_RETENTION_DAYS=14
BACKUP_CRON_SCHEDULE=0 2 * * *

COPIET_UPDATER_URL=http://updater:8090
COPIET_UPDATER_SECRET=${updater_secret}
EOF
    else
        cat > "${env_file}" <<EOF
COPIET_REGISTRY=${REGISTRY_URL}
COPIET_VERSION=${resolved_version}
COPIET_DOMAIN=${DOMAIN}
COPIET_ROUTING_MODE=${ROUTING_MODE}
COPIET_ENABLE_WEBSITE=${WITH_WEBSITE}
COPIET_HTTP_PORT=${http_port}
COPIET_HTTPS_PORT=${https_port}
COPIET_SERVER_PORT=${server_port}
COPIET_WEB_PORT=${web_port}
COPIET_STORE_WEB_PORT=${store_web_port}
COPIET_ADMIN_WEB_PORT=${admin_web_port}
COPIET_WEBSITE_PORT=${website_port}
COPIET_WHATSAPP_PORT=${whatsapp_port}

POSTGRES_DB=printify
POSTGRES_USER=postgres
POSTGRES_PASSWORD=${pg_pass}
DB_URL=jdbc:postgresql://database:5432/printify
DB_USER=postgres
DB_PASSWORD=${pg_pass}

PORT=7001
JWT_PRIVATE_KEY=${JWT_PRIVATE_KEY}
JWT_PUBLIC_KEY=${JWT_PUBLIC_KEY}
COPIET_CADDY_ASK_SECRET=${caddy_ask_secret}

WHATSAPP_PORT=8081
WHATSAPP_DAEMON_URL=http://whatsapp:8081
WHATSAPP_DAEMON_SECRET=${wa_secret}
WHATSAPP_WEBHOOK_URL=http://server:8080/webhook/v1/whatsapp
EOF
    fi
    chmod 600 "${env_file}"

    if [[ "${host_caddy_present}" == "true" ]]; then
        cat > "${INSTALL_DIR}/docker-compose.override.yml" <<'EOF'
services:
  caddy:
    profiles: ["disabled"]
EOF
        local host_caddy_conf="/etc/caddy/conf.d/copiet.caddy"
        if [[ -f /etc/caddy/Caddyfile ]]; then
            ${SUDO} cp /etc/caddy/Caddyfile "/etc/caddy/Caddyfile.bak.$(date +%Y%m%d%H%M%S)"
            if ! grep -q "conf.d/\*.caddy" /etc/caddy/Caddyfile; then
                printf "\nimport /etc/caddy/conf.d/*.caddy\n" | ${SUDO} tee -a /etc/caddy/Caddyfile >/dev/null
            fi
        fi
        ${SUDO} mkdir -p /etc/caddy/conf.d
        ${SUDO} tee "${host_caddy_conf}" >/dev/null <<EOF
${DOMAIN} {
    handle /api/* { reverse_proxy 127.0.0.1:${server_port} }
    handle /uploads/* { reverse_proxy 127.0.0.1:${server_port} }
    handle /webhook/* { reverse_proxy 127.0.0.1:${server_port} }
    redir /store /store/ 301
    handle_path /store/* { reverse_proxy 127.0.0.1:${store_web_port} }
    handle { reverse_proxy 127.0.0.1:${web_port} }
}
EOF
        if command -v caddy >/dev/null 2>&1; then
            ${SUDO} caddy validate --config /etc/caddy/Caddyfile
            ${SUDO} systemctl reload caddy 2>/dev/null || ${SUDO} caddy reload --config /etc/caddy/Caddyfile
        fi
    fi

    if [[ -n "${REGISTRY_USER}" && -n "${REGISTRY_PASSWORD}" && "${DRY_RUN}" == "false" ]]; then
        printf "%s" "${REGISTRY_PASSWORD}" | docker login "${REGISTRY_URL}" -u "${REGISTRY_USER}" --password-stdin
    fi

    if [[ "${DRY_RUN}" == "false" ]]; then
        step "5/5" "Pulling images & starting Copiet stack"
        local compose_args=(--env-file "${env_file}" -f "${INSTALL_DIR}/docker-compose.yaml")
        [[ -f "${INSTALL_DIR}/docker-compose.override.yml" ]] && compose_args+=(-f "${INSTALL_DIR}/docker-compose.override.yml")
        [[ "${AUTO_BACKUP}" == "true" ]] && compose_args+=(--profile auto-backup)

        run_with_spinner "Pulling Copiet Docker images" docker compose "${compose_args[@]}" pull
        run_with_spinner "Starting Copiet services" docker compose "${compose_args[@]}" up -d

        if [[ -w /usr/local/bin || -n "${SUDO}" ]]; then
            ${SUDO} tee /usr/local/bin/copiet >/dev/null <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "${INSTALL_DIR}"
case "\${1:-status}" in
  status) docker compose --env-file .env ps ;;
  logs) shift; docker compose --env-file .env logs -f "\$@" ;;
  upgrade) docker compose --env-file .env pull && docker compose --env-file .env up -d ;;
  backup) bash scripts/backup-stack.sh --deploy-dir "${INSTALL_DIR}" ;;
  restore) shift; bash scripts/restore-stack.sh "\$@" --deploy-dir "${INSTALL_DIR}" ;;
  uninstall) docker compose --env-file .env down && echo "Stopped Copiet containers. Data volumes preserved." ;;
  *) echo "Usage: copiet {status|logs|upgrade|backup|restore|uninstall}" ;;
esac
EOF
            ${SUDO} chmod +x /usr/local/bin/copiet
        fi
    fi

    printf "\n%s╭──────────────────────────────────────────────────────────╮%s\n" "${C_GREEN}" "${C_RESET}"
    printf "%s│%s  %s✔ Copiet (%s) is ready!%s\n" "${C_GREEN}" "${C_RESET}" "${C_GREEN}${C_BOLD}" "${MODE}" "${C_RESET}"
    printf "%s│%s  %sInstall Dir:%s %s\n" "${C_GREEN}" "${C_RESET}" "${C_DIM}" "${C_RESET}" "${INSTALL_DIR}"
    printf "%s│%s  %sRouting:%s     %s (website=%s)\n" "${C_GREEN}" "${C_RESET}" "${C_DIM}" "${C_RESET}" "${ROUTING_MODE}" "${WITH_WEBSITE}"
    printf "%s│%s  %sDomain:%s      %s\n" "${C_GREEN}" "${C_RESET}" "${C_DIM}" "${C_RESET}" "${DOMAIN}"
    printf "%s│%s  %sCommands:%s    copiet status | logs | upgrade | backup\n" "${C_GREEN}" "${C_RESET}" "${C_DIM}" "${C_RESET}"
    printf "%s╰──────────────────────────────────────────────────────────╯%s\n" "${C_GREEN}" "${C_RESET}"
}

main "$@"
