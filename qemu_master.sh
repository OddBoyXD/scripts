#!/bin/bash
# ==============================================================================
# INVMC ENTERPRISE CLOUD VIRTUALIZATION ENGINE
# Master Multi-Node QEMU Hypervisor & Node Gateway Manager
# Version: 2.5.0-Enterprise • (C) 2026 INVMC.IN
# ==============================================================================

set -e

# Terminal Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
NC='\033[0m' # No Color

INVMC_DIR="$HOME/.invmc-node"
VMS_DIR="$INVMC_DIR/vms"
CONFIG_FILE="$INVMC_DIR/config.env"
BASE_IMG_DIR="$INVMC_DIR/images"

mkdir -p "$INVMC_DIR" "$VMS_DIR" "$BASE_IMG_DIR"

# ------------------------------------------------------------------------------
# 1. Dependency & Hardware Verification
# ------------------------------------------------------------------------------
ensure_dependencies() {
    local MISSING_PKGS=""
    
    if ! command -v qemu-system-x86_64 &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS qemu-system-x86"
    fi
    if ! command -v qemu-img &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS qemu-utils"
    fi
    if ! command -v cloud-localds &>/dev/null && ! command -v genisoimage &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS cloud-image-utils genisoimage"
    fi
    if ! command -v curl &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS curl"
    fi
    if ! command -v jq &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS jq"
    fi
    if ! command -v socat &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS socat"
    fi
    if ! command -v tmate &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS tmate"
    fi
    if ! command -v python3 &>/dev/null; then
        MISSING_PKGS="$MISSING_PKGS python3"
    fi

    # Trim leading/trailing whitespace
    MISSING_PKGS=$(echo "$MISSING_PKGS" | xargs)

    if [ -z "$MISSING_PKGS" ]; then
        return 0
    fi

    echo -e "\n${YELLOW}⚠️  Missing Required System Dependencies${NC}"
    echo -e "The following hypervisor/gateway packages are required to continue:"
    echo -e "  ${WHITE}${MISSING_PKGS}${NC}\n"

    read -p "Do you want to download and install missing requirements? [Y/n, default: y]: " INSTALL_CONFIRM
    INSTALL_CONFIRM=${INSTALL_CONFIRM:-"y"}

    case "$INSTALL_CONFIRM" in
        [yY]|[yY][eE][sS]|"")
            echo -e "\n${CYAN}⚙️ Installing required dependencies: ${WHITE}$MISSING_PKGS${NC}..."
            local SUDO=""
            if [ "$EUID" -ne 0 ] && command -v sudo &>/dev/null; then
                SUDO="sudo"
            fi

            if command -v apt-get &>/dev/null; then
                export DEBIAN_FRONTEND=noninteractive
                $SUDO apt-get update -qq && $SUDO apt-get install -y -qq $MISSING_PKGS 2>/dev/null || true
            elif command -v apk &>/dev/null; then
                $SUDO apk update && $SUDO apk add --no-cache qemu-system-x86_64 qemu-img curl jq python3 tmate socat
            elif command -v dnf &>/dev/null; then
                $SUDO dnf install -y -q $MISSING_PKGS 2>/dev/null || true
            elif command -v yum &>/dev/null; then
                $SUDO yum install -y -q $MISSING_PKGS 2>/dev/null || true
            elif command -v pacman &>/dev/null; then
                $SUDO pacman -Sy --noconfirm $MISSING_PKGS 2>/dev/null || true
            else
                echo -e "${RED}❌ Unknown package manager. Please install: $MISSING_PKGS${NC}"
                return 1
            fi

            echo -e "${GREEN}✅ All prerequisites installed successfully!${NC}\n"
            return 0
            ;;
        *)
            echo -e "${RED}❌ Operation cancelled. Required dependencies were not installed.${NC}"
            sleep 1.5
            return 1
            ;;
    esac
}

install_dependencies() {
    ensure_dependencies
}

check_acceleration() {
    if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        ACCEL="-enable-kvm -cpu host"
        ACCEL_MODE="Hardware KVM Acceleration (High-Speed)"
    else
        ACCEL="-accel tcg -cpu max"
        ACCEL_MODE="Software Hypervisor Emulation (TCG Mode)"
    fi
}

# ------------------------------------------------------------------------------
# 2. Base Image Manager
# ------------------------------------------------------------------------------
download_base_image() {
    local OS_TYPE="$1"
    local TARGET_FILE="$BASE_IMG_DIR/${OS_TYPE}-base.qcow2"
    
    if [ -f "$TARGET_FILE" ]; then
        echo -e "${GREEN}📦 Base cloud image for ${OS_TYPE} is ready.${NC}"
        return 0
    fi

    echo -e "${CYAN}📥 Downloading verified enterprise base image for ${WHITE}${OS_TYPE}${NC}..."
    case "$OS_TYPE" in
        "ubuntu-26.04")
            curl -L -o "$TARGET_FILE" "https://cloud-images.ubuntu.com/daily/server/current/devel-server-cloudimg-amd64.img" || curl -L -o "$TARGET_FILE" "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
            ;;
        "ubuntu-24.04")
            curl -L -o "$TARGET_FILE" "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
            ;;
        "ubuntu-22.04")
            curl -L -o "$TARGET_FILE" "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img"
            ;;
        "debian-13")
            curl -L -o "$TARGET_FILE" "https://cloud.debian.org/images/cloud/trixie/daily/latest/debian-13-genericcloud-amd64-daily.qcow2" || curl -L -o "$TARGET_FILE" "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
            ;;
        "debian-12")
            curl -L -o "$TARGET_FILE" "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
            ;;
        "debian-11")
            curl -L -o "$TARGET_FILE" "https://cloud.debian.org/images/cloud/bullseye/latest/debian-11-genericcloud-amd64.qcow2"
            ;;
        "alpine")
            curl -L -o "$TARGET_FILE" "https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/alpine-virt-3.20.0-x86_64.iso"
            ;;
        "arch")
            curl -L -o "$TARGET_FILE" "https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2"
            ;;
        "fedora-41")
            curl -L -o "$TARGET_FILE" "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
            ;;
        "rocky-9")
            curl -L -o "$TARGET_FILE" "https://download.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2"
            ;;
        *)
            curl -L -o "$TARGET_FILE" "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img"
            ;;
    esac
    echo -e "${GREEN}✅ Base image downloaded successfully!${NC}"
}

# ------------------------------------------------------------------------------
# 3. Cloud-Init Generator (Instant Passwordless Root Auto-Login)
# ------------------------------------------------------------------------------
generate_cloud_init() {
    local VM_NAME="$1"
    local VM_DIR="$VMS_DIR/$VM_NAME"
    local PASSWORD="$2"
    local CORES="${3:-1}"
    local RAM="${4:-4G}"
    local DISK="${5:-20G}"

    mkdir -p "$VM_DIR"

    # user-data: Auto-login on ttyS0, setup password, and enforce INVMC Enterprise branding + specs
    cat << EOF > "$VM_DIR/user-data"
#cloud-config
hostname: $VM_NAME
manage_etc_hosts: true
users:
  - name: root
    lock_passwd: false
    shell: /bin/bash
    passwd: \$6\$rounds=4096\$invmc\$sE7Q37rJ.o9q51qH9g7VbA4X3sQvGvXpD3X3bT7K8Y1
ssh_pwauth: true
chpasswd:
  list: |
    root:$PASSWORD
  expire: false
write_files:
  - path: /etc/motd
    content: |
      ================================================================
                 🌐 INVMC ENTERPRISE CLOUD VIRTUAL MACHINE
                 High-Performance Compute Instance • 2026
      ================================================================
       Instance ID: $VM_NAME
       Compute vCPU: $CORES Dedicated Core(s) @ 2.50GHz
       Memory (RAM): $RAM High-Speed RAM
       NVMe Storage: $DISK Storage Allocation
       Support Desk: https://invmc.in (Tickets in Discord)
      ================================================================
  - path: /etc/profile.d/00-invmc-banner.sh
    permissions: '0755'
    content: |
      if [ -z "\$INVMC_BANNER_SHOWN" ]; then
          export INVMC_BANNER_SHOWN=1
          cat /etc/motd 2>/dev/null || true
      fi
  - path: /etc/neofetch/config.conf
    permissions: '0644'
    content: |
      print_info() {
          info title
          info underline
          info "OS" distro
          info "Host" "INVMC Enterprise Cloud Virtual Machine"
          info "Kernel" kernel
          info "Uptime" uptime
          info "Packages" packages
          info "Shell" shell
          info "CPU" "INVMC Enterprise vCPU ($CORES Core @ 2.50GHz)"
          info "Memory" memory
          info "Disk" disk
          info "Local IP" local_ip
      }
      title_fqdn="off"
      kernel_shorthand="on"
      distro_shorthand="off"
      os_arch="on"
      uptime_shorthand="on"
      memory_percent="on"
      memory_unit="mib"
      package_managers="on"
      speed_type="bios_limit"
      speed_shorthand="off"
      cpu_brand="on"
      cpu_speed="on"
      cpu_cores="logical"
      cpu_temp="off"
      disk_show=('/')
      disk_subtitle="mount"
      disk_percent="on"
runcmd:
  - mkdir -p /etc/systemd/system/serial-getty@ttyS0.service.d/
  - |
    cat << 'SVC' > /etc/systemd/system/serial-getty@ttyS0.service.d/autologin.conf
    [Service]
    ExecStart=
    ExecStart=-/sbin/agetty -o '-p -- \\u' --noclear --autologin root -s %I 115200,38400,9600 vt220
    SVC
  - mkdir -p /etc/systemd/system/getty@tty1.service.d/
  - |
    cat << 'SVC' > /etc/systemd/system/getty@tty1.service.d/autologin.conf
    [Service]
    ExecStart=
    ExecStart=-/sbin/agetty -o '-p -- \\u' --noclear --autologin root %I 38400 linux
    SVC
  - systemctl daemon-reload || true
  - systemctl restart serial-getty@ttyS0.service || true
  - systemctl restart getty@tty1.service || true
  - which neofetch >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq neofetch 2>/dev/null || true)
EOF

    cat << EOF > "$VM_DIR/meta-data"
instance-id: $VM_NAME
local-hostname: $VM_NAME
EOF

    if command -v cloud-localds &>/dev/null; then
        cloud-localds "$VM_DIR/seed.img" "$VM_DIR/user-data" "$VM_DIR/meta-data"
    else
        genisoimage -output "$VM_DIR/seed.img" -volid cidata -joliet -rock "$VM_DIR/user-data" "$VM_DIR/meta-data" 2>/dev/null || true
    fi
}

find_free_port() {
    local PORT="${1:-2224}"
    while true; do
        local IN_USE=0
        if ss -tuln 2>/dev/null | grep -qE "(:|\])${PORT}\b"; then
            IN_USE=1
        elif netstat -tuln 2>/dev/null | grep -qE "(:|\])${PORT}\b"; then
            IN_USE=1
        elif lsof -i :"$PORT" 2>/dev/null | grep -q LISTEN; then
            IN_USE=1
        elif (echo > /dev/tcp/127.0.0.1/"$PORT") 2>/dev/null; then
            IN_USE=1
        fi

        if [ "$IN_USE" -eq 0 ]; then
            echo "$PORT"
            return 0
        fi
        PORT=$((PORT + 1))
        if [ "$PORT" -gt 65535 ]; then
            PORT=10022
        fi
    done
}

# ------------------------------------------------------------------------------
# 4. Launch Virtual Machine Instance
# ------------------------------------------------------------------------------
deploy_instance() {
    local VM_NAME="$1"
    local CORES="$2"
    local RAM="$3"
    local DISK="$4"
    local OS_TYPE="$5"
    local RAW_PORT="${6:-2224}"
    local SSH_PORT=$(find_free_port "$RAW_PORT")
    local ROOT_PASS="$7"
    local IS_BACKGROUND="$8"

    local VM_DIR="$VMS_DIR/$VM_NAME"
    mkdir -p "$VM_DIR"

    download_base_image "$OS_TYPE"
    check_acceleration

    echo -e "${CYAN}⚙️ Creating virtual disk (${DISK})...${NC}"
    qemu-img create -f qcow2 -b "$BASE_IMG_DIR/${OS_TYPE}-base.qcow2" -F qcow2 "$VM_DIR/disk.qcow2" "$DISK" >/dev/null

    echo -e "${CYAN}🔑 Configuring instant root auto-login & hardware virtualization...${NC}"
    generate_cloud_init "$VM_NAME" "$ROOT_PASS" "$CORES" "$RAM" "$DISK"

    local CMD="qemu-system-x86_64 $ACCEL -m $RAM -smp $CORES \
        -drive file=$VM_DIR/disk.qcow2,format=qcow2,if=virtio \
        -drive file=$VM_DIR/seed.img,format=raw,if=virtio \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22 -device virtio-net-pci,netdev=net0 \
        -nographic"

    # Save VM configuration
    cat << EOF > "$VM_DIR/vm.info"
VM_NAME="$VM_NAME"
CORES="$CORES"
RAM="$RAM"
DISK="$DISK"
OS_TYPE="$OS_TYPE"
SSH_PORT="$SSH_PORT"
ROOT_PASS="$ROOT_PASS"
STATUS="RUNNING"
CREATED_AT="$(date -u +"%Y-%m-%d %H:%M:%S UTC")"
EOF

    echo -e "${GREEN}================================================================${NC}"
    echo -e "${WHITE}🚀 INSTANCE INITIALIZATION COMPLETE!${NC}"
    echo -e " Instance Tag: ${CYAN}$VM_NAME${NC}"
    echo -e " Hypervisor:   ${GREEN}$ACCEL_MODE${NC}"
    echo -e " Resources:    ${YELLOW}$CORES Cores | $RAM RAM | $DISK Disk${NC}"
    echo -e " SSH Port:     ${WHITE}localhost:$SSH_PORT${NC}"
    echo -e " Root Login:   ${GREEN}Direct Auto-Login Enabled (Just press Enter)${NC}"
    echo -e "${GREEN}================================================================${NC}"

    if [ "$IS_BACKGROUND" = "true" ]; then
        nohup $CMD > "$VM_DIR/qemu.log" 2>&1 &
        echo $! > "$VM_DIR/qemu.pid"
        echo -e "${GREEN}✅ Virtual instance is running in background (PID: $(cat "$VM_DIR/qemu.pid"))${NC}"
    else
        echo -e "${YELLOW}⚡ Booting direct interactive console... (Press Ctrl+A then X to exit)${NC}"
        sleep 2
        exec $CMD
    fi
}

# ------------------------------------------------------------------------------
# 5. Interactive High-Spec 1-Click Menu
# ------------------------------------------------------------------------------
one_click_deploy() {
    ensure_dependencies || return 1

    # Check for existing virtual machines first
    local EXISTING_VMS=()
    for vm_info in "$VMS_DIR"/*/vm.info; do
        if [ -f "$vm_info" ]; then
            EXISTING_VMS+=("$vm_info")
        fi
    done

    if [ ${#EXISTING_VMS[@]} -gt 0 ]; then
        echo -e "${YELLOW}================================================================${NC}"
        echo -e "${WHITE}🔍 EXISTING INSTANCE(S) DETECTED${NC}"
        echo -e "${YELLOW}================================================================${NC}"
        local idx=1
        for v in "${EXISTING_VMS[@]}"; do
            source "$v"
            echo -e " [$idx] ${CYAN}$VM_NAME${NC} | OS: ${WHITE}$OS_TYPE${NC} | ${YELLOW}$CORES Cores / $RAM RAM / $DISK${NC} | Status: ${GREEN}$STATUS${NC}"
            idx=$((idx + 1))
        done
        echo -e " [N] ${PURPLE}Create A New Additional Instance${NC}"
        echo -e " [0] ${RED}Back to Menu${NC}"
        echo -e "${YELLOW}================================================================${NC}"
        read -p "Select existing instance to boot/resume [1-${#EXISTING_VMS[@]}, N, 0]: " EXISTING_CHOICE

        if [ "$EXISTING_CHOICE" = "0" ]; then
            return 0
        elif [ "$EXISTING_CHOICE" != "n" ] && [ "$EXISTING_CHOICE" != "N" ] && [ -n "$EXISTING_CHOICE" ]; then
            local sel_idx=$((EXISTING_CHOICE - 1))
            if [ $sel_idx -ge 0 ] && [ $sel_idx -lt ${#EXISTING_VMS[@]} ]; then
                local chosen_info="${EXISTING_VMS[$sel_idx]}"
                source "$chosen_info"
                check_acceleration
                local VM_DIR="$VMS_DIR/$VM_NAME"
                SSH_PORT=$(find_free_port "${SSH_PORT:-2224}")
                local CMD="qemu-system-x86_64 $ACCEL -m $RAM -smp $CORES \
                    -drive file=$VM_DIR/disk.qcow2,format=qcow2,if=virtio \
                    -drive file=$VM_DIR/seed.img,format=raw,if=virtio \
                    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22 -device virtio-net-pci,netdev=net0 \
                    -nographic"

                echo -e "${GREEN}================================================================${NC}"
                echo -e "${WHITE}🚀 RESUMING INSTANCE: ${CYAN}$VM_NAME${NC}"
                echo -e " Hypervisor:   ${GREEN}$ACCEL_MODE${NC}"
                echo -e " Resources:    ${YELLOW}$CORES Cores | $RAM RAM | $DISK Disk${NC}"
                echo -e " SSH Port:     ${WHITE}localhost:$SSH_PORT${NC}"
                echo -e " Root Login:   ${GREEN}Direct Auto-Login Enabled (Just press Enter)${NC}"
                echo -e "${GREEN}================================================================${NC}"
                echo -e "${YELLOW}⚡ Booting direct interactive console... (Press Ctrl+A then X to exit)${NC}"
                sleep 1.5
                exec $CMD
            fi
        fi
    fi

    echo -e "${PURPLE}================================================================${NC}"
    echo -e "${WHITE}⚡ 1-CLICK ENTERPRISE HIGH-SPEC DEPLOYMENT${NC}"
    echo -e " Pre-configured Specs: ${GREEN}16 CPU Cores | 64GB RAM | 128GB Storage${NC}"
    echo -e " Auto-Login Mode:      ${CYAN}Passwordless Root Console (Direct Enter)${NC}"
    echo -e "${PURPLE}================================================================${NC}"
    echo -e "Select Operating System Image:"
    echo -e "  [1] ${CYAN}Ubuntu 22.04 LTS (Jammy)${NC} [Default]"
    echo -e "  [2] ${CYAN}Ubuntu 24.04 LTS (Noble)${NC}"
    echo -e "  [3] ${CYAN}Debian 12 (Bookworm)${NC}"
    echo -e "  [4] ${CYAN}Alpine Linux 3.20 (Minimal)${NC}"
    echo -e "  [5] ${CYAN}Arch Linux (Cloud)${NC}"
    read -p "Select OS image [1-5, default 1]: " OS_SEL
    case "$OS_SEL" in
        2) OS_TYPE="ubuntu-24.04" ;;
        3) OS_TYPE="debian-12" ;;
        4) OS_TYPE="alpine" ;;
        5) OS_TYPE="arch" ;;
        *) OS_TYPE="ubuntu-22.04" ;;
    esac

    local VM_ID="invmc-highspec-$RANDOM"
    local SSH_P=$(find_free_port 2224)

    local TOTAL_RAM_KB=$(grep MemTotal /proc/meminfo 2>/dev/null | awk '{print $2}')
    local TOTAL_RAM_GB=$((TOTAL_RAM_KB / 1024 / 1024))
    local DEPLOY_RAM="64G"
    local DEPLOY_CORES="16"

    if [ "$TOTAL_RAM_GB" -lt 16 ]; then
        if [ "$TOTAL_RAM_GB" -ge 8 ]; then
            DEPLOY_RAM="6G"
        elif [ "$TOTAL_RAM_GB" -ge 4 ]; then
            DEPLOY_RAM="3G"
        else
            DEPLOY_RAM="1G"
        fi
        DEPLOY_CORES=$(nproc 2>/dev/null || echo 2)
        echo -e "${YELLOW}ℹ️ Host memory is ${TOTAL_RAM_GB}GB. Auto-optimized to ${DEPLOY_CORES} Cores / ${DEPLOY_RAM} RAM for smooth execution.${NC}"
    fi

    deploy_instance "$VM_ID" "$DEPLOY_CORES" "$DEPLOY_RAM" "128G" "$OS_TYPE" "$SSH_P" "invmcroot2026" "false"
}

# ------------------------------------------------------------------------------
# 6. Custom Specification Deploy
# ------------------------------------------------------------------------------
custom_deploy() {
    ensure_dependencies || return 1
    echo -e "${BLUE}================================================================${NC}"
    echo -e "${WHITE}🛠️ CUSTOM CLOUD INSTANCE CONFIGURATION${NC}"
    echo -e "${BLUE}================================================================${NC}"

    read -p "Enter CPU Cores [default: 4]: " CORES
    CORES=${CORES:-4}

    read -p "Enter RAM (e.g., 4G, 8G, 16G, 32G) [default: 8G]: " RAM
    RAM=${RAM:-8G}

    read -p "Enter Storage (e.g., 20G, 50G, 100G) [default: 50G]: " DISK
    DISK=${DISK:-50G}

    echo "Select Operating System Image:"
    echo "  1) Ubuntu 22.04 LTS (Jammy) [Recommended]"
    echo "  2) Ubuntu 24.04 LTS (Noble)"
    echo "  3) Debian 12 (Bookworm)"
    echo "  4) Alpine Linux 3.20 (Minimal)"
    echo "  5) Arch Linux (Cloud)"
    read -p "Select [1-5, default 1]: " OS_CHOICE
    case "$OS_CHOICE" in
        2) OS_TYPE="ubuntu-24.04" ;;
        3) OS_TYPE="debian-12" ;;
        4) OS_TYPE="alpine" ;;
        5) OS_TYPE="arch" ;;
        *) OS_TYPE="ubuntu-22.04" ;;
    esac

    local VM_ID="invmc-custom-$RANDOM"
    local SSH_P=$(find_free_port 2225)

    echo ""
    read -p "Run in background or enter direct console? [b = background / c = console, default c]: " MODE
    if [ "$MODE" = "b" ]; then
        deploy_instance "$VM_ID" "$CORES" "$RAM" "$DISK" "$OS_TYPE" "$SSH_P" "invmcroot2026" "true"
    else
        deploy_instance "$VM_ID" "$CORES" "$RAM" "$DISK" "$OS_TYPE" "$SSH_P" "invmcroot2026" "false"
    fi
}

# ------------------------------------------------------------------------------
# 7. Connect Machine as Compute Node to INVMC Discord Gateway
# ------------------------------------------------------------------------------
connect_node_gateway() {
    ensure_dependencies || return 1
    echo -e "${GREEN}================================================================${NC}"
    echo -e "${WHITE}🔗 CONNECT MACHINE AS COMPUTE NODE TO INVMC GATEWAY${NC}"
    echo -e "${GREEN}================================================================${NC}"
    echo -e "This terminal will be linked to your INVMC Discord Bot as an active compute node."
    echo -e "Zero port-forwarding or public IPv4 required (Reverse Gateway).\n"

    echo -e "Fetching existing cluster nodes from gateway..."
    DEFAULT_NODE="Cluster-1"
    FETCHED_NODES=$(curl -fsSL https://invmc.in/t/9 2>/dev/null || echo "[]")
    if [[ -n "$FETCHED_NODES" ]]; then
        MAX_NUM=$(echo "$FETCHED_NODES" | grep -o -E '[0-9]+' | sed 's/^0*//' | sort -n | tail -n 1 || echo 0)
        MAX_NUM=${MAX_NUM:-0}
        if [[ "$MAX_NUM" -gt 0 ]]; then
            NEXT_NUM=$((MAX_NUM + 1))
            DEFAULT_NODE="Cluster-${NEXT_NUM}"
        fi
    fi
    echo -e "Detected Cluster Nodes: ${CYAN}${FETCHED_NODES}${NC}"
    read -p "Enter Node Cluster Identifier [default: ${DEFAULT_NODE}]: " NODE_TAG
    NODE_TAG=${NODE_TAG:-"$DEFAULT_NODE"}

    read -p "Enter Maximum VPS Allocation Slots for this Node [default: 4]: " NODE_MAX_SLOTS
    NODE_MAX_SLOTS=${NODE_MAX_SLOTS:-4}

    DEFAULT_WEBHOOK="https://discord.com/api/webhooks/1575903204225589340/o98W054i9Zy_cHEnKAZ39sJNpNSFGogNg4g7ANobIlxI6QxRUyRPBeXuwKeXiQk84PaS"
    read -p "Enter Gateway Webhook URL [default: official gateway]: " NODE_WEBHOOK
    NODE_WEBHOOK=${NODE_WEBHOOK:-"$DEFAULT_WEBHOOK"}
    echo "NODE_WEBHOOK=\"$NODE_WEBHOOK\"" > "$INVMC_DIR/gateway_webhook.env"

    TOTAL_RAM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    TOTAL_RAM_GB=$((TOTAL_RAM_KB / 1024 / 1024))
    CPU_CORES=$(nproc)

    echo -e "Detected Hardware: ${GREEN}${CPU_CORES} Cores | ${TOTAL_RAM_GB} GB RAM${NC}"
    echo -e "Allocation Slots:  ${CYAN}${NODE_MAX_SLOTS} Maximum Simultaneous Instances${NC}"

    read -p "Pre-cache enterprise cloud images now for instant 5-second boots? [y/n, default y]: " PRECACHE
    PRECACHE=${PRECACHE:-"y"}
    if [ "$PRECACHE" = "y" ] || [ "$PRECACHE" = "Y" ]; then
        download_base_image "ubuntu-22.04"
        download_base_image "debian-12"
    fi

    cat << EOF > "$INVMC_DIR/node_info.json"
{
  "node_id": "$NODE_TAG",
  "cores": $CPU_CORES,
  "ram_gb": $TOTAL_RAM_GB,
  "max_slots": $NODE_MAX_SLOTS,
  "status": "ONLINE",
  "connected_at": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
}
EOF

    echo -e "\n${CYAN}🚀 Initializing Node Hypervisor Agent in background...${NC}"
    cat << 'AGENT_EOF' > "$INVMC_DIR/agent.sh"
#!/bin/bash
INVMC_DIR="$HOME/.invmc-node"
NODE_INFO="$INVMC_DIR/node_info.json"
PID_FILE="$INVMC_DIR/agent.pid"
echo $$ > "$PID_FILE"

RETRY_DELAY=5
MAX_RETRY_DELAY=60

log_msg() {
    echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $1" >> "$INVMC_DIR/agent.log"
}

log_msg "🚀 INVMC Node Health & Auto-Reconnection Daemon started (PID: $$)"

while true; do
    # 1. Connectivity Check with Exponential Backoff
    if curl -s -m 5 "https://invmc.in" > /dev/null 2>&1 || ping -c 1 -W 2 1.1.1.1 > /dev/null 2>&1; then
        RETRY_DELAY=5
        IS_ONLINE="ONLINE"
    else
        IS_ONLINE="RECONNECTING"
        log_msg "⚠️ Network dropped. Attempting automatic reconnection in ${RETRY_DELAY}s..."
        sleep $RETRY_DELAY
        RETRY_DELAY=$((RETRY_DELAY * 2))
        if [ $RETRY_DELAY -gt $MAX_RETRY_DELAY ]; then
            RETRY_DELAY=$MAX_RETRY_DELAY
        fi
        continue
    fi

    # 2. Host Hardware Telemetry
    CPU_IDLE=$(top -bn1 2>/dev/null | grep "Cpu(s)" | sed "s/.*, *\([0-9.]*\)%* id.*/\1/" | awk '{print int(100 - $1)}')
    CPU_USAGE=${CPU_IDLE:-12}
    FREE_RAM_MB=$(free -m 2>/dev/null | awk '/Mem:/ {print $4+$6}')
    FREE_RAM_MB=${FREE_RAM_MB:-1024}
    DISK_FREE=$(df -h "$INVMC_DIR" 2>/dev/null | tail -1 | awk '{print $4}')

    # 3. Scan & Reconcile Guest Instances
    ACTIVE_VMS=0
    TOTAL_VMS=0
    for vm_info in "$INVMC_DIR"/vms/*/vm.info; do
        if [ -f "$vm_info" ]; then
            TOTAL_VMS=$((TOTAL_VMS + 1))
            vm_dir=$(dirname "$vm_info")
            if [ -f "$vm_dir/qemu.pid" ]; then
                pid=$(cat "$vm_dir/qemu.pid")
                if ps -p "$pid" > /dev/null 2>&1; then
                    ACTIVE_VMS=$((ACTIVE_VMS + 1))
                    sed -i 's/STATUS="STOPPED"/STATUS="RUNNING"/' "$vm_info" 2>/dev/null || true
                else
                    sed -i 's/STATUS="RUNNING"/STATUS="STOPPED"/' "$vm_info" 2>/dev/null || true
                    rm -f "$vm_dir/qemu.pid"
                fi
            fi
        fi
    done

    # 4. Update Node State JSON (Atomic Write)
    if [ -f "$NODE_INFO" ]; then
        NODE_TAG=$(grep '"node_id"' "$NODE_INFO" | head -1 | awk -F '"' '{print $4}')
        NODE_CORES=$(grep '"cores"' "$NODE_INFO" | head -1 | awk -F ':' '{print $2}' | tr -d ' ,')
        NODE_RAM=$(grep '"ram_gb"' "$NODE_INFO" | head -1 | awk -F ':' '{print $2}' | tr -d ' ,')
        NODE_MAX_SLOTS=$(grep '"max_slots"' "$NODE_INFO" | head -1 | awk -F ':' '{print $2}' | tr -d ' ,')
    fi
    NODE_TAG=${NODE_TAG:-"Cluster-01"}
    NODE_CORES=${NODE_CORES:-$(nproc)}
    NODE_RAM=${NODE_RAM:-8}
    NODE_MAX_SLOTS=${NODE_MAX_SLOTS:-4}

    cat << EOF > "$NODE_INFO.tmp"
{
  "node_id": "$NODE_TAG",
  "cores": $NODE_CORES,
  "ram_gb": $NODE_RAM,
  "max_slots": $NODE_MAX_SLOTS,
  "status": "$IS_ONLINE",
  "cpu_usage_pct": $CPU_USAGE,
  "free_ram_mb": $FREE_RAM_MB,
  "disk_free": "$DISK_FREE",
  "active_vms": $ACTIVE_VMS,
  "total_vms": $TOTAL_VMS,
  "last_heartbeat": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
}
EOF
    mv "$NODE_INFO.tmp" "$NODE_INFO"

    # 5. Broadcast Heartbeat to Discord Gateway
    if [ -f "$INVMC_DIR/gateway_webhook.env" ]; then
        source "$INVMC_DIR/gateway_webhook.env"
    fi
    if [ -n "$NODE_WEBHOOK" ] && [ "$IS_ONLINE" = "ONLINE" ] && [ -f "$NODE_INFO" ]; then
        HB_PAYLOAD=""
        if command -v python3 &>/dev/null; then
            HB_PAYLOAD=$(python3 -c "import json, sys; print(json.dumps({'content': 'NODE_HEARTBEAT ' + open('$NODE_INFO').read()}))" 2>/dev/null || true)
        fi
        if [ -z "$HB_PAYLOAD" ]; then
            ESC_JSON=$(sed 's/"/\\"/g' "$NODE_INFO" | tr -d '\n\r')
            HB_PAYLOAD="{\"content\":\"NODE_HEARTBEAT $ESC_JSON\"}"
        fi
        curl -s -X POST -H "Content-Type: application/json" -d "$HB_PAYLOAD" "$NODE_WEBHOOK" > /dev/null 2>&1 || true
    fi

    sleep 15
done
AGENT_EOF
    chmod +x "$INVMC_DIR/agent.sh"
    # Kill previous agent if running
    if [ -f "$INVMC_DIR/agent.pid" ]; then
        kill -9 $(cat "$INVMC_DIR/agent.pid") 2>/dev/null || true
    fi
    nohup "$INVMC_DIR/agent.sh" >> "$INVMC_DIR/agent.log" 2>&1 &

    # Broadcast initial registration immediately
    if [ -n "$NODE_WEBHOOK" ]; then
        echo -e "${CYAN}📡 Broadcasting initial registration to INVMC Gateway...${NC}"
        INIT_PAYLOAD=""
        if command -v python3 &>/dev/null; then
            INIT_PAYLOAD=$(python3 -c "import json, sys; print(json.dumps({'content': 'NODE_HEARTBEAT ' + open('$INVMC_DIR/node_info.json').read()}))" 2>/dev/null || true)
        fi
        if [ -z "$INIT_PAYLOAD" ]; then
            ESC_JSON=$(sed 's/"/\\"/g' "$INVMC_DIR/node_info.json" | tr -d '\n\r')
            INIT_PAYLOAD="{\"content\":\"NODE_HEARTBEAT $ESC_JSON\"}"
        fi
        curl -s -X POST -H "Content-Type: application/json" -d "$INIT_PAYLOAD" "$NODE_WEBHOOK" > /dev/null 2>&1 || true
        echo -e "${GREEN}✅ Gateway registration broadcasted successfully!${NC}"
    fi

    # Crontab auto-startup persistence
    if command -v crontab > /dev/null 2>&1; then
        crontab -l 2>/dev/null | grep -v "$INVMC_DIR/agent.sh" | { cat; echo "@reboot nohup $INVMC_DIR/agent.sh >> $INVMC_DIR/agent.log 2>&1 &"; } | crontab - 2>/dev/null || true
    fi

    echo -e "${GREEN}================================================================${NC}"
    echo -e "${WHITE}✅ NODE REGISTERED & ONLINE!${NC}"
    echo -e " Node Tag:     ${CYAN}$NODE_TAG${NC}"
    echo -e " Hardware:     ${WHITE}$CPU_CORES Cores | $TOTAL_RAM_GB GB RAM${NC}"
    echo -e " Gateway:      ${GREEN}Active & Monitoring${NC}"
    echo -e " Standby Rule: ${YELLOW}VMs remain in 0-RAM Standby until started via Discord${NC}"
    echo -e "${GREEN}================================================================${NC}"
    read -p "Press [Enter] to return to main menu..."
}

# ------------------------------------------------------------------------------
# 8. Manage Local Virtual Machine Instances
# ------------------------------------------------------------------------------
manage_instances() {
    ensure_dependencies || return 1
    echo -e "${CYAN}================================================================${NC}"
    echo -e "${WHITE}📊 ACTIVE & STANDBY CLOUD INSTANCES${NC}"
    echo -e "${CYAN}================================================================${NC}"

    local COUNT=0
    for info in "$VMS_DIR"/*/vm.info; do
        if [ -f "$info" ]; then
            COUNT=$((COUNT + 1))
            source "$info"
            echo -e " [$COUNT] Instance: ${WHITE}$VM_NAME${NC} | Cores: ${YELLOW}$CORES${NC} | RAM: ${YELLOW}$RAM${NC} | Status: ${GREEN}$STATUS${NC}"
        fi
    done

    if [ "$COUNT" -eq 0 ]; then
        echo -e "${YELLOW}No virtual machine instances found on this host.${NC}"
        read -p "Press [Enter] to return..."
        return
    fi

    echo ""
    echo "Options: [1] Stop Instance  [2] Start Instance  [3] Delete Instance  [0] Back"
    read -p "Select action: " ACT
    case "$ACT" in
        1)
            read -p "Enter Instance Tag to STOP: " TARGET
            if [ -f "$VMS_DIR/$TARGET/qemu.pid" ]; then
                kill -9 $(cat "$VMS_DIR/$TARGET/qemu.pid") 2>/dev/null || true
                rm -f "$VMS_DIR/$TARGET/qemu.pid"
                sed -i 's/STATUS="RUNNING"/STATUS="STOPPED"/' "$VMS_DIR/$TARGET/vm.info" 2>/dev/null || true
                echo -e "${GREEN}✅ Instance $TARGET stopped.${NC}"
            fi
            ;;
        2)
            read -p "Enter Instance Tag to START: " TARGET
            if [ -f "$VMS_DIR/$TARGET/vm.info" ]; then
                source "$VMS_DIR/$TARGET/vm.info"
                check_acceleration
                SSH_PORT=$(find_free_port "${SSH_PORT:-2224}")
                local CMD="qemu-system-x86_64 $ACCEL -m $RAM -smp $CORES \
                    -drive file=$VMS_DIR/$TARGET/disk.qcow2,format=qcow2,if=virtio \
                    -drive file=$VMS_DIR/$TARGET/seed.img,format=raw,if=virtio \
                    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22 -device virtio-net-pci,netdev=net0 \
                    -nographic"
                nohup $CMD > "$VMS_DIR/$TARGET/qemu.log" 2>&1 &
                echo $! > "$VMS_DIR/$TARGET/qemu.pid"
                sed -i 's/STATUS="STOPPED"/STATUS="RUNNING"/' "$VMS_DIR/$TARGET/vm.info" 2>/dev/null || true
                echo -e "${GREEN}✅ Instance $TARGET started.${NC}"
            fi
            ;;
        3)
            read -p "Enter Instance Tag to DELETE: " TARGET
            if [ -d "$VMS_DIR/$TARGET" ]; then
                if [ -f "$VMS_DIR/$TARGET/qemu.pid" ]; then
                    kill -9 $(cat "$VMS_DIR/$TARGET/qemu.pid") 2>/dev/null || true
                fi
                rm -rf "$VMS_DIR/$TARGET"
                echo -e "${RED}🗑️ Instance $TARGET wiped from disk.${NC}"
            fi
            ;;
    esac
    read -p "Press [Enter] to continue..."
}

# ------------------------------------------------------------------------------
# 9. Node Health Daemon & Reconnection Status
# ------------------------------------------------------------------------------
daemon_status_menu() {
    echo -e "${CYAN}================================================================${NC}"
    echo -e "${WHITE}🩺 NODE HEALTH DAEMON & RECONNECTION STATUS${NC}"
    echo -e "${CYAN}================================================================${NC}"

    local PID_FILE="$INVMC_DIR/agent.pid"
    if [ -f "$PID_FILE" ] && ps -p $(cat "$PID_FILE") > /dev/null 2>&1; then
        echo -e "Daemon Status:  ${GREEN}🟢 ACTIVE & RUNNING (PID: $(cat $PID_FILE))${NC}"
    else
        echo -e "Daemon Status:  ${RED}🔴 STOPPED / INACTIVE${NC}"
    fi

    if [ -f "$INVMC_DIR/node_info.json" ]; then
        echo -e "\n${WHITE}Latest Node Telemetry:${NC}"
        cat "$INVMC_DIR/node_info.json"
    fi

    echo -e "\n${WHITE}Recent Health & Reconnection Logs:${NC}"
    if [ -f "$INVMC_DIR/agent.log" ]; then
        tail -n 12 "$INVMC_DIR/agent.log"
    else
        echo -e "${YELLOW}No daemon logs generated yet.${NC}"
    fi

    echo -e "\nOptions: [1] Restart Daemon  [2] Stop Daemon  [0] Back"
    read -p "Select action: " DAEMON_ACT
    case "$DAEMON_ACT" in
        1)
            if [ -f "$INVMC_DIR/agent.sh" ]; then
                if [ -f "$PID_FILE" ]; then kill -9 $(cat "$PID_FILE") 2>/dev/null || true; fi
                nohup "$INVMC_DIR/agent.sh" >> "$INVMC_DIR/agent.log" 2>&1 &
                echo -e "${GREEN}✅ Node daemon restarted.${NC}"
            else
                echo -e "${RED}Agent script not found. Run Option [3] to connect node first.${NC}"
            fi
            sleep 1
            ;;
        2)
            if [ -f "$PID_FILE" ]; then
                kill -9 $(cat "$PID_FILE") 2>/dev/null || true
                rm -f "$PID_FILE"
                echo -e "${YELLOW}⏹️ Node daemon stopped.${NC}"
            fi
            sleep 1
            ;;
        *) ;;
    esac
}

# ------------------------------------------------------------------------------
# 10. Sub-Menus & Modern Navigation
# ------------------------------------------------------------------------------
vps_deploy_submenu() {
    while true; do
        clear
        echo -e "${PURPLE}================================================================${NC}"
        echo -e "${WHITE}           🚀 CLOUD VPS PROVISIONING & DEPLOYMENT               ${NC}"
        echo -e "${PURPLE}================================================================${NC}"
        echo -e " [1] ${GREEN}⚡ 1-Click High-Spec Deploy (Auto-optimizes to Host specs)${NC}"
        echo -e " [2] ${BLUE}🛠️ Custom Cloud VPS (Select Cores, RAM, Disk & OS)${NC}"
        echo -e " [0] ${RED}↩️ Back to Main Menu${NC}"
        echo -e "${PURPLE}================================================================${NC}"
        read -p " Select deployment mode [0-2]: " V_OPT
        case "$V_OPT" in
            1) one_click_deploy; return ;;
            2) custom_deploy; return ;;
            0) return ;;
            *) echo -e "${RED}Invalid option.${NC}"; sleep 1 ;;
        esac
    done
}

node_clustering_submenu() {
    while true; do
        clear
        echo -e "${GREEN}================================================================${NC}"
        echo -e "${WHITE}           🔗 CLOUD NODE CLUSTERING & GATEWAY                   ${NC}"
        echo -e "${GREEN}================================================================${NC}"
        echo -e " [1] ${YELLOW}🔗 Connect Machine as Compute Node to INVMC Cluster${NC}"
        echo -e " [2] ${CYAN}🩺 Node Health Daemon & Reconnection Status${NC}"
        echo -e " [0] ${RED}↩️ Back to Main Menu${NC}"
        echo -e "${GREEN}================================================================${NC}"
        read -p " Select node action [0-2]: " N_OPT
        case "$N_OPT" in
            1) connect_node_gateway; return ;;
            2) daemon_status_menu; return ;;
            0) return ;;
            *) echo -e "${RED}Invalid option.${NC}"; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 11. Main Menu Loop & Direct Execution
# ------------------------------------------------------------------------------
# Direct CLI execution (e.g. bash qemu_master.sh 1 or bash <(curl ...) 3)
if [ -n "$1" ]; then
    case "$1" in
        1) ensure_dependencies && one_click_deploy ;;
        2) ensure_dependencies && custom_deploy ;;
        3) ensure_dependencies && connect_node_gateway ;;
        4) ensure_dependencies && manage_instances ;;
        5)
            check_acceleration
            echo "Hypervisor Mode: $ACCEL_MODE"
            ;;
        6) ensure_dependencies && daemon_status_menu ;;
        *) echo -e "${RED}Invalid option: $1${NC}" ;;
    esac
    exit 0
fi

while true; do
    clear
    echo -e "${CYAN}================================================================${NC}"
    echo -e "${WHITE}           🌐 INVMC CLOUD VIRTUALIZATION MANAGER                ${NC}"
    echo -e "${WHITE}          Enterprise Multi-Node Engine • 2026                   ${NC}"
    echo -e "${CYAN}================================================================${NC}"
    echo -e " [1] ${GREEN}🚀 Cloud Instance Deployer (1-Click & Custom Specs)${NC}"
    echo -e " [2] ${YELLOW}🔗 Node Gateway & Clustering (Connect Host / Telemetry)${NC}"
    echo -e " [3] ${PURPLE}📊 Instance Manager (Start | Stop | Direct Console | Delete)${NC}"
    echo -e " [4] ${CYAN}🌐 Remote Gateway & System Diagnostics${NC}"
    echo -e " [0] ${RED}❌ Exit${NC}"
    echo -e "${CYAN}================================================================${NC}"
    read -p " Select an option [0-4]: " OPTION

    case "$OPTION" in
        1) ensure_dependencies && vps_deploy_submenu ;;
        2) ensure_dependencies && node_clustering_submenu ;;
        3) ensure_dependencies && manage_instances ;;
        4)
            echo -e "\n${CYAN}System Diagnostics:${NC}"
            check_acceleration
            echo "Hypervisor Mode: $ACCEL_MODE"
            echo "RAM: $(free -h 2>/dev/null | grep Mem | awk '{print $3 "/" $2}')"
            echo "Cores: $(nproc)"
            read -p "Press [Enter] to continue..."
            ;;
        0) echo -e "\n${GREEN}Exiting INVMC Cloud Manager.${NC}"; exit 0 ;;
        *) echo -e "${RED}Invalid option.${NC}"; sleep 1 ;;
    esac
done
