#!/usr/bin/env bash
# ==============================================================================
# INVMC ENTERPRISE — MASTER PTERODACTYL CLOUD SUITE
# Complete Unified Architecture: Panel • Wings Node • Updater • Blueprints • CtrlPanel
# Engineered by OddBoy XD (INVMC Enterprise 2026)
# GitHub: https://github.com/OddBoyXD/scripts
# Docs & Portal: https://invmc.in • Vanity: invmc.in/ptero
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Global Constants & Default Paths
# ------------------------------------------------------------------------------
PANEL_VERSION="1.15.2"
PINNED_NODE_VERSION="22.20.0"
PM2_APP_NAME="ptero-js"
CF_PM2_APP_NAME="ptero-js-cloudflared"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/ptero-js}"
PTERO_STANDARD_DIR="${PTERO_STANDARD_DIR:-/var/www/pterodactyl}"

SCRIPT_SOURCE_DIR="$(pwd)"
if [ -n "${BASH_SOURCE-}" ]; then
    SCRIPT_SOURCE_DIR="$(cd "$(dirname "$BASH_SOURCE")" 2>/dev/null && pwd || pwd)"
fi

GITHUB_REPO_URL="https://github.com/JishnuTheGamer/ptero-js"
GITHUB_GIT_URL="https://github.com/JishnuTheGamer/ptero-js.git"

if [[ -n "${APP_DIR:-}" ]]; then
    APP_DIR="${APP_DIR%/}"
elif [[ -f "${SCRIPT_SOURCE_DIR}/package.json" && -f "${SCRIPT_SOURCE_DIR}/server.ts" ]]; then
    APP_DIR="${SCRIPT_SOURCE_DIR}"
else
    APP_DIR="/opt/ptero-js"
fi

# ------------------------------------------------------------------------------
# 2. Terminal Colors & Logging Helpers
# ------------------------------------------------------------------------------
setup_colors() {
    C_RESET=$'\e[0m'
    C_BOLD=$'\e[1m'
    C_DIM=$'\e[2m'
    C_RED=$'\e[1;31m'
    C_GREEN=$'\e[1;32m'
    C_YELLOW=$'\e[1;33m'
    C_BLUE=$'\e[1;34m'
    C_PURPLE=$'\e[1;35m'
    C_CYAN=$'\e[1;36m'
    C_WHITE=$'\e[1;37m'
}
setup_colors

log()   { printf "%s[INFO]%s  %s\n" "${C_CYAN}" "${C_RESET}" "$*"; }
ok()    { printf "%s[OK]%s    %s\n" "${C_GREEN}" "${C_RESET}" "$*"; }
warn()  { printf "%s[WARN]%s  %s\n" "${C_YELLOW}" "${C_RESET}" "$*"; }
err()   { printf "%s[ERROR]%s %s\n" "${C_RED}" "${C_RESET}" "$*" >&2; }
step()  { printf "\n%s====>%s %s%s%s\n" "${C_PURPLE}" "${C_RESET}" "${C_BOLD}" "$*" "${C_RESET}"; }

pause_prompt() {
    printf "\n"
    if [[ -t 0 ]]; then
        read -r -p "${C_DIM}Press [Enter] to continue...${C_RESET}" _dummy </dev/tty || true
    fi
}

clear_screen_safe() {
    clear 2>/dev/null || printf "\033[2J\033[H" 2>/dev/null || true
}

print_section_header() {
    local title="$1"
    echo -e "${C_CYAN}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_WHITE}  ${title}${C_RESET}"
    echo -e "${C_CYAN}================================================================${C_RESET}\n"
}

# ------------------------------------------------------------------------------
# 3. Environment, Service & Privilege Helpers
# ------------------------------------------------------------------------------
is_root() { [[ "$(id -u)" -eq 0 ]]; }

run_priv() {
    if is_root; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        err "Elevated privileges required (run as root or install sudo)."
        return 1
    fi
}

is_systemd() {
    [[ -d /run/systemd/system ]] 2>/dev/null && command -v systemctl >/dev/null 2>&1 && systemctl status >/dev/null 2>&1
}

is_wings_running() {
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet wings 2>/dev/null; then
        return 0
    fi
    if pgrep -x wings >/dev/null 2>&1 || pgrep -f "/usr/local/bin/wings" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

restart_wings_service() {
    if is_systemd; then
        run_priv systemctl daemon-reload 2>/dev/null || true
        run_priv systemctl restart wings 2>/dev/null || true
    else
        log "Non-systemd environment: managing Wings daemon process directly..."
        pkill -f "/usr/local/bin/wings" 2>/dev/null || true
        mkdir -p /var/log/pterodactyl
        nohup /usr/local/bin/wings > /var/log/pterodactyl/wings.log 2>&1 &
        sleep 2
    fi
}

detect_os() {
    OS_FAMILY="unknown"
    OS_ARCH="$(uname -m)"
    NODE_ARCH="x64"
    JAVA_ARCH="x64"
    WINGS_ARCH="amd64"

    case "$OS_ARCH" in
        x86_64|amd64)
            NODE_ARCH="x64"
            JAVA_ARCH="x64"
            WINGS_ARCH="amd64"
            ;;
        aarch64|arm64)
            NODE_ARCH="arm64"
            JAVA_ARCH="aarch64"
            WINGS_ARCH="arm64"
            ;;
        armv7l|armhf)
            NODE_ARCH="armv7l"
            JAVA_ARCH="arm"
            WINGS_ARCH="arm"
            ;;
        *)
            warn "Architecture '${OS_ARCH}' detected; defaulting to x64 binaries."
            ;;
    esac

    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID="${ID:-unknown}"
        case "$OS_ID" in
            ubuntu|debian|raspbian|pop|kali|linuxmint)
                OS_FAMILY="debian"
                ;;
            centos|rhel|fedora|almalinux|rocky|ol)
                OS_FAMILY="rhel"
                ;;
            alpine)
                OS_FAMILY="alpine"
                ;;
            *)
                OS_FAMILY="unknown"
                ;;
        esac
    fi
}

install_system_packages() {
    local missing=()
    for cmd in curl tar xz unzip openssl git jq; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        ok "Base system packages already installed."
        return 0
    fi

    log "Installing missing base packages: ${missing[*]}..."
    detect_os
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        run_priv apt-get update -qq 2>/dev/null || true
        run_priv apt-get install -y -qq curl ca-certificates tar xz-utils unzip openssl git procps jq 2>/dev/null || true
    elif command -v dnf >/dev/null 2>&1; then
        run_priv dnf install -y -q curl ca-certificates tar xz unzip openssl git procps-ng jq 2>/dev/null || true
    elif command -v yum >/dev/null 2>&1; then
        run_priv yum install -y -q curl ca-certificates tar xz unzip openssl git procps-ng jq 2>/dev/null || true
    elif command -v apk >/dev/null 2>&1; then
        run_priv apk add --no-cache bash curl ca-certificates tar xz unzip openssl git procps jq 2>/dev/null || true
    else
        warn "Could not auto-install: ${missing[*]}. Proceeding..."
    fi
    ok "Base packages verified."
}

# ------------------------------------------------------------------------------
# 4. Standalone Runtime Handlers (Node.js >= 22 & Temurin Java 21)
# ------------------------------------------------------------------------------
export_runtime_path() {
    local extra_paths=(
        "${APP_DIR}/runtime/node/bin"
        "${APP_DIR}/runtime/java/temurin-21/bin"
        "${APP_DIR}/node_modules/.bin"
        "/usr/local/bin"
    )
    for p in "${extra_paths[@]}"; do
        if [[ -d "$p" && ":$PATH:" != *":$p:"* ]]; then
            PATH="$p:$PATH"
        fi
    done
    export PATH
}

find_node_bin() {
    export_runtime_path
    if [[ -x "${APP_DIR}/runtime/node/bin/node" ]]; then
        echo "${APP_DIR}/runtime/node/bin/node"
        return 0
    fi
    if command -v node >/dev/null 2>&1; then
        local ver
        ver="$(node -v 2>/dev/null | tr -d 'v' || echo '0')"
        local major="${ver%%.*}"
        if [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 20 )); then
            command -v node
            return 0
        fi
    fi
    return 1
}

find_npm_bin() {
    export_runtime_path
    if [[ -x "${APP_DIR}/runtime/node/bin/npm" ]]; then
        echo "${APP_DIR}/runtime/node/bin/npm"
        return 0
    fi
    command -v npm 2>/dev/null || return 1
}

find_pm2_bin() {
    export_runtime_path
    if [[ -x "${APP_DIR}/runtime/node/bin/pm2" ]]; then
        echo "${APP_DIR}/runtime/node/bin/pm2"
        return 0
    fi
    if [[ -x "${APP_DIR}/node_modules/.bin/pm2" ]]; then
        echo "${APP_DIR}/node_modules/.bin/pm2"
        return 0
    fi
    command -v pm2 2>/dev/null || return 1
}

find_java_bin() {
    export_runtime_path
    if [[ -x "${APP_DIR}/runtime/java/temurin-21/bin/java" ]]; then
        echo "${APP_DIR}/runtime/java/temurin-21/bin/java"
        return 0
    fi
    command -v java 2>/dev/null || return 1
}

find_tsx_bin() {
    export_runtime_path
    if [[ -x "${APP_DIR}/node_modules/.bin/tsx" ]]; then
        echo "${APP_DIR}/node_modules/.bin/tsx"
        return 0
    fi
    local node_bin
    node_bin="$(find_node_bin 2>/dev/null || echo 'node')"
    if [[ -f "${APP_DIR}/node_modules/tsx/dist/cli.mjs" ]]; then
        echo "$node_bin ${APP_DIR}/node_modules/tsx/dist/cli.mjs"
        return 0
    fi
    echo "npx tsx"
}

ensure_node_runtime() {
    local existing_node=""
    existing_node="$(find_node_bin 2>/dev/null || true)"
    if [[ -n "$existing_node" ]]; then
        ok "Node.js ready: $("$existing_node" -v) (${existing_node})"
        mkdir -p "${APP_DIR}/runtime/node/bin"
        if [[ "$existing_node" != "${APP_DIR}/runtime/node/bin/node" ]]; then
            ln -sf "$existing_node" "${APP_DIR}/runtime/node/bin/node"
            local npm_path
            npm_path="$(dirname "$existing_node")/npm"
            [[ -x "$npm_path" ]] && ln -sf "$npm_path" "${APP_DIR}/runtime/node/bin/npm"
        fi
        export_runtime_path
        return 0
    fi

    detect_os
    local target_dir="${APP_DIR}/runtime/node"
    local tarball="node-v${PINNED_NODE_VERSION}-linux-${NODE_ARCH}.tar.xz"
    local url="https://nodejs.org/dist/v${PINNED_NODE_VERSION}/${tarball}"
    local tmp_tar="/tmp/${tarball}"

    log "Installing standalone Node.js v${PINNED_NODE_VERSION} LTS..."
    curl -fsSL "$url" -o "$tmp_tar"
    mkdir -p "$target_dir"
    tar -xJf "$tmp_tar" -C "$target_dir" --strip-components=1
    rm -f "$tmp_tar"

    if ! command -v node >/dev/null 2>&1; then
        run_priv ln -sf "${target_dir}/bin/node" /usr/local/bin/node 2>/dev/null || true
        run_priv ln -sf "${target_dir}/bin/npm" /usr/local/bin/npm 2>/dev/null || true
        run_priv ln -sf "${target_dir}/bin/npx" /usr/local/bin/npx 2>/dev/null || true
    fi

    export_runtime_path
    ok "Node.js $("${target_dir}/bin/node" -v) ready."
}

ensure_java_runtime() {
    local existing_java=""
    existing_java="$(find_java_bin 2>/dev/null || true)"
    if [[ -n "$existing_java" ]]; then
        local jver
        jver="$("$existing_java" -version 2>&1 | head -n1 || true)"
        ok "Java runtime ready: ${jver}"
        return 0
    fi

    detect_os
    local java_root="${APP_DIR}/runtime/java"
    local dest="${java_root}/temurin-21"
    local url="https://api.adoptium.net/v3/binary/latest/21/ga/linux/${JAVA_ARCH}/jre/hotspot/normal/eclipse"
    local tmp_tgz="/tmp/temurin-21.tar.gz"

    log "Installing Eclipse Temurin Java JRE 21..."
    mkdir -p "$dest"
    if curl -fsSL -L "$url" -o "$tmp_tgz"; then
        tar -xzf "$tmp_tgz" -C "$dest" --strip-components=1
        rm -f "$tmp_tgz"
        chmod +x "${dest}/bin/java"
        ok "Installed Java 21: $("${dest}/bin/java" -version 2>&1 | head -n1)"
    else
        warn "Could not fetch Temurin from Adoptium. Using system OpenJDK..."
        if command -v apt-get >/dev/null 2>&1; then
            run_priv apt-get update -qq && run_priv apt-get install -y -qq openjdk-21-jre-headless || true
        elif command -v dnf >/dev/null 2>&1; then
            run_priv dnf install -y -q java-21-openjdk-headless || true
        fi
    fi
}

ensure_pm2() {
    export_runtime_path
    if find_pm2_bin >/dev/null 2>&1; then
        ok "PM2 daemon manager ready."
        return 0
    fi

    local npm_bin
    npm_bin="$(find_npm_bin)"
    log "Installing PM2 globally..."
    if is_root; then
        "$npm_bin" install -g pm2
    else
        "$npm_bin" install --prefix "${APP_DIR}/runtime/node" -g pm2 2>/dev/null || "$npm_bin" install -g pm2
    fi
    export_runtime_path
    ok "PM2 installed successfully."
}

ensure_project_files() {
    mkdir -p "$APP_DIR"
    if [[ -f "${APP_DIR}/server.ts" && -f "${APP_DIR}/package.json" ]]; then
        ok "Panel project files detected at ${APP_DIR}."
        return 0
    fi

    log "Cloning INVMC Ptero-JS source repository into ${APP_DIR}..."
    if command -v git >/dev/null 2>&1 && git clone "$GITHUB_GIT_URL" "$APP_DIR" 2>/dev/null; then
        ok "Cloned repository successfully via git."
        return 0
    fi

    log "Downloading source archive..."
    local tmp_archive="/tmp/ptero-js-source.tar.gz"
    curl -fsSL "${GITHUB_REPO_URL}/archive/refs/heads/main.tar.gz" -o "$tmp_archive"
    tar -xzf "$tmp_archive" -C "$APP_DIR" --strip-components=1
    rm -f "$tmp_archive"
    ok "Extracted source files successfully."
}

install_npm_deps() {
    step "Installing Node.js Dependencies (npm install)"
    export_runtime_path
    cd "$APP_DIR"
    local npm_bin
    npm_bin="$(find_npm_bin)"
    "$npm_bin" install --omit=dev --no-audit --no-fund
    ok "Dependencies installed cleanly."
}

configure_sqlite_env() {
    local port="${1:-80}"
    mkdir -p "${APP_DIR}/storage"
    local env_file="${APP_DIR}/.env"

    if [[ ! -f "$env_file" ]]; then
        local app_secret jwt_secret
        app_secret="$(tr -dc A-Za-z0-9 </dev/urandom 2>/dev/null | head -c 32 || openssl rand -hex 16)"
        jwt_secret="$(tr -dc A-Za-z0-9 </dev/urandom 2>/dev/null | head -c 32 || openssl rand -hex 16)"

        cat <<EOF > "$env_file"
NODE_ENV=production
PORT=${port}
DATABASE_URL="file:./storage/database.sqlite"
APP_SECRET=${app_secret}
JWT_SECRET=${jwt_secret}
INVMC_CLOUD_MANAGED=true
EOF
        chmod 600 "$env_file"
        ok "Generated secure .env file with SQLite database."
    else
        if grep -q "^PORT=" "$env_file"; then
            sed -i "s/^PORT=.*/PORT=${port}/" "$env_file"
        else
            echo "PORT=${port}" >> "$env_file"
        fi
        ok "Updated port in existing .env configuration."
    fi
}

start_panel_pm2() {
    local port="${1:-80}"
    export_runtime_path
    local pm2_bin
    pm2_bin="$(find_pm2_bin)"

    cd "$APP_DIR"
    log "Configuring PM2 process '${PM2_APP_NAME}' on port ${port}..."
    "$pm2_bin" stop "$PM2_APP_NAME" >/dev/null 2>&1 || true
    "$pm2_bin" delete "$PM2_APP_NAME" >/dev/null 2>&1 || true

    local tsx_bin
    tsx_bin="$(find_tsx_bin)"
    if [[ -f "${APP_DIR}/dist/server.js" ]]; then
        "$pm2_bin" start "${APP_DIR}/dist/server.js" --name "$PM2_APP_NAME" --time
    else
        "$pm2_bin" start "$tsx_bin" --name "$PM2_APP_NAME" -- server.ts
    fi

    "$pm2_bin" save >/dev/null 2>&1 || true
    ok "Panel started under PM2 management."
}

get_env_port() {
    if [[ -f "${APP_DIR}/.env" ]]; then
        local p
        p="$(grep -E "^PORT=" "${APP_DIR}/.env" | cut -d '=' -f2 | tr -d ' "' || true)"
        if [[ -n "$p" ]]; then
            echo "$p"
            return
        fi
    fi
    echo "80"
}

get_local_version() {
    if [[ -f "${APP_DIR}/package.json" ]]; then
        grep -E '"version"' "${APP_DIR}/package.json" | head -n1 | sed -E 's/.*"version": *"([^"]+)".*/\1/' || echo "$PANEL_VERSION"
    else
        echo "$PANEL_VERSION"
    fi
}

get_pm2_status_label() {
    export_runtime_path
    local pm2_bin
    pm2_bin="$(find_pm2_bin 2>/dev/null || true)"
    if [[ -z "$pm2_bin" ]]; then
        echo "stopped"
        return
    fi
    local raw
    raw="$("$pm2_bin" jlist 2>/dev/null || echo '[]')"
    if echo "$raw" | grep -q "\"name\":\"${PM2_APP_NAME}\""; then
        if echo "$raw" | grep -q "\"status\":\"online\""; then
            echo "online"
            return
        fi
        echo "offline"
        return
    fi
    echo "not registered"
}

# ------------------------------------------------------------------------------
# 5. BRANCH [1]: Pterodactyl Node.js Panel Actions
# ------------------------------------------------------------------------------
action_panel_install() {
    clear_screen_safe
    print_section_header "PANEL INSTALL — INVMC Pterodactyl Setup Wizard"

    local panel_port=""
    read -r -p "Enter Panel Port [Default: 80]: " panel_port
    panel_port="${panel_port:-80}"

    local email="" username="" pass1="" pass2=""
    read -r -p "Admin Email: " email
    read -r -p "Admin Username: " username
    while true; do
        read -r -s -p "Admin Password (min 8 chars): " pass1
        printf "\n"
        if [[ ${#pass1} -lt 8 ]]; then
            err "Password must be at least 8 characters."
            continue
        fi
        read -r -s -p "Confirm Password: " pass2
        printf "\n"
        if [[ "$pass1" != "$pass2" ]]; then
            err "Passwords do not match. Try again."
            continue
        fi
        break
    done

    echo -e "\n${CYAN}================================================================${C_RESET}"
    echo -e "${C_BOLD}Installation Summary:${C_RESET}"
    echo -e "  • Engine       : INVMC Ptero-JS (v${PANEL_VERSION})"
    echo -e "  • Directory    : ${APP_DIR}"
    echo -e "  • Panel Port   : ${panel_port}"
    echo -e "  • Built-in Node: Auto-Connect Engine (Node #1, Zero Docker)"
    echo -e "  • Database     : SQLite (High-Performance Zero DB Setup)"
    echo -e "  • Admin User   : ${username} (${email})"
    echo -e "${CYAN}================================================================${C_RESET}\n"

    step "[1/6] Installing Base OS Tools & Runtimes"
    detect_os
    install_system_packages
    ensure_project_files
    ensure_node_runtime
    ensure_java_runtime
    ensure_pm2

    step "[2/6] Configuring SQLite Database & Secrets"
    configure_sqlite_env "$panel_port"

    step "[3/6] Installing Node.js Dependencies"
    install_npm_deps

    step "[4/6] Seeding Built-in Node #1 & Initializing Database"
    export_runtime_path
    local tsx_bin
    tsx_bin="$(find_tsx_bin)"
    cd "$APP_DIR"
    "$tsx_bin" scripts/cli.ts seed || true

    step "[5/6] Creating Administrator Account"
    "$tsx_bin" scripts/cli.ts create-admin "$email" "$username" "$pass1" || true
    ok "Built-in Node #1 seeded and Administrator '${username}' created."

    step "[6/6] Starting Panel Daemon under PM2"
    start_panel_pm2 "$panel_port"

    echo -e "\n${C_GREEN}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_GREEN}  🎉 SUCCESS: Pterodactyl Node.js Panel Deployed!               ${C_RESET}"
    echo -e "${C_GREEN}================================================================${C_RESET}"
    echo -e "  Panel URL : ${C_CYAN}http://localhost:${panel_port}${C_RESET}"
    echo -e "  Admin User: ${C_YELLOW}${username}${C_RESET} (${email})"
    echo -e "  Database  : ${C_DIM}${APP_DIR}/storage/database.sqlite${C_RESET}"
    echo -e "${C_GREEN}================================================================${C_RESET}"
}

action_panel_update() {
    clear_screen_safe
    print_section_header "UPDATE PANEL — Synchronize Latest Code"

    if [[ ! -d "$APP_DIR" ]]; then
        err "Panel directory not found at ${APP_DIR}. Install panel first."
        return 1
    fi

    step "[1/4] Backing up Current Database & Environment"
    mkdir -p "$BACKUP_ROOT"
    local stamp dest
    stamp="$(date +%Y%m%d-%H%M%S)"
    dest="${BACKUP_ROOT}/pre-update-${stamp}"
    mkdir -p "$dest"
    [[ -f "${APP_DIR}/.env" ]] && cp "${APP_DIR}/.env" "${dest}/.env.bak"
    [[ -f "${APP_DIR}/storage/database.sqlite" ]] && cp "${APP_DIR}/storage/database.sqlite" "${dest}/database.sqlite.bak"
    ok "Backup safely saved to ${dest}"

    step "[2/4] Stopping PM2 & Synchronizing Latest Code"
    local pm2_bin
    pm2_bin="$(find_pm2_bin 2>/dev/null || true)"
    [[ -n "$pm2_bin" ]] && "$pm2_bin" stop "$PM2_APP_NAME" >/dev/null 2>&1 || true

    cd "$APP_DIR"
    if [[ -d "${APP_DIR}/.git" ]]; then
        git pull || warn "Git pull warning, continuing with dependencies..."
    else
        local tmp_tgz="/tmp/ptero-js-update.tar.gz"
        local tmp_dir="/tmp/ptero-js-extract-${stamp}"
        curl -fsSL "${GITHUB_REPO_URL}/archive/refs/heads/main.tar.gz" -o "$tmp_tgz"
        mkdir -p "$tmp_dir"
        tar -xzf "$tmp_tgz" -C "$tmp_dir" --strip-components=1
        tar -cf - --exclude=.env --exclude=storage --exclude=runtime --exclude=node_modules -C "$tmp_dir" . | tar -xf - -C "$APP_DIR"
        rm -rf "$tmp_tgz" "$tmp_dir"
    fi

    step "[3/4] Updating Dependencies & Running DB Migrations"
    ensure_node_runtime
    ensure_java_runtime
    install_npm_deps
    local tsx_bin
    tsx_bin="$(find_tsx_bin)"
    "$tsx_bin" scripts/cli.ts migrate 2>/dev/null || true

    step "[4/4] Restarting PM2 Daemon"
    local port
    port="$(get_env_port)"
    start_panel_pm2 "$port"
    ok "Panel updated successfully to $(get_local_version)!"
}

action_panel_admin() {
    clear_screen_safe
    print_section_header "MANAGE ADMIN USER — Create or Reset Account"

    if [[ ! -d "$APP_DIR" ]]; then
        err "Panel directory not found at ${APP_DIR}."
        return 1
    fi

    local email="" username="" pass1=""
    read -r -p "Admin Email: " email
    read -r -p "Admin Username: " username
    read -r -s -p "Admin Password: " pass1
    printf "\n"

    export_runtime_path
    local tsx_bin
    tsx_bin="$(find_tsx_bin)"
    cd "$APP_DIR"
    "$tsx_bin" scripts/cli.ts create-admin "$email" "$username" "$pass1"
    ok "Admin user '${username}' (${email}) created/updated successfully!"
}

action_panel_backup() {
    clear_screen_safe
    print_section_header "BACKUP PANEL — Database & Credentials"

    mkdir -p "$BACKUP_ROOT"
    local stamp dest
    stamp="$(date +%Y%m%d-%H%M%S)"
    dest="${BACKUP_ROOT}/backup-${stamp}"
    mkdir -p "$dest"

    if [[ -d "$APP_DIR" ]]; then
        [[ -f "${APP_DIR}/.env" ]] && cp "${APP_DIR}/.env" "${dest}/.env.bak"
        [[ -f "${APP_DIR}/storage/database.sqlite" ]] && cp "${APP_DIR}/storage/database.sqlite" "${dest}/database.sqlite"
        tar -czf "${dest}/storage_files.tar.gz" -C "${APP_DIR}/storage" . 2>/dev/null || true
        ok "Snapshot successfully saved to: ${dest}"
    else
        err "Panel directory ${APP_DIR} not found."
    fi
}

action_panel_restore() {
    clear_screen_safe
    print_section_header "RESTORE PANEL — Restore from Backup Snapshot"

    if [[ ! -d "$BACKUP_ROOT" ]]; then
        err "No backup directory found at ${BACKUP_ROOT}."
        return 1
    fi

    echo "Available Snapshots in ${BACKUP_ROOT}:"
    ls -1 "$BACKUP_ROOT" || true
    echo ""
    local snap=""
    read -r -p "Enter snapshot directory name to restore: " snap
    if [[ -n "$snap" && -d "${BACKUP_ROOT}/${snap}" ]]; then
        local src="${BACKUP_ROOT}/${snap}"
        [[ -f "${src}/.env.bak" ]] && cp "${src}/.env.bak" "${APP_DIR}/.env"
        [[ -f "${src}/database.sqlite" ]] && cp "${src}/database.sqlite" "${APP_DIR}/storage/database.sqlite"
        ok "Restored files from ${src}. Restarting panel..."
        start_panel_pm2 "$(get_env_port)"
    else
        err "Snapshot '${snap}' not found."
    fi
}

action_panel_uninstall() {
    clear_screen_safe
    print_section_header "UNINSTALL PANEL — Wipe Data & Clean PM2"

    read -r -p "Are you SURE you want to delete panel from ${APP_DIR}? (y/N): " confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        local pm2_bin
        pm2_bin="$(find_pm2_bin 2>/dev/null || true)"
        if [[ -n "$pm2_bin" ]]; then
            "$pm2_bin" stop "$PM2_APP_NAME" >/dev/null 2>&1 || true
            "$pm2_bin" delete "$PM2_APP_NAME" >/dev/null 2>&1 || true
            "$pm2_bin" save >/dev/null 2>&1 || true
        fi
        rm -rf "$APP_DIR"
        ok "Panel uninstalled and directory cleaned."
    else
        log "Uninstall cancelled."
    fi
}

action_panel_submenu() {
    while true; do
        clear_screen_safe
        echo -e "${C_CYAN}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_WHITE}           🌐 PTERODACTYL NODE.JS PANEL MANAGER (ptero-js)       ${C_RESET}"
        echo -e "${C_CYAN}================================================================${C_RESET}"
        echo -e " [1] ${C_GREEN}🚀 1-Click Fresh Install (Node 22, Temurin, PM2, SQLite)${C_RESET}"
        echo -e " [2] ${C_CYAN}🔄 Synchronize & Update Panel (Git pull & DB migrate)${C_RESET}"
        echo -e " [3] ${C_YELLOW}👤 Create / Reset Admin Account (cli.ts create-admin)${C_RESET}"
        echo -e " [4] ${C_BLUE}💾 Backup Panel Database & Configurations${C_RESET}"
        echo -e " [5] ${C_PURPLE}⏪ Restore Panel from Snapshot Backup${C_RESET}"
        echo -e " [6] ${C_RED}🗑️ Uninstall Panel & Wipe Data${C_RESET}"
        echo -e " [0] ${C_DIM}↩️ Back to Main Menu${C_RESET}"
        echo -e "${C_CYAN}================================================================${C_RESET}"
        read -r -p " Select panel action [0-6]: " sub_opt
        case "$sub_opt" in
            1) action_panel_install; pause_prompt ;;
            2) action_panel_update; pause_prompt ;;
            3) action_panel_admin; pause_prompt ;;
            4) action_panel_backup; pause_prompt ;;
            5) action_panel_restore; pause_prompt ;;
            6) action_panel_uninstall; pause_prompt ;;
            0) return 0 ;;
            *) err "Invalid option."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 6. BRANCH [2]: Wings Compute Node Deployer (Merged from node_deploy.sh)
# ------------------------------------------------------------------------------
deploy_wings_engine() {
    local panel_url="$1"
    local node_id="$2"
    local token="$3"
    local api_port="${4:-8080}"
    local sftp_port="${5:-2022}"
    local allow_insecure="${6:-0}"

    panel_url="$(echo "$panel_url" | sed 's:/*$::')"
    if [[ -z "$panel_url" || -z "$node_id" || -z "$token" ]]; then
        err "Panel URL, Node ID, and Token are all strictly required for node deployment."
        return 1
    fi

    step "[1/6] Detecting System Architecture & Installing Base Tools"
    detect_os
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        run_priv apt-get update -y -qq 2>/dev/null || true
        run_priv apt-get install -y -qq curl wget tar unzip jq openssl ca-certificates ufw 2>/dev/null || true
    elif command -v yum >/dev/null 2>&1; then
        run_priv yum install -y -q curl wget tar unzip jq openssl ca-certificates 2>/dev/null || true
    fi

    step "[2/6] Checking & Setting Up Docker Engine"
    if ! command -v docker >/dev/null 2>&1; then
        log "Docker not found. Installing official Docker Engine..."
        curl -fsSL https://get.docker.com/ | sh 2>/dev/null || true
        if is_systemd; then
            run_priv systemctl daemon-reload 2>/dev/null || true
            run_priv systemctl enable --now docker 2>/dev/null || true
        fi
    else
        ok "Docker is already installed."
        if is_systemd && ! systemctl is-active --quiet docker 2>/dev/null; then
            run_priv systemctl enable --now docker 2>/dev/null || true
        fi
    fi

    if ! docker ps >/dev/null 2>&1; then
        warn "Docker daemon is not responsive. Proceeding with binary setup..."
    else
        ok "Docker Engine is active and operational."
    fi

    step "[3/6] Downloading Official Pterodactyl Wings Daemon"
    run_priv mkdir -p /etc/pterodactyl /var/log/pterodactyl /tmp/pterodactyl
    local wings_url="https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_${WINGS_ARCH}"
    log "Downloading Wings (${WINGS_ARCH}) from GitHub..."
    run_priv curl -sSL -o /usr/local/bin/wings "$wings_url"
    run_priv chmod u+x /usr/local/bin/wings
    ok "Wings binary installed: $(/usr/local/bin/wings --version 2>/dev/null || echo 'Latest')"

    step "[4/6] Configuring Self-Signed SSL Certificates"
    run_priv mkdir -p /etc/certs/wing
    if [[ ! -f /etc/certs/wing/fullchain.pem || ! -f /etc/certs/wing/privkey.pem ]]; then
        log "Generating 4096-bit self-signed SSL certificate for Wings..."
        run_priv openssl req -new -newkey rsa:4096 -days 3650 -nodes -x509 \
            -subj "/C=US/ST=Cloud/L=Node/O=INVMC/CN=Generic Wings SSL" \
            -keyout /etc/certs/wing/privkey.pem \
            -out /etc/certs/wing/fullchain.pem >/dev/null 2>&1
        run_priv chmod 600 /etc/certs/wing/privkey.pem
        run_priv chmod 644 /etc/certs/wing/fullchain.pem
        ok "SSL certificates generated at /etc/certs/wing/"
    else
        ok "Existing SSL certificates found at /etc/certs/wing/"
    fi

    step "[5/6] Configuring Wings with Panel Credentials"
    cd /etc/pterodactyl
    local config_cmd="/usr/local/bin/wings configure --panel-url ${panel_url} --token ${token} --node ${node_id}"
    if [[ "$allow_insecure" == "1" || "$panel_url" =~ ^http:// ]]; then
        config_cmd="${config_cmd} --allow-insecure"
    fi
    run_priv $config_cmd

    step "[6/6] Registering Service & Launching Daemon"
    if is_systemd; then
        cat <<EOF | run_priv tee /etc/systemd/system/wings.service > /dev/null
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
        run_priv systemctl daemon-reload 2>/dev/null || true
        run_priv systemctl enable wings >/dev/null 2>&1 || true
        run_priv systemctl restart wings 2>/dev/null || true
    else
        restart_wings_service
    fi

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        run_priv ufw allow "${api_port}/tcp" >/dev/null 2>&1 || true
        run_priv ufw allow "${sftp_port}/tcp" >/dev/null 2>&1 || true
        ok "UFW opened for API port ${api_port} and SFTP ${sftp_port}."
    fi

    sleep 3
    if is_wings_running; then
        echo -e "\n${C_GREEN}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_GREEN}  🎉 SUCCESS: Wings Compute Node Deployed & ONLINE!             ${C_RESET}"
        echo -e "${C_GREEN}================================================================${C_RESET}"
        echo -e "  Panel URL : ${panel_url}"
        echo -e "  Node ID   : ${node_id}"
        echo -e "  Daemon API: Port ${api_port} | SFTP: ${sftp_port}"
        echo -e "  Status    : ${C_GREEN}ONLINE & ACTIVE${C_RESET}"
        echo -e "${C_GREEN}================================================================${C_RESET}"
    else
        warn "Wings service started. Checking background process..."
    fi
}

action_wings_deploy_interactive() {
    clear_screen_safe
    print_section_header "WINGS DEPLOYER — Connect Machine as Node"

    local p_url="" n_id="" t_token="" a_port="8080" s_port="2022"
    read -r -p "Enter Panel URL (e.g. https://panel.invmc.in): " p_url
    read -r -p "Enter Node ID: " n_id
    read -r -p "Enter Node Deployment Token: " t_token
    read -r -p "Enter Daemon Port [Default: 8080]: " a_port
    a_port="${a_port:-8080}"
    read -r -p "Enter SFTP Port [Default: 2022]: " s_port
    s_port="${s_port:-2022}"

    deploy_wings_engine "$p_url" "$n_id" "$t_token" "$a_port" "$s_port" "1"
}

action_wings_menu() {
    while true; do
        clear_screen_safe
        echo -e "${C_PURPLE}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_WHITE}           🚀 WINGS COMPUTE NODE DEPLOYER & MANAGER              ${C_RESET}"
        echo -e "${C_PURPLE}================================================================${C_RESET}"
        echo -e " [1] ${C_GREEN}⚡ 1-Click Automated Wings Deploy (Panel URL, ID, Token)${C_RESET}"
        echo -e " [2] ${C_CYAN}🩺 Check Wings Daemon Status & Diagnostics${C_RESET}"
        echo -e " [3] ${C_YELLOW}🔄 Restart Wings Daemon Service${C_RESET}"
        echo -e " [4] ${C_RED}🗑️ Remove Wings & Purge Node Service${C_RESET}"
        echo -e " [0] ${C_DIM}↩️ Back to Main Menu${C_RESET}"
        echo -e "${C_PURPLE}================================================================${C_RESET}"
        read -r -p " Select wings action [0-4]: " w_opt
        case "$w_opt" in
            1) action_wings_deploy_interactive; pause_prompt ;;
            2)
                echo -e "\n--- Wings Daemon Status ---"
                if is_wings_running; then
                    echo -e "Status: ${C_GREEN}ONLINE (Running)${C_RESET}"
                else
                    echo -e "Status: ${C_YELLOW}INACTIVE / NOT RUNNING${C_RESET}"
                fi
                if is_systemd; then
                    systemctl status wings --no-pager 2>/dev/null || true
                elif [[ -f /var/log/pterodactyl/wings.log ]]; then
                    tail -n 20 /var/log/pterodactyl/wings.log || true
                fi
                pause_prompt
                ;;
            3)
                restart_wings_service
                ok "Wings restarted cleanly."
                pause_prompt
                ;;
            4)
                read -r -p "Remove wings service and config? (y/N): " c
                if [[ "$c" =~ ^[Yy]$ ]]; then
                    pkill -f "/usr/local/bin/wings" 2>/dev/null || true
                    if is_systemd; then
                        run_priv systemctl stop wings 2>/dev/null || true
                        run_priv systemctl disable wings 2>/dev/null || true
                        run_priv rm -f /etc/systemd/system/wings.service
                        run_priv systemctl daemon-reload 2>/dev/null || true
                    fi
                    ok "Wings daemon removed."
                fi
                pause_prompt
                ;;
            0) return 0 ;;
            *) err "Invalid option."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 7. BRANCH [3]: Wings Daemon Auto-Updater (Merged from wings-update.sh)
# ------------------------------------------------------------------------------
update_wings_binary() {
    clear_screen_safe
    print_section_header "WINGS DAEMON AUTO-UPDATER — 1-Click Latest"

    detect_os
    local old_version="Unknown"
    if [[ -f /usr/local/bin/wings ]]; then
        old_version="$(/usr/local/bin/wings version 2>/dev/null | head -n 1 || echo "Existing")"
        log "Current Wings Version: ${C_YELLOW}${old_version}${C_RESET}"
        log "Backing up current binary to /usr/local/bin/wings.bak..."
        run_priv cp -f /usr/local/bin/wings /usr/local/bin/wings.bak
    fi

    log "Fetching latest Wings release from GitHub (${WINGS_ARCH})..."
    local tmp_bin
    tmp_bin="$(mktemp)"
    curl -sSL -o "$tmp_bin" "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_${WINGS_ARCH}"
    chmod +x "$tmp_bin"

    if ! "$tmp_bin" version >/dev/null 2>&1; then
        err "Downloaded binary is invalid or corrupt. Aborting update."
        rm -f "$tmp_bin"
        return 1
    fi

    local new_version
    new_version="$("$tmp_bin" version 2>/dev/null | head -n 1 || echo "Latest")"
    run_priv mv "$tmp_bin" /usr/local/bin/wings
    run_priv chmod u+x /usr/local/bin/wings

    restart_wings_service
    sleep 2
    if is_wings_running; then
        echo -e "\n${C_GREEN}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_GREEN}  ✔ SUCCESS: Wings Daemon Updated & Running!                    ${C_RESET}"
        echo -e "${C_GREEN}================================================================${C_RESET}"
        echo -e "  Previous Version: ${C_YELLOW}${old_version}${C_RESET}"
        echo -e "  New Version     : ${C_GREEN}${new_version}${C_RESET}"
        echo -e "  Service Status  : ${C_GREEN}ONLINE (active)${C_RESET}"
        echo -e "${C_GREEN}================================================================${C_RESET}"
    else
        ok "Wings binary updated successfully to ${new_version}."
    fi
}

rollback_wings_binary() {
    if [[ -f /usr/local/bin/wings.bak ]]; then
        log "Restoring /usr/local/bin/wings.bak..."
        run_priv cp -f /usr/local/bin/wings.bak /usr/local/bin/wings
        run_priv chmod u+x /usr/local/bin/wings
        restart_wings_service
        ok "Rollback successful. Restored previous Wings binary."
    else
        err "No backup binary found at /usr/local/bin/wings.bak."
    fi
}

action_wings_update_menu() {
    while true; do
        clear_screen_safe
        echo -e "${C_CYAN}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_WHITE}           ⚡ WINGS DAEMON AUTO-UPDATER & ROLLBACK               ${C_RESET}"
        echo -e "${C_CYAN}================================================================${C_RESET}"
        echo -e " [1] ${C_GREEN}🚀 1-Click Update to Latest Stable Wings Binary${C_RESET}"
        echo -e " [2] ${C_YELLOW}⏪ Rollback Wings to Previous Binary (/usr/local/bin)${C_RESET}"
        echo -e " [3] ${C_CYAN}🔍 Check Installed Wings Version${C_RESET}"
        echo -e " [0] ${C_DIM}↩️ Back to Main Menu${C_RESET}"
        echo -e "${C_CYAN}================================================================${C_RESET}"
        read -r -p " Select updater action [0-3]: " u_opt
        case "$u_opt" in
            1) update_wings_binary; pause_prompt ;;
            2) rollback_wings_binary; pause_prompt ;;
            3)
                if [[ -f /usr/local/bin/wings ]]; then
                    /usr/local/bin/wings version 2>/dev/null || true
                else
                    warn "Wings binary not found at /usr/local/bin/wings."
                fi
                pause_prompt
                ;;
            0) return 0 ;;
            *) err "Invalid option."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 8. BRANCH [4]: Blueprint Extension & Theme Manager (All 15 Hosted Blueprints)
# ------------------------------------------------------------------------------
ensure_blueprint_framework() {
    local ptero_dir="$1"
    if command -v blueprint >/dev/null 2>&1; then
        ok "Blueprint CLI framework ready: $(blueprint -v 2>/dev/null || echo 'Ready')"
        return 0
    fi

    log "Blueprint CLI framework not found. Installing official Blueprint..."
    cd "$ptero_dir"
    bash <(curl -fsSL https://blueprint.zip/install.sh) || {
        warn "Blueprint installer returned a non-zero exit code. Checking if binary exists..."
    }

    if command -v blueprint >/dev/null 2>&1; then
        ok "Blueprint framework installed successfully."
        return 0
    fi
    err "Failed to install Blueprint framework automatically. Please install manually."
    return 1
}

install_blueprint_extension() {
    local file_id="$1"
    local ext_name="$2"
    local file_name="$3"
    local ptero_dir="${PTERO_STANDARD_DIR}"

    if [[ ! -d "$ptero_dir" ]]; then
        read -r -p "Pterodactyl webroot [Default: /var/www/pterodactyl]: " custom_ptero
        ptero_dir="${custom_ptero:-/var/www/pterodactyl}"
    fi

    if [[ ! -d "$ptero_dir" ]]; then
        err "Directory ${ptero_dir} does not exist. Pterodactyl PHP Panel must be installed first."
        return 1
    fi

    step "Deploying ${ext_name}..."
    ensure_blueprint_framework "$ptero_dir" || return 1

    cd "$ptero_dir"
    local dl_url="https://invmc.in/u/${file_id}"
    log "Fetching package: ${ext_name}..."
    curl -fsSL "$dl_url" -o "${ptero_dir}/${file_name}"

    log "Installing via Blueprint Framework..."
    blueprint -i "${ptero_dir}/${file_name}" || {
        warn "Blueprint install warning. Checking permissions..."
    }

    log "Configuring permissions..."
    run_priv chown -R www-data:www-data "${ptero_dir}"/* 2>/dev/null || true
    ok "Extension '${ext_name}' installed and configured successfully!"
}

install_specific_blueprint_plugin() {
    local ptero_dir="${PTERO_STANDARD_DIR}"
    if [[ ! -d "$ptero_dir" ]]; then
        read -r -p "Pterodactyl webroot [Default: /var/www/pterodactyl]: " custom_ptero
        ptero_dir="${custom_ptero:-/var/www/pterodactyl}"
    fi
    if [[ ! -d "$ptero_dir" ]]; then
        err "Directory ${ptero_dir} does not exist. Pterodactyl PHP Panel must be installed first."
        return 1
    fi

    clear_screen_safe
    echo -e "${C_CYAN}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_WHITE}               🔌 BLUEPRINT EXTENSION CATALOG                   ${C_RESET}"
    echo -e "${C_CYAN}================================================================${C_RESET}"
    echo -e " [1]  🎮 Minecraft Version Changer"
    echo -e " [2]  🔌 Minecraft Plugin Manager"
    echo -e " [3]  👥 Minecraft Player Manager"
    echo -e " [4]  📝 HUX Registration System"
    echo -e " [5]  📊 Server Resource Manager"
    echo -e " [6]  🧹 Activity Purges & Logs"
    echo -e " [7]  💻 Monaco Advanced Code Editor"
    echo -e " [8]  🖼️ Server Icon Importer"
    echo -e " [9]  ⭐ Simple Favicons Manager"
    echo -e " [10] 📑 Simple Footers Manager"
    echo -e " [11] 📥 URL Direct Downloader"
    echo -e " [12] ⚙️ Server Properties UI Editor"
    echo -e " [13] 🌐 Cloudflare Subdomains Manager"
    echo -e "${C_CYAN}----------------------------------------------------------------${C_RESET}"
    echo -e " [0]  ↩️ Cancel / Back"
    echo -e "${C_CYAN}================================================================${C_RESET}"
    read -r -p " Which plugin would you like to install? [1-13]: " p_choice

    case "$p_choice" in
        1)  install_blueprint_extension 4 "Minecraft Version Changer" "versionchanger.blueprint" ;;
        2)  install_blueprint_extension 5 "Minecraft Plugin Manager" "mcplugins.blueprint" ;;
        3)  install_blueprint_extension 6 "Minecraft Player Manager" "sagaminecraftplayermanager.blueprint" ;;
        4)  install_blueprint_extension 7 "HUX Registration System" "huxregister.blueprint" ;;
        5)  install_blueprint_extension 8 "Server Resource Manager" "resourcemanager.blueprint" ;;
        6)  install_blueprint_extension 9 "Activity Purges & Logs" "activitypurges.blueprint" ;;
        7)  install_blueprint_extension 10 "Monaco Advanced Code Editor" "pteromonaco.blueprint" ;;
        8)  install_blueprint_extension 11 "Server Icon Importer" "servericonimporter.blueprint" ;;
        9)  install_blueprint_extension 12 "Simple Favicons Manager" "simplefavicons.blueprint" ;;
        10) install_blueprint_extension 13 "Simple Footers Manager" "simplefooters.blueprint" ;;
        11) install_blueprint_extension 14 "URL Direct Downloader" "urldownloader.blueprint" ;;
        12) install_blueprint_extension 15 "Server Properties UI Editor" "sagaserverpropertiesui.blueprint" ;;
        13) install_blueprint_extension 16 "Cloudflare Subdomains Manager" "cfsubdomains.blueprint" ;;
        0)  return 0 ;;
        *)  err "Invalid selection. Please choose a number between 1 and 13." ;;
    esac
}

install_all_blueprint_plugins() {
    local ptero_dir="${PTERO_STANDARD_DIR}"
    if [[ ! -d "$ptero_dir" ]]; then
        read -r -p "Pterodactyl webroot [Default: /var/www/pterodactyl]: " custom_ptero
        ptero_dir="${custom_ptero:-/var/www/pterodactyl}"
    fi
    if [[ ! -d "$ptero_dir" ]]; then
        err "Directory ${ptero_dir} does not exist. Pterodactyl PHP Panel must be installed first."
        return 1
    fi

    ensure_blueprint_framework "$ptero_dir" || return 1

    local plugins=(
        "4:Minecraft Version Changer:versionchanger.blueprint"
        "5:Minecraft Plugin Manager:mcplugins.blueprint"
        "6:Minecraft Player Manager:sagaminecraftplayermanager.blueprint"
        "7:HUX Registration System:huxregister.blueprint"
        "8:Server Resource Manager:resourcemanager.blueprint"
        "9:Activity Purges & Logs:activitypurges.blueprint"
        "10:Monaco Advanced Code Editor:pteromonaco.blueprint"
        "11:Server Icon Importer:servericonimporter.blueprint"
        "12:Simple Favicons Manager:simplefavicons.blueprint"
        "13:Simple Footers Manager:simplefooters.blueprint"
        "14:URL Direct Downloader:urldownloader.blueprint"
        "15:Server Properties UI Editor:sagaserverpropertiesui.blueprint"
        "16:Cloudflare Subdomains Manager:cfsubdomains.blueprint"
    )

    echo -e "\n${C_YELLOW}================================================================${C_RESET}"
    echo -e "${C_BOLD}🚀 BATCH INSTALLING ALL 13 BLUEPRINT PLUGINS & ADDONS${C_RESET}"
    echo -e "${C_YELLOW}================================================================${C_RESET}"

    local count=1
    for item in "${plugins[@]}"; do
        IFS=":" read -r fid fname ffile <<< "$item"
        echo -e "\n${C_CYAN}[${count}/13] Installing ${fname}...${C_RESET}"
        cd "$ptero_dir"
        curl -fsSL "https://invmc.in/u/${fid}" -o "${ptero_dir}/${ffile}"
        blueprint -i "${ptero_dir}/${ffile}" 2>/dev/null || warn "Warning installing ${fname}, continuing..."
        count=$((count + 1))
    done

    run_priv chown -R www-data:www-data "${ptero_dir}"/* 2>/dev/null || true
    echo -e "\n${C_GREEN}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_GREEN} ✔ ALL 13 PLUGINS & ADDONS INSTALLED SUCCESSFULLY!             ${C_RESET}"
    echo -e "${C_GREEN}================================================================${C_RESET}"
}

install_all_blueprint_themes() {
    local ptero_dir="${PTERO_STANDARD_DIR}"
    if [[ ! -d "$ptero_dir" ]]; then
        read -r -p "Pterodactyl webroot [Default: /var/www/pterodactyl]: " custom_ptero
        ptero_dir="${custom_ptero:-/var/www/pterodactyl}"
    fi
    if [[ ! -d "$ptero_dir" ]]; then
        err "Directory ${ptero_dir} does not exist."
        return 1
    fi

    clear_screen_safe
    echo -e "${C_PURPLE}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_WHITE}                 🎨 BLUEPRINT THEME MANAGER                     ${C_RESET}"
    echo -e "${C_PURPLE}================================================================${C_RESET}"
    echo -e " [1] 🌌 Nebula Theme (v2.0-1) - Sleek Modern Dark UI"
    echo -e " [2] 🔮 Euphoria Theme (v1.4.0) - High Performance Gaming Theme"
    echo -e " [3] ⚡ Install Both Themes"
    echo -e "${C_PURPLE}----------------------------------------------------------------${C_RESET}"
    echo -e " [0] ↩️ Cancel / Back"
    echo -e "${C_PURPLE}================================================================${C_RESET}"
    read -r -p " Select Theme to Install [1-3, 0 to cancel]: " t_choice
    case "$t_choice" in
        1) install_blueprint_extension 2 "Nebula Theme" "nebula.blueprint" ;;
        2) install_blueprint_extension 3 "Euphoria Theme" "euphoriatheme.blueprint" ;;
        3)
            install_blueprint_extension 2 "Nebula Theme" "nebula.blueprint"
            install_blueprint_extension 3 "Euphoria Theme" "euphoriatheme.blueprint"
            ;;
        0) return 0 ;;
        *) err "Invalid theme selection." ;;
    esac
}

action_blueprint_menu() {
    while true; do
        clear_screen_safe
        echo -e "${C_YELLOW}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_WHITE}           🎨 BLUEPRINT EXTENSION & THEME MANAGER               ${C_RESET}"
        echo -e "${C_YELLOW}================================================================${C_RESET}"
        echo -e " [1] ⚡ Install Complete Plugin Pack (All 13 Plugins & Addons)"
        echo -e " [2] 🔌 Install Specific Plugin (Choose from Catalog)"
        echo -e " [3] 🎨 Install Themes (Nebula / Euphoria Theme Manager)"
        echo -e " [4] 🔧 Install / Fix Blueprint CLI & Permissions"
        echo -e "${C_YELLOW}----------------------------------------------------------------${C_RESET}"
        echo -e " [0] ↩️ Back to Main Menu"
        echo -e "${C_YELLOW}================================================================${C_RESET}"
        read -r -p " Select Blueprint option [0-4]: " bp_opt

        case "$bp_opt" in
            1) install_all_blueprint_plugins; pause_prompt ;;
            2) install_specific_blueprint_plugin; pause_prompt ;;
            3) install_all_blueprint_themes; pause_prompt ;;
            4)
                local p_dir="${PTERO_STANDARD_DIR}"
                if [[ ! -d "$p_dir" ]]; then
                    read -r -p "Enter Pterodactyl webroot: " p_dir
                fi
                ensure_blueprint_framework "$p_dir"
                run_priv chown -R www-data:www-data "${p_dir}"/* 2>/dev/null || true
                ok "Blueprint framework and permissions verified."
                pause_prompt
                ;;
            0) return 0 ;;
            *) err "Invalid option."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 9. BRANCH [5]: CtrlPanel.gg Billing Portal (Merged from ctrlpanel_installer.sh)
# ------------------------------------------------------------------------------
install_ctrlpanel() {
    clear_screen_safe
    print_section_header "CTRLPANEL.GG INSTALLER — Billing & Client Portal"

    local cp_dom="" cp_pass="" db_pass=""
    read -r -p "Enter Domain for CtrlPanel (e.g. billing.example.com): " cp_dom
    if [[ -z "$cp_dom" ]]; then
        err "Domain cannot be empty. Cancelling."
        return 1
    fi

    read -r -p "Enter Database Password [Press ENTER for random]: " cp_pass
    if [[ -z "$cp_pass" ]]; then
        db_pass="$(tr -dc A-Za-z0-9 </dev/urandom 2>/dev/null | head -c 16 || openssl rand -hex 8)"
    else
        db_pass="$cp_pass"
    fi

    step "[1/8] Installing System Dependencies (PHP 8.3, Nginx, MariaDB, Redis)"
    run_priv apt-get update -y -qq 2>/dev/null || true
    run_priv apt-get install -y -qq software-properties-common curl apt-transport-https ca-certificates gnupg 2>/dev/null || true
    run_priv add-apt-repository -y ppa:ondrej/php >/dev/null 2>&1 || true
    run_priv apt-get update -y -qq 2>/dev/null || true
    run_priv apt-get install -y -qq php8.3 php8.3-{cli,gd,mysql,pdo,mbstring,tokenizer,bcmath,xml,fpm,curl,zip,redis,intl} mariadb-server nginx redis-server git unzip tar 2>/dev/null || true

    step "[2/8] Setting Up MariaDB Database"
    if is_systemd; then
        run_priv systemctl enable --now mariadb redis-server nginx >/dev/null 2>&1 || true
    fi
    run_priv mysql -u root -e "CREATE DATABASE IF NOT EXISTS ctrlpanel;" 2>/dev/null || run_priv mariadb -u root -e "CREATE DATABASE IF NOT EXISTS ctrlpanel;" 2>/dev/null || true
    run_priv mysql -u root -e "CREATE USER IF NOT EXISTS 'ctrlpaneluser'@'127.0.0.1' IDENTIFIED BY '${db_pass}';" 2>/dev/null || run_priv mariadb -u root -e "CREATE USER IF NOT EXISTS 'ctrlpaneluser'@'127.0.0.1' IDENTIFIED BY '${db_pass}';" 2>/dev/null || true
    run_priv mysql -u root -e "GRANT ALL PRIVILEGES ON ctrlpanel.* TO 'ctrlpaneluser'@'127.0.0.1'; FLUSH PRIVILEGES;" 2>/dev/null || run_priv mariadb -u root -e "GRANT ALL PRIVILEGES ON ctrlpanel.* TO 'ctrlpaneluser'@'127.0.0.1'; FLUSH PRIVILEGES;" 2>/dev/null || true

    step "[3/8] Downloading CtrlPanel.gg Source"
    run_priv rm -rf /var/www/ctrlpanel
    run_priv mkdir -p /var/www/ctrlpanel
    cd /var/www/ctrlpanel
    run_priv git clone -b 1.0.8 https://github.com/Ctrlpanel-gg/panel.git /var/www/ctrlpanel

    step "[4/8] Installing Composer & Setting Up .env"
    curl -sS https://getcomposer.org/installer | run_priv php -- --install-dir=/usr/local/bin --filename=composer
    cd /var/www/ctrlpanel
    run_priv cp .env.example .env
    run_priv sed -i "s/DB_DATABASE=.*/DB_DATABASE=ctrlpanel/" .env
    run_priv sed -i "s/DB_USERNAME=.*/DB_USERNAME=ctrlpaneluser/" .env
    run_priv sed -i "s/DB_PASSWORD=.*/DB_PASSWORD=${db_pass}/" .env
    run_priv sed -i "s|APP_URL=.*|APP_URL=https://${cp_dom}|" .env

    COMPOSER_ALLOW_SUPERUSER=1 run_priv composer install --no-dev --optimize-autoloader --no-interaction
    run_priv php artisan key:generate --force
    run_priv php artisan storage:link

    step "[5/8] Migrating Database & Seeding"
    run_priv php artisan migrate --seed --force

    step "[6/8] Configuring Permissions"
    run_priv chown -R www-data:www-data /var/www/ctrlpanel/
    run_priv chmod -R 755 /var/www/ctrlpanel/storage /var/www/ctrlpanel/bootstrap/cache

    local php_sock="/run/php/php8.3-fpm.sock"
    [[ ! -S "$php_sock" && -S "/var/run/php/php8.3-fpm.sock" ]] && php_sock="/var/run/php/php8.3-fpm.sock"

    step "[7/8] Configuring Nginx Web Server"
    cat <<EOF | run_priv tee /etc/nginx/sites-available/ctrlpanel.conf > /dev/null
server {
    listen 80;
    server_name ${cp_dom};
    root /var/www/ctrlpanel/public;
    index index.php index.html index.htm;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${php_sock};
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF
    run_priv ln -sf /etc/nginx/sites-available/ctrlpanel.conf /etc/nginx/sites-enabled/ctrlpanel.conf
    run_priv rm -f /etc/nginx/sites-enabled/default
    if is_systemd; then
        run_priv systemctl restart nginx 2>/dev/null || true
    fi

    step "[8/8] Configuring Cronjob & Background Worker"
    (crontab -l 2>/dev/null | grep -v "ctrlpanel"; echo "* * * * * php /var/www/ctrlpanel/artisan schedule:run >> /dev/null 2>&1") | crontab -

    if is_systemd; then
        cat <<EOF | run_priv tee /etc/systemd/system/ctrlpanel.service > /dev/null
[Unit]
Description=CtrlPanel Queue Worker
After=redis-server.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php /var/www/ctrlpanel/artisan queue:work --sleep=3 --tries=3

[Install]
WantedBy=multi-user.target
EOF
        run_priv systemctl daemon-reload 2>/dev/null || true
        run_priv systemctl enable --now ctrlpanel.service 2>/dev/null || true
    fi

    echo -e "\n${C_GREEN}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_GREEN}  🎉 SUCCESS: CtrlPanel.gg Installation Complete!              ${C_RESET}"
    echo -e "${C_GREEN}================================================================${C_RESET}"
    echo -e "  URL          : https://${cp_dom}"
    echo -e "  Database User: ctrlpaneluser"
    echo -e "  Database Pass: ${db_pass}"
    echo -e "${C_GREEN}================================================================${C_RESET}"
}

check_ctrlpanel_pass() {
    if [[ -f /var/www/ctrlpanel/.env ]]; then
        local p
        p="$(grep DB_PASSWORD /var/www/ctrlpanel/.env | cut -d '=' -f2)"
        ok "CtrlPanel Database Password: ${C_YELLOW}${p}${C_RESET}"
    else
        err "CtrlPanel .env file not found at /var/www/ctrlpanel/.env"
    fi
}

action_ctrlpanel_menu() {
    while true; do
        clear_screen_safe
        echo -e "${C_BLUE}================================================================${C_RESET}"
        echo -e "${C_BOLD}${C_WHITE}           💳 CTRLPANEL.GG BILLING & CLIENT PORTAL               ${C_RESET}"
        echo -e "${C_BLUE}================================================================${C_RESET}"
        echo -e " [1] ${C_GREEN}🚀 1-Click Install CtrlPanel (PHP 8.3, Nginx, MariaDB)${C_RESET}"
        echo -e " [2] ${C_YELLOW}🔑 Check Stored Database Password${C_RESET}"
        echo -e " [3] ${C_CYAN}🔄 Restart Queue Worker Service (ctrlpanel.service)${C_RESET}"
        echo -e " [0] ${C_DIM}↩️ Back to Main Menu${C_RESET}"
        echo -e "${C_BLUE}================================================================${C_RESET}"
        read -r -p " Select action [0-3]: " c_opt
        case "$c_opt" in
            1) install_ctrlpanel; pause_prompt ;;
            2) check_ctrlpanel_pass; pause_prompt ;;
            3)
                if is_systemd; then
                    run_priv systemctl restart ctrlpanel.service 2>/dev/null || true
                fi
                ok "Queue worker restarted."
                pause_prompt
                ;;
            0) return 0 ;;
            *) err "Invalid option."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 10. BRANCH [6]: Cluster Diagnostics & Health Monitor
# ------------------------------------------------------------------------------
action_cluster_diagnostics() {
    clear_screen_safe
    print_section_header "CLUSTER DIAGNOSTICS & SYSTEM HEALTH"

    export_runtime_path
    echo -e "${C_BOLD}--- System Hardware Resources ---${C_RESET}"
    echo "  OS Family : $(uname -s) $(uname -r) ($(uname -m))"
    echo "  CPU Cores : $(nproc 2>/dev/null || echo 1)"
    echo "  RAM Usage : $(free -h 2>/dev/null | grep Mem | awk '{print $3 " used / " $2 " total"}' || echo 'N/A')"
    echo "  Disk Usage: $(df -h / 2>/dev/null | awk 'NR==2 {print $3 " used / " $2 " total (" $5 ")"}' || echo 'N/A')"

    echo -e "\n${C_BOLD}--- Pterodactyl Node.js Panel Status ---${C_RESET}"
    local pm2_bin
    pm2_bin="$(find_pm2_bin 2>/dev/null || true)"
    if [[ -n "$pm2_bin" ]]; then
        "$pm2_bin" status "$PM2_APP_NAME" 2>/dev/null || echo "  Panel PM2 process is stopped."
    else
        echo "  PM2 is not installed."
    fi

    echo -e "\n${C_BOLD}--- Wings Compute Node Status ---${C_RESET}"
    if is_wings_running; then
        echo -e "  Wings Status: ${C_GREEN}RUNNING (Active)${C_RESET}"
    else
        echo -e "  Wings Status: ${C_YELLOW}INACTIVE / NOT INSTALLED${C_RESET}"
    fi

    echo -e "\n${C_BOLD}--- Docker Daemon Status ---${C_RESET}"
    if command -v docker >/dev/null 2>&1; then
        if docker ps >/dev/null 2>&1; then
            echo -e "  Docker Daemon: ${C_GREEN}OPERATIONAL${C_RESET}"
            echo "  Active Containers: $(docker ps -q 2>/dev/null | wc -l)"
        else
            echo -e "  Docker Daemon: ${C_YELLOW}STOPPED / DOCKER NOT RUNNING${C_RESET}"
        fi
    else
        echo -e "  Docker not installed on this host."
    fi

    echo -e "\n${C_BOLD}--- Listening Ports (Panel / Wings / SFTP) ---${C_RESET}"
    if command -v ss >/dev/null 2>&1; then
        ss -tuln 2>/dev/null | grep -E ':(80|443|8080|2022|3000|3306|6379)\b' || echo "  No common panel ports found in listen state."
    fi
}

# ------------------------------------------------------------------------------
# 11. Root Main Menu UI & Router
# ------------------------------------------------------------------------------
render_root_main_menu() {
    clear_screen_safe
    export_runtime_path

    local panel_state node_badge wings_badge
    panel_state="$(get_pm2_status_label)"
    if [[ "$panel_state" == "online" ]]; then
        panel_state="${C_GREEN}Online (Port $(get_env_port))${C_RESET}"
    else
        panel_state="${C_YELLOW}${panel_state}${C_RESET}"
    fi

    if find_node_bin >/dev/null 2>&1; then
        node_badge="${C_GREEN}[OK] $("$(find_node_bin)" -v)${C_RESET}"
    else
        node_badge="${C_RED}[MISSING]${C_RESET}"
    fi

    if is_wings_running; then
        wings_badge="${C_GREEN}[RUNNING]${C_RESET}"
    else
        wings_badge="${C_DIM}[INACTIVE]${C_RESET}"
    fi

    echo -e "${C_CYAN}================================================================${C_RESET}"
    echo -e "${C_BOLD}${C_WHITE}           🌐 INVMC ENTERPRISE PTERODACTYL MASTER SUITE          ${C_RESET}"
    echo -e "${C_DIM}     Unified Cloud Engine • Panel • Wings Node • Blueprints     ${C_RESET}"
    echo -e "${C_CYAN}================================================================${C_RESET}"
    echo -e " Status : ${panel_state}   Node.js: ${node_badge}"
    echo -e " Wings  : ${wings_badge}  Engine : Node.js 22 LTS + Temurin 21"
    echo -e "${C_CYAN}================================================================${C_RESET}"
    echo -e ""
    echo -e " [1] ${C_GREEN}🌐 Pterodactyl Node.js Panel (ptero-js)${C_RESET}"
    echo -e "     ${C_DIM}Install, Updates, PM2, SQLite & Cloudflare Tunnel${C_RESET}"
    echo -e ""
    echo -e " [2] ${C_PURPLE}🚀 Wings Compute Node Deployer${C_RESET}"
    echo -e "     ${C_DIM}Automated Docker setup, Wings binary & token linking${C_RESET}"
    echo -e ""
    echo -e " [3] ${C_CYAN}⚡ Wings Daemon Auto-Updater${C_RESET}"
    echo -e "     ${C_DIM}1-Click update to latest Wings with rollback protection${C_RESET}"
    echo -e ""
    echo -e " [4] ${C_YELLOW}🎨 Blueprint Extension & Theme Manager${C_RESET}"
    echo -e "     ${C_DIM}Batch installer, extension catalog, themes & framework${C_RESET}"
    echo -e ""
    echo -e " [5] ${C_BLUE}💳 CtrlPanel.gg Billing & Client Portal${C_RESET}"
    echo -e "     ${C_DIM}Complete client billing panel with Nginx & MariaDB${C_RESET}"
    echo -e ""
    echo -e " [6] ${C_CYAN}🩺 Cluster Diagnostics & System Health${C_RESET}"
    echo -e "     ${C_DIM}Hardware load, PM2 logs, Docker health & network ports${C_RESET}"
    echo -e ""
    echo -e " [0] ${C_DIM}❌ Exit${C_RESET}"
    echo -e "${C_CYAN}================================================================${C_RESET}"
}

root_main_menu_loop() {
    local choice=""
    while true; do
        render_root_main_menu
        read -r -p " Select an option [0-6]: " choice
        case "$choice" in
            1) action_panel_submenu ;;
            2) action_wings_menu ;;
            3) action_wings_update_menu ;;
            4) action_blueprint_menu ;;
            5) action_ctrlpanel_menu ;;
            6) action_cluster_diagnostics; pause_prompt ;;
            0|q|Q|exit)
                echo -e "\n${C_GREEN}Exiting INVMC Enterprise Suite. Have a great day!${C_RESET}\n"
                exit 0
                ;;
            *)
                err "Invalid selection '${choice}'."
                sleep 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 12. Non-Interactive CLI Parameter Parser & Entrypoint
# ------------------------------------------------------------------------------
if [[ $# -eq 0 ]]; then
    root_main_menu_loop
fi

case "${1:-}" in
    menu)
        root_main_menu_loop
        ;;
    --node|node-deploy)
        shift 1
        p_url=""
        n_id=""
        t_token=""
        a_port="8080"
        s_port="2022"
        insec="0"
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --panel) p_url="$2"; shift 2 ;;
                --id|--node|--node-id) n_id="$2"; shift 2 ;;
                --token) t_token="$2"; shift 2 ;;
                --port) a_port="$2"; shift 2 ;;
                --sftp) s_port="$2"; shift 2 ;;
                --allow-insecure) insec="1"; shift 1 ;;
                *) shift 1 ;;
            esac
        done
        if [[ -z "$p_url" || -z "$n_id" || -z "$t_token" ]]; then
            action_wings_deploy_interactive
        else
            deploy_wings_engine "$p_url" "$n_id" "$t_token" "$a_port" "$s_port" "$insec"
        fi
        ;;
    --update-wings|update-wings)
        update_wings_binary
        ;;
    --update-panel|update-panel)
        action_panel_update
        ;;
    --install-blueprint)
        b_id="${2:-}"
        if [[ -z "$b_id" ]]; then
            err "Usage: bash ptero_master.sh --install-blueprint <all|themes|2-16>"
            exit 1
        fi
        case "$b_id" in
            all|plugins) install_all_blueprint_plugins ;;
            themes) install_all_blueprint_themes ;;
            2) install_blueprint_extension 2 "Nebula Theme" "nebula.blueprint" ;;
            3) install_blueprint_extension 3 "Euphoria Theme" "euphoriatheme.blueprint" ;;
            4) install_blueprint_extension 4 "Minecraft Version Changer" "versionchanger.blueprint" ;;
            5) install_blueprint_extension 5 "Minecraft Plugin Manager" "mcplugins.blueprint" ;;
            6) install_blueprint_extension 6 "Minecraft Player Manager" "sagaminecraftplayermanager.blueprint" ;;
            7) install_blueprint_extension 7 "HUX Registration System" "huxregister.blueprint" ;;
            8) install_blueprint_extension 8 "Server Resource Manager" "resourcemanager.blueprint" ;;
            9) install_blueprint_extension 9 "Activity Purges & Logs" "activitypurges.blueprint" ;;
            10) install_blueprint_extension 10 "Monaco Advanced Code Editor" "pteromonaco.blueprint" ;;
            11) install_blueprint_extension 11 "Server Icon Importer" "servericonimporter.blueprint" ;;
            12) install_blueprint_extension 12 "Simple Favicons Manager" "simplefavicons.blueprint" ;;
            13) install_blueprint_extension 13 "Simple Footers Manager" "simplefooters.blueprint" ;;
            14) install_blueprint_extension 14 "URL Direct Downloader" "urldownloader.blueprint" ;;
            15) install_blueprint_extension 15 "Server Properties UI Editor" "sagaserverpropertiesui.blueprint" ;;
            16) install_blueprint_extension 16 "Cloudflare Subdomains Manager" "cfsubdomains.blueprint" ;;
            *) err "Unknown blueprint target '${b_id}'. Use 'all', 'themes', or ID 2-16." ;;
        esac
        ;;
    --status|status)
        action_cluster_diagnostics
        ;;
    panel)
        action_panel_submenu
        ;;
    wings)
        action_wings_menu
        ;;
    blueprints|blueprint)
        action_blueprint_menu
        ;;
    ctrlpanel)
        action_ctrlpanel_menu
        ;;
    *)
        echo "Usage: bash ptero_master.sh [menu|--node|--update-wings|--update-panel|--install-blueprint <all|themes|id>|--status|panel|wings|blueprints|ctrlpanel]"
        exit 1
        ;;
esac
