#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
MANAGER_LIB="$SCRIPT_DIR/vm-manager-1.sh"
if [[ ! -r "$MANAGER_LIB" ]]; then
    printf 'ERROR: required companion file is missing: %s\n' "$MANAGER_LIB" >&2
    exit 1
fi
# Reuse the reviewed validation, cloud-image, cloud-init, QEMU and KVM/TCG code.
source "$MANAGER_LIB"

GHCS_VM_CPUS=4
GHCS_VM_MEMORY_MB=14336
GHCS_VM_DISK_SIZE=400G
GHCS_VM_DIR=/mnt/minhneko-vms

require_mount_tools() {
    local missing=() tool
    for tool in lsblk mountpoint findmnt nproc; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if (( ${#missing[@]} > 0 )); then
        print_status "ERROR" "Missing required host/storage tools: ${missing[*]}"
        return 1
    fi
}

ghcs_has_large_disk() {
    lsblk -b -n -r -p -o SIZE,TYPE 2>/dev/null |
        awk '$1 ~ /^[0-9]+$/ && $1 > 500000000000 && ($2 == "disk" || $2 == "part") { found=1 } END { exit !found }'
}

ghcs_memory_capacity_bytes() {
    local total_kb capacity_bytes file limit
    total_kb=$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || true)
    [[ "$total_kb" =~ ^[0-9]+$ ]] || return 1
    capacity_bytes=$((total_kb * 1024))
    for file in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        [[ -r "$file" ]] || continue
        limit=$(cat -- "$file" 2>/dev/null || true)
        if [[ "$limit" =~ ^[0-9]+$ ]] && (( limit > 0 && limit < capacity_bytes )); then
            capacity_bytes=$limit
        fi
    done
    printf '%s\n' "$capacity_bytes"
}

ghcs_kvm_is_usable() {
    [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || return 1
    kvm_device_ready && kvm_available
}

check_ghcs_host() {
    local kernel memory_bytes cpu_count
    local -a failures=()

    if ! ghcs_kvm_is_usable; then
        failures+=("/dev/kvm or hardware KVM is unavailable or not usable")
    fi

    kernel=$(uname -r 2>/dev/null || true)
    if [[ "${kernel,,}" != *azure* ]]; then
        failures+=("kernel release does not contain 'azure' (found: ${kernel:-unknown})")
    fi

    if ! ghcs_has_large_disk; then
        failures+=("no disk or partition larger than 500 GB was found")
    fi

    memory_bytes=$(ghcs_memory_capacity_bytes 2>/dev/null || true)
    if [[ ! "$memory_bytes" =~ ^[0-9]+$ ]] || (( memory_bytes < 16000000000 )); then
        failures+=("available memory capacity is below 16 GB")
    fi

    cpu_count=$(nproc 2>/dev/null || true)
    if [[ ! "$cpu_count" =~ ^[0-9]+$ ]] || (( cpu_count < 4 )); then
        failures+=("fewer than 4 CPU cores are available")
    fi

    if (( ${#failures[@]} > 0 )); then
        print_status "ERROR" "This host did not pass the GHCS environment checks:"
        printf '  - %s\n' "${failures[@]}"
        return 1
    fi
    print_status "SUCCESS" "GHCS checks passed: usable KVM, Azure kernel, >500 GB disk, at least 16 GB RAM and 4 CPU cores."
}

request_host_shutdown() {
    local -a privilege_cmd=()
    print_status "ERROR" "Host is not recognized as GHCS; requesting immediate system shutdown."
    if (( EUID != 0 )); then
        command -v sudo >/dev/null 2>&1 || {
            print_status "ERROR" "Cannot shut down the host: sudo is unavailable."
            return 1
        }
        privilege_cmd=(sudo)
    fi
    if command -v systemctl >/dev/null 2>&1; then
        "${privilege_cmd[@]}" systemctl poweroff && return 0
    fi
    if command -v shutdown >/dev/null 2>&1; then
        "${privilege_cmd[@]}" shutdown -h now && return 0
    fi
    if command -v poweroff >/dev/null 2>&1; then
        "${privilege_cmd[@]}" poweroff && return 0
    fi
    print_status "ERROR" "Could not execute any available system shutdown command."
    return 1
}

mount_data_volume() {
    local threshold=500000000000 source mounted_size mounted_type mounted_fstype mounted_options candidate required_option
    local -a candidates=()
    echo "Checking the data volume mounted at /mnt..."
    if mountpoint -q /mnt; then
        source=$(findmnt -n -o SOURCE --target /mnt 2>/dev/null || true)
        source=${source%%\[*}
        source=$(readlink -f -- "$source" 2>/dev/null || printf '%s' "$source")
        mounted_size=$(lsblk -b -n -d -o SIZE -- "$source" 2>/dev/null | sed -n '1p' || true)
        mounted_type=$(lsblk -n -o TYPE -- "$source" 2>/dev/null | sed -n '1p' || true)
        mounted_fstype=$(findmnt -n -o FSTYPE --target /mnt 2>/dev/null || true)
        mounted_options=$(findmnt -n -o OPTIONS --target /mnt 2>/dev/null || true)
        for required_option in nodev nosuid noexec; do
            case ",$mounted_options," in
                *",$required_option,"*) ;;
                *)
                    print_status "ERROR" "/mnt is missing the required $required_option mount option; remount the data partition with nodev,nosuid,noexec."
                    return 1
                    ;;
            esac
        done
        if [[ "$source" == /dev/* && "$mounted_type" == "part" \
           && "$mounted_fstype" =~ ^(ext2|ext3|ext4|xfs|btrfs)$ \
           && "$mounted_size" =~ ^[0-9]+$ ]] && (( mounted_size > threshold )); then
            echo "Verified a supported data partition larger than 500 GB at /mnt."
        else
            print_status "ERROR" "/mnt is mounted, but it is not a verified supported partition larger than 500 GB. Refusing to use it."
            return 1
        fi
    else
        echo "No volume is mounted at /mnt; searching for one supported, unmounted partition larger than 500 GB..."
        while IFS= read -r candidate; do
            [[ -n "$candidate" ]] && candidates+=("$candidate")
        done < <(
            lsblk -b -n -r -p -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null |
                awk '$2 > 500000000000 && $3 == "part" && $4 ~ /^(ext2|ext3|ext4|xfs|btrfs)$/ && $5 == "" { print $1 }'
        )
        if (( ${#candidates[@]} == 0 )); then
            print_status "ERROR" "No supported unmounted data partition larger than 500 GB was found."
            return 1
        fi
        if (( ${#candidates[@]} != 1 )); then
            print_status "ERROR" "More than one matching partition was found; mount the intended data volume at /mnt manually."
            printf '  %s\n' "${candidates[@]}"
            return 1
        fi
        candidate=${candidates[0]}
        [[ ! -L /mnt && ( ! -e /mnt || -d /mnt ) ]] || {
            print_status "ERROR" "/mnt must be a real directory, not a symlink or file."
            return 1
        }
        if [[ -n "$(find /mnt -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
            print_status "ERROR" "/mnt is not empty and is not mounted; refusing to hide existing data."
            return 1
        fi
        local -a privilege_cmd=()
        if (( EUID != 0 )); then
            command -v sudo >/dev/null 2>&1 || {
                print_status "ERROR" "sudo is required to mount the data volume at /mnt."
                return 1
            }
            privilege_cmd=(sudo)
        fi
        "${privilege_cmd[@]}" mkdir -p -- /mnt || {
            print_status "ERROR" "Could not create /mnt."
            return 1
        }
        local -a mount_cmd=("${privilege_cmd[@]}" mount -o nodev,nosuid,noexec -- "$candidate" /mnt)
        if ! "${mount_cmd[@]}"; then
            print_status "ERROR" "Could not mount $candidate at /mnt."
            return 1
        fi
        mountpoint -q /mnt || {
            print_status "ERROR" "The mount command succeeded but /mnt is not a mountpoint."
            return 1
        }
        mounted_options=$(findmnt -n -o OPTIONS --target /mnt 2>/dev/null || true)
        for required_option in nodev nosuid noexec; do
            case ",$mounted_options," in
                *",$required_option,"*) ;;
                *)
                    print_status "ERROR" "Mounted /mnt is missing the required $required_option option."
                    return 1
                    ;;
            esac
        done
        echo "Mounted $candidate at /mnt."
    fi
}

prepare_data_directory() {
    local owner mode mnt_device vm_device
    [[ ! -L /mnt && -d /mnt ]] || {
        print_status "ERROR" "/mnt is not a real directory."
        return 1
    }
    [[ ! -L "$GHCS_VM_DIR" ]] || {
        print_status "ERROR" "$GHCS_VM_DIR must not be a symlink."
        return 1
    }
    if [[ ! -e "$GHCS_VM_DIR" ]]; then
        if (( EUID == 0 )); then
            mkdir -p -- "$GHCS_VM_DIR" && chmod 700 -- "$GHCS_VM_DIR" || return 1
        else
            command -v sudo >/dev/null 2>&1 || {
                print_status "ERROR" "sudo is required to create VM storage on the mounted volume."
                return 1
            }
            sudo mkdir -p -- "$GHCS_VM_DIR" || return 1
            sudo chown -- "$(id -u):$(id -g)" "$GHCS_VM_DIR" || return 1
            sudo chmod 700 -- "$GHCS_VM_DIR" || return 1
        fi
    fi
    [[ -d "$GHCS_VM_DIR" ]] || {
        print_status "ERROR" "VM storage path exists but is not a directory."
        return 1
    }
    owner=$(stat -c '%u' -- "$GHCS_VM_DIR") || return 1
    [[ "$owner" == "$EUID" ]] || {
        print_status "ERROR" "VM storage must be owned by the current user."
        return 1
    }
    mode=$(stat -c '%a' -- "$GHCS_VM_DIR") || return 1
    (( (8#$mode & 077) == 0 )) || {
        print_status "ERROR" "VM storage is accessible to other users; restrict its permissions to 700."
        return 1
    }
    [[ -w "$GHCS_VM_DIR" ]] || {
        print_status "ERROR" "VM storage is not writable by the current user."
        return 1
    }
    mnt_device=$(stat -c '%d' -- /mnt) || return 1
    vm_device=$(stat -c '%d' -- "$GHCS_VM_DIR") || return 1
    [[ "$mnt_device" == "$vm_device" ]] || {
        print_status "ERROR" "VM storage is on a different filesystem from /mnt; refusing to place VM data outside the verified volume."
        return 1
    }
    VM_DIR=$GHCS_VM_DIR
}

choose_os() {
    local -a os_options=()
    local i=1 os choice
    while IFS= read -r os; do
        printf '  %2d) %s\n' "$i" "$os"
        os_options[$i]=$os
        ((i+=1))
    done < <(printf '%s\n' "${!OS_OPTIONS[@]}" | sort)
    while true; do
        read -rp "Select an OS (1-${#OS_OPTIONS[@]}): " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#OS_OPTIONS[@]} )); then
            os=${os_options[$choice]}
            IFS='|' read -r OS_TYPE CODENAME IMG_URL \
                DEFAULT_HOSTNAME DEFAULT_USERNAME EXPECTED_CHECKSUM <<< "${OS_OPTIONS[$os]}"
            return 0
        fi
        print_status "ERROR" "Choose one of the displayed OS numbers."
    done
}

choose_username() {
    while true; do
        read -rp "VM username (lowercase): " USERNAME
        if validate_input username "$USERNAME"; then return 0; fi
    done
}

choose_ssh_port() {
    local port=2222
    while (( port <= 65535 )); do
        if ! host_port_taken "$port"; then
            SSH_PORT=$port
            return 0
        fi
        ((port+=1))
    done
    print_status "ERROR" "No available SSH forwarding port was found."
    return 1
}

create_ghcs_vm() {
    local os
    echo "Select the operating system for your VM:"
    choose_os || return 1

    VM_NAME=ghcs-vm
    for os in "$VM_DIR/$VM_NAME.conf" "$VM_DIR/$VM_NAME.img" \
              "$VM_DIR/$VM_NAME-seed.iso" "$VM_DIR/$VM_NAME-vars.fd"; do
        if [[ -e "$os" || -L "$os" ]]; then
            print_status "ERROR" "VM artifacts already exist without a discoverable VM config: $os"
            return 1
        fi
    done

    HOSTNAME=$VM_NAME
    choose_username || return 1
    prompt_vm_password "VM password (input is hidden): " || return 1

    DISK_SIZE=$GHCS_VM_DISK_SIZE
    MEMORY=$GHCS_VM_MEMORY_MB
    CPUS=$GHCS_VM_CPUS
    GUI_MODE=false
    PORT_FORWARDS=""
    choose_ssh_port || return 1
    ACCEL=kvm
    CPU_MODEL=host
    if ! kvm_available; then
        ACCEL=tcg
        CPU_MODEL=max
        print_status "WARN" "KVM is unavailable; the VM will use TCG."
    fi
    FIRMWARE=uefi
    IMG_FILE="$VM_DIR/$VM_NAME.img"
    SEED_FILE="$VM_DIR/$VM_NAME-seed.iso"
    UEFI_VARS_FILE="$VM_DIR/$VM_NAME-vars.fd"
    CREATED=$(date)

    # Require OVMF before downloading a potentially large cloud image.
    prepare_uefi_nvram || return 1
    setup_vm_image || return 1
    save_vm_config || return 1
    print_status "SUCCESS" "Created $VM_NAME with UEFI, 4 vCPUs, 14 GiB RAM and a 400 GiB disk."
}

prepare_existing_vm() {
    local vm_name=$1 current_size target_size
    load_vm_config "$vm_name" || return 1
    if is_vm_running "$vm_name"; then
        print_status "INFO" "VM '$vm_name' is already running; leaving it running."
        return 2
    fi
    [[ -f "$IMG_FILE" ]] || {
        print_status "ERROR" "VM disk is missing: $IMG_FILE"
        return 1
    }
    ensure_raw "$IMG_FILE" || return 1
    current_size=$(image_virtual_size_bytes "$IMG_FILE") || current_size=""
    target_size=$(disk_size_to_bytes "$GHCS_VM_DISK_SIZE") || return 1
    [[ "$current_size" =~ ^[0-9]+$ ]] || {
        print_status "ERROR" "Cannot read the existing VM disk size; refusing to resize it."
        return 1
    }
    if (( current_size > target_size )); then
        print_status "ERROR" "Existing disk is larger than 400G; refusing to shrink it."
        return 1
    fi
    if (( current_size < target_size )); then
        qemu-img resize -f raw "$IMG_FILE" "$GHCS_VM_DISK_SIZE" || {
            print_status "ERROR" "Could not expand the existing VM disk to 400G."
            return 1
        }
    fi
    DISK_SIZE=$GHCS_VM_DISK_SIZE
    MEMORY=$GHCS_VM_MEMORY_MB
    CPUS=$GHCS_VM_CPUS
    if [[ "$FIRMWARE" != "uefi" ]]; then
        print_status "WARN" "This existing VM uses its saved $FIRMWARE firmware. New VMs created by this script always use UEFI."
    fi
    save_vm_config || return 1
}

ghcs_main() {
    local -a vms=()
    local vm_name="" prepare_rc
    valid_ipv4_address "$BIND_ADDR" || {
        print_status "ERROR" "BIND_ADDR must be a valid IPv4 address."
        return 1
    }
    if ! check_ghcs_host; then
        request_host_shutdown || true
        return 1
    fi
    require_mount_tools || return 1
    mount_data_volume || return 1
    prepare_data_directory || return 1
    check_dependencies

    mapfile -t vms < <(get_vm_list)
    if (( ${#vms[@]} == 0 )); then
        create_ghcs_vm || return 1
        vm_name=$VM_NAME
    elif (( ${#vms[@]} == 1 )); then
        vm_name=${vms[0]}
        if prepare_existing_vm "$vm_name"; then
            :
        else
            prepare_rc=$?
            (( prepare_rc == 2 )) && return 0
            return "$prepare_rc"
        fi
    else
        for vm_name in "${vms[@]}"; do
            if [[ "$vm_name" == ghcs-vm ]]; then
                print_status "WARN" "Several VM configs exist; using the dedicated ghcs-vm config."
                if prepare_existing_vm "$vm_name"; then
                    break
                else
                    prepare_rc=$?
                    (( prepare_rc == 2 )) && return 0
                    return "$prepare_rc"
                fi
                break
            fi
        done
        if [[ "$vm_name" != ghcs-vm ]]; then
            print_status "ERROR" "Several VM configs exist and none is named ghcs-vm; refusing to choose a VM automatically."
            return 1
        fi
    fi
    start_vm "$vm_name"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    ghcs_main "$@"
fi
