#!/bin/bash
# minhneko-ghcsvm.sh - Tạo và khởi chạy VM trên GHCS (GitHub Codespaces)
# Repo: VM-Scripts/MinhNeko-Group (thực tế trên GitHub: MinhNeko-Group/VM-Script)
# Cách dùng: sudo bash minhneko-ghcsvm.sh
#   Có thể ghi đè biến qua môi trường, ví dụ:
#   sudo NOVNC_PORT=6080 VNC_PORT=0 bash minhneko-ghcsvm.sh
#
# Luồng chạy:
#   1. apt update + cài package cần thiết (qemu-kvm, cpulimit, python3-pip, ...)
#   2. Mount ổ >500GB vào /mnt (nếu /mnt chưa được mount)
#   3. Chọn OS (Ubuntu 22.04 / 24.04), tải image về /mnt, chuyển QCOW2 -> Raw (disk.img),
#      resize disk lên 450GB
#   4. Cài OVMF và copy firmware vào /mnt
#   5. Chọn cấu hình VM: 1) 2vCPU|7GB|450GB  2) 4vCPU|15GB|450GB
#   6. Tối ưu RAM trên GHCS (best-effort, không làm dừng script nếu lỗi)
#   7. Khởi chạy VM bằng KVM/QEMU (Virtio GPU + card mạng virtio-net-pci)
#   8. Tải/chạy noVNC âm thầm: noVNC port 6080 -> VNC port 5900 (display :0)
#
# Các bug đã fix so với bản nháp:
#   - "-spice port=${SPICE_PORT}" -> thay bằng "-vnc :${VNC_DISPLAY}" (SPICE_PORT -> VNC_PORT)
#   - Bỏ chardev "spicevmc" vì không còn SPICE server (giữ lại sẽ khiến QEMU lỗi khởi động)
#   - "-soundhw hda" đã bị deprecated/removed ở QEMU mới -> "-device intel-hda + hda-duplex"
#   - "-vga virtio" deprecated -> "-vga none" + "-device virtio-gpu-pci" (Virtio GPU)
#   - "-net nic,..." deprecated -> "-device virtio-net-pci,netdev=n0" + "-netdev user,..." (thêm card mạng)
#   - OVMF: Ubuntu 24.04 dùng /usr/share/OVMF/OVMF_CODE.fd + OVMF_VARS.fd,
#     Ubuntu 22.04 dùng /usr/share/ovmf/OVMF.fd -> script tự detect và copy vào /mnt
#   - Mount: bản nháp gắn thêm số "1" một cách mù quáng ("/dev/${partition}1") -> sai với
#     nvme0n1p1 / sdb1 / disk không có partition. Bản fix mount đúng "/dev/$partition".
#   - "sudo cpulimit ... -- sudo kvm -daemonize": cpulimit sẽ bao con QEMU (child) chưa
#     nhưng khi QEMU fork daemonize, PID của cpulimit không còn khớp với PID QEMU ->
#     start QEMU trước (có -pidfile), rồi cpulimit theo PID của QEMU
#   - Thêm "-display none" để QEMU không lỗi trên môi trường headless của GHCS
#   - Bỏ "+svm,+pae,+nx" khỏi -cpu: GHCS dùng Intel (không có SVM) và host đã có sẵn pae/nx
#   - Thêm format=raw/if=virtio cho ổ đĩa, -pidfile và serial log để debug khi VM không lên
#   - Detect định dạng image bằng qemu-img thay vì giả định luôn là qcow2

set -o pipefail

# ---------- Biến cấu hình (có thể ghi đè bằng biến môi trường) ----------
NOVNC_PORT="${NOVNC_PORT:-6080}"   # Port noVNC (mặc định 6080)
VNC_PORT="${VNC_PORT:-0}"          # 0 = display :0 (port 5900). Nếu >= 1000 thì hiểu là port thật, vd 5900
DISK_SIZE_GB="${DISK_SIZE_GB:-450}" # Dung lượng disk VM sau khi resize
VM_UUID="${VM_UUID:-e47ddb84-fb4d-46f9-b531-14bb15156336}"
MNT="/mnt"                          # Mọi thứ đều bỏ vào /mnt
DISK_IMG="$MNT/disk.img"            # File ổ đĩa sau khi đã chuyển sang Raw
QCOW2_TMP="$MNT/disk.qcow2"         # File tải về (qcow2) trước khi convert
OVMF_CODE_DST="$MNT/OVMF_CODE.fd"
OVMF_VARS_DST="$MNT/OVMF_VARS.fd"
OVMF_SINGLE_DST="$MNT/OVMF.fd"
QEMU_PIDFILE="$MNT/qemu.pid"
NOVNC_PIDFILE="$MNT/novnc.pid"
CPULIMIT_PIDFILE="$MNT/cpulimit.pid"

UBUNTU_2204_URL="https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-7.3.0-qemu-20261213/ubuntu-22.04-server-minhneko-cloud-amd64.img"
UBUNTU_2404_URL="https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-7.3.0-qemu-20261213/ubuntu-24.04-server-minhneko-cloud-amd64.img"
NOVNC_VERSION="v1.4.0"
NOVNC_TARBALL_URL="https://github.com/novnc/noVNC/archive/refs/tags/${NOVNC_VERSION}.tar.gz"

# ---------- sudo (nếu đã là root thì không cần sudo) ----------
SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Lỗi: cần sudo để chạy script này. Vui lòng chạy bằng root hoặc cài sudo."
        exit 1
    fi
    SUDO=(sudo)
fi

# Đọc từ terminal kể cả khi script được chạy bằng curl | bash
if { : </dev/tty; } 2>/dev/null; then
    TTY=/dev/tty
else
    TTY=/dev/stdin
fi

# Kiểm tra biến port là số
case "$NOVNC_PORT" in
    ''|*[!0-9]*) echo "Lỗi: NOVNC_PORT phải là số (hiện tại: $NOVNC_PORT)"; exit 1 ;;
esac
case "$VNC_PORT" in
    ''|*[!0-9]*) echo "Lỗi: VNC_PORT phải là số (hiện tại: $VNC_PORT)"; exit 1 ;;
esac
case "$DISK_SIZE_GB" in
    ''|*[!0-9]*) echo "Lỗi: DISK_SIZE_GB phải là số (hiện tại: $DISK_SIZE_GB)"; exit 1 ;;
esac

# Tính VNC display/port thực tế từ VNC_PORT
if [ "$VNC_PORT" -ge 1000 ]; then
    VNC_ACTUAL_PORT="$VNC_PORT"
    VNC_DISPLAY=$((VNC_PORT - 5900))
else
    VNC_DISPLAY="$VNC_PORT"
    VNC_ACTUAL_PORT=$((5900 + VNC_PORT))
fi

if [ "$(uname -m)" != "x86_64" ]; then
    echo "Lỗi: script này cần máy x86_64 (hiện tại: $(uname -m))."
    exit 1
fi

echo "=============================="
echo "  MinhNeko GHCS VM"
echo "  NOVNC_PORT=$NOVNC_PORT | VNC_PORT=$VNC_PORT (display :$VNC_DISPLAY -> port $VNC_ACTUAL_PORT)"
echo "=============================="

# =====================================================================
# 1. Cập nhật hệ thống và cài đặt gói cần thiết
# =====================================================================
install_packages() {
    echo "[1/8] Đang cập nhật hệ thống..."
    "${SUDO[@]}" apt update
    if [ $? -ne 0 ]; then
        echo "Lỗi khi cập nhật hệ thống. Vui lòng kiểm tra lại mạng/apt."
        exit 1
    fi

    echo "[1/8] Đang cài đặt các gói cần thiết..."
    # Giữ nguyên 4 gói gốc của bạn, bổ sung thêm gói cần cho các bước sau:
    # qemu-utils (qemu-img convert/resize), ovmf (firmware UEFI),
    # wget/curl/tar (tải image + noVNC), novnc/websockify (noVNC server),
    # iproute2 (ss kiểm tra port), procps (ps/pkill tối ưu RAM)
    "${SUDO[@]}" apt install -y qemu-kvm qemu-utils ovmf unzip cpulimit python3-pip python3 wget curl tar novnc websockify iproute2 procps
    if [ $? -ne 0 ]; then
        echo "Lỗi khi cập nhật hệ thống và cài đặt các gói cần thiết. Vui lòng kiểm tra lại."
        exit 1
    fi
    echo "[1/8] Cài đặt gói hoàn tất."
}

# =====================================================================
# 2. Mount ổ 500GB vào /mnt
# =====================================================================
# Tìm phân vùng >500GB chưa mount bằng lsblk JSON + python3 (chính xác hơn awk
# vì cột MOUNTPOINT rỗng làm lệch cột của awk). Fallback về cách awk gốc nếu cần.
find_large_unmounted_partition() {
    if command -v python3 >/dev/null 2>&1; then
        lsblk -b -J -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)

parts = []
disks = []

def mounted(d):
    if d.get("mountpoint"):
        return True
    for m in (d.get("mountpoints") or []):
        if m:
            return True
    return False

def walk(devs):
    for d in devs or []:
        try:
            size = int(d.get("size") or 0)
        except Exception:
            size = 0
        name = d.get("name") or ""
        if d.get("type") == "part" and size > 500000000000 and not mounted(d):
            # Ưu tiên partition có sẵn filesystem (fstype), rồi đến dung lượng lớn nhất
            parts.append((0 if d.get("fstype") else 1, -size, name))
        if d.get("type") == "disk" and size > 500000000000:
            disks.append((-size, name))
        walk(d.get("children"))

walk(data.get("blockdevices"))
if parts:
    parts.sort()
    print(parts[0][2])
    sys.exit(0)
if disks:
    disks.sort()
    print(disks[0][1])
    sys.exit(0)
sys.exit(1)
' 2>/dev/null && return 0
    fi

    # Fallback: cách awk như bạn nhập (chỉ dùng khi không có python3/lsblk JSON)
    lsblk -b --output NAME,SIZE,MOUNTPOINT 2>/dev/null | awk '$2 > 500000000000 && $3 == "" {print $1}' | head -n 1
}

mount_large_disk() {
    echo "[2/8] Kiểm tra phân vùng đã được mount vào /mnt..."
    "${SUDO[@]}" mkdir -p "$MNT"

    if mountpoint -q "$MNT" 2>/dev/null || mount | grep -q "on $MNT "; then
        echo "Phân vùng đã được mount vào /mnt. Tiếp tục..."
        return 0
    fi

    echo "Phân vùng chưa được mount. Đang tìm phân vùng lớn hơn 500GB..."
    partition=$(find_large_unmounted_partition)

    if [ -z "$partition" ]; then
        echo "Không tìm thấy phân vùng có dung lượng lớn hơn 500GB chưa được mount. Vui lòng kiểm tra lại."
        echo "Danh sách ổ đĩa hiện tại:"
        lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE || true
        exit 1
    fi

    # Nếu tìm thấy cả ổ đĩa (disk) thì lấy partition đầu tiên bên trong nó.
    # Nếu tìm thấy thẳng partition thì dùng thẳng đó, không gắn thêm số "1".
    target_dev="/dev/$partition"
    dev_type=$(lsblk -dn -o TYPE "/dev/$partition" 2>/dev/null || true)
    if [ "$dev_type" = "disk" ]; then
        child_part=$(lsblk -n -o NAME,TYPE "/dev/$partition" 2>/dev/null | awk '$2 == "part" {print $1; exit}')
        if [ -n "$child_part" ]; then
            target_dev="/dev/$child_part"
        fi
    fi

    echo "Đã tìm thấy phân vùng: $target_dev"
    "${SUDO[@]}" mount "$target_dev" "$MNT"
    if [ $? -ne 0 ]; then
        echo "Lỗi khi mount phân vùng $target_dev vào /mnt. Vui lòng kiểm tra lại."
        exit 1
    fi
    echo "Phân vùng $target_dev đã được mount vào /mnt."
}

# Đảm bảo thư mục /mnt ghi/được đọc bởi user đang chạy QEMU (QEMU chạy bằng SUDO ở bước 7,
# nhưng file tải/convert ở các bước trước có thể thuộc user khác -> chmod 777 để tránh lỗi quyền)
ensure_mnt_writable() {
    "${SUDO[@]}" chmod 777 "$MNT" 2>/dev/null || true
}

# =====================================================================
# 3. Chọn hệ điều hành, tải image, chuyển QCOW2 -> Raw, resize 450GB
# =====================================================================
choose_and_download_os() {
    echo "[3/8] Chọn một trong số hệ điều hành dưới đây (tôi sẽ update dần dần những hệ điều hành khác):"
    echo "1. Ubuntu 22.04 LTS"
    echo "2. Ubuntu 24.04 LTS"

    os_choice=""
    while true; do
        read -r -p "Nhập lựa chọn (1/2): " os_choice <"$TTY" || os_choice=""
        case "$os_choice" in
            1|2) break ;;
            *) echo "Lựa chọn không hợp lệ. Vui lòng nhập 1 hoặc 2." ;;
        esac
    done

    case "$os_choice" in
        1)
            echo "Đã chọn Ubuntu 22.04 LTS"
            IMAGE_URL="$UBUNTU_2204_URL"
            ;;
        2)
            echo "Đã chọn Ubuntu 24.04 LTS"
            IMAGE_URL="$UBUNTU_2404_URL"
            ;;
    esac

    # Nếu disk.img đã tồn tại và hợp lệ thì bỏ qua tải + convert (chạy lại script không mất thời gian)
    if [ -f "$DISK_IMG" ] && command -v qemu-img >/dev/null 2>&1; then
        if qemu-img info "$DISK_IMG" >/dev/null 2>&1; then
            disk_bytes=$(stat -c%s "$DISK_IMG" 2>/dev/null || echo 0)
            if [ "$disk_bytes" -gt 1073741824 ]; then
                echo "[3/8] Đã có $DISK_IMG (raw, $(du -h "$DISK_IMG" | cut -f1)). Bỏ qua bước tải và convert."
                echo "      (Xoá $DISK_IMG rồi chạy lại script nếu muốn tải lại image.)"
                resize_disk
                return 0
            fi
        fi
    fi

    echo "[3/8] Đang tải image về $QCOW2_TMP ..."
    echo "      URL: $IMAGE_URL"
    if command -v wget >/dev/null 2>&1; then
        wget -c --show-progress -O "$QCOW2_TMP" "$IMAGE_URL"
    elif command -v curl >/dev/null 2>&1; then
        curl -L -C - --fail -o "$QCOW2_TMP" "$IMAGE_URL"
    else
        echo "Lỗi: không có wget hoặc curl để tải image."
        exit 1
    fi
    if [ $? -ne 0 ] || [ ! -s "$QCOW2_TMP" ]; then
        echo "Lỗi khi tải image. Vui lòng kiểm tra lại mạng và URL."
        exit 1
    fi

    # Nhận dạng định dạng thật bằng qemu-img rồi mới convert
    img_format=$(qemu-img info --output=json "$QCOW2_TMP" 2>/dev/null | grep -o '"format": *"[^"]*"' | head -n 1 | cut -d'"' -f4)
    echo "[3/8] Định dạng image tải về: ${img_format:-không xác định được}"

    echo "[3/8] Đang chuyển QCOW2 sang Raw thành $DISK_IMG ..."
    if [ "$img_format" = "raw" ]; then
        "${SUDO[@]}" mv -f "$QCOW2_TMP" "$DISK_IMG.tmp"
        "${SUDO[@]}" mv -f "$DISK_IMG.tmp" "$DISK_IMG"
    else
        # Mặc định convert theo qcow2; nếu file thực sự không phải qcow2 thì lỗi sẽ hiện rõ ở đây
        "${SUDO[@]}" qemu-img convert -f qcow2 -O raw -p "$QCOW2_TMP" "$DISK_IMG.tmp"
        if [ $? -ne 0 ]; then
            echo "Lỗi khi convert QCOW2 sang Raw. Thông tin image:"
            qemu-img info "$QCOW2_TMP" || true
            exit 1
        fi
        "${SUDO[@]}" mv -f "$DISK_IMG.tmp" "$DISK_IMG"
    fi
    echo "[3/8] Convert hoàn tất: $DISK_IMG ($(du -h "$DISK_IMG" | cut -f1))"

    resize_disk
}

resize_disk() {
    if [ ! -f "$DISK_IMG" ]; then
        return 0
    fi
    cur_size=$(stat -c%s "$DISK_IMG" 2>/dev/null || echo 0)
    target_size=$((DISK_SIZE_GB * 1024 * 1024 * 1024))

    if [ "$cur_size" -lt "$target_size" ]; then
        avail=$(df -PB1 "$MNT" 2>/dev/null | awk 'NR==2 {print $4}')
        if [ -n "$avail" ] && [ "$avail" -lt $((target_size - cur_size)) ]; then
            echo "[3/8] Cảnh báo: dung lượng trống tại /mnt không đủ để mở rộng đầy đủ ${DISK_SIZE_GB}GB."
            echo "      Vẫn mở rộng dạng sparse (chỉ tốn dung lượng khi VM ghi dữ liệu)."
        fi
        echo "[3/8] Đang resize disk lên ${DISK_SIZE_GB}GB..."
        if ! qemu-img resize "$DISK_IMG" "${DISK_SIZE_GB}G" 2>/dev/null; then
            "${SUDO[@]}" truncate -s "${DISK_SIZE_GB}G" "$DISK_IMG" || {
                echo "Lỗi khi resize $DISK_IMG lên ${DISK_SIZE_GB}GB."
                exit 1
            }
        fi
        echo "[3/8] Resize hoàn tất: $DISK_IMG -> ${DISK_SIZE_GB}GB"
    else
        echo "[3/8] Disk đã có dung lượng >= ${DISK_SIZE_GB}GB, không cần resize."
    fi
}

# =====================================================================
# 4. Cài OVMF và copy firmware vào /mnt
# =====================================================================
OVMF_MODE=""   # "split" (CODE/VARS) hoặc "single" (OVMF.fd đơn)
setup_ovmf() {
    echo "[4/8] Đang cài đặt OVMF và copy firmware vào /mnt..."

    code_src=""
    vars_src=""
    single_src=""
    for p in /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/qemu/OVMF_CODE.fd; do
        if [ -f "$p" ]; then code_src="$p"; break; fi
    done
    for p in /usr/share/OVMF/OVMF_VARS.fd /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/qemu/OVMF_VARS.fd; do
        if [ -f "$p" ]; then vars_src="$p"; break; fi
    done
    for p in /usr/share/ovmf/OVMF.fd /usr/share/OVMF/OVMF.fd /usr/share/qemu/OVMF.fd /usr/share/edk2-ovmf/OVMF.fd; do
        if [ -f "$p" ]; then single_src="$p"; break; fi
    done

    if [ -n "$code_src" ] && [ -n "$vars_src" ]; then
        OVMF_MODE="split"
        "${SUDO[@]}" cp -f "$code_src" "$OVMF_CODE_DST"
        # VARS phải là bản ghi được (VM sẽ ghi biến EFI vào đây) -> copy riêng, không dùng chung file gốc
        "${SUDO[@]}" cp -f "$vars_src" "$OVMF_VARS_DST"
        echo "[4/8] OVMF (split): CODE=$code_src -> $OVMF_CODE_DST"
        echo "[4/8] OVMF (split): VARS=$vars_src -> $OVMF_VARS_DST"
    elif [ -n "$single_src" ]; then
        OVMF_MODE="single"
        "${SUDO[@]}" cp -f "$single_src" "$OVMF_SINGLE_DST"
        echo "[4/8] OVMF (single): $single_src -> $OVMF_SINGLE_DST"
    else
        echo "Lỗi: không tìm thấy file OVMF nào trong /usr/share/OVMF, /usr/share/ovmf, /usr/share/qemu."
        echo "     Gói ovmf có thể chưa cài đúng. Chạy: sudo apt install -y ovmf"
        exit 1
    fi
}

# =====================================================================
# 5. Chọn cấu hình VM
# =====================================================================
VM_VCPU=""
VM_CORES=""
VM_RAM=""
choose_vm_spec() {
    echo "[5/8] Chọn cấu hình VM:"
    echo "1. 2vCPU | 7GB RAM | 450GB Disk"
    echo "2. 4vCPU | 15GB RAM | 450GB Disk"

    spec_choice=""
    while true; do
        read -r -p "Nhập lựa chọn (1/2): " spec_choice <"$TTY" || spec_choice=""
        case "$spec_choice" in
            1|2) break ;;
            *) echo "Lựa chọn không hợp lệ. Vui lòng nhập 1 hoặc 2." ;;
        esac
    done

    case "$spec_choice" in
        1)
            VM_VCPU=2; VM_CORES=2; VM_RAM="7G"
            echo "Đã chọn: 2vCPU | 7GB RAM | 450GB Disk"
            ;;
        2)
            VM_VCPU=4; VM_CORES=4; VM_RAM="15G"
            echo "Đã chọn: 4vCPU | 15GB RAM | 450GB Disk"
            ;;
    esac
}

# =====================================================================
# 6. Tối ưu RAM trên GHCS (best-effort: lỗi ở đây không làm dừng script)
# =====================================================================
optimize_ram_ghcs() {
    echo "[6/8] Đang tối ưu RAM trên GHCS (tắt tiến trình không cần thiết, xoá cache)..."

    # Giảm swap & cache pressure (chỉ hiệu lực trên máy ảo/host có sysctl)
    "${SUDO[@]}" sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
    "${SUDO[@]}" sysctl -w vm.vfs_cache_pressure=50 >/dev/null 2>&1 || true

    # Tắt các service không cần thiết nếu có tồn tại (bỏ qua nếu không có systemd)
    for svc in apport.service cups.service bluetooth.service snapd.service packagekit.service unattended-upgrades.service; do
        "${SUDO[@]}" systemctl stop "$svc" >/dev/null 2>&1 || true
        "${SUDO[@]}" systemctl disable "$svc" >/dev/null 2>&1 || true
    done

    # Tắt tiến trình desktop/tiện ích nặng mà GHCS không cần (chỉ khi đang chạy)
    for proc in tracker-miner-fs-3 tracker-extract gnome-software evolution-alarm-notify; do
        pkill -f "$proc" >/dev/null 2>&1 || true
    done

    # Xoá page cache (cần quyền root, bỏ qua nếu không được)
    sync || true
    "${SUDO[@]}" sh -c 'echo 3 > /proc/sys/vm/drop_caches' >/dev/null 2>&1 || true

    echo "[6/8] Tối ưu RAM hoàn tất. RAM hiện tại:"
    free -h || true
}

# =====================================================================
# 7. Khởi chạy VM với KVM (Virtio GPU + card mạng virtio-net-pci)
# =====================================================================
stop_old_processes() {
    for pidfile in "$QEMU_PIDFILE" "$NOVNC_PIDFILE" "$CPULIMIT_PIDFILE"; do
        if [ -f "$pidfile" ]; then
            old_pid=$(cat "$pidfile" 2>/dev/null || true)
            case "$old_pid" in
                ''|*[!0-9]*) continue ;;
            esac
            if kill -0 "$old_pid" >/dev/null 2>&1; then
                echo "[7/8] Đang tắt tiến trình cũ PID $old_pid ($pidfile) để khởi chạy lại sạch..."
                "${SUDO[@]}" kill "$old_pid" >/dev/null 2>&1 || true
                sleep 2
                kill -0 "$old_pid" >/dev/null 2>&1 && "${SUDO[@]}" kill -9 "$old_pid" >/dev/null 2>&1 || true
            fi
            rm -f "$pidfile" || true
        fi
    done
}

start_vm() {
    echo "[7/8] Đang khởi chạy VM...."

    stop_old_processes

    QEMU_BIN=$(command -v qemu-system-x86_64 || command -v kvm || true)
    if [ -z "$QEMU_BIN" ]; then
        echo "Lỗi: không tìm thấy qemu-system-x86_64/kvm. Kiểm tra lại gói qemu-kvm."
        exit 1
    fi

    # Kiểm tra KVM: có /dev/kvm thì dùng host CPU + KVM, không có thì fallback TCG (chậm hơn nhiều)
    if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        ACCEL="kvm"
        # host đã bao gồm pae/nx; +svm chỉ dùng trên AMD có SVM, GHCS (Intel) không có -> bỏ đi để tránh lỗi
        CPU_MODEL="host,+topoext,hv_relaxed,hv_spinlocks=0x1fff,hv-vapic,hv-time,kvm=on"
        echo "[7/8] Phát hiện /dev/kvm -> chạy KVM (accel=$ACCEL, cpu=host)"
    else
        ACCEL="tcg"
        CPU_MODEL="max,+topoext,hv_relaxed,hv_spinlocks=0x1fff,hv-vapic,hv-time"
        echo "[7/8] Cảnh báo: không thấy /dev/kvm (GHCS không có nested virt?) -> fallback TCG, VM sẽ chậm."
    fi

    # Tham số OVMF theo dạng firmware tìm thấy ở bước 4 (đã copy vào /mnt)
    OVMF_ARGS=()
    if [ "$OVMF_MODE" = "split" ]; then
        OVMF_ARGS=(
            -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE_DST"
            -drive if=pflash,format=raw,readonly=off,file="$OVMF_VARS_DST"
        )
    else
        OVMF_ARGS=(
            -drive if=pflash,format=raw,readonly=off,file="$OVMF_SINGLE_DST"
        )
    fi

    echo "Đã khởi động VM thành công, đang chạy noVNC"
    "${SUDO[@]}" "$QEMU_BIN" \
        -daemonize \
        -pidfile "$QEMU_PIDFILE" \
        -name minhneko-ghcsvm \
        -machine "q35,usb=on,accel=$ACCEL" \
        -cpu "$CPU_MODEL" \
        -smp "${VM_VCPU},cores=${VM_CORES}" \
        -m "$VM_RAM" \
        -display none \
        -vga none \
        -device virtio-gpu-pci,max_outputs=1 \
        -device qemu-xhci,id=usb0 \
        -device usb-tablet,bus=usb0.0 \
        -device virtio-balloon-pci \
        -device virtio-serial-pci \
        -device virtio-rng-pci \
        -device virtio-net-pci,netdev=n0 \
        -netdev user,id=n0,hostfwd=tcp::3389-:3389 \
        -boot order=c \
        -drive "file=$DISK_IMG,format=raw,if=virtio,cache=writeback" \
        "${OVMF_ARGS[@]}" \
        -uuid "$VM_UUID" \
        -device intel-hda,id=snd0 \
        -device hda-duplex,bus=snd0.0 \
        -vnc ":$VNC_DISPLAY" \
        -serial "file:$MNT/vm-console.log"

    if [ $? -ne 0 ]; then
        echo "Lỗi: QEMU không khởi động được. Kiểm tra log/kiem tra /dev/kvm và file disk."
        echo "     Thử chạy thủ công để xem lỗi đầy đủ:"
        echo "     $QEMU_BIN -machine q35,usb=on,accel=$ACCEL -cpu $CPU_MODEL -m $VM_RAM -drive file=$DISK_IMG,format=raw,if=virtio -vnc :$VNC_DISPLAY -display none"
        exit 1
    fi

    sleep 2
    VM_PID=""
    [ -f "$QEMU_PIDFILE" ] && VM_PID=$(cat "$QEMU_PIDFILE" 2>/dev/null || true)
    if [ -z "$VM_PID" ] || ! kill -0 "$VM_PID" >/dev/null 2>&1; then
        echo "Lỗi: QEMU đã thoát ngay sau khi khởi động. Xem console log:"
        tail -n 50 "$MNT/vm-console.log" 2>/dev/null || true
        exit 1
    fi
    echo "[7/8] VM đang chạy, PID=$VM_PID (pidfile: $QEMU_PIDFILE)"

    # cpulimit theo PID (bản nháp dùng "cpulimit -- sudo kvm -daemonize" sẽ mất track PID)
    if command -v cpulimit >/dev/null 2>&1; then
        nohup cpulimit -l 80 -p "$VM_PID" -m >"$MNT/cpulimit.log" 2>&1 &
        echo $! >"$CPULIMIT_PIDFILE"
        echo "[7/8] Đã giới hạn CPU cho QEMU bằng cpulimit -l 80 (PID $VM_PID), log: $MNT/cpulimit.log"
    else
        echo "[7/8] Cảnh báo: không có cpulimit, bỏ qua giới hạn CPU."
    fi

    # Đợi VNC port sẵn sàng (tối đa ~10 giây)
    for _ in $(seq 1 20); do
        if command -v ss >/dev/null 2>&1; then
            ss -tln 2>/dev/null | grep -q ":$VNC_ACTUAL_PORT " && break
        else
            break
        fi
        sleep 0.5
    done
    echo "[7/8] VNC đang nghe trên port $VNC_ACTUAL_PORT (display :$VNC_DISPLAY)"
}

# =====================================================================
# 8. Tải noVNC về (nếu chưa có) và chạy âm thầm: 6080 -> 5900
# =====================================================================
start_novnc() {
    echo "[8/8] Đang cài đặt/chạy noVNC âm thầm (port $NOVNC_PORT -> VNC $VNC_ACTUAL_PORT)..."

    NOVNC_WEB_ROOT=""
    if [ -f /usr/share/novnc/vnc.html ]; then
        NOVNC_WEB_ROOT="/usr/share/novnc"
    elif [ -f "$MNT/novnc/vnc.html" ]; then
        NOVNC_WEB_ROOT="$MNT/novnc"
    else
        echo "[8/8] Chưa có noVNC, đang tải từ $NOVNC_TARBALL_URL về $MNT/novnc ..."
        tmp_tgz="$MNT/novnc.tar.gz"
        if command -v wget >/dev/null 2>&1; then
            wget -q --show-progress -O "$tmp_tgz" "$NOVNC_TARBALL_URL" || wget -O "$tmp_tgz" "$NOVNC_TARBALL_URL"
        else
            curl -L --fail -o "$tmp_tgz" "$NOVNC_TARBALL_URL"
        fi
        if [ $? -ne 0 ] || [ ! -s "$tmp_tgz" ]; then
            echo "Lỗi: tải noVNC thất bại. Kiểm tra mạng, hoặc cài gói novnc bằng apt rồi chạy lại."
            exit 1
        fi
        rm -rf "$MNT/novnc" "$MNT/noVNC-${NOVNC_VERSION#v}" 2>/dev/null || true
        tar -xzf "$tmp_tgz" -C "$MNT" || {
            echo "Lỗi: giải nén noVNC thất bại."
            exit 1
        }
        extracted_dir="$MNT/noVNC-${NOVNC_VERSION#v}"
        if [ -d "$extracted_dir" ]; then
            mv "$extracted_dir" "$MNT/novnc"
        fi
        NOVNC_WEB_ROOT="$MNT/novnc"
    fi

    if [ ! -f "$NOVNC_WEB_ROOT/vnc.html" ]; then
        echo "Lỗi: không tìm thấy vnc.html trong $NOVNC_WEB_ROOT"
        exit 1
    fi

    WEBSOCKIFY_BIN=$(command -v websockify || true)
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "[8/8] Chưa có websockify, đang cài bằng pip3..."
        pip3 install --break-system-packages websockify >/dev/null 2>&1 || pip3 install websockify >/dev/null 2>&1 || true
        WEBSOCKIFY_BIN=$(command -v websockify || true)
        if [ -z "$WEBSOCKIFY_BIN" ] && [ -x "$HOME/.local/bin/websockify" ]; then
            WEBSOCKIFY_BIN="$HOME/.local/bin/websockify"
        fi
    fi
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "Lỗi: không cài được websockify (cần để noVNC nối vào VNC port $VNC_ACTUAL_PORT)."
        exit 1
    fi

    # Chạy âm thầm (nền + log ra file), ghi pidfile để dừng lại khi cần
    nohup "$WEBSOCKIFY_BIN" --web "$NOVNC_WEB_ROOT" "$NOVNC_PORT" "127.0.0.1:$VNC_ACTUAL_PORT" >"$MNT/novnc.log" 2>&1 &
    echo $! >"$NOVNC_PIDFILE"
    sleep 1

    NOVNC_PID=$(cat "$NOVNC_PIDFILE" 2>/dev/null || true)
    if [ -z "$NOVNC_PID" ] || ! kill -0 "$NOVNC_PID" >/dev/null 2>&1; then
        echo "Lỗi: noVNC không chạy được. Xem log $MNT/novnc.log:"
        cat "$MNT/novnc.log" 2>/dev/null || true
        exit 1
    fi
    echo "[8/8] noVNC đang chạy âm thầm, PID=$NOVNC_PID, web root: $NOVNC_WEB_ROOT"
    echo "      Log noVNC: $MNT/novnc.log"
}

print_done() {
    echo ""
    echo "=============================="
    echo "  HOÀN TẤT - VM ĐÃ ĐƯỢC KHỞI ĐỘNG"
    echo "=============================="
    echo "  Cấu hình VM : ${VM_VCPU}vCPU | ${VM_RAM} RAM | ${DISK_SIZE_GB}GB Disk ($DISK_IMG)"
    echo "  noVNC       : http://localhost:$NOVNC_PORT/vnc.html   (mở port $NOVNC_PORT trên GHCS nếu cần)"
    echo "  VNC trực tiếp: localhost:$VNC_ACTUAL_PORT (display :$VNC_DISPLAY)"
    echo "  RDP forward : localhost:3389 -> VM:3389 (user-mode networking)"
    echo "  OVMF        : $OVMF_CODE_DST / $OVMF_VARS_DST / $OVMF_SINGLE_DST (mode: $OVMF_MODE)"
    echo "  PID VM      : $(cat "$QEMU_PIDFILE" 2>/dev/null || echo '?') (file $QEMU_PIDFILE)"
    echo "  PID noVNC   : $(cat "$NOVNC_PIDFILE" 2>/dev/null || echo '?') (file $NOVNC_PIDFILE)"
    echo "  Log VM      : $MNT/vm-console.log"
    echo "  Log noVNC   : $MNT/novnc.log"
    echo ""
    echo "  Dừng VM:  sudo kill \$(cat $QEMU_PIDFILE) \$(cat $NOVNC_PIDFILE) 2>/dev/null; sudo kill \$(cat $CPULIMIT_PIDFILE) 2>/dev/null; true"
    echo "=============================="
}

# ---------- Chạy chính ----------
install_packages
mount_large_disk
ensure_mnt_writable
choose_and_download_os
setup_ovmf
choose_vm_spec
optimize_ram_ghcs
start_vm
start_novnc
print_done
