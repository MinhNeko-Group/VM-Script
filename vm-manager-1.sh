#!/usr/bin/env bash
# re-exec with bash if started via `sh vm-manager.sh` (dash has no pipefail/arrays)
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
if (( BASH_VERSINFO[0] < 4 )); then
    echo "Bash >= 4 is required (found $BASH_VERSION)" >&2
    exit 1
fi
set -euo pipefail
umask 077

# =============================
# MinhNeko VM — Multi-VM Manager (KVM-aware, raw+virtio)
# =============================

# SSH forwards bind to localhost by default; use BIND_ADDR=0.0.0.0 only when public access is intentional.
BIND_ADDR="${BIND_ADDR:-127.0.0.1}"
VM_DIR="${VM_DIR:-}"

# ── OS catalogue ──────────────────────────────────────────────────────────────
declare -A OS_OPTIONS=(
    ["Ubuntu 24.04 LTS"]="ubuntu|noble|https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-6.18-qemu-20261208/ubuntu-24.04-server-minhneko-cloud-amd64.img|ubuntu-vm|ubuntu|sha256:215f72f76065f988514a6c8a892d8764464e390d7bc2ff46607c9a33df53e176"
    ["Ubuntu 22.04 LTS"]="ubuntu|jammy|https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-6.18-qemu-20261208/ubuntu-22.04-server-minhneko-cloud-amd64.img|ubuntu-vm|ubuntu|sha256:fd581a60d14abc4900bc7a74d72191c28d953fcec2c18b862a81eb0fb94f6d09"
    ["Debian 13"]="debian|trixie|https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-6.18-qemu-20261208/debian-13-server-minhneko-cloud-amd64.img|debian-vm|debian|sha256:0f494dc242abf9969fd4da5364fd1f46a6e26f938d923cb2335d72a8e1a52552"
    ["Debian 12"]="debian|bookworm|https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-6.18-qemu-20261208/debian-12-server-minhneko-cloud-amd64.img|debian-vm|debian|sha256:1ff14f4f895705ae3bc3b6d987f46883e408ad4b9a4d5fe301a2989badcdbf15"
)

# ── header ────────────────────────────────────────────────────────────────────
display_header() {
    clear 2>/dev/null || true
    cat << "EOF"
╔════════════════════════════════════════════════════════════════════════╗
║   ███╗   ███╗██╗███╗   ██╗██╗  ██╗███╗   ██╗███████╗██╗  ██╗ ██████╗   ║
║  ████╗ ████║██║████╗  ██║██║  ██║████╗  ██║██╔════╝██║ ██╔╝██╔═══██╗   ║
║  ██╔████╔██║██║██╔██╗ ██║███████║██╔██╗ ██║█████╗  █████╔╝ ██║   ██║   ║
║  ██║╚██╔╝██║██║██║╚██╗██║██╔══██║██║╚██╗██║██╔══╝  ██╔═██╗ ██║   ██║   ║
║  ██║ ╚═╝ ██║██║██║ ╚████║██║  ██║██║ ╚████║███████╗██║  ██╗╚██████╔╝   ║
║   ╚═╝     ╚═╝╚═╝╚═╝  ╚═══╝╚═╝  ╚═╝╚═╝  ╚═══╝╚══════╝╚═╝  ╚═╝ ╚═════╝   ║
║                                                                        ║
║                          V M   M A N A G E R                           ║
╚════════════════════════════════════════════════════════════════════════╝
      MinhNeko VM — Multi-VM Manager (KVM-aware, raw+virtio)
EOF
    echo
}

# ── print helpers ─────────────────────────────────────────────────────────────
print_status() {
    local type=$1 message=$2 prefix
    case $type in
        "INFO")    prefix="\033[1;34m📋 [INFO]\033[0m" ;;
        "WARN")    prefix="\033[1;33m⚠️  [WARN]\033[0m" ;;
        "ERROR")   prefix="\033[1;31m❌ [ERROR]\033[0m" ;;
        "SUCCESS") prefix="\033[1;32m✅ [SUCCESS]\033[0m" ;;
        "INPUT")   prefix="\033[1;36m🎯 [INPUT]\033[0m" ;;
        *)         prefix="[$type]" ;;
    esac
    printf '%b %s\n' "$prefix" "$message"
}

valid_ipv4_address() {
    local address=$1 a b c d extra octet
    IFS='.' read -r a b c d extra <<< "$address"
    [[ -z "${extra:-}" && -n "${a:-}" && -n "${b:-}" && -n "${c:-}" && -n "${d:-}" ]] || return 1
    for octet in "$a" "$b" "$c" "$d"; do
        [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( 10#$octet <= 255 )) || return 1
    done
}

prepare_vm_directory() {
    local owner mode account_home resolved_dir
    [[ ! -L "$VM_DIR" ]] || { print_status "ERROR" "VM_DIR must not be a symlink."; return 1; }
    account_home=$(getent passwd "$EUID" 2>/dev/null | cut -d: -f6 || true)
    [[ -n "$account_home" ]] || account_home=/root
    account_home=$(realpath -m -- "$account_home") || return 1
    resolved_dir=$(realpath -m -- "$VM_DIR") || return 1
    if [[ "$resolved_dir" != "$account_home"/* ]]; then
        print_status "ERROR" "VM_DIR must be inside a dedicated subdirectory of the current user's home ($account_home)."
        return 1
    fi
    VM_DIR=$resolved_dir
    case "$VM_DIR" in
        /|/root|/home|/mnt|/workspaces|/etc|/usr|/var|/opt|/tmp|/dev|/proc|/sys)
            print_status "ERROR" "VM_DIR must be a dedicated VM directory, not a system or mount-root directory."
            return 1 ;;
    esac
    if [[ "$VM_DIR" == "$account_home" || ( -n "${HOME:-}" && "$VM_DIR" == "$HOME" ) ]]; then
        print_status "ERROR" "VM_DIR must be a dedicated subdirectory, not the home directory itself."
        return 1
    fi
    if [[ -e "$VM_DIR" ]]; then
        [[ -d "$VM_DIR" ]] || { print_status "ERROR" "VM_DIR exists and is not a directory."; return 1; }
        owner=$(stat -c '%u' -- "$VM_DIR") || return 1
        [[ "$owner" == "$EUID" ]] || { print_status "ERROR" "VM_DIR must be owned by the current user."; return 1; }
        mode=$(stat -c '%a' -- "$VM_DIR") || return 1
        (( (8#$mode & 077) == 0 )) || { print_status "ERROR" "VM_DIR is accessible to other users; restrict permissions to 700."; return 1; }
    else
        mkdir -p -- "$VM_DIR" || return 1
        chmod 700 -- "$VM_DIR" || return 1
    fi
    [[ -d "$VM_DIR" && -w "$VM_DIR" ]]
}

initialize_storage() {
    if [[ -z "$VM_DIR" ]]; then
        local home
        if (( EUID == 0 )); then
            home=/root
        else
            home=$(getent passwd "$EUID" 2>/dev/null | cut -d: -f6 || true)
            [[ -n "$home" ]] || {
                print_status "ERROR" "Cannot determine the current user's home directory."
                return 1
            }
        fi
        VM_DIR="$home/minhneko-vms"
    fi
    [[ "$VM_DIR" == /* ]] || VM_DIR="$PWD/$VM_DIR"
    if [[ "$VM_DIR" == *,* || "$VM_DIR" == *'='* || "$VM_DIR" == *'\'* ]]; then
        print_status "ERROR" "VM_DIR must not contain comma, equals sign, or backslash because QEMU interprets them in device paths."
        return 1
    fi
    prepare_vm_directory
}

pause() {
    read -rp "$(print_status "INPUT" "⏎ Press Enter to continue...")" _
}

# ── dependency check ──────────────────────────────────────────────────────────
check_dependencies() {
    local deps=("qemu-system-x86_64" "wget" "qemu-img" "openssl" "ps" "base64" "sha256sum" "sha512sum")
    if kvm_device_ready; then
        if ! command -v python3 >/dev/null 2>&1; then
            deps+=("python3" "cpulimit")
        elif kvm_available; then
            deps+=("cpulimit")
        fi
    fi
    local missing=() dep t
    for dep in "${deps[@]}"; do
        command -v "$dep" &>/dev/null || missing+=("$dep")
    done
    # cloud-init seed: cloud-localds, or any ISO builder we can fall back to
    local seed_ok=false
    for t in cloud-localds genisoimage mkisofs xorriso; do
        if command -v "$t" &>/dev/null; then seed_ok=true; fi
    done
    if ! $seed_ok; then missing+=("cloud-localds"); fi
    # graceful shutdown talks to the QEMU monitor through socat or python3
    if ! command -v socat >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        print_status "WARN" "Neither socat nor python3 found — guest console and authenticated VNC are unavailable (Stop will hard-kill QEMU)"
    fi
    if (( ${#missing[@]} == 0 )); then return 0; fi

    print_status "ERROR" "Missing dependencies: ${missing[*]}"

    # NixOS / Replit: cannot apt-get — print the replit.nix packages instead
    # only take the Nix path when apt is not an option (Nix installed on Debian/Ubuntu/freeroot must still use apt)
    if [[ -e /etc/NIXOS ]] || { ! command -v apt-get >/dev/null 2>&1 && command -v nix-shell >/dev/null 2>&1; }; then
        local nixpkgs=() n
        for dep in "${missing[@]}"; do
            case $dep in
                qemu-system-x86_64|qemu-img) n="pkgs.qemu" ;;
                base64|sha256sum|sha512sum)  n="pkgs.coreutils" ;;
                cpulimit)                    n="pkgs.cpulimit" ;;
                python3)                     n="pkgs.python3" ;;
                cloud-localds)               n="pkgs.cloud-utils pkgs.cdrkit" ;;
                ps)                           n="pkgs.procps" ;;
                *)                           n="pkgs.$dep" ;;
            esac
            for t in $n; do [[ " ${nixpkgs[*]:-} " == *" $t "* ]] || nixpkgs+=("$t"); done
        done
        print_status "INFO" "NixOS/Replit: add to replit.nix deps = [ ${nixpkgs[*]} ];"
        print_status "INFO" "or try: nix-shell -p ${nixpkgs[*]//pkgs./} --run \"bash $0\""
        exit 1
    fi

    # map command → apt package
    local pkgs=() pkg
    for dep in "${missing[@]}"; do
        case $dep in
            qemu-system-x86_64) pkg="qemu-system-x86" ;;
            base64|sha256sum|sha512sum) pkg="coreutils" ;;
            cpulimit)            pkg="cpulimit" ;;
            python3)             pkg="python3" ;;
            qemu-img)           pkg="qemu-utils" ;;
            cloud-localds)      pkg="cloud-image-utils" ;;
            ps)                 pkg="procps" ;;
            *)                  pkg="$dep" ;;
        esac
        [[ " ${pkgs[*]:-} " == *" $pkg "* ]] || pkgs+=("$pkg")
    done

    local SUDO=""
    if [[ "$(id -u)" != "0" ]] && command -v sudo >/dev/null 2>&1; then SUDO="sudo"; fi
    if command -v apt-get >/dev/null 2>&1 && { [[ "$(id -u)" == "0" ]] || [[ -n "$SUDO" ]]; }; then
        print_status "INFO" "📦 Packages to install: ${pkgs[*]}"
        local ans
        read -rp "$(print_status "INPUT" "Install them now with apt-get? (y/N): ")" ans
        if [[ "$ans" =~ ^[Yy]$ ]]; then
            $SUDO apt-get update -y && $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" || {
                print_status "ERROR" "apt-get failed — install manually: apt-get install -y ${pkgs[*]}"
                exit 1
            }
            hash -r
            for dep in "${missing[@]}"; do
                if [[ "$dep" == "cloud-localds" ]]; then
                    command -v cloud-localds &>/dev/null && continue
                    command -v genisoimage &>/dev/null && continue
                fi
                if ! command -v "$dep" &>/dev/null; then
                    print_status "ERROR" "'$dep' is still missing after install"
                    exit 1
                fi
            done
            return 0
        fi
    fi
    print_status "INFO" "Ubuntu/Debian: sudo apt install ${pkgs[*]}"
    exit 1
}

# ── KVM probe ─────────────────────────────────────────────────────────────────
kvm_device_ready() {
    grep -qE '(vmx|svm)' /proc/cpuinfo 2>/dev/null \
        && [[ -c /dev/kvm ]] \
        && [[ -r /dev/kvm && -w /dev/kvm ]]
}

kvm_available() {
    kvm_device_ready || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - >/dev/null 2>&1 <<'PY'
import fcntl
import os
import sys

KVM_GET_API_VERSION = 0xAE00
KVM_CREATE_VM = 0xAE01
KVM_CREATE_VCPU = 0xAE41
fd = vm_fd = vcpu_fd = None
try:
    fd = os.open('/dev/kvm', os.O_RDWR | getattr(os, 'O_CLOEXEC', 0))
    if fcntl.ioctl(fd, KVM_GET_API_VERSION, 0) != 12:
        sys.exit(1)
    vm_fd = fcntl.ioctl(fd, KVM_CREATE_VM, 0)
    vcpu_fd = fcntl.ioctl(vm_fd, KVM_CREATE_VCPU, 0)
except (OSError, ValueError):
    sys.exit(1)
finally:
    for resource_fd in (vcpu_fd, vm_fd, fd):
        if resource_fd is not None:
            os.close(resource_fd)
PY
}

find_ovmf_pair() {
    OVMF_CODE_PATH=""
    OVMF_VARS_TEMPLATE=""
    local pair code vars
    local -a pairs=(
        "/usr/share/OVMF/OVMF_CODE_4M.fd|/usr/share/OVMF/OVMF_VARS_4M.fd"
        "/usr/share/OVMF/OVMF_CODE.fd|/usr/share/OVMF/OVMF_VARS.fd"
        "/usr/share/edk2/ovmf/OVMF_CODE.fd|/usr/share/edk2/ovmf/OVMF_VARS.fd"
        "/usr/share/edk2/ovmf/OVMF_CODE_4M.fd|/usr/share/edk2/ovmf/OVMF_VARS_4M.fd"
        "/usr/share/edk2/x64/OVMF_CODE.4m.fd|/usr/share/edk2/x64/OVMF_VARS.4m.fd"
        "/usr/share/edk2/x64/OVMF_CODE.fd|/usr/share/edk2/x64/OVMF_VARS.fd"
        "/usr/share/qemu/OVMF_CODE_4M.fd|/usr/share/qemu/OVMF_VARS_4M.fd"
        "/usr/share/qemu/OVMF_CODE.fd|/usr/share/qemu/OVMF_VARS.fd"
    )
    for pair in "${pairs[@]}"; do
        IFS='|' read -r code vars <<< "$pair"
        if [[ -r "$code" && -r "$vars" ]]; then
            OVMF_CODE_PATH="$code"
            OVMF_VARS_TEMPLATE="$vars"
            return 0
        fi
    done
    return 1
}

ensure_ovmf_available() {
    find_ovmf_pair && return 0
    print_status "WARN" "UEFI needs OVMF firmware files (CODE + VARS), but no compatible pair was found."
    if command -v apt-get >/dev/null 2>&1 && { [[ "$(id -u)" == "0" ]] || command -v sudo >/dev/null 2>&1; }; then
        local install_choice
        read -rp "Install the ovmf package now? (y/N): " install_choice
        if [[ "$install_choice" =~ ^[Yy]$ ]]; then
            local -a sudo_cmd=()
            [[ "$(id -u)" == "0" ]] || sudo_cmd=(sudo)
            "${sudo_cmd[@]}" apt-get update -y && \
                "${sudo_cmd[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y ovmf || return 1
            hash -r
            find_ovmf_pair && return 0
            print_status "ERROR" "OVMF was installed, but a matching non-secure CODE/VARS pair was not found."
        fi
    fi
    print_status "INFO" "Install OVMF manually (Ubuntu/Debian: sudo apt install ovmf; Fedora: sudo dnf install edk2-ovmf), then retry."
    return 1
}

prepare_uefi_nvram() {
    [[ "${FIRMWARE:-bios}" == "uefi" ]] || return 0
    ensure_ovmf_available || return 1
    UEFI_VARS_FILE="${UEFI_VARS_FILE:-$VM_DIR/$VM_NAME-vars.fd}"
    [[ ! -L "$UEFI_VARS_FILE" ]] || { print_status "ERROR" "UEFI NVRAM path must not be a symlink."; return 1; }
    if [[ ! -f "$UEFI_VARS_FILE" ]]; then
        if ! cp -- "$OVMF_VARS_TEMPLATE" "$UEFI_VARS_FILE"; then
            print_status "ERROR" "Cannot copy the OVMF variable template to $UEFI_VARS_FILE"
            return 1
        fi
        chmod 600 "$UEFI_VARS_FILE"
        print_status "SUCCESS" "Created per-VM UEFI NVRAM: $UEFI_VARS_FILE"
    fi
    [[ -r "$UEFI_VARS_FILE" && -w "$UEFI_VARS_FILE" ]]
}

select_accelerator() {
    local choice
    if ! kvm_available; then
        ACCEL="tcg"
        CPU_MODEL="max"
        print_status "WARN" "KVM is unavailable — using TCG software emulation (no accelerator choice is needed)."
        return 0
    fi
    echo "Acceleration mode:"
    echo "  1) KVM — hardware acceleration (default)"
    echo "  2) TCG — software emulation"
    while true; do
        read -rp "Choose acceleration (1/2, default: 1): " choice
        choice="${choice:-1}"
        case "$choice" in
            1) ACCEL="kvm"; CPU_MODEL="host"; return 0 ;;
            2) ACCEL="tcg"; CPU_MODEL="max"; return 0 ;;
            *) print_status "ERROR" "Choose 1 for KVM or 2 for TCG." ;;
        esac
    done
}

select_firmware() {
    local choice
    echo "Boot firmware:"
    echo "  1) BIOS (SeaBIOS, default)"
    echo "  2) UEFI (OVMF / TianoCore)"
    while true; do
        read -rp "Choose firmware (1/2, default: 1): " choice
        choice="${choice:-1}"
        case "$choice" in
            1) FIRMWARE="bios"; UEFI_VARS_FILE=""; return 0 ;;
            2)
                FIRMWARE="uefi"
                UEFI_VARS_FILE="$VM_DIR/$VM_NAME-vars.fd"
                prepare_uefi_nvram || return 1
                return 0
                ;;
            *) print_status "ERROR" "Choose 1 for BIOS or 2 for UEFI." ;;
        esac
    done
}

# usable host memory in MB (min of MemAvailable and the cgroup limit); 0 = unknown
host_mem_limit_mb() {
    local avail=0 lim f v
    avail=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || true)
    avail=${avail:-0}
    for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        if [[ -r "$f" ]]; then
            v=$(cat "$f" 2>/dev/null || true)
            if [[ "$v" =~ ^[0-9]+$ ]]; then
                lim=$(( v / 1024 / 1024 ))
                if (( lim > 0 && (avail == 0 || lim < avail) )); then avail=$lim; fi
            fi
        fi
    done
    echo "$avail"
}

# ── validation ────────────────────────────────────────────────────────────────
validate_input() {
    local type=$1 value=$2 amount unit
    case $type in
        "number")
            if ! [[ "$value" =~ ^[0-9]{1,7}$ ]] || (( 10#$value < 256 || 10#$value > 1048576 )); then
                print_status "ERROR" "Memory must be between 256 and 1048576 MB"; return 1
            fi ;;
        "cpus")
            if ! [[ "$value" =~ ^[0-9]{1,3}$ ]] || (( 10#$value < 1 || 10#$value > 256 )); then
                print_status "ERROR" "CPU count must be between 1 and 256"; return 1
            fi ;;
        "size")
            if [[ "$value" =~ ^([0-9]{1,18})[Bb]$ ]]; then
                amount=$((10#${BASH_REMATCH[1]}))
                (( amount > 0 )) || { print_status "ERROR" "Byte-sized disk must be greater than zero."; return 1; }
            elif [[ "$value" =~ ^([0-9]{1,8})([GgMm])$ ]]; then
                amount=$((10#${BASH_REMATCH[1]})); unit=${BASH_REMATCH[2]^^}
                if [[ "$unit" == "G" ]]; then
                    (( amount >= 1 && amount <= 16384 )) || { print_status "ERROR" "Disk size must be at most 16384G"; return 1; }
                else
                    (( amount >= 512 && amount <= 16777216 )) || { print_status "ERROR" "M-sized disk must be between 512M and 16777216M"; return 1; }
                fi
            else
                print_status "ERROR" "Must be a size such as 20G or 512M"; return 1
            fi ;;
        "port")
            if ! [[ "$value" =~ ^[0-9]{1,5}$ ]] || (( 10#$value < 23 || 10#$value > 65535 )); then
                print_status "ERROR" "Must be a valid port number (23-65535)"; return 1
            fi ;;
        "name")
            if ! [[ "$value" =~ ^[a-zA-Z0-9_-]{1,64}$ ]]; then
                print_status "ERROR" "VM name can only contain letters, numbers, hyphens, underscores"; return 1
            fi ;;
        "hostname")
            if ! [[ "$value" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
                print_status "ERROR" "Hostname: letters, digits and hyphens only (no underscore, no leading/trailing hyphen)"; return 1
            fi ;;
        "username")
            if ! [[ "$value" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
                print_status "ERROR" "Username must start with letter/underscore, lowercase only"; return 1
            fi ;;
    esac
    return 0
}

# Convert a one-decimal core-equivalent value (e.g. 1.6) to cpulimit percent (160).
cpu_cores_to_percent() {
    local value=$1 max_cpus=$2 whole fraction percent max_percent
    [[ "$value" =~ ^([0-9]{1,3})(\.([0-9]))?$ ]] || return 1
    whole=${BASH_REMATCH[1]}
    fraction=${BASH_REMATCH[3]:-0}
    percent=$((10#$whole * 100 + 10#$fraction * 10))
    max_percent=$((10#$max_cpus * 100))
    (( percent >= 10 && percent <= max_percent )) || return 1
    printf '%s\n' "$percent"
}

disk_size_to_bytes() {
    local size=$1 amount unit
    if [[ "$size" =~ ^([0-9]{1,18})[Bb]$ ]]; then
        amount=$((10#${BASH_REMATCH[1]}))
        (( amount > 0 )) || return 1
        printf '%s\n' "$amount"
        return 0
    fi
    [[ "$size" =~ ^([0-9]{1,8})([GgMm])$ ]] || return 1
    amount=$((10#${BASH_REMATCH[1]}))
    unit=${BASH_REMATCH[2]^^}
    if [[ "$unit" == "G" ]]; then
        printf '%s\n' "$((amount * 1024 * 1024 * 1024))"
    else
        printf '%s\n' "$((amount * 1024 * 1024))"
    fi
}

image_virtual_size_bytes() {
    qemu-img info --output=json "$1" 2>/dev/null |
        sed -nE 's/.*"virtual-size"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | sed -n '1p'
}

# ── lock check ────────────────────────────────────────────────────────────────
# Enumerate QEMU executables, then match NUL-delimited argv to the VM name and disk.
qemu_pid_is_binary() {
    local pid=$1 actual
    actual=$(readlink -- "/proc/$pid/exe" 2>/dev/null) || return 1
    actual=${actual% (deleted)}
    # The executable may be the previous package version after an in-place QEMU upgrade.
    [[ "${actual##*/}" == "qemu-system-x86_64" ]]
}

qemu_process_ids() {
    local cmdline pid executable
    for cmdline in /proc/[0-9]*/cmdline; do
        [[ -r "$cmdline" ]] || continue
        pid=${cmdline#/proc/}
        pid=${pid%/cmdline}
        executable=""
        IFS= read -r -d '' executable < "$cmdline" || true
        [[ "${executable##*/}" == "qemu-system-x86_64" ]] || continue
        qemu_pid_is_binary "$pid" || continue
        printf '%s\n' "$pid"
    done
}

qemu_pid_uses_image() {
    local pid=$1 img=$2 arg needle="file=$2," cmdline="/proc/$1/cmdline"
    [[ -r "$cmdline" ]] && qemu_pid_is_binary "$pid" || return 1
    while IFS= read -r -d '' arg; do
        [[ "$arg" == "$needle"* || "$arg" == "file=$img" ]] && return 0
    done < "$cmdline"
    return 1
}

qemu_pid_matches_vm() {
    local pid=$1 vm_name=$2 arg previous="" cmdline="/proc/$1/cmdline"
    [[ -r "$cmdline" ]] && qemu_pid_is_binary "$pid" || return 1
    while IFS= read -r -d '' arg; do
        if [[ "$previous" == "-name" && "${arg%%,*}" == "$vm_name" ]]; then return 0; fi
        previous=$arg
    done < "$cmdline"
    return 1
}

image_qemu_pids() {
    local pid
    while IFS= read -r pid; do
        qemu_pid_uses_image "$pid" "$1" && printf '%s\n' "$pid"
    done < <(qemu_process_ids)
}

vm_qemu_pids() {
    local pid vm_name=$1 img_file
    img_file=$(get_config_field "$VM_DIR/$vm_name.conf" IMG_FILE 2>/dev/null || true)
    [[ "$img_file" == "$VM_DIR/$vm_name.img" ]] || return 0
    while IFS= read -r pid; do
        qemu_pid_matches_vm "$pid" "$vm_name" && qemu_pid_uses_image "$pid" "$img_file" && printf '%s\n' "$pid"
    done < <(qemu_process_ids)
}

check_image_lock() {
    local img_file=$1
    local vm_name=$2
    local pid
    while IFS= read -r pid; do
        print_status "WARN" "🔒 Image file $img_file is already in use by another QEMU process"
        print_status "INFO" "🔍 Process ID using the image: $pid"
        if qemu_pid_matches_vm "$pid" "$vm_name" && qemu_pid_uses_image "$pid" "$img_file"; then
            print_status "INFO" "🤔 This appears to be the same VM already running"
            read -rp "$(print_status "INPUT" "🔄 Kill existing process and restart? (y/N): ")" kill_choice
            if [[ "$kill_choice" =~ ^[Yy]$ ]]; then
                if ! terminate_pid "$pid" 10; then
                    print_status "ERROR" "Could not terminate QEMU process $pid; refusing to reuse its image."
                    return 1
                fi
                return 0
            fi
            return 1
        fi
        print_status "ERROR" "🚫 Another QEMU instance is using this image"
        return 1
    done < <(image_qemu_pids "$img_file")

    local lock_file="${img_file}.lock"
    if [[ -f "$lock_file" ]]; then
        print_status "WARN" "🔒 Lock file found: $lock_file"
        if [[ $(find "$lock_file" -mmin +5 2>/dev/null) ]]; then
            print_status "WARN" "⏰ Lock file appears stale (older than 5 minutes)"
            read -rp "$(print_status "INPUT" "🗑️  Remove stale lock file? (y/N): ")" remove_lock
            if [[ "$remove_lock" =~ ^[Yy]$ ]]; then
                rm -f "$lock_file"
                print_status "SUCCESS" "✅ Removed stale lock file"
                return 0
            fi
        fi
        return 1
    fi
    return 0
}

# ── conf helpers ──────────────────────────────────────────────────────────────
config_key_allowed() {
    case "$1" in
        # Accept obsolete fields only so old config files remain readable.
        VM_NAME|OS_TYPE|CODENAME|IMG_URL|HOSTNAME|USERNAME|DISK_SIZE|MEMORY|CPUS|CPU_LIMIT_PERCENT|SSH_PORT|GUI_MODE|PORT_FORWARDS|IMG_FILE|SEED_FILE|CREATED|ACCEL|CPU_MODEL|FIRMWARE|UEFI_VARS_FILE)
            return 0 ;;
        *) return 1 ;;
    esac
}

decode_legacy_config_value() {
    local encoded=$1 decoded="" i ch
    for (( i=0; i<${#encoded}; i++ )); do
        ch=${encoded:i:1}
        if [[ "$ch" == "\\" ]]; then
            (( i + 1 < ${#encoded} )) || return 1
            ((i+=1))
            decoded+=${encoded:i:1}
        else
            [[ "$ch" =~ ^[a-zA-Z0-9_./,:@%+=-]$ ]] || return 1
            decoded+=$ch
        fi
    done
    printf '%s' "$decoded"
}

get_config_field() {
    local file=$1 wanted=$2 first_key first_value line key encoded decoded
    IFS='=' read -r first_key first_value < "$file" || return 1
    if [[ "$first_key" == "FORMAT" ]]; then
        [[ "$first_value" == "base64-v1" ]] || return 1
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" == FORMAT=* ]] && continue
            [[ "$line" == *=* ]] || return 1
            key=${line%%=*}
            encoded=${line#*=}
            [[ "$key" == "$wanted" ]] || continue
            config_key_allowed "$key" || return 1
            [[ "$encoded" =~ ^[A-Za-z0-9+/]*={0,2}$ ]] || return 1
            decoded=$(printf '%s' "$encoded" | base64 --decode 2>/dev/null) || return 1
            printf '%s' "$decoded"
            return 0
        done < "$file"
    else
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" ]] && continue
            [[ "$line" == *=* ]] || return 1
            key=${line%%=*}
            encoded=${line#*=}
            [[ "$key" == "$wanted" ]] || continue
            [[ "$key" == "PASSWORD" ]] && return 1
            config_key_allowed "$key" || return 1
            decode_legacy_config_value "$encoded"
            return $?
        done < "$file"
    fi
    return 1
}

load_vm_config() {
    local vm_name=$1
    local config_file="$VM_DIR/$vm_name.conf"
    local first_key="" first_value="" line key encoded value is_v2=false
    local -A seen=()
    if [[ ! -f "$config_file" || -L "$config_file" ]]; then
        print_status "ERROR" "📂 Configuration for VM '$vm_name' not found"
        return 1
    fi
    validate_input "name" "$vm_name" || return 1
    IFS='=' read -r first_key first_value < "$config_file" || true
    if [[ "$first_key" == "FORMAT" ]]; then
        [[ "$first_value" == "base64-v1" ]] || { print_status "ERROR" "Unsupported VM config format."; return 1; }
        is_v2=true
    fi

    unset VM_NAME OS_TYPE CODENAME IMG_URL HOSTNAME USERNAME PASSWORD \
          DISK_SIZE MEMORY CPUS CPU_LIMIT_PERCENT SSH_PORT \
          IMG_FILE SEED_FILE CREATED ACCEL CPU_MODEL FIRMWARE UEFI_VARS_FILE
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        [[ "$line" == *=* ]] || { print_status "ERROR" "Malformed VM config line."; return 1; }
        key=${line%%=*}
        encoded=${line#*=}
        if [[ "$key" == "FORMAT" && "$is_v2" == "true" ]]; then continue; fi
        # Passwords in legacy files are intentionally ignored; they are never loaded or re-saved.
        if [[ "$key" == "PASSWORD" && "$is_v2" == "false" ]]; then continue; fi
        if ! config_key_allowed "$key" || [[ -n "${seen[$key]:-}" ]]; then
            print_status "ERROR" "Invalid or duplicate field in VM config."
            return 1
        fi
        seen[$key]=1
        if [[ "$key" == GUI_MODE || "$key" == PORT_FORWARDS ]]; then
            continue
        fi
        if [[ "$is_v2" == "true" ]]; then
            [[ "$encoded" =~ ^[A-Za-z0-9+/]*={0,2}$ ]] || { print_status "ERROR" "Malformed VM config value."; return 1; }
            value=$(printf '%s' "$encoded" | base64 --decode 2>/dev/null) || { print_status "ERROR" "Cannot decode VM config value."; return 1; }
        else
            value=$(decode_legacy_config_value "$encoded") || { print_status "ERROR" "Legacy VM config contains unsupported quoting; back up and recreate it."; return 1; }
        fi
        printf -v "$key" '%s' "$value"
    done < "$config_file"

    ACCEL="${ACCEL:-}"
    CPU_MODEL="${CPU_MODEL:-}"
    FIRMWARE="${FIRMWARE:-bios}"
    UEFI_VARS_FILE="${UEFI_VARS_FILE:-}"
    PASSWORD=""

    [[ "${VM_NAME:-}" == "$vm_name" && "${IMG_URL:-}" == https://* ]] || { print_status "ERROR" "VM config identity or image URL is invalid."; return 1; }
    validate_input "hostname" "${HOSTNAME:-}" || return 1
    validate_input "username" "${USERNAME:-}" || return 1
    validate_input "size" "${DISK_SIZE:-}" || return 1
    validate_input "number" "${MEMORY:-}" || return 1
    validate_input "cpus" "${CPUS:-}" || return 1
    local max_cpu_limit=$((10#$CPUS * 100))
    CPU_LIMIT_PERCENT=${CPU_LIMIT_PERCENT:-$max_cpu_limit}
    if ! [[ "$CPU_LIMIT_PERCENT" =~ ^[0-9]{1,5}$ ]] \
       || (( 10#$CPU_LIMIT_PERCENT < 10 || 10#$CPU_LIMIT_PERCENT > max_cpu_limit || 10#$CPU_LIMIT_PERCENT % 10 != 0 )); then
        print_status "ERROR" "CPU limit in VM config must be 10-${max_cpu_limit}% in 10% increments."
        return 1
    fi
    CPU_LIMIT_PERCENT=$((10#$CPU_LIMIT_PERCENT))
    validate_input "port" "${SSH_PORT:-}" || return 1
    SSH_PORT=$((10#$SSH_PORT))
    [[ -z "$ACCEL" || "$ACCEL" == kvm || "$ACCEL" == tcg ]] || { print_status "ERROR" "Invalid accelerator in VM config."; return 1; }
    [[ -z "$CPU_MODEL" || "$CPU_MODEL" == host || "$CPU_MODEL" == max ]] || { print_status "ERROR" "Invalid CPU model in VM config."; return 1; }
    [[ "$FIRMWARE" == bios || "$FIRMWARE" == uefi ]] || { print_status "ERROR" "Invalid firmware in VM config."; return 1; }
    [[ "${IMG_FILE:-}" == "$VM_DIR/$vm_name.img" && "${SEED_FILE:-}" == "$VM_DIR/$vm_name-seed.iso" ]] || { print_status "ERROR" "VM config contains an unexpected file path."; return 1; }
    [[ -z "$UEFI_VARS_FILE" || "$UEFI_VARS_FILE" == "$VM_DIR/$vm_name-vars.fd" ]] || { print_status "ERROR" "VM config contains an unexpected NVRAM path."; return 1; }
    [[ ! -L "$IMG_FILE" && ! -L "$SEED_FILE" && ( -z "$UEFI_VARS_FILE" || ! -L "$UEFI_VARS_FILE" ) ]] || { print_status "ERROR" "VM artifact paths must not be symlinks."; return 1; }
    if [[ "$is_v2" == "false" ]]; then
        print_status "INFO" "Migrating legacy VM config to the safe format; saved passwords are discarded."
        save_vm_config || return 1
    fi
    return 0
}

save_vm_config() {
    local f="$VM_DIR/$VM_NAME.conf" tmp k encoded
    CPU_LIMIT_PERCENT="${CPU_LIMIT_PERCENT:-$((10#$CPUS * 100))}"
    local -a keys=(VM_NAME OS_TYPE CODENAME IMG_URL HOSTNAME USERNAME DISK_SIZE MEMORY CPUS CPU_LIMIT_PERCENT SSH_PORT IMG_FILE SEED_FILE CREATED ACCEL CPU_MODEL FIRMWARE UEFI_VARS_FILE)
    mkdir -p -- "$VM_DIR" || { print_status "ERROR" "Cannot create VM config directory: $VM_DIR"; return 1; }
    tmp=$(mktemp "$VM_DIR/.$VM_NAME.conf.XXXXXX") || { print_status "ERROR" "Cannot create temporary VM config file."; return 1; }
    if ! chmod 600 -- "$tmp" || ! printf 'FORMAT=base64-v1\n' > "$tmp"; then
        rm -f -- "$tmp"
        print_status "ERROR" "Cannot initialize temporary VM config file."
        return 1
    fi
    for k in "${keys[@]}"; do
        encoded=$(printf '%s' "${!k:-}" | base64 | tr -d '\n') || { rm -f -- "$tmp"; return 1; }
        if ! printf '%s=%s\n' "$k" "$encoded" >> "$tmp"; then
            rm -f -- "$tmp"
            print_status "ERROR" "Cannot write VM config field $k."
            return 1
        fi
    done
    if ! mv -f -- "$tmp" "$f"; then
        rm -f -- "$tmp"
        print_status "ERROR" "Cannot replace VM config file: $f"
        return 1
    fi
    print_status "SUCCESS" "💾 Configuration saved to $f"
}

conf_set() {
    local file=$1 key=$2 value=$3 vm_name=${1##*/}
    vm_name=${vm_name%.conf}
    load_vm_config "$vm_name" || return 1
    case "$key" in
        ACCEL) ACCEL=$value ;;
        CPU_MODEL) CPU_MODEL=$value ;;
        *) print_status "ERROR" "Unsupported config field update."; return 1 ;;
    esac
    save_vm_config
}

# ── VM discovery ──────────────────────────────────────────────────────────────
get_vm_list() {
    local f
    for f in "$VM_DIR"/*.conf; do
        [[ -f "$f" ]] || continue
        f=${f##*/}
        echo "${f%.conf}"
    done | sort
}

# wait up to N seconds for a pid to disappear
wait_pid_exit() {
    local pid=$1 secs=$2 i
    for (( i = 0; i < secs * 2; i++ )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.5
    done
    return 1
}

terminate_pid() {
    local pid=$1 secs=${2:-5}
    kill -0 "$pid" 2>/dev/null || return 0
    kill -TERM "$pid" 2>/dev/null || true
    if wait_pid_exit "$pid" "$secs"; then return 0; fi
    kill -KILL "$pid" 2>/dev/null || true
    wait_pid_exit "$pid" 5
}

# wait up to N seconds for the VM's qemu process to disappear
wait_vm_exit() {
    local vm_name=$1 secs=$2 i
    for (( i = 0; i < secs * 2; i++ )); do
        is_vm_running "$vm_name" || return 0
        sleep 0.5
    done
    return 1
}

monitor_sock() { echo "$VM_DIR/$1.mon"; }
guest_console_sock() { echo "$VM_DIR/$1.serial.sock"; }

# send one human-monitor command to the VM (socat, else python3)
send_monitor_cmd() {
    local sock=$1 cmd=$2
    [[ -S "$sock" ]] || return 1
    if command -v socat >/dev/null 2>&1; then
        printf '%s\n' "$cmd" | socat - "UNIX-CONNECT:$sock" >/dev/null 2>&1
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$sock" "$cmd" <<'PY' >/dev/null 2>&1
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.settimeout(3)
s.connect(sys.argv[1])
time.sleep(0.3)
s.sendall((sys.argv[2] + "\n").encode())
time.sleep(0.5)
s.close()
PY
    else
        return 1
    fi
}

is_vm_running() {
    [[ -n "$(vm_qemu_pids "$1")" ]]
}

# hard kill: SIGTERM, wait, then SIGKILL
kill_vm_process() {
    local vm_name=$1 pid
    while IFS= read -r pid; do
        if ! terminate_pid "$pid" 5; then
            print_status "ERROR" "Could not stop QEMU process $pid for VM '$vm_name'."
            return 1
        fi
    done < <(vm_qemu_pids "$vm_name")
    if ! wait_vm_exit "$vm_name" 3; then
        print_status "ERROR" "VM '$vm_name' is still running; refusing to continue."
        return 1
    fi
    rm -f -- "$(monitor_sock "$vm_name")" "$(guest_console_sock "$vm_name")" \
        "$(vnc_port_file "$vm_name")" "$(vnc_password_file "$vm_name")"
}

port_listening() {
    local port=$1 out=""
    if command -v ss >/dev/null 2>&1; then
        out=$(ss -tln 2>/dev/null || true)
    elif command -v netstat >/dev/null 2>&1; then
        out=$(netstat -tln 2>/dev/null || true)
    else
        if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then return 0; else return 1; fi
    fi
    # here-string, not a pipe: under pipefail `cmd | grep -q` can fail with SIGPIPE
    grep -qE "[:.]${port}[[:space:]]" <<<"$out"
}

# is this host port used by a listener or another VM's SSH port?
host_port_taken() {
    local port=$1 self=${2:-} f other configured_port
    if port_listening "$port"; then return 0; fi
    for f in "$VM_DIR"/*.conf; do
        [[ -f "$f" ]] || continue
        other=$(basename "$f" .conf)
        [[ "$other" == "$self" ]] && continue
        configured_port=$(get_config_field "$f" SSH_PORT 2>/dev/null || true)
        if [[ "$configured_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$configured_port == 10#$port )); then return 0; fi
    done
    return 1
}

ssh_port_taken() { host_port_taken "$@"; }

vnc_port_file() { echo "$VM_DIR/$1.vnc-port"; }
vnc_password_file() { echo "$VM_DIR/$1.vnc-password"; }

find_free_vnc_port() {
    local vm_name=$1 port
    for (( port = 5900; port < 6000; port++ )); do
        (( port != SSH_PORT )) || continue
        if ! host_port_taken "$port" "$vm_name"; then
            printf '%s\n' "$port"
            return 0
        fi
    done
    print_status "ERROR" "No free VNC port is available in 5900-5999."
    return 1
}

# pick a VM interactively → sets global SELECTED_VM (no subshell, prompts stay visible)
SELECTED_VM=""
select_vm() {
    local -a vms
    mapfile -t vms < <(get_vm_list)

    if (( ${#vms[@]} == 0 )); then
        print_status "ERROR" "No VM configurations found in $VM_DIR"
        return 1
    fi
    if (( ${#vms[@]} == 1 )); then
        SELECTED_VM="${vms[0]}"
        print_status "INFO" "One VM found — auto-selecting: $SELECTED_VM"
        return 0
    fi

    echo
    print_status "INFO" "🌐 Select a VM:"
    local i=1 vm
    for vm in "${vms[@]}"; do
        local status="💤"
        is_vm_running "$vm" && status="🚀"
        printf "  \033[1;36m%d)\033[0m %s %s\n" "$i" "$status" "$vm"
        i=$((i + 1))
    done
    echo

    local choice
    while true; do
        read -rp "$(print_status "INPUT" "Enter number (1-${#vms[@]}): ")" choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#vms[@]} )); then
            SELECTED_VM="${vms[$((choice - 1))]}"
            return 0
        fi
        print_status "ERROR" "Invalid selection. Try again."
    done
}

show_vm_info() {
    local vm_name=$1
    load_vm_config "$vm_name" || return 1
    echo
    print_status "INFO" "📊 VM Information: $vm_name"
    echo "🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹"
    echo "🌍 OS:            $OS_TYPE"
    echo "🏷️  Hostname:      $HOSTNAME"
    echo "👤 Username:      $USERNAME"
    echo "🔌 SSH Port:      $SSH_PORT"
    echo "🧠 Memory:        ${MEMORY} MB"
    echo "⚡ CPUs:          $CPUS"
    echo "💾 Disk:          $DISK_SIZE"
    echo "⚡ Accel:         ${ACCEL:-auto-detect}"
    echo "🧠 CPU Model:     ${CPU_MODEL:-auto-detect}"
    echo "🧩 Firmware:     ${FIRMWARE:-bios}"
    echo "📅 Created:       $CREATED"
    echo "💿 Image File:    $IMG_FILE"
    echo "🌱 Seed File:     $SEED_FILE"
    # non-interactive check (check_image_lock may prompt/kill, so not used here)
    if [[ -n "$(image_qemu_pids "$IMG_FILE")" || -f "${IMG_FILE}.lock" ]]; then
        echo "🔒 Image Status:  Locked (possibly in use)"
    else
        echo "🔓 Image Status:  Unlocked"
    fi
    if is_vm_running "$vm_name"; then
        echo "🚀 Status:        Running"
    else
        echo "💤 Status:        Stopped"
    fi
    echo "🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹🔹"
    echo
    pause
}

# ── ensure image is raw (convert in-place if not) ─────────────────────────────
ensure_raw() {
    local img=$1
    local fmt
    # awk reads all input (no SIGPIPE); `|| true` so a failure is reported below instead of aborting under set -e
    fmt=$(qemu-img info "$img" 2>/dev/null | awk '/^file format:/ {f=$3} END {print f}') || true
    if [[ -z "$fmt" ]]; then
        print_status "ERROR" "❌ Cannot detect image format of $img"
        return 1
    fi
    [[ "$fmt" == "raw" ]] && return 0

    print_status "INFO" "🔄 Image is $fmt — converting to raw (one-time, may take a moment)..."
    local tmp="${img}.raw.tmp"
    if ! qemu-img convert -p -f "$fmt" -O raw "$img" "$tmp"; then
        rm -f "$tmp"
        print_status "ERROR" "❌ Conversion to raw failed (original image kept)"
        return 1
    fi
    mv -f "$tmp" "$img"
    print_status "SUCCESS" "✅ Converted to raw: $img"
}

# ── cloud-init seed ───────────────────────────────────────────────────────────
# build the NoCloud seed (volume label "cidata"): cloud-localds, else genisoimage/mkisofs/xorriso
build_seed_image() {
    local out=$1 ud=$2 md=$3 tmpd mk=""
    if command -v cloud-localds >/dev/null 2>&1; then
        if cloud-localds "$out" "$ud" "$md"; then return 0; fi
        print_status "WARN" "⚠️  cloud-localds failed — trying a plain ISO builder"
    fi
    if   command -v genisoimage >/dev/null 2>&1; then mk="genisoimage"
    elif command -v mkisofs     >/dev/null 2>&1; then mk="mkisofs"
    elif command -v xorriso     >/dev/null 2>&1; then mk="xorriso"
    else
        print_status "ERROR" "❌ No tool to build the seed ISO (need cloud-localds, genisoimage, mkisofs or xorriso)"
        return 1
    fi
    tmpd=$(mktemp -d "$VM_DIR/.seed-build.XXXXXX") || return 1
    cp "$ud" "$tmpd/user-data"
    cp "$md" "$tmpd/meta-data"
    if [[ "$mk" == "xorriso" ]]; then
        xorriso -as mkisofs -quiet -output "$out" -volid cidata -joliet -rock "$tmpd" >/dev/null 2>&1 || { rm -rf "$tmpd"; return 1; }
    else
        "$mk" -quiet -output "$out" -volid cidata -joliet -rock "$tmpd/user-data" "$tmpd/meta-data" >/dev/null 2>&1 || { rm -rf "$tmpd"; return 1; }
    fi
    rm -rf "$tmpd"
    return 0
}

create_seed_iso() {
    local tmpd ud md seed_tmp password_hash password_input=${PASSWORD:-}
    unset PASSWORD
    PASSWORD=""
    [[ -n "$password_input" ]] || { print_status "ERROR" "Password cannot be empty."; return 1; }
    tmpd=$(mktemp -d "$VM_DIR/.seed.XXXXXX") || return 1
    chmod 700 -- "$tmpd"
    ud="$tmpd/user-data"
    md="$tmpd/meta-data"
    seed_tmp="$tmpd/seed.iso"
    password_hash=$(printf '%s' "$password_input" | openssl passwd -6 -stdin | tr -d '\n') || {
        password_input=""
        rm -rf -- "$tmpd"
        print_status "ERROR" "Failed to hash the VM password."
        return 1
    }
    password_input=""
    [[ "$password_hash" =~ ^\$6\$[A-Za-z0-9./$]+$ ]] || { rm -rf -- "$tmpd"; return 1; }

    cat > "$ud" <<EOF
#cloud-config
hostname: $HOSTNAME
ssh_pwauth: true
disable_root: true
packages:
  - sudo
users:
  - name: $USERNAME
    groups: [sudo]
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    shell: /bin/bash
    lock_passwd: false
    passwd: '$password_hash'
chpasswd:
  expire: false
  users:
    - name: $USERNAME
      password: '$password_hash'
      type: hash
runcmd:
  - [systemctl, enable, --now, "serial-getty@ttyS0.service"]
EOF

    cat > "$md" <<EOF
instance-id: iid-$VM_NAME-$(date +%s)
local-hostname: $HOSTNAME
EOF

    if ! build_seed_image "$seed_tmp" "$ud" "$md"; then
        print_status "ERROR" "❌ Failed to create cloud-init seed image"
        rm -rf -- "$tmpd"
        return 1
    fi
    chmod 600 -- "$seed_tmp"
    if ! mv -f -- "$seed_tmp" "$SEED_FILE"; then
        print_status "ERROR" "Cannot safely install the cloud-init seed image."
        rm -rf -- "$tmpd"
        return 1
    fi
    rm -rf -- "$tmpd"
    return 0
}

prompt_vm_password() {
    local prompt=${1:-"VM password (cannot be empty): "}
    unset PASSWORD
    while true; do
        if ! read -rsp "$prompt" PASSWORD; then
            echo
            unset PASSWORD
            PASSWORD=""
            print_status "ERROR" "Password input ended before a non-empty password was entered."
            return 1
        fi
        echo
        if [[ -n "$PASSWORD" ]]; then return 0; fi
        PASSWORD=""
        print_status "ERROR" "Password cannot be empty."
    done
}

# ── create VM ─────────────────────────────────────────────────────────────────
create_new_vm() {
    print_status "INFO" "🆕 Creating a new VM"

    # OS selection (sorted so numbering is stable)
    print_status "INFO" "🌍 Select an OS to set up:"
    local os_options=()
    local i=1 os
    while IFS= read -r os; do
        echo "  $i) $os"
        os_options[$i]="$os"
        i=$((i + 1))
    done < <(printf '%s\n' "${!OS_OPTIONS[@]}" | sort)

    local choice artifact CPU_LIMIT_INPUT cpu_limit_default
    local -a existing_artifacts=()
    while true; do
        read -rp "$(print_status "INPUT" "🎯 Enter your choice (1-${#OS_OPTIONS[@]}): ")" choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#OS_OPTIONS[@]}" ]; then
            os="${os_options[$choice]}"
            IFS='|' read -r OS_TYPE CODENAME IMG_URL \
                DEFAULT_HOSTNAME DEFAULT_USERNAME EXPECTED_CHECKSUM \
                <<< "${OS_OPTIONS[$os]}"
            break
        else
            print_status "ERROR" "❌ Invalid selection. Try again."
        fi
    done

    # VM name
    while true; do
        read -rp "$(print_status "INPUT" "🏷️  Enter VM name (default: $DEFAULT_HOSTNAME): ")" VM_NAME
        VM_NAME="${VM_NAME:-$DEFAULT_HOSTNAME}"
        validate_input "name" "$VM_NAME" || continue
        existing_artifacts=()
        for artifact in "$VM_DIR/$VM_NAME.conf" "$VM_DIR/$VM_NAME.img" \
                        "$VM_DIR/$VM_NAME-seed.iso" "$VM_DIR/$VM_NAME-vars.fd" \
                        "$VM_DIR/$VM_NAME.img.raw.tmp"; do
            [[ -e "$artifact" || -L "$artifact" ]] && existing_artifacts+=("$artifact")
        done
        if (( ${#existing_artifacts[@]} > 0 )); then
            print_status "ERROR" "VM name '$VM_NAME' already has a config or VM artifacts: ${existing_artifacts[*]}"
            print_status "INFO" "Choose another name or inspect/remove these orphaned files manually before retrying."
            continue
        fi
        break
    done

    # hostname
    while true; do
        read -rp "$(print_status "INPUT" "🏠 Enter hostname (default: $VM_NAME): ")" HOSTNAME
        HOSTNAME="${HOSTNAME:-$VM_NAME}"
        validate_input "hostname" "$HOSTNAME" && break
    done

    # username
    while true; do
        read -rp "$(print_status "INPUT" "👤 Enter username (default: $DEFAULT_USERNAME): ")" USERNAME
        USERNAME="${USERNAME:-$DEFAULT_USERNAME}"
        validate_input "username" "$USERNAME" && break
    done

    # The non-empty password is used only for the cloud-init seed and is never saved.
    prompt_vm_password "$(print_status "INPUT" "🔑 Enter password (cannot be empty): ")" || return 1

    while true; do
        read -rp "$(print_status "INPUT" "💾 Disk size (default: 20G): ")" DISK_SIZE
        DISK_SIZE="${DISK_SIZE:-20G}"
        validate_input "size" "$DISK_SIZE" && break
    done
    while true; do
        read -rp "$(print_status "INPUT" "🧠 Memory in MB (default: 2048): ")" MEMORY
        MEMORY="${MEMORY:-2048}"
        validate_input "number" "$MEMORY" && break
    done
    while true; do
        read -rp "$(print_status "INPUT" "⚡ Number of vCPUs (integer, default: 2): ")" CPUS
        CPUS="${CPUS:-2}"
        validate_input "cpus" "$CPUS" && break
    done
    cpu_limit_default="$((10#$CPUS)).0"
    while true; do
        read -rp "$(print_status "INPUT" "⚡ CPU usage cap in core-equivalents, e.g. 1.6 = 160% (default: ${cpu_limit_default}; KVM only): ")" CPU_LIMIT_INPUT
        CPU_LIMIT_INPUT="${CPU_LIMIT_INPUT:-$CPUS}"
        if CPU_LIMIT_PERCENT=$(cpu_cores_to_percent "$CPU_LIMIT_INPUT" "$CPUS"); then break; fi
        print_status "ERROR" "Enter a value from 0.1 to ${cpu_limit_default} with at most one decimal place."
    done

    # SSH port
    while true; do
        read -rp "$(print_status "INPUT" "🔌 SSH Port (default: 2222): ")" SSH_PORT
        SSH_PORT="${SSH_PORT:-2222}"
        validate_input "port" "$SSH_PORT" || continue
        SSH_PORT=$((10#$SSH_PORT))
        if ssh_port_taken "$SSH_PORT"; then
            print_status "ERROR" "🚫 Port $SSH_PORT is already in use (listener or another VM)"
            continue
        fi
        break
    done

    select_accelerator
    select_firmware || return 1

    IMG_FILE="$VM_DIR/$VM_NAME.img"
    SEED_FILE="$VM_DIR/$VM_NAME-seed.iso"
    CREATED="$(date)"

    setup_vm_image || return 1
    save_vm_config
}

# ── setup VM image ────────────────────────────────────────────────────────────
setup_vm_image() {
    if [[ -L "$IMG_FILE" || -L "$SEED_FILE" ]]; then
        print_status "ERROR" "VM image and seed paths must not be symlinks."
        return 1
    fi
    mkdir -p "$VM_DIR"
    print_status "INFO" "📥 Downloading and preparing image..."

    local tmp_dl actual_digest checksum_algorithm expected_digest
    if [[ ! -f "$IMG_FILE" ]]; then
        print_status "INFO" "🌐 Downloading image from $IMG_URL..."
        tmp_dl=$(mktemp "$VM_DIR/.${VM_NAME}.download.XXXXXX") || return 1
        chmod 600 -- "$tmp_dl"
        if ! wget --tries=3 --timeout=30 --progress=bar:force "$IMG_URL" -O "$tmp_dl"; then
            print_status "ERROR" "❌ Failed to download image from $IMG_URL"
            rm -f -- "$tmp_dl"
            return 1
        fi
        if [[ -n "${EXPECTED_CHECKSUM:-}" ]]; then
            IFS=':' read -r checksum_algorithm expected_digest <<< "$EXPECTED_CHECKSUM"
            case "$checksum_algorithm:$expected_digest" in
                sha256:[a-f0-9][a-f0-9]*) [[ "$expected_digest" =~ ^[a-f0-9]{64}$ ]] || checksum_algorithm="" ;;
                sha512:[a-f0-9][a-f0-9]*) [[ "$expected_digest" =~ ^[a-f0-9]{128}$ ]] || checksum_algorithm="" ;;
                *) checksum_algorithm="" ;;
            esac
            if [[ -z "$checksum_algorithm" ]]; then
                print_status "ERROR" "Invalid built-in checksum for the selected image."
                rm -f -- "$tmp_dl"
                return 1
            fi
            actual_digest=$("${checksum_algorithm}sum" -- "$tmp_dl") || { rm -f -- "$tmp_dl"; return 1; }
            actual_digest=${actual_digest%% *}
            if [[ "$actual_digest" != "$expected_digest" ]]; then
                print_status "ERROR" "Downloaded image checksum does not match the pinned upstream digest; the file was discarded."
                rm -f -- "$tmp_dl"
                return 1
            fi
            print_status "SUCCESS" "Verified downloaded image ${checksum_algorithm^^}."
        fi
        mv -- "$tmp_dl" "$IMG_FILE"
    else
        print_status "INFO" "✅ Image file already exists. Skipping download."
    fi

    chmod 600 -- "$IMG_FILE"

    # convert to raw in-place
    ensure_raw "$IMG_FILE" || return 1

    # resize only after comparing virtual size; never shrink a disk silently.
    local target_size current_size
    target_size=$(disk_size_to_bytes "$DISK_SIZE") || return 1
    current_size=$(image_virtual_size_bytes "$IMG_FILE") || current_size=""
    if ! [[ "$current_size" =~ ^[0-9]+$ ]]; then
        print_status "ERROR" "Cannot read the image virtual size; refusing to resize it."
        return 1
    fi
    if (( target_size < current_size )); then
        print_status "ERROR" "Requested disk size $DISK_SIZE is smaller than the image's current virtual size; no resize was made."
        return 1
    fi
    if ! qemu-img resize -f raw "$IMG_FILE" "$DISK_SIZE"; then
        print_status "ERROR" "Could not resize image to $DISK_SIZE; no disk reduction was attempted."
        return 1
    fi

    create_seed_iso || return 1

    print_status "SUCCESS" "🎉 VM '$VM_NAME' created successfully."
    print_status "INFO" "Login: username=$USERNAME; password is the one entered during creation."
    print_status "INFO" "🔌 SSH: ssh -p $SSH_PORT $USERNAME@localhost"
}

# ── stop VM ───────────────────────────────────────────────────────────────────
stop_vm() {
    local vm_name=$1
    if ! is_vm_running "$vm_name"; then
        rm -f -- "$(vnc_port_file "$vm_name")" "$(vnc_password_file "$vm_name")"
        print_status "WARN" "⚠️  VM $vm_name is not running"
        return 0
    fi
    print_status "INFO" "🛑 Stopping $vm_name..."
    if send_monitor_cmd "$(monitor_sock "$vm_name")" "system_powerdown"; then
        print_status "INFO" "⏻  Sent ACPI shutdown — waiting up to 30s for the guest to power off..."
        if wait_vm_exit "$vm_name" 30; then
            rm -f -- "$(monitor_sock "$vm_name")" "$(guest_console_sock "$vm_name")" \
                "$(vnc_port_file "$vm_name")" "$(vnc_password_file "$vm_name")"
            print_status "SUCCESS" "✅ VM $vm_name shut down cleanly"
            return 0
        fi
        print_status "WARN" "⚠️  Guest did not power off in time — forcing stop"
    fi
    kill_vm_process "$vm_name" || return 1
    rm -f -- "$(monitor_sock "$vm_name")" "$(guest_console_sock "$vm_name")" \
        "$(vnc_port_file "$vm_name")" "$(vnc_password_file "$vm_name")"
    print_status "SUCCESS" "✅ VM $vm_name stopped"
}

open_guest_console() {
    local vm_name=$1 console_socket rc=0
    load_vm_config "$vm_name" || return 1
    if ! is_vm_running "$vm_name"; then
        print_status "ERROR" "VM '$vm_name' is not running; start it before opening the guest console."
        return 1
    fi
    console_socket=$(guest_console_sock "$vm_name")
    if [[ ! -S "$console_socket" || -L "$console_socket" ]]; then
        print_status "ERROR" "Guest serial console socket is unavailable. Stop and start this VM with the updated manager first."
        return 1
    fi

    print_status "INFO" "Connected to '$vm_name' guest serial console. Press Ctrl+E to disconnect; the VM will keep running."
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import os, select, socket, sys, termios, tty

path = sys.argv[1]
conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    conn.connect(path)
except OSError as exc:
    print(f"Cannot connect to guest console: {exc}", file=sys.stderr)
    sys.exit(1)

stdin_fd = sys.stdin.fileno()
saved = None
try:
    if os.isatty(stdin_fd):
        saved = termios.tcgetattr(stdin_fd)
        tty.setraw(stdin_fd)
    while True:
        readable, _, _ = select.select([stdin_fd, conn], [], [])
        if stdin_fd in readable:
            data = os.read(stdin_fd, 4096)
            if not data or b"\x05" in data:
                break
            conn.sendall(data)
        if conn in readable:
            data = conn.recv(4096)
            if not data:
                break
            os.write(sys.stdout.fileno(), data)
finally:
    if saved is not None:
        termios.tcsetattr(stdin_fd, termios.TCSADRAIN, saved)
    conn.close()
' "$console_socket" || rc=$?
    elif command -v socat >/dev/null 2>&1; then
        socat -,rawer,escape=0x05 "UNIX-CONNECT:$console_socket" || rc=$?
    else
        print_status "ERROR" "Opening the guest console requires python3 or socat."
        return 1
    fi
    (( rc == 0 )) || return "$rc"
    print_status "INFO" "Console disconnected; VM '$vm_name' is still running."
}

show_vnc_connection() {
    local vm_name=$1 port_file password_file vnc_port vnc_password
    load_vm_config "$vm_name" || return 1
    if ! is_vm_running "$vm_name"; then
        print_status "ERROR" "VM '$vm_name' is not running; start it before connecting over VNC."
        return 1
    fi
    port_file=$(vnc_port_file "$vm_name")
    password_file=$(vnc_password_file "$vm_name")
    [[ -f "$port_file" && ! -L "$port_file" && -f "$password_file" && ! -L "$password_file" ]] || {
        print_status "ERROR" "VNC details are unavailable. Stop and start this VM with the updated manager first."
        return 1
    }
    IFS= read -r vnc_port < "$port_file" || return 1
    IFS= read -r vnc_password < "$password_file" || return 1
    [[ "$vnc_port" =~ ^59[0-9]{2}$ && "$vnc_password" =~ ^[a-f0-9]{8}$ ]] || {
        print_status "ERROR" "The saved VNC connection details are invalid."
        return 1
    }
    if ! port_listening "$vnc_port"; then
        print_status "ERROR" "The recorded VNC port is not listening; restart the VM to refresh its VNC endpoint."
        return 1
    fi
    print_status "INFO" "VNC listens on loopback only: vncviewer 127.0.0.1::$vnc_port"
    print_status "INFO" "VNC password: $vnc_password"
    print_status "INFO" "For remote access, create an SSH tunnel to the host forwarding TCP $vnc_port to 127.0.0.1:$vnc_port."
}

LAUNCHED_RUNNER_PID=""

launch_qemu_detached() {
    local use_limit=$1 limit=$2 log_file="$VM_DIR/$VM_NAME.qemu.log"
    local runner_pid attempts=0 pid
    shift 2
    [[ ! -L "$log_file" ]] || { print_status "ERROR" "QEMU log path must not be a symlink: $log_file"; return 1; }
    : >> "$log_file" || { print_status "ERROR" "Cannot write QEMU log: $log_file"; return 1; }
    chmod 600 -- "$log_file" || return 1

    if command -v setsid >/dev/null 2>&1; then
        if [[ "$use_limit" == "true" ]]; then
            nohup setsid cpulimit --limit="$limit" -- "$@" >> "$log_file" 2>&1 </dev/null &
        else
            nohup setsid "$@" >> "$log_file" 2>&1 </dev/null &
        fi
    elif [[ "$use_limit" == "true" ]]; then
        nohup cpulimit --limit="$limit" -- "$@" >> "$log_file" 2>&1 </dev/null &
    else
        nohup "$@" >> "$log_file" 2>&1 </dev/null &
    fi
    runner_pid=$!
    LAUNCHED_RUNNER_PID=$runner_pid

    # Wait up to 30 seconds for QEMU, the monitor socket and guest-console socket.
    # Each half-second poll counts once; do not kill a slow but valid startup too early.
    while (( attempts < 60 )); do
        if [[ -S "$(monitor_sock "$VM_NAME")" ]] \
           && [[ -S "$(guest_console_sock "$VM_NAME")" ]] \
           && [[ -n "$(image_qemu_pids "$IMG_FILE")" ]]; then
            print_status "SUCCESS" "QEMU is running in the background. Closing this terminal will not stop the VM."
            print_status "INFO" "QEMU log: $log_file"
            return 0
        fi
        if ! kill -0 "$runner_pid" 2>/dev/null && [[ -z "$(image_qemu_pids "$IMG_FILE")" ]]; then
            break
        fi
        sleep 0.5
        attempts=$((attempts + 1))
    done

    while IFS= read -r pid; do terminate_pid "$pid" 3 || true; done < <(image_qemu_pids "$IMG_FILE")
    terminate_pid "$runner_pid" 2>/dev/null || true
    rm -f -- "$(monitor_sock "$VM_NAME")" "$(guest_console_sock "$VM_NAME")"
    print_status "ERROR" "QEMU did not become ready; recent log output follows:"
    tail -n 20 -- "$log_file" 2>/dev/null || true
    return 1
}

# ── start VM ──────────────────────────────────────────────────────────────────
start_vm() {
    local vm_name=$1
    load_vm_config "$vm_name" || return 1

    # running guard
    if is_vm_running "$vm_name"; then
        print_status "WARN" "⚠️  VM '$vm_name' is already running"
        read -rp "$(print_status "INPUT" "🔄 Stop and restart? (y/N): ")" restart_choice
        if [[ "$restart_choice" =~ ^[Yy]$ ]]; then
            kill_vm_process "$vm_name" || return 1
        else
            return 1
        fi
    fi

    if ! command -v socat >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        print_status "ERROR" "Starting an authenticated VNC server requires python3 or socat for the QEMU monitor."
        return 1
    fi

    # lock guard
    if ! check_image_lock "$IMG_FILE" "$vm_name"; then
        print_status "ERROR" "🔒 Cannot start VM: Image file is locked by another process"
        read -rp "$(print_status "INPUT" "🔄 Do you want to force kill all QEMU processes using this image? (y/N): ")" force_kill
        if [[ "$force_kill" =~ ^[Yy]$ ]]; then
            local image_pid
            while IFS= read -r image_pid; do
                if ! terminate_pid "$image_pid" 5; then
                    print_status "ERROR" "Could not terminate QEMU process $image_pid; image remains protected."
                    return 1
                fi
            done < <(image_qemu_pids "$IMG_FILE")
            if [[ -n "$(image_qemu_pids "$IMG_FILE")" ]]; then
                print_status "ERROR" "A QEMU process still uses this image; refusing to start another VM."
                return 1
            fi
            rm -f "${IMG_FILE}.lock" 2>/dev/null || true
            print_status "SUCCESS" "✅ Terminated processes using the image"
        else
            return 1
        fi
    fi

    if ssh_port_taken "$SSH_PORT" "$vm_name"; then
        print_status "ERROR" "The configured SSH port is in use; resolve the conflict before starting this VM."
        return 1
    fi

    local vnc_port vnc_display vnc_password vnc_port_path vnc_password_path
    vnc_port=$(find_free_vnc_port "$vm_name") || return 1
    vnc_display=$((vnc_port - 5900))
    vnc_password=$(openssl rand -hex 4) || { print_status "ERROR" "Could not generate a VNC password."; return 1; }
    [[ "$vnc_password" =~ ^[a-f0-9]{8}$ ]] || { print_status "ERROR" "Generated VNC password has an invalid format."; return 1; }
    vnc_port_path=$(vnc_port_file "$vm_name")
    vnc_password_path=$(vnc_password_file "$vm_name")

    # sanity checks
    if [[ ! -f "$IMG_FILE" ]]; then
        print_status "ERROR" "❌ VM image file not found: $IMG_FILE"
        return 1
    fi
    if [[ ! -f "$SEED_FILE" ]]; then
        print_status "WARN" "Seed file is missing. Re-enter the VM password to recreate it."
        prompt_vm_password
        create_seed_iso || return 1
    fi

    # Prefer KVM whenever it is available, even if this VM previously used TCG.
    local accel cpu_model disk_cache aio_mode tcg_threads="${QEMU_TCG_THREADS:-multi}"
    local console_socket
    console_socket=$(guest_console_sock "$vm_name")
    if [[ "$tcg_threads" != "multi" && "$tcg_threads" != "single" ]]; then
        print_status "WARN" "QEMU_TCG_THREADS must be multi or single; using multi by default."
        tcg_threads=multi
    fi

    if kvm_available; then
        accel="kvm"
        cpu_model="host"
        disk_cache="none"
        aio_mode="native"      # native AIO requires O_DIRECT (cache=none)
        print_status "SUCCESS" "🚀 KVM available — hardware-accelerated mode"
    elif [[ "${ACCEL:-}" == "tcg" ]]; then
        accel="tcg"
        cpu_model="max"
        disk_cache="writeback"
        aio_mode="threads"
        print_status "INFO" "🐌 KVM unavailable — using TCG software emulation"
    elif [[ "${ACCEL:-}" == "kvm" ]]; then
        accel="tcg"
        cpu_model="max"
        disk_cache="writeback"
        aio_mode="threads"
        print_status "WARN" "KVM is unavailable now — falling back to TCG software emulation"
    else
        accel="tcg"
        cpu_model="max"
        disk_cache="writeback"
        aio_mode="threads"     # aio=native is rejected with cache=writeback
        print_status "WARN" "🐌 KVM not available — TCG (software) emulation"
    fi

    local machine_type="pc"
    [[ "$accel" == "kvm" ]] && machine_type="q35"
    FIRMWARE="${FIRMWARE:-bios}"
    case "$FIRMWARE" in
        bios) ;;
        uefi)
            machine_type="q35"
            prepare_uefi_nvram || return 1
            ;;
        *)
            print_status "ERROR" "Unsupported firmware setting: $FIRMWARE"
            return 1
            ;;
    esac

    # cache=none needs O_DIRECT — fall back if the filesystem refuses it
    if [[ "$disk_cache" == "none" ]] \
       && ! dd if="$IMG_FILE" of=/dev/null iflag=direct bs=4096 count=1 2>/dev/null; then
        print_status "WARN" "⚠️  Filesystem does not support O_DIRECT — using cache=writeback,aio=threads"
        disk_cache="writeback"
        aio_mode="threads"
    fi

    # warn if the VM asks for more RAM than the host/container can give (OOM-kill = "Killed")
    local host_mb
    host_mb=$(host_mem_limit_mb)
    if (( host_mb > 0 && MEMORY > host_mb )); then
        print_status "WARN" "⚠️  VM wants ${MEMORY}MB but only ~${host_mb}MB is available — QEMU may be killed. Lower MEMORY via Edit."
    fi

    # ensure raw
    ensure_raw "$IMG_FILE" || return 1

    # Persist the selected accelerator and matching CPU model.
    ACCEL=$accel
    CPU_MODEL=$cpu_model
    if ! save_vm_config; then
        print_status "ERROR" "Could not save the selected accelerator and CPU model; refusing to start the VM."
        return 1
    fi
    print_status "INFO" "💾 Patched conf: ACCEL=$accel  CPU_MODEL=$cpu_model"

    # ── build QEMU command ───────────────────────────────────────────────────
    local -a qemu_cmd=(
        qemu-system-x86_64
        -name "$vm_name"
        -m "$MEMORY"
        -smp "$CPUS"
        -machine "type=${machine_type},hpet=off"
        -cpu "$cpu_model"
        -monitor "unix:$(monitor_sock "$vm_name"),server,nowait"
        -chardev "socket,id=serial0,path=${console_socket},server=on,wait=off"
        -serial chardev:serial0
    )

    if [[ "$accel" == "kvm" ]]; then
        qemu_cmd+=( -accel kvm )
    else
        qemu_cmd+=( -accel "tcg,thread=$tcg_threads" )
    fi

    # OVMF needs read-only firmware code plus a writable, per-VM NVRAM copy.
    # q35 and this CODE/VARS layout are used by the linux repo's BIOS/UEFI boot tests.
    if [[ "$FIRMWARE" == "uefi" ]]; then
        qemu_cmd+=(
            -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE_PATH}"
            -drive "if=pflash,format=raw,file=${UEFI_VARS_FILE}"
        )
    fi

    # disks — raw + virtio-blk-pci
    qemu_cmd+=(
        -drive "file=${IMG_FILE},format=raw,if=none,id=hd0,cache=${disk_cache},aio=${aio_mode}"
        -device "virtio-blk-pci,drive=hd0"
        -drive "file=${SEED_FILE},format=raw,if=none,id=cd0,readonly=on"
        -device "virtio-blk-pci,drive=cd0"
    )
    # Let OVMF discover the cloud image's EFI fallback loader itself; BIOS uses QEMU's disk order.
    [[ "$FIRMWARE" == "bios" ]] && qemu_cmd+=( -boot order=c )

    # Keep only SSH access; configurable extra port forwards are unsupported.
    local hostfwd="hostfwd=tcp:${BIND_ADDR}:${SSH_PORT}-:22"
    qemu_cmd+=(
        -device "virtio-net-pci,netdev=net0"
        -netdev "user,id=net0,${hostfwd}"
    )

    # VNC serves the guest display on loopback only; serial I/O stays on its private Unix socket.
    # Create an explicit USB bus before attaching the tablet (pc/q35 may not provide one by default).
    qemu_cmd+=( -vga none -device virtio-gpu-pci -device qemu-xhci,id=xhci \
        -device usb-tablet,bus=xhci.0 \
        -display "vnc=127.0.0.1:${vnc_display},password=on" )

    # shared extras
    qemu_cmd+=(
        -device virtio-balloon-pci
        -object rng-random,filename=/dev/urandom,id=rng0
        -device virtio-rng-pci,rng=rng0
        -rtc base=utc,clock=host
    )

    if [[ "$BIND_ADDR" == "0.0.0.0" ]]; then
        print_status "WARN" "SSH forwarding is exposed on all IPv4 interfaces; use BIND_ADDR=127.0.0.1 to restrict it."
    fi

    # announce
    local cpu_cap_display
    if [[ "$accel" == "kvm" ]]; then
        cpu_cap_display="${CPULIMIT_PERCENT:-$CPU_LIMIT_PERCENT}%"
    else
        cpu_cap_display="not applied by TCG (saved setting ${CPU_LIMIT_PERCENT}%)"
    fi
    echo
    echo "📊 VM: $vm_name | accel: $accel | cpu: $cpu_model | RAM: ${MEMORY}MB | vCPUs: $CPUS | CPU cap: ${cpu_cap_display} | disk: raw+virtio"
    print_status "INFO" "🔌 SSH: ssh -p ${SSH_PORT} ${USERNAME}@localhost"
    print_status "INFO" "🖥️  VNC will listen on 127.0.0.1::$vnc_port; view its password with menu option 9."
    echo

    # fire
    [[ ! -L "$console_socket" ]] || { print_status "ERROR" "Guest console socket path must not be a symlink."; return 1; }
    [[ ! -d "$console_socket" ]] || { print_status "ERROR" "Guest console socket path is a directory."; return 1; }
    [[ ! -L "$vnc_port_path" && ! -L "$vnc_password_path" ]] || { print_status "ERROR" "VNC metadata paths must not be symlinks."; return 1; }
    [[ ! -d "$vnc_port_path" && ! -d "$vnc_password_path" ]] || { print_status "ERROR" "VNC metadata paths must not be directories."; return 1; }
    rm -f -- "$(monitor_sock "$vm_name")" "$console_socket" "$vnc_port_path" "$vnc_password_path"
    local use_cpulimit=false cpu_limit=0
    if [[ "$accel" == "kvm" ]]; then
        use_cpulimit=true
        cpu_limit=${CPULIMIT_PERCENT:-$CPU_LIMIT_PERCENT}
        if ! [[ "$cpu_limit" =~ ^[0-9]{1,6}$ ]] || (( 10#$cpu_limit < 1 || 10#$cpu_limit > 100000 )); then
            print_status "ERROR" "CPULIMIT_PERCENT must be an integer from 1 to 100000."
            return 1
        fi
    fi
    local rc=0
    launch_qemu_detached "$use_cpulimit" "$cpu_limit" "${qemu_cmd[@]}" || rc=$?
    if (( rc != 0 )) && [[ "$accel" == "kvm" ]]; then
        print_status "WARN" "⚠️  QEMU failed to start with KVM — retrying with TCG (software emulation)"
        local -a tcg_cmd=()
        local el prev=""
        for el in "${qemu_cmd[@]}"; do
            [[ "$prev" == "-accel" && "$el" == "kvm" ]] && el="tcg,thread=$tcg_threads"
            [[ "$prev" == "-cpu" && "$el" == "host" ]] && el="max"
            tcg_cmd+=( "$el" )
            prev="$el"
        done
        qemu_cmd=( "${tcg_cmd[@]}" )
        use_cpulimit=false
        accel=tcg
        ACCEL=tcg
        CPU_MODEL=max
        if ! save_vm_config; then
            print_status "ERROR" "Could not save the TCG fallback configuration; refusing to start the VM."
            return 1
        fi
        rm -f "$(monitor_sock "$vm_name")"
        rc=0
        launch_qemu_detached "$use_cpulimit" "$cpu_limit" "${qemu_cmd[@]}" || rc=$?
    fi
    if (( rc != 0 )) && [[ "$accel" == "tcg" && "$tcg_threads" == "multi" ]]; then
        print_status "WARN" "QEMU could not initialize multi-threaded TCG; retrying with single-threaded TCG."
        local -a single_tcg_cmd=()
        local el prev=""
        for el in "${qemu_cmd[@]}"; do
            [[ "$prev" == "-accel" && "$el" == "tcg,thread=multi" ]] && el="tcg,thread=single"
            single_tcg_cmd+=( "$el" )
            prev="$el"
        done
        qemu_cmd=( "${single_tcg_cmd[@]}" )
        tcg_threads=single
        rm -f "$(monitor_sock "$vm_name")"
        rc=0
        launch_qemu_detached "$use_cpulimit" "$cpu_limit" "${qemu_cmd[@]}" || rc=$?
    fi
    if (( rc != 0 )) && [[ "$accel" == "tcg" && "$tcg_threads" == "single" ]]; then
        print_status "WARN" "QEMU does not support the TCG thread property; retrying with its default TCG mode."
        local -a default_tcg_cmd=()
        local el prev=""
        for el in "${qemu_cmd[@]}"; do
            if [[ "$prev" == "-accel" && "$el" == "tcg,thread=single" ]]; then el=tcg; fi
            default_tcg_cmd+=( "$el" )
            prev="$el"
        done
        qemu_cmd=( "${default_tcg_cmd[@]}" )
        tcg_threads=plain
        rm -f "$(monitor_sock "$vm_name")"
        rc=0
        launch_qemu_detached "$use_cpulimit" "$cpu_limit" "${qemu_cmd[@]}" || rc=$?
    fi
    if (( rc != 0 )); then
        print_status "ERROR" "❌ QEMU exited with error (code $rc)"
        rm -f -- "${IMG_FILE}.lock" "$(monitor_sock "$vm_name")" "$vnc_port_path" "$vnc_password_path" 2>/dev/null || true
        return 1
    fi
    if ! port_listening "$vnc_port" || ! send_monitor_cmd "$(monitor_sock "$vm_name")" "set_password vnc $vnc_password"; then
        print_status "ERROR" "VNC did not become ready or its password could not be configured; stopping the VM."
        kill_vm_process "$vm_name" || return 1
        rm -f -- "$vnc_port_path" "$vnc_password_path"
        return 1
    fi
    if ! { printf '%s\n' "$vnc_port" > "$vnc_port_path" &&
          printf '%s\n' "$vnc_password" > "$vnc_password_path" &&
          chmod 600 -- "$vnc_port_path" "$vnc_password_path"; }; then
        print_status "ERROR" "Could not save private VNC connection details; stopping the VM."
        kill_vm_process "$vm_name" || return 1
        rm -f -- "$vnc_port_path" "$vnc_password_path"
        return 1
    fi
    print_status "INFO" "VNC is ready at 127.0.0.1::$vnc_port; choose menu option 9 to view its password."
    print_status "INFO" "VM $vm_name remains active in the background; use Stop from this manager to shut it down."
}

# ── edit VM config ────────────────────────────────────────────────────────────
edit_vm_config() {
    local vm_name=$1
    load_vm_config "$vm_name" || return 1

    local running=false
    if is_vm_running "$vm_name"; then
        running=true
        print_status "WARN" "⚠️  VM is running — changes apply after restart; hostname/user/password need the VM stopped"
    fi

    local choice new
    while true; do
        echo
        print_status "INFO" "✏️  Editing VM: $vm_name"
        echo "  1) Hostname        ($HOSTNAME)"
        echo "  2) Username        ($USERNAME)"
        echo "  3) Password"
        echo "  4) SSH port        ($SSH_PORT)"
        echo "  5) Memory (MB)     ($MEMORY)"
        echo "  6) vCPUs           ($CPUS, integer)"
        echo "  7) CPU usage cap   (${CPU_LIMIT_PERCENT}%, KVM only)"
        echo "  0) Back"
        read -rp "$(print_status "INPUT" "🎯 Choose: ")" choice

        case $choice in
            1)
                if $running; then print_status "ERROR" "❌ Stop the VM first (its cloud-init seed is in use)"; continue; fi
                read -rp "$(print_status "INPUT" "🏠 New hostname: ")" new
                if validate_input "hostname" "$new"; then
                    prompt_vm_password "Password for the regenerated cloud-init seed (cannot be empty): "
                    HOSTNAME="$new"
                    if create_seed_iso; then save_vm_config; else PASSWORD=""; fi
                fi ;;
            2)
                if $running; then print_status "ERROR" "❌ Stop the VM first (its cloud-init seed is in use)"; continue; fi
                read -rp "$(print_status "INPUT" "👤 New username: ")" new
                if validate_input "username" "$new"; then
                    prompt_vm_password "Password for the regenerated cloud-init seed (cannot be empty): "
                    USERNAME="$new"
                    if create_seed_iso; then save_vm_config; else PASSWORD=""; fi
                fi ;;
            3)
                if $running; then print_status "ERROR" "❌ Stop the VM first (its cloud-init seed is in use)"; continue; fi
                read -rsp "$(print_status "INPUT" "🔑 New password (cannot be empty): ")" new; echo
                if [[ -n "$new" ]]; then
                    PASSWORD="$new"
                    new=""
                    if create_seed_iso; then save_vm_config; else PASSWORD=""; fi
                else
                    new=""
                    print_status "ERROR" "Password cannot be empty."
                fi ;;
            4)
                read -rp "$(print_status "INPUT" "🔌 New SSH port: ")" new
                if validate_input "port" "$new"; then
                    new=$((10#$new))
                    if [[ "$new" != "$SSH_PORT" ]] && ssh_port_taken "$new" "$vm_name"; then
                        print_status "ERROR" "🚫 Port $new is already in use (listener or another VM)"
                    else
                        SSH_PORT="$new"; save_vm_config
                    fi
                fi ;;
            5)
                read -rp "$(print_status "INPUT" "🧠 New memory (MB): ")" new
                if validate_input "number" "$new"; then MEMORY="$new"; save_vm_config; fi ;;
            6)
                read -rp "$(print_status "INPUT" "⚡ New CPU count: ")" new
                if validate_input "cpus" "$new"; then
                    CPUS="$new"
                    local max_cpu_limit=$((10#$CPUS * 100))
                    if (( CPU_LIMIT_PERCENT > max_cpu_limit )); then
                        CPU_LIMIT_PERCENT=$max_cpu_limit
                        print_status "WARN" "CPU cap was reduced to ${CPU_LIMIT_PERCENT}% to fit the new vCPU count."
                    fi
                    save_vm_config
                fi ;;
            7)
                local cap_input
                read -rp "$(print_status "INPUT" "⚡ New CPU cap in core-equivalents (e.g. 1.6 = 160%, max ${CPUS}.0): ")" cap_input
                if new_cap=$(cpu_cores_to_percent "$cap_input" "$CPUS"); then
                    CPU_LIMIT_PERCENT=$new_cap
                    save_vm_config
                else
                    print_status "ERROR" "Enter a value from 0.1 to ${CPUS}.0 with at most one decimal place."
                fi ;;
            0) break ;;
            *) print_status "ERROR" "❌ Invalid choice" ;;
        esac
    done
    print_status "INFO" "ℹ️  Hostname/user/password changes are re-applied by cloud-init on next boot (new seed)."
}

# ── resize disk ───────────────────────────────────────────────────────────────
resize_vm_disk() {
    local vm_name=$1
    local new target_size current_size
    load_vm_config "$vm_name" || return 1

    if is_vm_running "$vm_name"; then
        print_status "ERROR" "❌ Stop the VM before resizing its disk"
        return 1
    fi

    print_status "INFO" "💾 Current disk size: $DISK_SIZE"
    while true; do
        read -rp "$(print_status "INPUT" "📈 New disk size (e.g. 40G): ")" new
        validate_input "size" "$new" && break
    done

    target_size=$(disk_size_to_bytes "$new") || return 1
    current_size=$(image_virtual_size_bytes "$IMG_FILE") || current_size=""
    if ! [[ "$current_size" =~ ^[0-9]+$ ]]; then
        print_status "ERROR" "Cannot read the image virtual size; refusing to resize it."
        return 1
    fi
    if (( target_size < current_size )); then
        print_status "ERROR" "Requested size $new is smaller than the current disk; shrinking is not supported."
        return 1
    fi
    if qemu-img resize -f raw "$IMG_FILE" "$new"; then
        DISK_SIZE="$new"
        save_vm_config
        print_status "SUCCESS" "✅ Disk resized to $new (guest grows its filesystem on next boot)"
    else
        print_status "ERROR" "❌ Resize failed — shrinking is not supported (data is untouched)"
        return 1
    fi
}

# ── delete VM ─────────────────────────────────────────────────────────────────
delete_vm() {
    local vm_name=$1
    local pid
    load_vm_config "$vm_name" || return 1

    print_status "WARN" "🗑️  This permanently deletes VM '$vm_name' (disk, seed, config)"
    local confirm
    read -rp "$(print_status "INPUT" "Type the VM name to confirm: ")" confirm
    if [[ "$confirm" != "$vm_name" ]]; then
        print_status "INFO" "↩️  Cancelled"
        return 1
    fi

    if is_vm_running "$vm_name"; then
        stop_vm "$vm_name" || return 1
    fi
    # Image matching also catches a QEMU process that survived a binary upgrade or
    # lost its monitor socket; its listeners disappear when the process exits.
    while IFS= read -r pid; do
        if ! terminate_pid "$pid" 5; then
            print_status "ERROR" "Could not stop QEMU process $pid using this VM disk; refusing to delete its files."
            return 1
        fi
    done < <(image_qemu_pids "$IMG_FILE")
    if [[ -n "$(image_qemu_pids "$IMG_FILE")" ]]; then
        print_status "ERROR" "A QEMU process still uses this VM disk; refusing to delete VM files."
        return 1
    fi
    rm -f -- "$IMG_FILE" "${IMG_FILE}.lock" "$SEED_FILE" "${UEFI_VARS_FILE:-}" \
        "$VM_DIR/$vm_name.qemu.log" "$VM_DIR/$vm_name.serial.log" \
        "$(monitor_sock "$vm_name")" "$(guest_console_sock "$vm_name")" \
        "$(vnc_port_file "$vm_name")" "$(vnc_password_file "$vm_name")" "$VM_DIR/$vm_name.conf"
    print_status "SUCCESS" "✅ VM '$vm_name' deleted"
}

# ── performance ───────────────────────────────────────────────────────────────
show_vm_performance() {
    local vm_name=$1
    load_vm_config "$vm_name" || return 1

    echo
    print_status "INFO" "📈 Performance: $vm_name"
    if is_vm_running "$vm_name"; then
        local pid
        pid=$(vm_qemu_pids "$vm_name" | head -1)
        echo "🔹 QEMU process:"
        ps -p "$pid" -o pid,%cpu,%mem,rss,etime
        echo
    else
        print_status "WARN" "⚠️  VM is not running"
    fi
    echo "🔹 Disk usage (actual / apparent):"
    du -h "$IMG_FILE" | awk '{print "   actual:   " $1}'
    du -h --apparent-size "$IMG_FILE" | awk '{print "   apparent: " $1}'
    echo
    echo "🔹 Host memory:"
    free -h
    echo
}

# ── main menu ─────────────────────────────────────────────────────────────────
main_menu() {
    while true; do
        display_header

        local -a vms
        mapfile -t vms < <(get_vm_list)
        if (( ${#vms[@]} > 0 )); then
            print_status "INFO" "📂 Found ${#vms[@]} VM(s):"
            local i=1 vm
            for vm in "${vms[@]}"; do
                if is_vm_running "$vm"; then
                    printf "  %2d) 🚀 %s\n" "$i" "$vm"
                else
                    printf "  %2d) 💤 %s\n" "$i" "$vm"
                fi
                i=$((i + 1))
            done
            echo
        else
            print_status "INFO" "📭 No VMs yet — create one first"
            echo
        fi

        echo "Main Menu:"
        echo "  1) 🆕 Create a new VM"
        if (( ${#vms[@]} > 0 )); then
            echo "  2) 🚀 Start a VM"
            echo "  3) 🛑 Stop a VM"
            echo "  4) 📊 Show VM info"
            echo "  5) ✏️  Edit VM configuration"
            echo "  6) 🗑️  Delete a VM"
            echo "  7) 📈 Show VM performance"
            echo "  8) 🖥️  Open guest console"
            echo "  9) 🖥️  Show VNC connection"
        fi
        echo "  0) 👋 Exit"
        echo

        local choice
        read -rp "$(print_status "INPUT" "🎯 Enter your choice: ")" choice

        case $choice in
            1) create_new_vm || true; pause ;;
            2) if (( ${#vms[@]} > 0 )) && select_vm; then start_vm "$SELECTED_VM" || true; pause; fi ;;
            3) if (( ${#vms[@]} > 0 )) && select_vm; then stop_vm "$SELECTED_VM" || true; pause; fi ;;
            4) if (( ${#vms[@]} > 0 )) && select_vm; then show_vm_info "$SELECTED_VM" || true; fi ;;
            5) if (( ${#vms[@]} > 0 )) && select_vm; then edit_vm_config "$SELECTED_VM" || true; pause; fi ;;
            6) if (( ${#vms[@]} > 0 )) && select_vm; then delete_vm "$SELECTED_VM" || true; pause; fi ;;
            7) if (( ${#vms[@]} > 0 )) && select_vm; then show_vm_performance "$SELECTED_VM" || true; pause; fi ;;
            8) if (( ${#vms[@]} > 0 )) && select_vm; then open_guest_console "$SELECTED_VM" || true; fi ;;
            9) if (( ${#vms[@]} > 0 )) && select_vm; then show_vnc_connection "$SELECTED_VM" || true; pause; fi ;;
            0) print_status "INFO" "👋 Goodbye!"; exit 0 ;;
            *) print_status "ERROR" "❌ Invalid option"; sleep 1 ;;
        esac
    done
}

# ── main ──────────────────────────────────────────────────────────────────────
main() {
    if ! valid_ipv4_address "$BIND_ADDR"; then
        print_status "ERROR" "BIND_ADDR must be a valid IPv4 address; use 127.0.0.1 or 0.0.0.0."
        exit 1
    fi
    if ! initialize_storage; then
        print_status "ERROR" "Cannot initialize VM storage at ${VM_DIR:-/mnt}."
        exit 1
    fi
    check_dependencies
    main_menu
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
