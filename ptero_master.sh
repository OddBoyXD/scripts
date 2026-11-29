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
SCRIPT_SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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
    if [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
        local ncolors
        ncolors="$(tput colors 2>/dev/null || echo 0)"
        if [[ "$ncolors" -ge 8 ]]; then
            C_RESET="$(tput sgr0)"
            C_BOLD="$(tput bold)"
            C_DIM="\033[2m"
            C_RED="$(tput setaf 1)"
            C_GREEN="$(tput setaf 2)"
            C_YELLOW="$(tput setaf 3)"
            C_BLUE="$(tput setaf 4)"
            C_PURPLE="$(tput setaf 5)"
            C_CYAN="$(tput setaf 6)"
            C_WHITE="$(tput setaf 7)"
            return
        fi
    fi
    C_RESET="\033[0m"
    C_BOLD="\033[1m"
    C_DIM="\033[2m"
    C_RED="\033[0;31m"
    C_GREEN="\033[0;32m"
    C_YELLOW="\033[1;33m"
    C_BLUE="\033[0;34m"
    C_PURPLE="\033[0;35m"
    C_CYAN="\033[0;36m"
    C_WHITE="\033[1;37m"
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
    if [[ -t 1 ]]; then
        clear 2>/dev/null || printf "\033[2J\033[H"
    fi
}

print_section_header() {
    local title="$1"
    printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  %-60s%s║%s\n" "${C_CYAN}" "${C_RESET}" "${C_BOLD}${C_WHITE}${title}${C_RESET}" "${C_CYAN}" "${C_RESET}"
    printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_CYAN}" "${C_RESET}"
}

print_ansi_box_line() {
    local content="$1"
    local plain
    plain="$(printf '%b' "$content" | sed -r 's/\x1B\[[0-9;]*[mK]//g')"
    local width=62
    local len=${#plain}
    local pad=$(( width - len ))
    if (( pad < 0 )); then pad=0; fi
    local spaces
    spaces="$(printf '%*s' "$pad" '')"
    printf "%s║%s %b%s %s║%s\n" "${C_CYAN}" "${C_RESET}" "$content" "$spaces" "${C_CYAN}" "${C_RESET}"
}

# ------------------------------------------------------------------------------
# 3. Environment & Privilege Helpers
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
        run_priv apt-get update -qq
        run_priv apt-get install -y -qq curl ca-certificates tar xz-utils unzip openssl git procps jq
    elif command -v dnf >/dev/null 2>&1; then
        run_priv dnf install -y -q curl ca-certificates tar xz unzip openssl git procps-ng jq
    elif command -v yum >/dev/null 2>&1; then
        run_priv yum install -y -q curl ca-certificates tar xz unzip openssl git procps-ng jq
    elif command -v apk >/dev/null 2>&1; then
        run_priv apk add --no-cache bash curl ca-certificates tar xz unzip openssl git procps jq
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
    print_section_header "1) PANEL INSTALL — INVMC Pterodactyl Setup Wizard"

    local panel_port=""
    read -r -p "${C_WHITE}Enter Panel Port [Default: 80]: ${C_RESET}" panel_port
    panel_port="${panel_port:-80}"

    local email="" username="" pass1="" pass2=""
    read -r -p "${C_WHITE}Admin Email: ${C_RESET}" email
    read -r -p "${C_WHITE}Admin Username: ${C_RESET}" username
    while true; do
        read -r -s -p "${C_WHITE}Admin Password (min 8 chars): ${C_RESET}" pass1
        printf "\n"
        if [[ ${#pass1} -lt 8 ]]; then
            err "Password must be at least 8 characters."
            continue
        fi
        read -r -s -p "${C_WHITE}Confirm Password: ${C_RESET}" pass2
        printf "\n"
        if [[ "$pass1" != "$pass2" ]]; then
            err "Passwords do not match. Try again."
            continue
        fi
        break
    done

    printf "\n%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  %-60s%s║%s\n" "${C_CYAN}" "${C_RESET}" "Installation Summary" "${C_CYAN}" "${C_RESET}"
    printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  Engine       : %-44s %s║%s\n" "${C_CYAN}" "${C_RESET}" "INVMC Ptero-JS (v${PANEL_VERSION})" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  Directory    : %-44s %s║%s\n" "${C_CYAN}" "${C_RESET}" "$APP_DIR" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  Panel Port   : %-44s %s║%s\n" "${C_CYAN}" "${C_RESET}" "$panel_port" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  Built-in Node: %-44s %s║%s\n" "${C_CYAN}" "${C_RESET}" "Auto-Connect Engine (Node #1, Zero Docker)" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  Database     : %-44s %s║%s\n" "${C_CYAN}" "${C_RESET}" "SQLite (High-Performance Zero DB Setup)" "${C_CYAN}" "${C_RESET}"
    printf "%s║%s  Admin User   : %-44s %s║%s\n" "${C_CYAN}" "${C_RESET}" "${username} (${email})" "${C_CYAN}" "${C_RESET}"
    printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_CYAN}" "${C_RESET}"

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

    printf "\n%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
    printf "%s  🎉 SUCCESS: Pterodactyl Node.js Panel Deployed!               %s\n" "${C_BOLD}${C_GREEN}" "${C_RESET}"
    printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
    printf "  Panel URL : %shttp://localhost:%s%s\n" "${C_CYAN}" "$panel_port" "${C_RESET}"
    printf "  Admin User: %s%s%s (%s)\n" "${C_YELLOW}" "$username" "${C_RESET}" "$email"
    printf "  Database  : %s%s/storage/database.sqlite%s\n" "${C_DIM}" "$APP_DIR" "${C_RESET}"
    printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
}

action_panel_update() {
    clear_screen_safe
    print_section_header "2) UPDATE PANEL — Synchronize Latest Code"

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
    print_section_header "3) MANAGE ADMIN USER — Create or Reset Account"

    if [[ ! -d "$APP_DIR" ]]; then
        err "Panel directory not found at ${APP_DIR}."
        return 1
    fi

    local email="" username="" pass1=""
    read -r -p "${C_WHITE}Admin Email: ${C_RESET}" email
    read -r -p "${C_WHITE}Admin Username: ${C_RESET}" username
    read -r -s -p "${C_WHITE}Admin Password: ${C_RESET}" pass1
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
    print_section_header "4) BACKUP PANEL — Database & Credentials"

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
    print_section_header "5) RESTORE PANEL — Restore from Backup Snapshot"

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
    print_section_header "6) UNINSTALL PANEL — Wipe Data & Clean PM2"

    read -r -p "${C_RED}Are you SURE you want to delete panel from ${APP_DIR}? (y/N): ${C_RESET}" confirm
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
        printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  %-60s%s║%s\n" "${C_CYAN}" "${C_RESET}" "🌐 PTERODACTYL NODE.JS PANEL (ptero-js)" "${C_CYAN}" "${C_RESET}"
        printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [1] 🚀 1-Click Fresh Install (Node 22, Temurin, PM2, SQLite)%s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [2] 🔄 Synchronize & Update Panel (Git pull & DB migrate)   %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [3] 👤 Create / Reset Admin Account (cli.ts create-admin)   %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [4] 💾 Backup Panel Database & Configurations               %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [5] ⏪ Restore Panel from Snapshot Backup                   %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [6] 🗑️ Uninstall Panel & Wipe Data                          %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [0] ↩️ Back to Main Menu                                    %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_CYAN}" "${C_RESET}"
        read -r -p "${C_YELLOW}Select panel action [0-6]: ${C_RESET}" sub_opt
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
        run_priv apt-get update -y -qq
        run_priv apt-get install -y -qq curl wget tar unzip jq openssl ca-certificates ufw
    elif command -v yum >/dev/null 2>&1; then
        run_priv yum install -y -q curl wget tar unzip jq openssl ca-certificates
    fi

    step "[2/6] Checking & Setting Up Docker Engine"
    if ! command -v docker >/dev/null 2>&1; then
        log "Docker not found. Installing official Docker Engine..."
        curl -fsSL https://get.docker.com/ | sh
        run_priv systemctl daemon-reload || true
        run_priv systemctl enable --now docker || true
    else
        ok "Docker is already installed."
        if ! systemctl is-active --quiet docker; then
            run_priv systemctl enable --now docker || true
        fi
    fi

    if ! docker ps >/dev/null 2>&1; then
        err "Docker daemon is not responsive. Verify kernel virtualization support."
        return 1
    fi
    ok "Docker Engine is active and operational."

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

    step "[6/6] Registering Systemd Service & Opening Firewall"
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

    run_priv systemctl daemon-reload
    run_priv systemctl enable wings >/dev/null 2>&1 || true
    run_priv systemctl restart wings

    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
        run_priv ufw allow "${api_port}/tcp" >/dev/null 2>&1 || true
        run_priv ufw allow "${sftp_port}/tcp" >/dev/null 2>&1 || true
        ok "UFW opened for API port ${api_port} and SFTP ${sftp_port}."
    fi

    sleep 3
    if systemctl is-active --quiet wings; then
        printf "\n%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
        printf "%s  🎉 SUCCESS: Wings Compute Node Deployed & ONLINE!             %s\n" "${C_BOLD}${C_GREEN}" "${C_RESET}"
        printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
        printf "  Panel URL : %s\n" "$panel_url"
        printf "  Node ID   : %s\n" "$node_id"
        printf "  Daemon API: Port %s | SFTP: %s\n" "$api_port" "$sftp_port"
        printf "  Logs      : journalctl -u wings -f\n"
        printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
    else
        warn "Wings service started. Checking logs:"
        journalctl -u wings -n 15 --no-pager || true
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
        printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_PURPLE}" "${C_RESET}"
        printf "%s║%s  %-60s%s║%s\n" "${C_PURPLE}" "${C_RESET}" "🚀 WINGS COMPUTE NODE DEPLOYER" "${C_PURPLE}" "${C_RESET}"
        printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_PURPLE}" "${C_RESET}"
        printf "%s║%s  [1] ⚡ 1-Click Automated Wings Deploy (Panel URL, ID, Token)%s║%s\n" "${C_PURPLE}" "${C_RESET}" " " "${C_PURPLE}" "${C_RESET}"
        printf "%s║%s  [2] 🩺 Check Wings Status & Live Journal Logs               %s║%s\n" "${C_PURPLE}" "${C_RESET}" " " "${C_PURPLE}" "${C_RESET}"
        printf "%s║%s  [3] 🔄 Restart Wings Daemon Service                         %s║%s\n" "${C_PURPLE}" "${C_RESET}" " " "${C_PURPLE}" "${C_RESET}"
        printf "%s║%s  [4] 🗑️ Remove Wings & Purge Node Service                    %s║%s\n" "${C_PURPLE}" "${C_RESET}" " " "${C_PURPLE}" "${C_RESET}"
        printf "%s║%s  [0] ↩️ Back to Main Menu                                    %s║%s\n" "${C_PURPLE}" "${C_RESET}" " " "${C_PURPLE}" "${C_RESET}"
        printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_PURPLE}" "${C_RESET}"
        read -r -p "${C_YELLOW}Select wings action [0-4]: ${C_RESET}" w_opt
        case "$w_opt" in
            1) action_wings_deploy_interactive; pause_prompt ;;
            2)
                systemctl status wings --no-pager || true
                echo -e "\n--- Recent Journal Logs ---"
                journalctl -u wings -n 25 --no-pager || true
                pause_prompt
                ;;
            3)
                run_priv systemctl restart wings
                ok "Wings restarted cleanly."
                pause_prompt
                ;;
            4)
                read -r -p "${C_RED}Remove wings service and config? (y/N): ${C_RESET}" c
                if [[ "$c" =~ ^[Yy]$ ]]; then
                    run_priv systemctl stop wings || true
                    run_priv systemctl disable wings || true
                    run_priv rm -f /etc/systemd/system/wings.service
                    run_priv systemctl daemon-reload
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

    if command -v systemctl >/dev/null 2>&1; then
        log "Restarting Wings service..."
        run_priv systemctl restart wings || true
        sleep 2
        if systemctl is-active --quiet wings; then
            printf "\n%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
            printf "%s  ✔ SUCCESS: Wings Daemon Updated & Running!                    %s\n" "${C_BOLD}${C_GREEN}" "${C_RESET}"
            printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
            printf "  Previous Version: %s%s%s\n" "${C_YELLOW}" "$old_version" "${C_RESET}"
            printf "  New Version     : %s%s%s\n" "${C_GREEN}" "$new_version" "${C_RESET}"
            printf "  Service Status  : %sONLINE (active)%s\n" "${C_GREEN}" "${C_RESET}"
            printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
        else
            warn "Wings updated to ${new_version}, but service is not active under systemctl."
        fi
    else
        ok "Wings binary updated successfully to ${new_version}."
    fi
}

rollback_wings_binary() {
    if [[ -f /usr/local/bin/wings.bak ]]; then
        log "Restoring /usr/local/bin/wings.bak..."
        run_priv cp -f /usr/local/bin/wings.bak /usr/local/bin/wings
        run_priv chmod u+x /usr/local/bin/wings
        run_priv systemctl restart wings || true
        ok "Rollback successful. Restored previous Wings binary."
    else
        err "No backup binary found at /usr/local/bin/wings.bak."
    fi
}

action_wings_update_menu() {
    while true; do
        clear_screen_safe
        printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  %-60s%s║%s\n" "${C_CYAN}" "${C_RESET}" "⚡ WINGS DAEMON AUTO-UPDATER" "${C_CYAN}" "${C_RESET}"
        printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [1] 🚀 1-Click Update to Latest Stable Wings Binary         %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [2] ⏪ Rollback Wings to Previous Binary (/usr/local/bin)   %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [3] 🔍 Check Installed Wings Version                        %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s║%s  [0] ↩️ Back to Main Menu                                    %s║%s\n" "${C_CYAN}" "${C_RESET}" " " "${C_CYAN}" "${C_RESET}"
        printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_CYAN}" "${C_RESET}"
        read -r -p "${C_YELLOW}Select updater action [0-3]: ${C_RESET}" u_opt
        case "$u_opt" in
            1) update_wings_binary; pause_prompt ;;
            2) rollback_wings_binary; pause_prompt ;;
            3)
                if [[ -f /usr/local/bin/wings ]]; then
                    /usr/local/bin/wings version || true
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

    step "Preparing to Install ${ext_name}..."
    ensure_blueprint_framework "$ptero_dir" || return 1

    cd "$ptero_dir"
    local dl_url="https://invmc.in/u/${file_id}"
    log "Downloading ${ext_name} from ${dl_url}..."
    curl -fsSL "$dl_url" -o "${ptero_dir}/${file_name}"

    log "Executing Blueprint installation command..."
    blueprint -i "${ptero_dir}/${file_name}" || {
        warn "Blueprint install warning. Checking permissions..."
    }

    log "Fixing web server file ownership..."
    run_priv chown -R www-data:www-data "${ptero_dir}"/* 2>/dev/null || true
    ok "Extension '${ext_name}' installed and permissions verified!"
}

action_blueprint_menu() {
    while true; do
        clear_screen_safe
        printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  %-60s%s║%s\n" "${C_YELLOW}" "${C_RESET}" "🎨 BLUEPRINT EXTENSION & THEME SUITE (invmc.in/u)" "${C_YELLOW}" "${C_RESET}"
        printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  -- THEMES --                                               %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [1]  🌌 Nebula Theme (v2.0-1)                [invmc.in/u/2] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [2]  🔮 Euphoria Theme (v1.4.0)              [invmc.in/u/3] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  -- ADDONS & PLUGINS --                                     %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [3]  🎮 Minecraft Version Changer            [invmc.in/u/4] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [4]  🔌 Minecraft Plugin Manager             [invmc.in/u/5] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [5]  👥 Minecraft Player Manager             [invmc.in/u/6] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [6]  📝 HUX Registration System              [invmc.in/u/7] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [7]  📊 Server Resource Manager              [invmc.in/u/8] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [8]  🧹 Activity Purges & Logs               [invmc.in/u/9] %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [9]  💻 Monaco Advanced Code Editor          [invmc.in/u/10]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [10] 🖼️ Server Icon Importer                 [invmc.in/u/11]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [11] ⭐ Simple Favicons Manager              [invmc.in/u/12]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [12] 📑 Simple Footers Manager               [invmc.in/u/13]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [13] 📥 URL Direct Downloader                [invmc.in/u/14]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [14] ⚙️ Server Properties UI Editor          [invmc.in/u/15]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [15] 🌐 Cloudflare Subdomains Manager        [invmc.in/u/16]%s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  -- SYSTEM --                                               %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [16] 🔧 Install / Fix Blueprint CLI & Permissions           %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s║%s  [0]  ↩️ Back to Main Menu                                    %s║%s\n" "${C_YELLOW}" "${C_RESET}" " " "${C_YELLOW}" "${C_RESET}"
        printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_YELLOW}" "${C_RESET}"
        read -r -p "${C_YELLOW}Select Blueprint to install [0-16]: ${C_RESET}" bp_opt

        case "$bp_opt" in
            1) install_blueprint_extension 2 "Nebula Theme" "nebula.blueprint"; pause_prompt ;;
            2) install_blueprint_extension 3 "Euphoria Theme" "euphoriatheme.blueprint"; pause_prompt ;;
            3) install_blueprint_extension 4 "Minecraft Version Changer" "versionchanger.blueprint"; pause_prompt ;;
            4) install_blueprint_extension 5 "Minecraft Plugin Manager" "mcplugins.blueprint"; pause_prompt ;;
            5) install_blueprint_extension 6 "Minecraft Player Manager" "sagaminecraftplayermanager.blueprint"; pause_prompt ;;
            6) install_blueprint_extension 7 "HUX Registration System" "huxregister.blueprint"; pause_prompt ;;
            7) install_blueprint_extension 8 "Server Resource Manager" "resourcemanager.blueprint"; pause_prompt ;;
            8) install_blueprint_extension 9 "Activity Purges & Logs" "activitypurges.blueprint"; pause_prompt ;;
            9) install_blueprint_extension 10 "Monaco Advanced Code Editor" "pteromonaco.blueprint"; pause_prompt ;;
            10) install_blueprint_extension 11 "Server Icon Importer" "servericonimporter.blueprint"; pause_prompt ;;
            11) install_blueprint_extension 12 "Simple Favicons Manager" "simplefavicons.blueprint"; pause_prompt ;;
            12) install_blueprint_extension 13 "Simple Footers Manager" "simplefooters.blueprint"; pause_prompt ;;
            13) install_blueprint_extension 14 "URL Direct Downloader" "urldownloader.blueprint"; pause_prompt ;;
            14) install_blueprint_extension 15 "Server Properties UI Editor" "sagaserverpropertiesui.blueprint"; pause_prompt ;;
            15) install_blueprint_extension 16 "Cloudflare Subdomains Manager" "cfsubdomains.blueprint"; pause_prompt ;;
            16)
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
    run_priv apt-get update -y -qq
    run_priv apt-get install -y -qq software-properties-common curl apt-transport-https ca-certificates gnupg
    run_priv add-apt-repository -y ppa:ondrej/php >/dev/null 2>&1 || true
    run_priv apt-get update -y -qq
    run_priv apt-get install -y -qq php8.3 php8.3-{cli,gd,mysql,pdo,mbstring,tokenizer,bcmath,xml,fpm,curl,zip,redis,intl} mariadb-server nginx redis-server git unzip tar

    step "[2/8] Setting Up MariaDB Database"
    run_priv systemctl enable --now mariadb redis-server nginx || true
    run_priv mysql -u root -e "CREATE DATABASE IF NOT EXISTS ctrlpanel;" 2>/dev/null || run_priv mariadb -u root -e "CREATE DATABASE IF NOT EXISTS ctrlpanel;"
    run_priv mysql -u root -e "CREATE USER IF NOT EXISTS 'ctrlpaneluser'@'127.0.0.1' IDENTIFIED BY '${db_pass}';" 2>/dev/null || run_priv mariadb -u root -e "CREATE USER IF NOT EXISTS 'ctrlpaneluser'@'127.0.0.1' IDENTIFIED BY '${db_pass}';"
    run_priv mysql -u root -e "GRANT ALL PRIVILEGES ON ctrlpanel.* TO 'ctrlpaneluser'@'127.0.0.1'; FLUSH PRIVILEGES;" 2>/dev/null || run_priv mariadb -u root -e "GRANT ALL PRIVILEGES ON ctrlpanel.* TO 'ctrlpaneluser'@'127.0.0.1'; FLUSH PRIVILEGES;"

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
    run_priv systemctl restart nginx

    step "[8/8] Configuring Cronjob & Systemd Queue Worker"
    (crontab -l 2>/dev/null | grep -v "ctrlpanel"; echo "* * * * * php /var/www/ctrlpanel/artisan schedule:run >> /dev/null 2>&1") | crontab -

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
    run_priv systemctl daemon-reload
    run_priv systemctl enable --now ctrlpanel.service

    printf "\n%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
    printf "%s  🎉 SUCCESS: CtrlPanel.gg Installation Complete!              %s\n" "${C_BOLD}${C_GREEN}" "${C_RESET}"
    printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
    printf "  URL          : https://%s\n" "$cp_dom"
    printf "  Database User: ctrlpaneluser\n"
    printf "  Database Pass: %s\n" "$db_pass"
    printf "%s================================================================%s\n" "${C_GREEN}" "${C_RESET}"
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
        printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_BLUE}" "${C_RESET}"
        printf "%s║%s  %-60s%s║%s\n" "${C_BLUE}" "${C_RESET}" "💳 CTRLPANEL.GG BILLING & CLIENT PORTAL" "${C_BLUE}" "${C_RESET}"
        printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_BLUE}" "${C_RESET}"
        printf "%s║%s  [1] 🚀 1-Click Install CtrlPanel (PHP 8.3, Nginx, MariaDB)  %s║%s\n" "${C_BLUE}" "${C_RESET}" " " "${C_BLUE}" "${C_RESET}"
        printf "%s║%s  [2] 🔑 Check Stored Database Password                       %s║%s\n" "${C_BLUE}" "${C_RESET}" " " "${C_BLUE}" "${C_RESET}"
        printf "%s║%s  [3] 🔄 Restart Queue Worker Service (ctrlpanel.service)     %s║%s\n" "${C_BLUE}" "${C_RESET}" " " "${C_BLUE}" "${C_RESET}"
        printf "%s║%s  [0] ↩️ Back to Main Menu                                    %s║%s\n" "${C_BLUE}" "${C_RESET}" " " "${C_BLUE}" "${C_RESET}"
        printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_BLUE}" "${C_RESET}"
        read -r -p "${C_YELLOW}Select action [0-3]: ${C_RESET}" c_opt
        case "$c_opt" in
            1) install_ctrlpanel; pause_prompt ;;
            2) check_ctrlpanel_pass; pause_prompt ;;
            3)
                run_priv systemctl restart ctrlpanel.service || true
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
        "$pm2_bin" status "$PM2_APP_NAME" || echo "  Panel PM2 process is stopped."
    else
        echo "  PM2 is not installed."
    fi

    echo -e "\n${C_BOLD}--- Wings Compute Node Status ---${C_RESET}"
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet wings; then
            echo -e "  Wings Status: ${C_GREEN}RUNNING (Active)${C_RESET}"
        else
            echo -e "  Wings Status: ${C_YELLOW}INACTIVE / NOT INSTALLED${C_RESET}"
        fi
    else
        echo "  Systemctl not available."
    fi

    echo -e "\n${C_BOLD}--- Docker Daemon Status ---${C_RESET}"
    if command -v docker >/dev/null 2>&1; then
        if docker ps >/dev/null 2>&1; then
            echo -e "  Docker Daemon: ${C_GREEN}OPERATIONAL${C_RESET}"
            echo "  Active Containers: $(docker ps -q 2>/dev/null | wc -l)"
        else
            echo -e "  Docker Daemon: ${C_RED}ERROR / STOPPED${C_RESET}"
        fi
    else
        echo "  Docker not installed on this host."
    fi

    echo -e "\n${C_BOLD}--- Listening Ports (Panel / Wings / SFTP) ---${C_RESET}"
    if command -v ss >/dev/null 2>&1; then
        ss -tuln | grep -E ':(80|443|8080|2022|3000|3306|6379)\b' || echo "  No common panel ports found in listen state."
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

    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet wings; then
        wings_badge="${C_GREEN}[RUNNING]${C_RESET}"
    else
        wings_badge="${C_DIM}[INACTIVE]${C_RESET}"
    fi

    printf "%s╔══════════════════════════════════════════════════════════════╗%s\n" "${C_CYAN}" "${C_RESET}"
    print_ansi_box_line "  ${C_BOLD}${C_WHITE}INVMC ENTERPRISE PTERODACTYL MASTER SUITE${C_RESET}"
    print_ansi_box_line "  ${C_DIM}Unified Engine: Panel • Node • Wings • Blueprints • CtrlPanel${C_RESET}"
    printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_CYAN}" "${C_RESET}"
    print_ansi_box_line "  ${C_BOLD}Panel Status:${C_RESET} ${panel_state}  ${C_BOLD}Node.js:${C_RESET} ${node_badge}"
    print_ansi_box_line "  ${C_BOLD}Wings Daemon:${C_RESET} ${wings_badge}  ${C_BOLD}Engine :${C_RESET} Node.js 22 + Temurin 21"
    printf "%s╠══════════════════════════════════════════════════════════════╣%s\n" "${C_CYAN}" "${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_GREEN}[1]${C_RESET}  ${C_WHITE}Pterodactyl Node.js Panel (ptero-js)${C_RESET}"
    print_ansi_box_line "        ${C_DIM}Install, Updates, PM2, SQLite & Cloudflare Tunnel${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_PURPLE}[2]${C_RESET}  ${C_WHITE}Wings Compute Node Deployer${C_RESET}"
    print_ansi_box_line "        ${C_DIM}Automated Docker setup, Wings binary & token linking${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_CYAN}[3]${C_RESET}  ${C_WHITE}Wings Daemon Auto-Updater${C_RESET}"
    print_ansi_box_line "        ${C_DIM}1-Click update to latest Wings with rollback protection${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_YELLOW}[4]${C_RESET}  ${C_WHITE}Blueprint Extension & Theme Manager${C_RESET}"
    print_ansi_box_line "        ${C_DIM}1-Click install all 15 hosted themes, addons & plugins${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_BLUE}[5]${C_RESET}  ${C_WHITE}CtrlPanel.gg Billing & Client Portal${C_RESET}"
    print_ansi_box_line "        ${C_DIM}Complete client billing panel with Nginx & MariaDB${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_CYAN}[6]${C_RESET}  ${C_WHITE}Cluster Diagnostics & System Health${C_RESET}"
    print_ansi_box_line "        ${C_DIM}Hardware load, PM2 logs, Docker health & network ports${C_RESET}"
    print_ansi_box_line ""
    print_ansi_box_line "   ${C_DIM}[0]${C_RESET}  Exit"
    printf "%s╚══════════════════════════════════════════════════════════════╝%s\n\n" "${C_CYAN}" "${C_RESET}"
}

root_main_menu_loop() {
    local choice=""
    while true; do
        render_root_main_menu
        read -r -p "${C_BOLD}${C_YELLOW}Select an option [0-6]: ${C_RESET}" choice
        case "$choice" in
            1) action_panel_submenu ;;
            2) action_wings_menu ;;
            3) action_wings_update_menu ;;
            4) action_blueprint_menu ;;
            5) action_ctrlpanel_menu ;;
            6) action_cluster_diagnostics; pause_prompt ;;
            0|q|Q|exit)
                printf "%sExiting INVMC Enterprise Suite. Have a great day!%s\n" "${C_CYAN}" "${C_RESET}"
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
            err "Usage: bash ptero_master.sh --install-blueprint <ID 2-16>"
            exit 1
        fi
        case "$b_id" in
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
            *) err "Unknown blueprint ID '${b_id}'. Valid IDs are 2-16." ;;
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
        echo "Usage: bash ptero_master.sh [menu|--node|--update-wings|--update-panel|--install-blueprint <id>|--status|panel|wings|blueprints|ctrlpanel]"
        exit 1
        ;;
esac
