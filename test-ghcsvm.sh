#!/bin/bash
# test-ghcsvm.sh - BẢN TEST: cài Ubuntu bằng ISO trên GHCS (GitHub Codespaces)
#   Đây là biến thể của minhneko-ghcsvm.sh để test luồng cài đặt từ ISO:
#   GHCS dùng CPU AMD (không phải Intel), cả Ubuntu 22.04 lẫn 24.04 đều dùng
#   OVMF (TianoCore) để boot từ CD-ROM ISO, GPU dùng virtio-vga-gl, không còn
#   cpulimit, không còn menu chọn cấu hình VM, và không lạm dụng biến môi trường.
# Repo: VM-Scripts/MinhNeko-Group (thực tế trên GitHub: MinhNeko-Group/VM-Script)
# Cách dùng: chạy trong root shell bằng sudo su rồi chạy script:
#   sudo su
#   bash test-ghcsvm.sh
#   (Nếu chạy trực tiếp bằng user thường, script sẽ tự chuyển sang root bằng
#    sudo su rồi exec lại chính nó một lần duy nhất.)
#
# Luồng chạy:
#   1. apt update + cài package cần thiết (qemu-kvm, python3-pip, ...)
#   2. Mount ổ >500GB vào /mnt (nếu /mnt chưa được mount)
#   3. Chọn Ubuntu 22.04 / 24.04, tải file ISO từ Singapore mirror
#      (mirror.sg.gs) vào /mnt/ubuntu-*.iso, kiểm tra SHA256, tạo sẵn ổ đĩa
#      Raw /mnt/disk.img dung lượng 450GB (đĩa trắng để cài hệ điều hành)
#   4. Cài OVMF và copy firmware vào /mnt (dùng cho cả 22.04 lẫn 24.04)
#   5. Tối ưu RAM trên GHCS (best-effort, không làm dừng script nếu lỗi)
#   6. Khởi chạy VM bằng KVM/QEMU trên CPU AMD: ổ NVMe disk.img + CD-ROM ISO,
#      GPU virtio-vga-gl, card mạng virtio-net-pci, cấu hình cố định
#      15G RAM | 4 Core | 450GB Disk
#   7. Tải/chạy noVNC latest âm thầm: noVNC port 6080 -> VNC port 5900 (display :0)
#
# Sau khi cài xong Ubuntu vào disk.img thì xoá ISO trong /mnt (hoặc chạy lại
# script, ISO sẽ tự được bỏ qua nếu disk.img đã có dữ liệu cài đặt).
#
# noVNC: luôn dùng bản LATEST từ GitHub (tự lấy tag mới nhất qua redirect
#   /releases/latest, fallback v1.7.0 nếu mạng lỗi). Có thể ghim phiên bản bằng
#   biến NOVNC_VERSION (vd NOVNC_VERSION=v1.6.0) hoặc bỏ qua tải lại bằng
#   NOVNC_SKIP_DOWNLOAD=1 (dùng bản đã có trong /mnt/novnc).
#
# Các điểm đã thay đổi so với minhneko-ghcsvm.sh:
#   - GHCS dùng CPU AMD: -cpu host,kvm=on (bỏ các cờ hv_* vốn dành cho Hyper-V/Intel,
#     vốn có thể khiến TianoCore treo khi chạy trên AMD); máy AMD có SVM nên
#     host đã tự mang sẵn tính năng ảo hoá cần thiết
#   - OVMF dùng cho CẢ Ubuntu 22.04 lẫn 24.04 (bỏ nhánh single-file OVMF.fd cũ):
#     luôn copy cặp OVMF_CODE/OVMF_VARS vào /mnt và gắn pflash đúng chuẩn
#   - Sửa lỗi TianoCore bị treo: (1) gắn OVMF_VARS đúng định dạng raw và ghi được,
#     (2) -machine q35,smm=on (OVMF cần SMM), (3) GPU virtio-vga-gl thay cho
#     virtio-gpu-pci (thiếu VGA compatibility nên firmware phải tự dò và dễ treo
#     ở màn hình TianoCore), (4) vẫn giữ -display none + VNC để QEMU không cần
#     backend hiển thị thật trên GHCS headless, (5) bỏ cờ hv_* trên CPU AMD
#   - Bỏ hẳn VGA std và biến VM_GPU: GPU luôn là virtio-vga-gl, không còn lựa chọn
#   - Bỏ cpulimit hoàn toàn (không cài gói, không chạy nền, không pidfile):
#     GHCS đã tự giới hạn tài nguyên, cpulimit chỉ thêm tiến trình thừa
#   - Bỏ menu chọn cấu hình VM và các biến VM_SPEC/VM_DISK_TYPE/DISK_SIZE_GB/
#     FAST_RUN/FORCE_APT: cấu hình cố định 15G RAM | 4 Core | 450GB Disk, ổ đĩa
#     luôn là NVMe, không lạm dụng biến môi trường để tránh cấu hình sai khó hiểu
#   - Chỉ còn 3 biến môi trường thật sự cần: NOVNC_PORT, VNC_PORT, RDP_HOST_PORT
#     (đổi port khi bị trùng) và NOVNC_VERSION/NOVNC_SKIP_DOWNLOAD cho noVNC
#   - Thay cloud-image QCOW2 bằng ISO cài đặt từ Singapore mirror (mirror.sg.gs):
#     Ubuntu 22.04.5-live-server-amd64.iso và 24.04.5-live-server-amd64.iso,
#     có kiểm tra SHA256SUMS chính thức sau khi tải
#   - disk.img giờ là đĩa Raw TRẮNG dung lượng 450GB tạo sẵn bằng qemu-img
#     (không còn bước convert QCOW2 -> Raw): ISO được gắn làm CD-ROM để cài
#     hệ điều hành vào disk.img qua noVNC
#   - Giữ nguyên các phần đã ổn định: root shell bằng sudo su, mount /mnt,
#     chmod 700, dừng tiến trình cũ, kill tiến trình giữ port, noVNC latest,
#     websockify chỉ nghe localhost, kiểm tra tarball noVNC
#
set -o pipefail

# ---------- Quyền root: bắt buộc chạy trong root shell (sudo su) ----------
# Cách chạy đúng: sudo su rồi bash test-ghcsvm.sh (đã là root -> đi tiếp).
# Nếu chạy trực tiếp bằng user thường, script tự chuyển sang root bằng
# `sudo su -c ...` rồi exec lại chính file này (một lần duy nhất, cờ
# MINHNEKO_GHCSVM_ROOTED chống lặp, giữ nguyên các biến cấu hình đã truyền
# qua môi trường như NOVNC_PORT... và mọi đối số dòng lệnh).
if [ "$(id -u)" -ne 0 ]; then
    if [ "${MINHNEKO_GHCSVM_ROOTED:-}" = "1" ]; then
        echo "Lỗi: đã thử chuyển root bằng sudo su nhưng vẫn không phải root. Hãy chạy lại:"
        echo "     sudo su"
        echo "     bash test-ghcsvm.sh"
        exit 1
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Lỗi: cần sudo để chuyển sang root. Hãy chạy bằng root:"
        echo "     sudo su"
        echo "     bash test-ghcsvm.sh"
        exit 1
    fi
    case "$(basename -- "$0")" in
        bash|sh|dash|-)
            echo "Lỗi: không chạy kiểu pipe (curl | bash) được vì script phải tự chuyển sang root bằng sudo su."
            echo "     Hãy tải file test-ghcsvm.sh về máy rồi chạy:"
            echo "     sudo su"
            echo "     bash test-ghcsvm.sh"
            exit 1
            ;;
    esac
    case "$0" in
        /*) _ghcs_script_abs="$0" ;;
        */*) _ghcs_script_abs="$PWD/${0#./}" ;;
        *) _ghcs_script_abs=$(command -v "$0" 2>/dev/null || printf '%s/%s' "$PWD" "$0") ;;
    esac
    if [ ! -f "$_ghcs_script_abs" ]; then
        echo "Lỗi: không xác định được đường dẫn script ($0). Hãy tải file test-ghcsvm.sh về máy rồi chạy:"
        echo "     sudo su"
        echo "     bash test-ghcsvm.sh"
        exit 1
    fi
    _ghcs_root_cmd="MINHNEKO_GHCSVM_ROOTED=1"
    for _ghcs_v in NOVNC_PORT VNC_PORT RDP_HOST_PORT NOVNC_VERSION NOVNC_SKIP_DOWNLOAD; do
        if [ -n "${!_ghcs_v+x}" ]; then
            _ghcs_root_cmd="$_ghcs_root_cmd $_ghcs_v=$(printf '%q' "${!_ghcs_v}")"
        fi
    done
    _ghcs_root_cmd="$_ghcs_root_cmd exec bash $(printf '%q' "$_ghcs_script_abs")"
    for _ghcs_a in "$@"; do
        _ghcs_root_cmd="$_ghcs_root_cmd $(printf '%q' "$_ghcs_a")"
    done
    echo "[*] Script cần chạy bằng root. Đang chuyển sang root shell bằng sudo su..."
    exec sudo su -c "$_ghcs_root_cmd"
fi
export MINHNEKO_GHCSVM_ROOTED=1

# ---------- Biến cấu hình ----------
# Chỉ giữ 3 port có thể phải đổi khi bị trùng trên GHCS; mọi thứ còn lại cố định
# trong script (không lạm dụng biến môi trường). Ví dụ trong root shell:
#   NOVNC_PORT=6081 bash test-ghcsvm.sh
NOVNC_PORT="${NOVNC_PORT:-6080}"   # Port noVNC (mặc định 6080)
VNC_PORT="${VNC_PORT:-0}"          # 0 = display :0 (port 5900). Nếu >= 1000 thì hiểu là port thật, vd 5900
RDP_HOST_PORT="${RDP_HOST_PORT:-3389}" # Port RDP phía host (forward vào VM:3389). Đổi nếu 3389 đã bị chiếm
MNT="/mnt"                          # Mọi thứ đều bỏ vào /mnt
DISK_IMG="$MNT/disk.img"            # Ổ đĩa Raw của VM (450GB, tạo sẵn bằng qemu-img)
ISO_FILE="$MNT/ubuntu.iso"          # File ISO cài đặt (tải từ Singapore mirror)
QEMU_PIDFILE="$MNT/qemu.pid"
NOVNC_PIDFILE="$MNT/novnc.pid"
VM_CONSOLE_LOG="$MNT/vm-console.log"

# Singapore mirror (mirror.sg.gs) - ISO live-server chính thức của Ubuntu.
# Kiểm tra SHA256 sau khi tải bằng đúng giá trị trong SHA256SUMS của mirror.
UBUNTU_2204_ISO_URL="https://mirror.sg.gs/ubuntu-releases/22.04/ubuntu-22.04.5-live-server-amd64.iso"
UBUNTU_2204_ISO_SHA256="9bc6028870aef3f74f4e16b900008179e78b130e6b0b9a140635434a46aa98b0"
UBUNTU_2404_ISO_URL="https://mirror.sg.gs/ubuntu-releases/24.04/ubuntu-24.04.5-live-server-amd64.iso"
UBUNTU_2404_ISO_SHA256="97f3d7ffb032c3eb3b23d2c8be9cc76e60c2c1f2c0146ba5ba9fe01cafae0fd8"
# noVNC LATEST: để trống = tự lấy bản mới nhất từ GitHub khi chạy.
# Ghim phiên bản bằng NOVNC_VERSION=v1.7.0 (hoặc 1.7.0) nếu muốn cố định.
NOVNC_VERSION="${NOVNC_VERSION:-}"
NOVNC_SKIP_DOWNLOAD="${NOVNC_SKIP_DOWNLOAD:-0}"

# Dọn file tạm (giải nén noVNC dở) khi thoát script kể cả Ctrl-C.
# disk.img và ubuntu.iso luôn được giữ lại để chạy tiếp, không bị xoá oan.
cleanup_tmp_files() {
    rm -rf "$MNT/.novnc-extract" 2>/dev/null || true
}
trap cleanup_tmp_files EXIT
trap 'cleanup_tmp_files; exit 130' INT
trap 'cleanup_tmp_files; exit 143' TERM

# ---------- Quyền root ----------
# Script luôn chạy trong root shell (sudo su) nhờ bootstrap ở đầu file:
# nếu tới đây vẫn chưa phải root nghĩa là sudo su thất bại -> dừng ngay thay
# vì chạy nửa vời bằng sudo từng lệnh. Vì vậy SUDO luôn rỗng và các lệnh
# "${SUDO[@]} ..." chạy thẳng bằng root.
SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    echo "Lỗi: script phải chạy trong root shell. Hãy chạy lại bằng:"
    echo "     sudo su"
    echo "     bash test-ghcsvm.sh"
    exit 1
fi

# Kiểm tra tiến trình còn sống qua /proc (kill -0 báo sai với tiến trình của root
# khi người chạy không phải root; script luôn ở root shell sudo su)
pid_alive() {
    [ -n "${1:-}" ] && [ -d "/proc/$1" ]
}

# Chạy lệnh "nhìn tiến trình" (ss/ps/pgrep...): script luôn ở root shell
# (sudo su) nên nhìn thấy mọi PID kể cả của root. Trả output + giữ nguyên mã thoát.
run_priv() {
    # Đã là root (sudo su) nên chạy thẳng; giữ hàm này để các chỗ gọi
    # "nhìn tiến trình của root" không phải sửa logic.
    "$@"
}

# Đọc từ terminal kể cả khi script được chạy bằng curl | bash
if { : </dev/tty; } 2>/dev/null; then
    TTY=/dev/tty
else
    TTY=/dev/stdin
fi

# Kiểm tra biến số/port hợp lệ
check_port_var() {
    local name="$1" val="$2"
    case "$val" in
        ''|*[!0-9]*) echo "Lỗi: $name phải là số (hiện tại: $val)"; exit 1 ;;
    esac
}
check_port_var "NOVNC_PORT" "$NOVNC_PORT"
check_port_var "VNC_PORT" "$VNC_PORT"
check_port_var "RDP_HOST_PORT" "$RDP_HOST_PORT"
if [ "$NOVNC_PORT" -lt 1 ] || [ "$NOVNC_PORT" -gt 65535 ]; then
    echo "Lỗi: NOVNC_PORT phải nằm trong 1..65535 (hiện tại: $NOVNC_PORT)"
    exit 1
fi
if [ "$RDP_HOST_PORT" -lt 1 ] || [ "$RDP_HOST_PORT" -gt 65535 ]; then
    echo "Lỗi: RDP_HOST_PORT phải nằm trong 1..65535 (hiện tại: $RDP_HOST_PORT)"
    exit 1
fi
# noVNC luôn chỉ nghe localhost (127.0.0.1): không còn biến NOVNC_BIND để tránh
# vô tình mở noVNC (không có xác thực) ra toàn bộ mạng.

# Tính VNC display/port thực tế từ VNC_PORT
if [ "$VNC_PORT" -ge 1000 ]; then
    VNC_ACTUAL_PORT="$VNC_PORT"
    VNC_DISPLAY=$((VNC_PORT - 5900))
else
    VNC_DISPLAY="$VNC_PORT"
    VNC_ACTUAL_PORT=$((5900 + VNC_PORT))
fi
if [ "$VNC_ACTUAL_PORT" -lt 5900 ] || [ "$VNC_ACTUAL_PORT" -gt 65535 ]; then
    echo "Lỗi: VNC port tính được ($VNC_ACTUAL_PORT) nằm ngoài 5900..65535. Kiểm tra lại VNC_PORT=$VNC_PORT"
    exit 1
fi
if [ "$NOVNC_PORT" -eq "$VNC_ACTUAL_PORT" ] || [ "$NOVNC_PORT" -eq "$RDP_HOST_PORT" ] || [ "$VNC_ACTUAL_PORT" -eq "$RDP_HOST_PORT" ]; then
    echo "Lỗi: các port NOVNC_PORT=$NOVNC_PORT, VNC=$VNC_ACTUAL_PORT, RDP_HOST_PORT=$RDP_HOST_PORT không được trùng nhau."
    exit 1
fi

# Chuẩn hoá NOVNC_VERSION: thêm tiền tố "v" nếu thiếu (1.7.0 -> v1.7.0)
if [ -n "$NOVNC_VERSION" ]; then
    case "$NOVNC_VERSION" in
        v*) ;;
        *) NOVNC_VERSION="v$NOVNC_VERSION" ;;
    esac
fi

if [ "$(uname -m)" != "x86_64" ]; then
    echo "Lỗi: script này cần máy x86_64 (hiện tại: $(uname -m))."
    exit 1
fi

if [ "$NOVNC_PORT" -lt 1024 ] && [ "$(id -u)" -ne 0 ]; then
    echo "Cảnh báo: NOVNC_PORT=$NOVNC_PORT < 1024 cần quyền root để mở port. Script phải chạy trong root shell (sudo su) hoặc chọn port >= 1024."
fi

echo "=============================="
echo "  MinhNeko GHCS VM"
echo "  NOVNC_PORT=$NOVNC_PORT | VNC_PORT=$VNC_PORT (display :$VNC_DISPLAY -> port $VNC_ACTUAL_PORT) | RDP host=$RDP_HOST_PORT"
echo "  Ổ đĩa VM    : NVMe $DISK_IMG (Raw 450GB) + CD-ROM ISO"
echo "  GPU         : virtio-vga-gl | CPU: host (AMD, KVM)"
echo "  Cấu hình    : 15G RAM | 4 Core | 450GB Disk (cố định, không chọn cấu hình)"
if [ -n "$NOVNC_VERSION" ]; then
    echo "  noVNC       : $NOVNC_VERSION (đã ghim)"
else
    echo "  noVNC       : latest (sẽ tự lấy bản mới nhất từ GitHub)"
fi
echo "=============================="

# =====================================================================
# 1. Cập nhật hệ thống và cài đặt gói cần thiết
# =====================================================================
# Kiểm tra nhanh mọi công cụ cần thiết đã có hay chưa (để bỏ qua apt khi đã đủ)
packages_installed() {
    local cmd="" p="" ovmf_found=0
    for cmd in qemu-system-x86_64 qemu-img python3 pip3 tar websockify ss fuser ps unzip sha256sum; do
        command -v "$cmd" >/dev/null 2>&1 || return 1
    done
    command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 || return 1
    for p in /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/qemu/OVMF_CODE.fd /usr/share/qemu/OVMF.fd; do
        if [ -f "$p" ]; then ovmf_found=1; break; fi
    done
    [ "$ovmf_found" -eq 1 ]
}

install_packages() {
    # Đã đủ package thì bỏ qua apt update/install để vào thẳng các bước sau.
    if packages_installed; then
        echo "[1/7] Package đã đủ, bỏ qua apt update/install."
        return 0
    fi
    echo "[1/7] Đang cập nhật hệ thống..."
    "${SUDO[@]}" apt update
    if [ $? -ne 0 ]; then
        echo "Lỗi khi cập nhật hệ thống. Vui lòng kiểm tra lại mạng/apt."
        exit 1
    fi

    echo "[1/7] Đang cài đặt các gói cần thiết..."
    # qemu-utils (qemu-img tạo disk.img), ovmf (firmware UEFI/TianoCore),
    # wget/curl/tar (tải ISO + noVNC), websockify (noVNC server; gói novnc của apt
    # đã cũ nên không cài nữa - script tải noVNC latest trực tiếp từ GitHub),
    # iproute2 (ss kiểm tra port), psmisc (fuser tìm tiến trình giữ port),
    # procps (ps/pkill tối ưu RAM). Không cài cpulimit theo yêu cầu.
    "${SUDO[@]}" apt install -y qemu-kvm qemu-utils ovmf unzip python3-pip python3 wget curl tar websockify iproute2 psmisc procps coreutils
    if [ $? -ne 0 ]; then
        echo "Lỗi khi cập nhật hệ thống và cài đặt các gói cần thiết. Vui lòng kiểm tra lại."
        exit 1
    fi
    echo "[1/7] Cài đặt gói hoàn tất."
}

# =====================================================================
# 2. Mount ổ 500GB vào /mnt
# =====================================================================
# Tìm phân vùng >500GB chưa mount bằng lsblk JSON + python3 (chính xác hơn awk
# vì cột MOUNTPOINT rỗng làm lệch cột của awk). Fallback về cách awk gốc nếu cần.
find_large_unmounted_partition() {
    if command -v python3 >/dev/null 2>&1; then
        run_priv lsblk -b -J -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE 2>/dev/null | python3 -c '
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
            # Chỉ xét cả ổ đĩa khi chưa partition con nào của nó được mount
            # (tránh chọn nhầm ổ hệ thống đã mount partition ở nơi khác)
            child_mounted = any(
                c.get("mountpoint") or any(c.get("mountpoints") or [])
                for c in (d.get("children") or [])
            )
            if not child_mounted:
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
    run_priv lsblk -b --output NAME,SIZE,MOUNTPOINT 2>/dev/null | awk '$2 > 500000000000 && $3 == "" {print $1}' | head -n 1
}

mount_large_disk() {
    echo "[2/7] Kiểm tra phân vùng đã được mount vào /mnt..."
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
    dev_type=$(run_priv lsblk -dn -o TYPE "/dev/$partition" 2>/dev/null || true)
    if [ "$dev_type" = "disk" ]; then
        child_part=$(run_priv lsblk -n -o NAME,TYPE "/dev/$partition" 2>/dev/null | awk '$2 == "part" {print $1; exit}')
        if [ -n "$child_part" ]; then
            target_dev="/dev/$child_part"
        fi
    fi

    echo "Đã tìm thấy phân vùng: $target_dev"
    "${SUDO[@]}" mount "$target_dev" "$MNT"
    if [ $? -ne 0 ]; then
        echo "Lỗi khi mount phân vùng $target_dev vào /mnt. Vui lòng kiểm tra lại."
        echo "Danh sách ổ đĩa hiện tại:"
        lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE || true
        echo "Gợi ý: phân vùng cần có sẵn filesystem (ext4/xfs/ntfs...). Script không tự format để tránh mất dữ liệu."
        exit 1
    fi
    echo "Phân vùng $target_dev đã được mount vào /mnt."
}

# Đảm bảo /mnt an toàn: script luôn chạy trong root shell (sudo su) nên chỉ
# cần chmod 700 (root đọc/ghi được mọi thứ). Chỉ fallback 777 khi filesystem
# không hỗ trợ chmod, kèm cảnh báo để script vẫn chạy được.
ensure_mnt_writable() {
    chmod 700 "$MNT" 2>/dev/null || true
    if [ ! -w "$MNT" ]; then
        echo "[*] Cảnh báo bảo mật: không đặt được quyền 700 an toàn cho $MNT (filesystem có thể không hỗ trợ chmod)."
        echo "    Đang fallback chmod 777 để script chạy tiếp được trên filesystem này."
        chmod 777 "$MNT" 2>/dev/null || true
    fi
}

# =====================================================================
# 3. Chọn Ubuntu, tải ISO từ Singapore mirror, tạo disk.img Raw 450GB
# =====================================================================
# Đọc định dạng thật của image bằng qemu-img.
# Lỗi "không nhận diện được Raw" thường do qemu-img info bị khoá file
# (Failed to get shared "write" lock) khi file đang được tiến trình khác mở,
# khiến JSON rỗng và hàm cũ trả về chuỗi rỗng dù ruột thật vẫn là raw.
# Cách sửa: thử --force-share trước (đọc được cả khi file đang mở), nếu vẫn
# rỗng thì nhận diện dự phòng bằng magic bytes của qcow2 (4 byte đầu là
# "QFI\xfb" = hex 514649fb): file hợp lệ không có magic qcow2 thì ruột là raw.
detect_image_format() {
    local fmt=""
    fmt=$(qemu-img info --force-share --output=json "$1" 2>/dev/null | grep -o '"format": *"[^"]*"' | head -n 1 | cut -d'"' -f4 || true)
    if [ -z "$fmt" ]; then
        fmt=$(qemu-img info --output=json "$1" 2>/dev/null | grep -o '"format": *"[^"]*"' | head -n 1 | cut -d'"' -f4 || true)
    fi
    if [ -z "$fmt" ] && [ -f "$1" ] && [ -r "$1" ]; then
        local magic=""
        magic=$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')
        if [ -n "$magic" ]; then
            case "$magic" in
                514649fb) fmt="qcow2" ;;
                *) fmt="raw" ;;
            esac
        fi
    fi
    printf '%s' "$fmt"
}

# Tải file về đúng tên đích, có resume khi tải dở.
# resume=1: tải nối vào file đang có (wget -c / curl -C -).
# resume=0: xoá file cũ rồi tải sạch từ đầu.
download_file() {
    local url="$1" dest="$2" resume="${3:-0}"
    local dl_rc=0

    echo "[3/7] Đang tải file về $dest ..."
    echo "      URL: $url"
    # Bảo mật: chỉ tải từ https, tránh bị MITM chèn file giả qua http thuần
    case "$url" in
        https://*) ;;
        *) echo "Lỗi bảo mật: chỉ cho phép tải qua https (URL hiện tại: $url)"; return 1 ;;
    esac

    if [ "$resume" != "1" ]; then
        rm -f "$dest" || true
    fi

    if command -v wget >/dev/null 2>&1; then
        if [ "$resume" = "1" ]; then
            wget -c --tries=3 --waitretry=2 --timeout=30 --show-progress -O "$dest" "$url"
        else
            wget --tries=3 --waitretry=2 --timeout=30 --show-progress -O "$dest" "$url"
        fi
        dl_rc=$?
    elif command -v curl >/dev/null 2>&1; then
        if [ "$resume" = "1" ]; then
            curl -L -C - --fail -o "$dest" "$url"
        else
            curl -L --fail -o "$dest" "$url"
        fi
        dl_rc=$?
    else
        echo "Lỗi: không có wget hoặc curl để tải file."
        return 1
    fi

    if [ $dl_rc -ne 0 ] || [ ! -s "$dest" ]; then
        echo "Lỗi khi tải file. Vui lòng kiểm tra lại mạng và URL."
        return 1
    fi
    return 0
}

# Kiểm tra SHA256 của ISO đúng với giá trị chính thức trên Singapore mirror.
iso_sha256_ok() {
    local expected="$1" actual=""
    actual=$(sha256sum "$ISO_FILE" 2>/dev/null | awk '{print $1}')
    [ "$actual" = "$expected" ]
}

# Tải ISO đã chọn (nếu chưa có hoặc sai SHA256 thì tải lại từ đầu), kiểm tra
# SHA256; nếu tải nối vẫn sai thì xoá và tải sạch một lần nữa.
ensure_iso_downloaded() {
    local url="$1" sha="$2"

    if [ -f "$ISO_FILE" ] && [ -s "$ISO_FILE" ] && iso_sha256_ok "$sha"; then
        echo "[3/7] Đã có $ISO_FILE đúng SHA256, bỏ qua tải ISO."
        return 0
    fi

    if [ -f "$ISO_FILE" ] && [ -s "$ISO_FILE" ]; then
        echo "[3/7] ISO hiện có không đúng SHA256 (có thể tải dở hoặc khác phiên bản), đang tải bổ sung/tải lại..."
        if download_file "$url" "$ISO_FILE" 1 && iso_sha256_ok "$sha"; then
            echo "[3/7] ISO đã hoàn chỉnh, SHA256 khớp."
            return 0
        fi
        echo "[3/7] Tải bổ sung vẫn không khớp SHA256, xoá file cũ và tải lại từ đầu..."
        rm -f "$ISO_FILE" || true
    fi

    download_file "$url" "$ISO_FILE" 0 || return 1
    if ! iso_sha256_ok "$sha"; then
        echo "Lỗi: SHA256 của ISO không khớp với giá trị chính thức trên Singapore mirror. Đã xoá file hỏng, hãy chạy lại script."
        rm -f "$ISO_FILE" || true
        return 1
    fi
    echo "[3/7] Tải ISO hoàn tất, SHA256 khớp với Singapore mirror."
    chmod 644 "$ISO_FILE" 2>/dev/null || true
    return 0
}

# Tạo ổ đĩa Raw /mnt/disk.img dung lượng 450GB bằng qemu-img.
# Chỉ tạo khi chưa có disk.img; disk.img đã có (đã cài Ubuntu ở lần chạy trước)
# thì giữ nguyên tuyệt đối, không ghi đè dữ liệu đã cài.
ensure_disk_img() {
    if [ -f "$DISK_IMG" ]; then
        if [ "$(detect_image_format "$DISK_IMG")" = "raw" ]; then
            echo "[3/7] Đã có $DISK_IMG (Raw, $(stat -c%s "$DISK_IMG" 2>/dev/null || echo 0) bytes), giữ nguyên không tạo lại."
            return 0
        fi
        echo "Lỗi: $DISK_IMG đã tồn tại nhưng không phải Raw (định dạng: $(detect_image_format "$DISK_IMG" || echo không xác định))."
        echo "     Hãy kiểm tra file này trước khi chạy lại; script không tự xoá/ghi đè ổ đĩa đã có."
        exit 1
    fi

    echo "[3/7] Đang tạo ổ đĩa Raw $DISK_IMG (450GB) bằng qemu-img..."
    if ! qemu-img create -f raw "$DISK_IMG" 450G; then
        echo "Lỗi khi tạo $DISK_IMG bằng qemu-img."
        exit 1
    fi
    chmod 600 "$DISK_IMG" 2>/dev/null || true
    if [ "$(detect_image_format "$DISK_IMG")" != "raw" ]; then
        echo "Lỗi: file vừa tạo không được nhận diện là Raw."
        exit 1
    fi
    echo "[3/7] Đã tạo $DISK_IMG (Raw 450GB)."
}

choose_and_download_iso() {
    echo "[3/7] Chọn một trong số hệ điều hành dưới đây:"
    echo "1. Ubuntu 22.04 LTS (ISO live-server 22.04.5, Singapore mirror)"
    echo "2. Ubuntu 24.04 LTS (ISO live-server 24.04.5, Singapore mirror)"

    os_choice=""
    attempts=0
    while true; do
        attempts=$((attempts + 1))
        if [ "$attempts" -gt 10 ]; then
            echo "Lỗi: nhập lựa chọn quá 10 lần (hoặc hết input từ terminal). Vui lòng chạy lại script."
            exit 1
        fi
        read -r -p "Nhập lựa chọn (1/2): " os_choice <"$TTY" || os_choice="${os_choice:-}"
        # Chấp nhận cả "1." / " 1 " do người dùng gõ thừa dấu cách
        os_choice=$(printf '%s' "$os_choice" | tr -d ' 
	.')
        case "$os_choice" in
            1|2) break ;;
            *) echo "Lựa chọn không hợp lệ. Vui lòng nhập 1 hoặc 2." ;;
        esac
    done

    case "$os_choice" in
        1)
            echo "Đã chọn Ubuntu 22.04 LTS"
            ensure_iso_downloaded "$UBUNTU_2204_ISO_URL" "$UBUNTU_2204_ISO_SHA256" || exit 1
            ;;
        2)
            echo "Đã chọn Ubuntu 24.04 LTS"
            ensure_iso_downloaded "$UBUNTU_2404_ISO_URL" "$UBUNTU_2404_ISO_SHA256" || exit 1
            ;;
    esac

    ensure_disk_img
}

# =====================================================================
# 4. Cài OVMF và copy firmware vào /mnt (dùng cho cả Ubuntu 22.04 lẫn 24.04)
# =====================================================================
# Sửa lỗi TianoCore bị treo: luôn dùng cặp OVMF_CODE (readonly) + OVMF_VARS
# (ghi được, format raw) theo đúng chuẩn pflash của QEMU. Bản cũ còn nhánh
# "single" (OVMF.fd đơn): file đơn vừa chứa CODE vừa chứa VARS, khi gắn sai
# kiểu sẽ khiến TianoCore treo ở màn hình logo. Bản test bỏ hẳn nhánh single.
setup_ovmf() {
    echo "[4/7] Đang cài đặt OVMF (TianoCore) và copy firmware vào /mnt..."

    local code_src="" vars_src=""
    for p in /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/qemu/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE.secboot.fd; do
        if [ -f "$p" ]; then code_src="$p"; break; fi
    done
    for p in /usr/share/OVMF/OVMF_VARS.fd /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/qemu/OVMF_VARS.fd /usr/share/OVMF/OVMF_VARS.secboot.fd; do
        if [ -f "$p" ]; then vars_src="$p"; break; fi
    done

    if [ -z "$code_src" ] || [ -z "$vars_src" ]; then
        echo "Lỗi: không tìm thấy cặp OVMF_CODE/OVMF_VARS trong /usr/share/OVMF hoặc /usr/share/qemu."
        echo "     Gói ovmf có thể chưa cài đúng. Chạy lại: apt install -y ovmf (đang ở root shell sudo su)"
        exit 1
    fi

    "${SUDO[@]}" install -m 0644 "$code_src" "$OVMF_CODE_DST"
    # VARS là nơi VM ghi biến EFI/boot order: chỉ copy lần đầu, các lần chạy sau
    # giữ nguyên file đã có để không reset trạng thái EFI của VM.
    if [ -f "$OVMF_VARS_DST" ] && [ -s "$OVMF_VARS_DST" ]; then
        echo "[4/7] Giữ nguyên $OVMF_VARS_DST hiện có (bảo toàn biến EFI/boot order)."
    else
        "${SUDO[@]}" install -m 0644 "$vars_src" "$OVMF_VARS_DST"
        echo "[4/7] OVMF (split): VARS=$vars_src -> $OVMF_VARS_DST"
    fi
    echo "[4/7] OVMF (split): CODE=$code_src -> $OVMF_CODE_DST"
}

# =====================================================================
# 6. Tối ưu RAM trên GHCS (best-effort: lỗi ở đây không làm dừng script)
# =====================================================================
optimize_ram_ghcs() {
    echo "[5/7] Đang tối ưu RAM trên GHCS (tắt tiến trình không cần thiết, xoá cache)..."

    # Giảm swap & cache pressure (chỉ hiệu lực trên máy ảo/host có sysctl)
    "${SUDO[@]}" sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
    "${SUDO[@]}" sysctl -w vm.vfs_cache_pressure=50 >/dev/null 2>&1 || true

    # Tắt các service không cần thiết nếu có tồn tại (bỏ qua nếu không có systemd)
    for svc in apport.service cups.service bluetooth.service snapd.service packagekit.service unattended-upgrades.service; do
        "${SUDO[@]}" systemctl stop "$svc" >/dev/null 2>&1 || true
        "${SUDO[@]}" systemctl disable "$svc" >/dev/null 2>&1 || true
    done

    # Tắt tiến trình desktop/tiện ích nặng mà GHCS không cần (chỉ khi đang chạy).
    # Dùng pkill theo tên tiến trình (không -f) để tránh bắn nhầm tiến trình khác
    # chỉ tình cờ chứa chuỗi này trong dòng lệnh của nó.
    for proc in tracker-miner-fs-3 tracker-extract gnome-software evolution-alarm-notify; do
        run_priv pkill -x "$proc" >/dev/null 2>&1 || run_priv pkill "$proc" >/dev/null 2>&1 || true
    done

    # Xoá page cache (cần quyền root, bỏ qua nếu không được)
    sync || true
    "${SUDO[@]}" sh -c 'echo 3 > /proc/sys/vm/drop_caches' >/dev/null 2>&1 || true

    echo "[5/7] Tối ưu RAM hoàn tất. RAM hiện tại:"
    free -h || true
}

# =====================================================================
# 7. Khởi chạy VM với KVM (Virtio GPU + card mạng virtio-net-pci)
# =====================================================================
stop_old_processes() {
    local self_pid="$$" parent_pid="" old_pid="" pidfile="" proc_comm="" proc_cmd="" expect_comm="" is_ours=0
    parent_pid=$(run_priv ps -o ppid= -p "$$" 2>/dev/null | tr -d ' ' || true)
    for pidfile in "$QEMU_PIDFILE" "$NOVNC_PIDFILE"; do
        [ -f "$pidfile" ] || continue
        old_pid=$(cat "$pidfile" 2>/dev/null || true)
        case "$old_pid" in
            ''|*[!0-9]*) rm -f "$pidfile" || true; continue ;;
        esac
        # Tự bảo vệ: pidfile hỏng/lạc có thể chứa PID của chính script, tiến trình
        # cha hoặc PID 1 -> tuyệt đối không kill các PID này
        if [ "$old_pid" = "1" ] || [ "$old_pid" = "$self_pid" ] || { [ -n "$parent_pid" ] && [ "$old_pid" = "$parent_pid" ]; }; then
            echo "[*] Bỏ qua PID $old_pid trong $pidfile vì đó là script/tiến trình cha/PID 1."
            rm -f "$pidfile" || true
            continue
        fi
        # PID có thể đã được tái sử dụng cho tiến trình khác sau khi VM cũ chết:
        # chỉ kill khi tiến trình còn sống đúng là QEMU/websockify của
        # script này (khớp tên trong /proc/<pid>/comm hoặc cmdline chứa minhneko).
        proc_comm=$(run_priv ps -o comm= -p "$old_pid" 2>/dev/null | tr -d ' ' || true)
        proc_cmd=$(run_priv ps -o args= -p "$old_pid" 2>/dev/null || true)
        case "$pidfile" in
            "$QEMU_PIDFILE") expect_comm="qemu-system-x86_64|kvm" ;;
            "$NOVNC_PIDFILE") expect_comm="websockify|python3" ;;
            *) expect_comm="" ;;
        esac
        is_ours=0
        if [ -n "$expect_comm" ] && printf '%s' "$proc_comm" | grep -Eq "^($expect_comm)$"; then
            is_ours=1
        fi
        case "$proc_cmd" in
            *test-ghcsvm*|*"$DISK_IMG"*|*"test-ghcsvm"*) is_ours=1 ;;
        esac
        if pid_alive "$old_pid" && [ "$is_ours" -eq 1 ]; then
            echo "[*] Đang tắt tiến trình cũ PID $old_pid ($proc_comm, $pidfile)..."
            "${SUDO[@]}" kill "$old_pid" >/dev/null 2>&1 || true
            # Đợi tiến trình chết hẳn (tối đa ~5s) rồi mới kill -9 nếu còn sống
            for _ in $(seq 1 10); do
                pid_alive "$old_pid" || break
                sleep 0.5
            done
            if pid_alive "$old_pid"; then
                "${SUDO[@]}" kill -9 "$old_pid" >/dev/null 2>&1 || true
            fi
        fi
        rm -f "$pidfile" || true
    done
}

# Liệt kê PID đang nghe trên một TCP port (ưu tiên ss, dự phòng fuser).
# Script luôn ở root shell (sudo su) nên ss hiện được PID của mọi tiến trình.
port_listener_pids() {
    local port="$1" pids=""
    if command -v ss >/dev/null 2>&1; then
        # run_priv chạy thẳng (đã là root sudo su) để thấy PID của tiến trình root
        pids=$(run_priv ss -tlnp 2>/dev/null | grep -E ":${port}([[:space:]]|$)" | grep -oE "pid=[0-9]+" | cut -d= -f2 | sort -un | tr '\n' ' ')
    fi
    if [ -z "$pids" ] && command -v fuser >/dev/null 2>&1; then
        pids=$(run_priv fuser -n tcp "$port" 2>/dev/null | tr '\n' ' ')
    fi
    printf '%s' "$pids"
}

# Đảm bảo port trống trước khi start: port nào bị chiếm thì kill tiến trình giữ port đó
# (kill thường trước, đợi ~3s, còn cứng đầu thì kill -9), rồi kiểm tra lại port trống.
# Tự bảo vệ: không bao giờ kill chính script (PID hiện tại), tiến trình cha hay PID 1.
# Nếu port đang nghe mà không xác định được PID (thiếu quyền) hoặc kill không hiệu lực
# thì mới báo lỗi rõ ràng và dừng, thay vì để QEMU/websockify lỗi bind khó hiểu.
ensure_port_free() {
    local port="$1" label="$2" pids="" pid="" self_pid="$$" parent_pid="" comm="" filtered="" still=""
    parent_pid=$(run_priv ps -o ppid= -p "$$" 2>/dev/null | tr -d ' ' || true)

    if ! command -v ss >/dev/null 2>&1 && ! command -v fuser >/dev/null 2>&1; then
        echo "[*] Cảnh báo: không có ss/fuser để kiểm tra port $port ($label), bỏ qua bước giải phóng port."
        return 0
    fi

    pids=$(port_listener_pids "$port")
    # Lọc bỏ PID của chính script, tiến trình cha và PID 1 (phòng khi ss/fuser trả nhầm)
    filtered=""
    for pid in $pids; do
        case "$pid" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$pid" = "1" ] || [ "$pid" = "$self_pid" ] || { [ -n "$parent_pid" ] && [ "$pid" = "$parent_pid" ]; }; then
            echo "[*] Bỏ qua PID $pid trên port $port ($label) vì đó là script/tiến trình cha/PID 1."
            continue
        fi
        filtered="$filtered $pid"
    done
    pids=$(printf '%s' "$filtered" | sed 's/^ *//')

    if [ -z "$pids" ]; then
        # Port vẫn đang nghe nhưng không lấy được PID (thiếu quyền) -> báo rõ thay vì
        # lặng lẽ đi tiếp rồi lỗi bind ở bước start QEMU/websockify
        if command -v ss >/dev/null 2>&1 && run_priv ss -tln 2>/dev/null | grep -qE ":${port}([[:space:]]|$)"; then
            echo "Lỗi: port $port ($label) đang bị chiếm nhưng không xác định được PID của tiến trình giữ port."
            echo "     Hãy chạy lại trong root shell: sudo su rồi bash test-ghcsvm.sh, hoặc tắt tiến trình đang giữ port rồi chạy lại."
            exit 1
        fi
        return 0
    fi

    echo "[*] Port $port ($label) đang bị chiếm bởi PID:$pids Đang kill để giải phóng..."
    for pid in $pids; do
        comm=$(run_priv ps -o comm= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        # Cảnh báo khi tiến trình giữ port không phải QEMU/websockify quen thuộc:
        # vẫn kill theo đúng yêu cầu "bị chiếm thì kill" nhưng để người dùng thấy rõ.
        case "$comm" in
            qemu-system-x86_64|kvm|websockify|python*|node*) ;;
            *) echo "[*]   Lưu ý: PID $pid là tiến trình lạ '$comm' (không phải QEMU/websockify), vẫn kill theo yêu cầu giải phóng port." ;;
        esac
        echo "[*]   Kill PID $pid (${comm:-không rõ tên}, port $port, $label)..."
        "${SUDO[@]}" kill "$pid" >/dev/null 2>&1 || true
    done

    # Đợi tiến trình cũ chết hẳn (tối đa ~3s)
    for _ in $(seq 1 6); do
        still=""
        for pid in $pids; do
            pid_alive "$pid" && still="$still $pid"
        done
        [ -z "$still" ] && break
        sleep 0.5
    done

    # Còn cứng đầu thì kill -9
    for pid in $pids; do
        if pid_alive "$pid"; then
            echo "[*]   PID $pid vẫn còn sống, kill -9..."
            "${SUDO[@]}" kill -9 "$pid" >/dev/null 2>&1 || true
        fi
    done
    sleep 0.5

    # Kiểm tra lại: port phải trống trước khi start
    if [ -n "$(port_listener_pids "$port")" ]; then
        echo "Lỗi: không giải phóng được port $port ($label) (PID còn lại: $(port_listener_pids "$port"))."
        echo "     Hãy kiểm tra tiến trình đang giữ port, hoặc đổi port bằng biến môi trường rồi chạy lại:"
        echo "     ví dụ: NOVNC_PORT=6081 VNC_PORT=1 RDP_HOST_PORT=3390 bash test-ghcsvm.sh"
        exit 1
    fi
    echo "[*] Đã giải phóng port $port ($label)."
}

start_vm() {
    echo "[6/7] Đang khởi chạy VM...."

    stop_old_processes

    QEMU_BIN=$(command -v qemu-system-x86_64 || command -v kvm || true)
    if [ -z "$QEMU_BIN" ]; then
        echo "Lỗi: không tìm thấy qemu-system-x86_64/kvm. Kiểm tra lại gói qemu-kvm."
        exit 1
    fi

    # GHCS dùng CPU AMD: luôn chạy KVM với -cpu host,kvm=on.
    # Bỏ các cờ hv_relaxed/hv_spinlocks/hv-vapic/hv-time/+topoext của bản cũ:
    # đó là cờ dành cho Hyper-V trên Intel, trên AMD chúng khiến TianoCore
    # treo khi khởi tạo. CPU AMD đã có sẵn SVM nên host mang đủ tính năng.
    ACCEL="kvm"
    CPU_MODEL="host,kvm=on"
    echo "[6/7] Chạy VM bằng KVM trên AMD (accel=kvm, cpu=host,kvm=on)"

    # Kiểm tra sớm: disk phải tồn tại, đúng đuôi .img và ruột Raw trước khi gọi QEMU
    if [ ! -f "$DISK_IMG" ]; then
        echo "Lỗi: không tìm thấy file ổ đĩa $DISK_IMG."
        exit 1
    fi
    case "$DISK_IMG" in
        *.img) ;;
        *) echo "Lỗi: file ổ đĩa Raw phải có đuôi .img (hiện tại: $DISK_IMG)"; exit 1 ;;
    esac
    if [ "$(detect_image_format "$DISK_IMG")" != "raw" ]; then
        echo "Lỗi: $DISK_IMG chưa phải Raw (định dạng: $(detect_image_format "$DISK_IMG" || echo không xác định))."
        exit 1
    fi

    # ISO cài đặt phải tồn tại để gắn làm CD-ROM
    if [ ! -f "$ISO_FILE" ] || [ ! -s "$ISO_FILE" ]; then
        echo "Lỗi: không tìm thấy ISO cài đặt $ISO_FILE. Hãy xoá $DISK_IMG (nếu có) rồi chạy lại script để tải ISO."
        exit 1
    fi

    # Port nào bị chiếm thì kill tiến trình giữ port đó (tiến trình cũ đã tắt ở trên)
    ensure_port_free "$VNC_ACTUAL_PORT" "VNC"
    ensure_port_free "$RDP_HOST_PORT" "RDP hostfwd"

    # Tham số OVMF: luôn dùng cặp CODE (readonly) + VARS (ghi được) đúng chuẩn
    # pflash. Đây là một phần của việc sửa lỗi TianoCore bị treo.
    OVMF_ARGS=(
        -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE_DST"
        -drive "if=pflash,format=raw,readonly=off,file=$OVMF_VARS_DST"
    )

    # Ổ đĩa hệ thống: NVMe gắn disk.img Raw.
    # NVMe: gắn drive dạng if=none,id=nvme0 rồi thêm controller nvme
    # (serial cố định để guest nhận diện ổn định).
    DISK_ARGS=(
        -drive "file=$DISK_IMG,format=raw,if=none,id=nvme0,cache=writeback"
        -device "nvme,drive=nvme0,serial=minhneko"
    )
    echo "[6/7] Ổ đĩa: NVMe (drive nvme0, serial=minhneko, file $DISK_IMG)"

    # CD-ROM cài đặt: gắn ISO bằng ide-cd để firmware nhận diện ổ quang.
    # Sau khi cài xong Ubuntu vào disk.img có thể xoá ISO trong /mnt.
    CDROM_ARGS=(
        -drive "file=$ISO_FILE,format=raw,if=none,id=cd0,readonly=on"
        -device "ide-cd,drive=cd0,bootindex=2"
    )
    echo "[6/7] CD-ROM: $ISO_FILE (ide-cd, bootindex=2 sau ổ cứng)"

    # GPU: virtio-vga-gl duy nhất (bỏ hẳn VGA std và virtio-gpu-pci cũ).
    # virtio-gpu-pci không có VGA compatibility nên TianoCore phải tự dò
    # GOP và dễ treo ở màn hình logo; virtio-vga-gl có VGA mode nên firmware
    # khởi tạo màn hình ổn định hơn. Vẫn giữ -display none + VNC bên dưới để
    # QEMU không cần backend hiển thị thật trên GHCS headless.
    GPU_ARGS=(-device "virtio-vga-gl,max_outputs=1")
    echo "[6/7] GPU: virtio-vga-gl"

    echo "Đã khởi động VM thành công, đang chạy noVNC"
    "${SUDO[@]}" "$QEMU_BIN" \
        -daemonize \
        -pidfile "$QEMU_PIDFILE" \
        -name minhneko-ghcsvm \
        -machine "q35,usb=on,smm=on,accel=$ACCEL" \
        -cpu "$CPU_MODEL" \
        -smp "4,cores=4" \
        -m "15G" \
        -display none \
        "${GPU_ARGS[@]}" \
        -device qemu-xhci,id=usb0 \
        -device usb-tablet,bus=usb0.0 \
        -device virtio-balloon-pci \
        -device virtio-serial-pci \
        -device virtio-rng-pci \
        -device virtio-net-pci,netdev=n0 \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${RDP_HOST_PORT}-:3389" \
        -boot order=dc \
        "${DISK_ARGS[@]}" \
        "${CDROM_ARGS[@]}" \
        "${OVMF_ARGS[@]}" \
        -vnc "127.0.0.1:$VNC_DISPLAY" \
        -chardev "file,id=console0,path=$VM_CONSOLE_LOG,logappend=on" \
        -serial chardev:console0

    if [ $? -ne 0 ]; then
        echo "Lỗi: QEMU không khởi động được. Kiểm tra log và file disk (script luôn chạy KVM, không dùng TCG)."
        echo "     Thử chạy thủ công để xem lỗi đầy đủ:"
        echo "     $QEMU_BIN -machine q35,usb=on,smm=on,accel=$ACCEL -cpu $CPU_MODEL -m 15G -drive file=$DISK_IMG,format=raw,if=none,id=nvme0 -device nvme,drive=nvme0,serial=minhneko -drive file=$ISO_FILE,format=raw,if=none,id=cd0,readonly=on -device ide-cd,drive=cd0 -vnc 127.0.0.1:$VNC_DISPLAY -display none"
        exit 1
    fi

    sleep 2
    VM_PID=""
    [ -f "$QEMU_PIDFILE" ] && VM_PID=$(cat "$QEMU_PIDFILE" 2>/dev/null || true)
    if ! pid_alive "$VM_PID"; then
        echo "Lỗi: QEMU đã thoát ngay sau khi khởi động. Xem console log:"
        tail -n 50 "$VM_CONSOLE_LOG" 2>/dev/null || true
        exit 1
    fi
    echo "[6/7] VM đang chạy, PID=$VM_PID (pidfile: $QEMU_PIDFILE)"
    echo "[6/7] Đã bỏ cpulimit: VM chạy tự nhiên, GHCS tự giới hạn tài nguyên."

    # Đợi VNC port sẵn sàng (tối đa ~10 giây)
    for _ in $(seq 1 20); do
        if command -v ss >/dev/null 2>&1; then
            run_priv ss -tln 2>/dev/null | grep -q ":$VNC_ACTUAL_PORT " && break
        else
            break
        fi
        sleep 0.5
    done
    if command -v ss >/dev/null 2>&1; then
        if run_priv ss -tln 2>/dev/null | grep -q ":$VNC_ACTUAL_PORT "; then
            echo "[6/7] VNC đang nghe trên port $VNC_ACTUAL_PORT (display :$VNC_DISPLAY, chỉ localhost)"
        else
            echo "[6/7] Cảnh báo: chưa thấy VNC port $VNC_ACTUAL_PORT sau 10s. Kiểm tra log $VM_CONSOLE_LOG"
        fi
    else
        echo "[6/7] VNC sẽ nghe trên port $VNC_ACTUAL_PORT (display :$VNC_DISPLAY) - không có ss để kiểm tra."
    fi
}

# =====================================================================
# 8. Tải noVNC LATEST về (nếu chưa có) và chạy âm thầm: 6080 -> 5900
# =====================================================================
# Lấy tag mới nhất của noVNC từ GitHub qua redirect /releases/latest.
# Ví dụ Location: https://github.com/novnc/noVNC/releases/tag/v1.7.0 -> v1.7.0
resolve_novnc_latest_tag() {
    local loc tag
    loc=$(curl -sI --max-time 15 "https://github.com/novnc/noVNC/releases/latest" 2>/dev/null | grep -i '^location:' | tr -d '\r' | awk '{print $2}' | tail -n 1)
    if [ -z "$loc" ] && command -v wget >/dev/null 2>&1; then
        loc=$(wget -q --server-response --spider "https://github.com/novnc/noVNC/releases/latest" 2>&1 | grep -i '^  location:' | tr -d '\r' | awk '{print $2}' | tail -n 1)
    fi
    tag=$(printf '%s' "$loc" | grep -o 'tag/v[^/[:space:]]*' | head -n 1 | cut -d/ -f2)
    if [ -n "$tag" ]; then
        printf '%s' "$tag"
        return 0
    fi
    return 1
}

start_novnc() {
    echo "[7/7] Đang cài đặt/chạy noVNC latest âm thầm (port $NOVNC_PORT -> VNC $VNC_ACTUAL_PORT)..."

    NOVNC_DIR="$MNT/novnc"
    NOVNC_VERSION_FILE="$NOVNC_DIR/.novnc-version"
    installed_ver=$(cat "$NOVNC_VERSION_FILE" 2>/dev/null || true)

    # Quyết định có cần tải hay không trước khi gọi mạng lấy latest:
    # - NOVNC_SKIP_DOWNLOAD=1 + đã có bản cài -> dùng luôn, khỏi cần mạng
    # - Không lấy được latest nhưng đã có bản cài -> dùng bản đã cài thay vì ép tải fallback
    need_download=1
    if [ "$NOVNC_SKIP_DOWNLOAD" = "1" ] && [ -f "$NOVNC_DIR/vnc.html" ]; then
        need_download=0
        if [ -n "$installed_ver" ]; then
            NOVNC_VERSION="$installed_ver"
        elif [ -z "$NOVNC_VERSION" ]; then
            NOVNC_VERSION="đã có sẵn"
        fi
        echo "[7/7] NOVNC_SKIP_DOWNLOAD=1: dùng noVNC đã có tại $NOVNC_DIR (bỏ qua tải)."
    else
        if [ -z "$NOVNC_VERSION" ]; then
            echo "[7/7] Đang lấy phiên bản noVNC latest từ GitHub..."
            if ! resolved_ver=$(resolve_novnc_latest_tag); then
                if [ -n "$installed_ver" ] && [ -f "$NOVNC_DIR/vnc.html" ]; then
                    NOVNC_VERSION="$installed_ver"
                    need_download=0
                    echo "[7/7] Cảnh báo: không lấy được latest (mạng?), dùng bản đã cài $NOVNC_VERSION."
                else
                    NOVNC_VERSION="v1.7.0"
                    echo "[7/7] Cảnh báo: không lấy được latest (mạng?), dùng fallback v1.7.0"
                fi
            else
                NOVNC_VERSION="$resolved_ver"
            fi
        fi
        # Đã cài đúng phiên bản cần dùng -> bỏ qua tải
        if [ "$need_download" -eq 1 ] && [ -f "$NOVNC_DIR/vnc.html" ] && [ "$installed_ver" = "$NOVNC_VERSION" ]; then
            need_download=0
            echo "[7/7] Đã có noVNC $NOVNC_VERSION tại $NOVNC_DIR. Bỏ qua tải."
        elif [ "$need_download" -eq 1 ] && [ -f "$NOVNC_DIR/vnc.html" ]; then
            echo "[7/7] noVNC hiện tại (${installed_ver:-không rõ phiên bản}) khác $NOVNC_VERSION, sẽ tải bản mới."
        fi
    fi

    if [ "$need_download" -eq 1 ]; then
        NOVNC_TARBALL_URL="https://github.com/novnc/noVNC/archive/refs/tags/${NOVNC_VERSION}.tar.gz"
        echo "[7/7] Sẽ dùng noVNC $NOVNC_VERSION ($NOVNC_TARBALL_URL)"
        echo "[7/7] Đang tải noVNC $NOVNC_VERSION về $NOVNC_DIR ..."
        tmp_tgz="$MNT/novnc.tar.gz"
        tmp_extract="$MNT/.novnc-extract"
        rm -rf "$tmp_extract" 2>/dev/null || true
        mkdir -p "$tmp_extract" || true
        if command -v wget >/dev/null 2>&1; then
            wget --tries=3 --waitretry=2 --timeout=30 --show-progress -O "$tmp_tgz" "$NOVNC_TARBALL_URL"
        elif command -v curl >/dev/null 2>&1; then
            curl -L --fail -o "$tmp_tgz" "$NOVNC_TARBALL_URL"
        else
            echo "Lỗi: không có wget hoặc curl để tải noVNC."
            exit 1
        fi
        if [ $? -ne 0 ] || [ ! -s "$tmp_tgz" ]; then
            echo "Lỗi: tải noVNC thất bại. Kiểm tra mạng rồi chạy lại."
            exit 1
        fi
        # Kiểm tra tarball đọc được và không chứa đường dẫn nguy hiểm (../, tuyệt đối)
        # trước khi giải nén: chặn tarball độc cố ghi đè file hệ thống.
        if ! tar -tzf "$tmp_tgz" >/dev/null 2>&1; then
            echo "Lỗi: file tải về không phải tarball hợp lệ (có thể tải hỏng hoặc bị thay đổi)."
            exit 1
        fi
        if tar -tzf "$tmp_tgz" 2>/dev/null | grep -Eq '^/|(^|/)\.\.(/|$)'; then
            echo "Lỗi bảo mật: tarball noVNC chứa đường dẫn nguy hiểm (.. hoặc tuyệt đối), từ chối giải nén."
            exit 1
        fi
        # --no-same-owner/--no-same-permissions: tránh tarball lạ đặt setuid/owner nguy hiểm
        tar --no-same-owner --no-same-permissions -xzf "$tmp_tgz" -C "$tmp_extract" || {
            echo "Lỗi: giải nén noVNC thất bại."
            exit 1
        }
        # Tự detect thư mục gốc trong tarball (vd noVNC-1.7.0) thay vì đoán tên cứng
        extracted_dir=$(find "$tmp_extract" -maxdepth 1 -type d -name 'noVNC-*' | head -n 1)
        if [ -z "$extracted_dir" ] || [ ! -f "$extracted_dir/vnc.html" ]; then
            echo "Lỗi: tarball noVNC không chứa vnc.html như kỳ vọng."
            find "$tmp_extract" -maxdepth 3 -name 'vnc.html' 2>/dev/null || true
            exit 1
        fi
        # Thay thế thư mục cũ bằng bản latest (giữ lại nếu giải nén lỗi thì đã exit ở trên)
        rm -rf "$NOVNC_DIR" 2>/dev/null || true
        mv "$extracted_dir" "$NOVNC_DIR"
        rm -rf "$tmp_extract" "$tmp_tgz" 2>/dev/null || true
        printf '%s' "$NOVNC_VERSION" >"$NOVNC_VERSION_FILE"
        echo "[7/7] Đã cài noVNC $NOVNC_VERSION vào $NOVNC_DIR"
    fi

    NOVNC_WEB_ROOT="$NOVNC_DIR"
    if [ ! -f "$NOVNC_WEB_ROOT/vnc.html" ]; then
        echo "Lỗi: không tìm thấy vnc.html trong $NOVNC_WEB_ROOT"
        exit 1
    fi

    WEBSOCKIFY_BIN=$(command -v websockify || true)
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "[7/7] Chưa có websockify, đang cài bằng pip3..."
        # Script chạy trong root shell (sudo su): pip --user của root cài vào
        # /root/.local/bin (script đã kiểm tra đường dẫn này ở dưới). Nếu bị
        # PEP 668 chặn thì mới dùng --break-system-packages (máy GHCS tạm thời).
        pip3 install --user websockify >/dev/null 2>&1 || pip3 install --break-system-packages websockify >/dev/null 2>&1 || true
        WEBSOCKIFY_BIN=$(command -v websockify || true)
        if [ -z "$WEBSOCKIFY_BIN" ] && [ -x "$HOME/.local/bin/websockify" ]; then
            WEBSOCKIFY_BIN="$HOME/.local/bin/websockify"
        fi
        # pip3 trên GHCS có thể cài vào /usr/local/bin nhưng PATH chưa cập nhật trong phiên này
        if [ -z "$WEBSOCKIFY_BIN" ]; then
            for cand in /usr/local/bin/websockify /usr/bin/websockify "$HOME/.local/bin/websockify"; do
                if [ -x "$cand" ]; then WEBSOCKIFY_BIN="$cand"; break; fi
            done
        fi
    fi
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "Lỗi: không cài được websockify (cần để noVNC nối vào VNC port $VNC_ACTUAL_PORT)."
        exit 1
    fi

    # Port noVNC bị chiếm thì kill tiến trình giữ port rồi mới start websockify
    ensure_port_free "$NOVNC_PORT" "noVNC"

    # Chạy âm thầm (nền + log ra file), ghi pidfile để dừng lại khi cần.
    # Luôn chỉ nghe 127.0.0.1: GHCS forward port vẫn vào được localhost,
    # nhưng không lộ noVNC (không có xác thực) ra toàn bộ mạng.
    # Log noVNC có thể lộ thông tin phiên -> tạo file 600 trước khi ghi
    "${SUDO[@]}" install -m 0600 /dev/null "$MNT/novnc.log" 2>/dev/null || true
    nohup "$WEBSOCKIFY_BIN" --web "$NOVNC_WEB_ROOT" "127.0.0.1:$NOVNC_PORT" "127.0.0.1:$VNC_ACTUAL_PORT" >"$MNT/novnc.log" 2>&1 &
    echo $! >"$NOVNC_PIDFILE"
    sleep 1

    NOVNC_PID=$(cat "$NOVNC_PIDFILE" 2>/dev/null || true)
    if ! pid_alive "$NOVNC_PID"; then
        echo "Lỗi: noVNC không chạy được. Xem log $MNT/novnc.log:"
        cat "$MNT/novnc.log" 2>/dev/null || true
        exit 1
    fi
    # Đợi thêm một nhịp và xác nhận port noVNC đã nghe thật (tối đa ~5 giây)
    novnc_listening=0
    for _ in $(seq 1 10); do
        if command -v ss >/dev/null 2>&1; then
            if run_priv ss -tln 2>/dev/null | grep -q ":$NOVNC_PORT "; then
                novnc_listening=1
                break
            fi
        else
            novnc_listening=1
            break
        fi
        sleep 0.5
    done
    echo "[7/7] noVNC $NOVNC_VERSION đang chạy âm thầm, PID=$NOVNC_PID, web root: $NOVNC_WEB_ROOT"
    echo "      Log noVNC: $MNT/novnc.log"
    if [ "$novnc_listening" -ne 1 ]; then
        echo "[7/7] Cảnh báo: tiến trình websockify còn sống nhưng chưa thấy port $NOVNC_PORT đang nghe sau 5s."
        echo "      Kiểm tra log $MNT/novnc.log (có thể port bị chiếm bởi tiến trình khác hoặc websockify lỗi)."
    fi
}

print_done() {
    echo ""
    echo "=============================="
    echo "  HOÀN TẤT - VM ĐÃ ĐƯỢC KHỞI ĐỘNG"
    echo "=============================="
    echo "  Cấu hình VM : 15G RAM | 4 Core | 450GB Disk ($DISK_IMG)"
    echo "  Disk file   : $DISK_IMG (Raw .img, NVMe)"
    echo "  CD-ROM ISO  : $ISO_FILE (cài Ubuntu vào disk.img qua noVNC; cài xong có thể xoá ISO này)"
    echo "  noVNC bind  : 127.0.0.1:$NOVNC_PORT (chỉ localhost)"
    echo "  noVNC       : http://localhost:$NOVNC_PORT/vnc.html   (mở port $NOVNC_PORT trên GHCS nếu cần) - bản $NOVNC_VERSION"
    echo "  VNC trực tiếp: localhost:$VNC_ACTUAL_PORT (display :$VNC_DISPLAY)"
    echo "  RDP forward : localhost:$RDP_HOST_PORT -> VM:3389 (user-mode networking)"
    echo "  GPU         : virtio-vga-gl | CPU: host (AMD, KVM) | cpulimit: đã bỏ"
    echo "  OVMF        : $OVMF_CODE_DST / $OVMF_VARS_DST (TianoCore, dùng cho cả 22.04 và 24.04)"
    echo "  PID VM      : $(cat "$QEMU_PIDFILE" 2>/dev/null || echo '?') (file $QEMU_PIDFILE)"
    echo "  PID noVNC   : $(cat "$NOVNC_PIDFILE" 2>/dev/null || echo '?') (file $NOVNC_PIDFILE)"
    echo "  Log VM      : $VM_CONSOLE_LOG"
    echo "  Log noVNC   : $MNT/novnc.log"
    echo ""
    echo "  Dừng VM:  kill \$(cat $QEMU_PIDFILE $NOVNC_PIDFILE 2>/dev/null) 2>/dev/null; true"
    echo "  (Lần chạy sau: port VNC/RDP/noVNC bị chiếm sẽ tự được kill để giải phóng.)"
    echo "=============================="
}

# ---------- Chạy chính ----------
install_packages
mount_large_disk
ensure_mnt_writable
# Dừng VM/noVNC cũ ngay từ đây để không ghi đè disk.img/OVMF đang được VM cũ dùng
stop_old_processes
choose_and_download_iso
setup_ovmf
optimize_ram_ghcs
start_vm
start_novnc
print_done
