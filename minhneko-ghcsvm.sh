#!/bin/bash
# minhneko-ghcsvm.sh - Tạo và khởi chạy VM trên GHCS (GitHub Codespaces)
# Repo: VM-Scripts/MinhNeko-Group (thực tế trên GitHub: MinhNeko-Group/VM-Script)
# Cách dùng: chạy trong root shell bằng sudo su rồi chạy script:
#   sudo su
#   bash minhneko-ghcsvm.sh
#   (Nếu chạy trực tiếp bằng user thường, script sẽ tự chuyển sang root bằng
#    sudo su rồi exec lại chính nó một lần duy nhất.)
#   Có thể ghi đè biến qua môi trường, ví dụ (trong root shell):
#   NOVNC_PORT=6080 VNC_PORT=0 bash minhneko-ghcsvm.sh
#
# Luồng chạy:
#   1. apt update + cài package cần thiết (qemu-kvm, cpulimit, python3-pip, ...)
#   2. Mount ổ >500GB vào /mnt (nếu /mnt chưa được mount)
#   3. Chọn OS (Ubuntu 22.04 / 24.04), tải image về /mnt/disk.img (định dạng QCOW2),
#      dùng qemu-img convert QCOW2 -> Raw (định dạng Raw dùng đuôi .img) rồi thay
#      thế /mnt/disk.img, resize lên 450GB
#   4. Cài OVMF và copy firmware vào /mnt
#   5. Chọn cấu hình VM: 1) 2vCPU|7GB|450GB  2) 4vCPU|15GB|450GB
#   6. Tối ưu RAM trên GHCS (best-effort, không làm dừng script nếu lỗi)
#   7. Khởi chạy VM bằng KVM/QEMU (ổ NVMe, Virtio GPU + card mạng virtio-net-pci)
#   8. Tải/chạy noVNC latest âm thầm: noVNC port 6080 -> VNC port 5900 (display :0)
#
# noVNC: luôn dùng bản LATEST từ GitHub (tự lấy tag mới nhất qua redirect
#   /releases/latest, fallback v1.7.0 nếu mạng lỗi). Có thể ghim phiên bản bằng
#   biến NOVNC_VERSION (vd NOVNC_VERSION=v1.6.0) hoặc bỏ qua tải lại bằng
#   NOVNC_SKIP_DOWNLOAD=1 (dùng bản đã có trong /mnt/novnc).
#
# Các bug đã fix so với bản nháp:
#   - "-spice port=${SPICE_PORT}" -> thay bằng "-vnc :${VNC_DISPLAY}" (SPICE_PORT -> VNC_PORT)
#   - Bỏ chardev "spicevmc" vì không còn SPICE server (giữ lại sẽ khiến QEMU lỗi khởi động)
#   - Bỏ hẳn card audio HDA theo yêu cầu (không dùng -soundhw/intel-hda/hda-duplex nữa)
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
#   - cpulimit: dùng "-b -m -l 80 -p PID" (-m = --monitor-forks, hợp lệ) kèm kiểm tra
#     PID sống sau 1s (trước đây chỉ ghi pidfile mù)
#   - hostfwd 3389 trùng cổng nếu GHCS đã dùng: cho phép đổi bằng biến RDP_HOST_PORT
#   - "-serial file:..." ghi đè log mỗi lần chạy: dùng -chardev file,...,logappend=on
#     để nối tiếp log cũ thay vì ghi đè
#   - virtio-gpu cần guest có driver virtio-gpu: nếu VM trắng màn hình, đổi sang
#     "-vga std" bằng biến VM_GPU=std (mặc định virtio)
#   - Kiểm tra NOVNC_PORT/VNC/RDP không trùng nhau và nằm trong 1..65535
#   - noVNC cũ (v1.4.0 + gói apt novnc) -> nâng lên latest v1.7.0, tải trực tiếp từ
#     GitHub vào /mnt/novnc (không phụ thuộc gói apt cũ), tự detect thư mục giải nén
#   - File tải dùng thẳng tên disk.img (nội dung QCOW2): tải xong dùng
#     "qemu-img convert -O raw" MỘT lần duy nhất ra file tạm đuôi .img
#     (disk.convert.tmp.img) rồi mv thay thế disk.img. KHÔNG convert ra file
#     .raw rồi lại convert/đổi thành .img (convert trực tiếp lên cùng file
#     input=output sẽ lỗi/hỏng file nên cần file tạm, nhưng file tạm cũng
#     phải đuôi .img và được kiểm tra đúng định dạng Raw trước khi thay thế).
#     File disk.qcow2 của bản cũ (nếu có) được tự đổi tên/xoá khi nâng cấp.
#   - Kiểm tra định dạng thật trước khi bỏ qua tải: disk.img còn là qcow2 thì
#     convert tiếp thay vì nhầm là disk raw đã xong; file tạm khi convert được
#     dọn sạch kể cả khi nhấn Ctrl-C (trap)
#   - Dừng VM/noVNC cũ ngay sau bước mount (trước khi tải/convert/resize ổ đĩa)
#     để không ghi đè disk.img/OVMF đang được VM cũ dùng
#   - pid_alive qua /proc thay cho kill -0 (kill -0 báo sai với tiến trình root
#     khi chạy script không bằng sudo); VNC bind 127.0.0.1 (chỉ localhost/noVNC
#     nối vào được); cpulimit chạy bằng sudo khi QEMU thuộc root
#   - Giữ nguyên OVMF_VARS đã có thay vì copy đè mỗi lần chạy (tránh reset
#     biến EFI/boot order); menu chống lặp vô hạn khi hết input (EOF)
#   - Chặn tải nối (resume) nhầm sang OS khác bằng file .disk-source-url:
#     đổi lựa chọn OS thì tải lại từ đầu thay vì nối đuôi file cũ gây hỏng image
#   - Luôn chạy KVM, không check /dev/kvm, không còn nhánh TCG (GHCS luôn có KVM):
#     máy nào không có KVM sẽ báo lỗi rõ ràng ngay khi QEMU khởi động
#   - Port VNC/RDP/noVNC bị chiếm thì tự kill tiến trình giữ port (kill thường rồi
#     kill -9 nếu cần, kiểm tra lại port trống) thay vì dừng script; tự bảo vệ không
#     kill chính script, tiến trình cha hay PID 1
#   - FAST_RUN (mặc định 1): package đã đủ thì bỏ qua apt update/install, /mnt đã
#     mount thì dùng luôn, disk.img Raw hoàn chỉnh thì bỏ qua menu chọn OS/tải/
#     convert, OVMF đã có trong /mnt và cấu hình VM đã lưu (/mnt/.vm-spec) thì dùng
#     luôn -> chạy QEMU ngay. FAST_RUN=0 để quay lại luồng đầy đủ, FORCE_APT=1 để
#     ép chạy lại apt, VM_SPEC=1|2 để chọn cấu hình mà không cần menu
#   - Bảo mật: /mnt chmod 700 thay vì 777, hostfwd RDP và noVNC chỉ nghe 127.0.0.1
#     (NOVNC_BIND=0.0.0.0 nếu cần mở ra ngoài, sẽ có cảnh báo vì noVNC không có xác
#     thực), giải nén noVNC bằng --no-same-owner --no-same-permissions, pip fallback
#     cài --user trước rồi mới --break-system-packages khi bị PEP 668 chặn (root shell)
#   - Quy tắc tên file: định dạng Raw dùng đuôi .img nên file sau convert vẫn là
#     disk.img (convert MỘT lần duy nhất ra file tạm đuôi .img
#     disk.convert.tmp.img, kiểm tra đúng đuôi .img + đúng định dạng Raw thật,
#     mv thay thế rồi kiểm tra lại disk.img; file tạm bị dọn ở trap, file cũ
#     disk.raw.tmp nếu còn sót từ bản trước cũng bị dọn)
#   - Quyền chạy: script bắt buộc chạy trong root shell (sudo su). Nếu chạy
#     bằng user thường, script tự exec lại bằng sudo su một lần duy nhất
#     (chống lặp bằng biến MINHNEKO_GHCSVM_ROOTED, giữ nguyên các biến cấu
#     hình như NOVNC_PORT/VM_SPEC... và đối số dòng lệnh) nên mọi lệnh đặc
#     quyền chạy thẳng bằng root, không còn sudo lẻ tẻ từng lệnh (SUDO luôn rỗng)
#   - Sửa lỗi logic/bảo mật: download_image ghi .disk-source-url bằng sudo khi
#     cần (tránh lỗi quyền làm mất dấu vết resume), convert xong đặt quyền 600
#     cho disk.img, wget/curl tải image kiểm tra https + mã thoát rõ ràng,
#     resize không dùng qemu-img resize trên file Raw (chỉ truncate), noVNC
#     kiểm tra tarball bằng tar -tzf trước khi giải nén, websockify log ghi 600
#   - Thêm ổ đĩa NVMe vào lệnh QEMU: -drive file=...,format=raw,if=none,id=nvme0
#     kèm -device nvme,drive=nvme0,serial=minhneko (VM_DISK_TYPE=virtio để quay lại
#     virtio-blk); QEMU lỗi thì gợi ý thử lại bằng VM_DISK_TYPE=virtio
#   - Kiểm tra tiến trình bằng sudo khi chạy không phải root (tránh bỏ sót tiến
#     trình của root trong ss/fuser/pgrep/ps), stop_old_processes không kill
#     script/tiến trình cha/PID 1, noVNC báo cảnh báo nếu không nghe port sau 5s
#   - pattern pgrep của cpulimit thêm ranh giới số để không khớp nhầm PID khác,
#     python tìm ổ đĩa bỏ qua disk đã có partition được mount, và cảnh báo khi
#     disk.img Raw hiện tại thuộc OS khác với lựa chọn lần này

set -o pipefail

# ---------- Quyền root: bắt buộc chạy trong root shell (sudo su) ----------
# Cách chạy đúng: sudo su rồi bash minhneko-ghcsvm.sh (đã là root -> đi tiếp).
# Nếu chạy trực tiếp bằng user thường, script tự chuyển sang root bằng
# `sudo su -c ...` rồi exec lại chính file này (một lần duy nhất, cờ
# MINHNEKO_GHCSVM_ROOTED chống lặp, giữ nguyên các biến cấu hình đã truyền
# qua môi trường như NOVNC_PORT/VM_SPEC/FAST_RUN... và mọi đối số dòng lệnh).
if [ "$(id -u)" -ne 0 ]; then
    if [ "${MINHNEKO_GHCSVM_ROOTED:-}" = "1" ]; then
        echo "Lỗi: đã thử chuyển root bằng sudo su nhưng vẫn không phải root. Hãy chạy lại:"
        echo "     sudo su"
        echo "     bash minhneko-ghcsvm.sh"
        exit 1
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Lỗi: cần sudo để chuyển sang root. Hãy chạy bằng root:"
        echo "     sudo su"
        echo "     bash minhneko-ghcsvm.sh"
        exit 1
    fi
    case "$(basename -- "$0")" in
        bash|sh|dash|-)
            echo "Lỗi: không chạy kiểu pipe (curl | bash) được vì script phải tự chuyển sang root bằng sudo su."
            echo "     Hãy tải file minhneko-ghcsvm.sh về máy rồi chạy:"
            echo "     sudo su"
            echo "     bash minhneko-ghcsvm.sh"
            exit 1
            ;;
    esac
    case "$0" in
        /*) _ghcs_script_abs="$0" ;;
        */*) _ghcs_script_abs="$PWD/${0#./}" ;;
        *) _ghcs_script_abs=$(command -v "$0" 2>/dev/null || printf '%s/%s' "$PWD" "$0") ;;
    esac
    if [ ! -f "$_ghcs_script_abs" ]; then
        echo "Lỗi: không xác định được đường dẫn script ($0). Hãy tải file minhneko-ghcsvm.sh về máy rồi chạy:"
        echo "     sudo su"
        echo "     bash minhneko-ghcsvm.sh"
        exit 1
    fi
    _ghcs_root_cmd="MINHNEKO_GHCSVM_ROOTED=1"
    for _ghcs_v in NOVNC_PORT VNC_PORT RDP_HOST_PORT VM_GPU VM_DISK_TYPE FAST_RUN FORCE_APT VM_SPEC NOVNC_BIND DISK_SIZE_GB VM_UUID NOVNC_VERSION NOVNC_SKIP_DOWNLOAD; do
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

# ---------- Biến cấu hình (có thể ghi đè bằng biến môi trường) ----------
NOVNC_PORT="${NOVNC_PORT:-6080}"   # Port noVNC (mặc định 6080)
VNC_PORT="${VNC_PORT:-0}"          # 0 = display :0 (port 5900). Nếu >= 1000 thì hiểu là port thật, vd 5900
RDP_HOST_PORT="${RDP_HOST_PORT:-3389}" # Port RDP phía host (forward vào VM:3389). Đổi nếu 3389 đã bị chiếm
VM_GPU="${VM_GPU:-virtio}"         # virtio (mặc định) hoặc std nếu guest không có driver virtio-gpu
VM_DISK_TYPE="${VM_DISK_TYPE:-nvme}" # nvme (mặc định) hoặc virtio nếu guest thiếu driver nvme
FAST_RUN="${FAST_RUN:-1}"           # 1 = chạy nhanh khi đã đủ điều kiện (bỏ qua apt/menu/tải lại); 0 = chạy đầy đủ như cũ
FORCE_APT="${FORCE_APT:-0}"         # 1 = ép apt update/install kể cả khi package đã đủ
VM_SPEC="${VM_SPEC:-}"              # 1 hoặc 2 để chọn cấu hình VM mà không cần menu (2vCPU/7GB hoặc 4vCPU/15GB)
NOVNC_BIND="${NOVNC_BIND:-127.0.0.1}" # Địa chỉ websockify lắng nghe; mặc định chỉ localhost
DISK_SIZE_GB="${DISK_SIZE_GB:-450}" # Dung lượng disk VM sau khi resize
VM_UUID="${VM_UUID:-e47ddb84-fb4d-46f9-b531-14bb15156336}"
MNT="/mnt"                          # Mọi thứ đều bỏ vào /mnt
DISK_IMG="$MNT/disk.img"            # File ổ đĩa duy nhất: tải về chứa QCOW2, sau convert là Raw (đuôi .img)
DISK_CONVERT_TMP="$MNT/disk.convert.tmp.img" # File Raw tạm ĐUÔI .img khi convert 1 lần duy nhất (cùng /mnt để mv thay thế tức thì, dọn bởi trap)
DISK_SOURCE_FILE="$MNT/.disk-source-url" # URL của image đã tải, tránh resume nhầm sang OS khác
OVMF_CODE_DST="$MNT/OVMF_CODE.fd"
OVMF_VARS_DST="$MNT/OVMF_VARS.fd"
OVMF_SINGLE_DST="$MNT/OVMF.fd"
QEMU_PIDFILE="$MNT/qemu.pid"
NOVNC_PIDFILE="$MNT/novnc.pid"
CPULIMIT_PIDFILE="$MNT/cpulimit.pid"
VM_CONSOLE_LOG="$MNT/vm-console.log"
VM_SPEC_FILE="$MNT/.vm-spec"        # Cấu hình VM đã chọn ở lần chạy trước (để FAST_RUN dùng lại)

UBUNTU_2204_URL="https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-7.3.0-qemu-20261213/ubuntu-22.04-server-minhneko-cloud-amd64.img"
UBUNTU_2404_URL="https://github.com/MinhNeko-Group/linux/releases/download/cloud-amd64-7.3.0-qemu-20261213/ubuntu-24.04-server-minhneko-cloud-amd64.img"
# noVNC LATEST: để trống = tự lấy bản mới nhất từ GitHub khi chạy.
# Ghim phiên bản bằng NOVNC_VERSION=v1.7.0 (hoặc 1.7.0) nếu muốn cố định.
NOVNC_VERSION="${NOVNC_VERSION:-}"
NOVNC_SKIP_DOWNLOAD="${NOVNC_SKIP_DOWNLOAD:-0}"

# Dọn file tạm (convert Raw dở, giải nén noVNC dở) khi thoát script kể cả Ctrl-C.
# File disk.img gốc (QCOW2) luôn được giữ lại để chạy sau convert tiếp, không bị xoá oan.
cleanup_tmp_files() {
    # File tạm convert hiện tại (đuôi .img) + file sót từ bản cũ (disk.raw.tmp) nếu có
    rm -f "$DISK_CONVERT_TMP" "$MNT/disk.raw.tmp" 2>/dev/null || true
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
    echo "     bash minhneko-ghcsvm.sh"
    exit 1
fi

# Kiểm tra một file có phải Raw hoàn chỉnh theo đúng quy tắc tên file hay không:
# định dạng Raw dùng đuôi .img nên file hợp lệ phải tên disk.img (đuôi .img) VÀ
# ruột thật là raw (qemu-img) VÀ dung lượng > 1GB (tránh file Raw rỗng/dở dang).
disk_img_is_complete_raw() {
    local f="${1:-$DISK_IMG}"
    case "$f" in
        *.img) ;;
        *) return 1 ;;
    esac
    [ -f "$f" ] && [ -s "$f" ] || return 1
    [ "$(detect_image_format "$f")" = "raw" ] || return 1
    [ "$(stat -c%s "$f" 2>/dev/null || echo 0)" -gt 1073741824 ]
}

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
check_port_var "DISK_SIZE_GB" "$DISK_SIZE_GB"
if [ "$DISK_SIZE_GB" -lt 1 ]; then
    echo "Lỗi: DISK_SIZE_GB phải >= 1 (hiện tại: $DISK_SIZE_GB)"
    exit 1
fi
if [ "$NOVNC_PORT" -lt 1 ] || [ "$NOVNC_PORT" -gt 65535 ]; then
    echo "Lỗi: NOVNC_PORT phải nằm trong 1..65535 (hiện tại: $NOVNC_PORT)"
    exit 1
fi
if [ "$RDP_HOST_PORT" -lt 1 ] || [ "$RDP_HOST_PORT" -gt 65535 ]; then
    echo "Lỗi: RDP_HOST_PORT phải nằm trong 1..65535 (hiện tại: $RDP_HOST_PORT)"
    exit 1
fi
case "$VM_GPU" in
    virtio|std) ;;
    *) echo "Lỗi: VM_GPU chỉ nhận 'virtio' hoặc 'std' (hiện tại: $VM_GPU)"; exit 1 ;;
esac
case "$VM_DISK_TYPE" in
    nvme|virtio) ;;
    *) echo "Lỗi: VM_DISK_TYPE chỉ nhận 'nvme' hoặc 'virtio' (hiện tại: $VM_DISK_TYPE)"; exit 1 ;;
esac
case "$FAST_RUN" in
    0|1) ;;
    *) echo "Lỗi: FAST_RUN chỉ nhận 0 hoặc 1 (hiện tại: $FAST_RUN)"; exit 1 ;;
esac
case "$VM_SPEC" in
    ''|1|2) ;;
    *) echo "Lỗi: VM_SPEC chỉ nhận 1 hoặc 2 (hiện tại: $VM_SPEC)"; exit 1 ;;
esac
case "$NOVNC_BIND" in
    127.0.0.1|0.0.0.0) ;;
    *) echo "Lỗi: NOVNC_BIND chỉ nhận 127.0.0.1 hoặc 0.0.0.0 (hiện tại: $NOVNC_BIND)"; exit 1 ;;
esac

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
echo "  Ổ đĩa VM    : $VM_DISK_TYPE | GPU: $VM_GPU"
echo "  Chạy nhanh  : FAST_RUN=$FAST_RUN (1 = đủ điều kiện thì bỏ qua apt/menu/tải, chạy QEMU ngay)"
if [ -n "$NOVNC_VERSION" ]; then
    echo "  noVNC       : $NOVNC_VERSION (đã ghim)"
else
    echo "  noVNC       : latest (sẽ tự lấy bản mới nhất từ GitHub)"
fi
echo "=============================="

# =====================================================================
# 1. Cập nhật hệ thống và cài đặt gói cần thiết
# =====================================================================
# Kiểm tra nhanh mọi công cụ cần thiết đã có hay chưa (để FAST_RUN bỏ qua apt)
packages_installed() {
    local cmd="" p="" ovmf_found=0
    for cmd in qemu-system-x86_64 qemu-img cpulimit python3 pip3 tar websockify ss fuser ps unzip; do
        command -v "$cmd" >/dev/null 2>&1 || return 1
    done
    command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 || return 1
    for p in /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/ovmf/OVMF.fd /usr/share/qemu/OVMF_CODE.fd /usr/share/qemu/OVMF.fd; do
        if [ -f "$p" ]; then ovmf_found=1; break; fi
    done
    [ "$ovmf_found" -eq 1 ]
}

install_packages() {
    # FAST_RUN: đã đủ package thì bỏ qua apt update/install để chạy QEMU ngay.
    # Đặt FORCE_APT=1 (hoặc FAST_RUN=0) để cài lại từ đầu.
    if [ "$FAST_RUN" = "1" ] && [ "$FORCE_APT" != "1" ] && packages_installed; then
        echo "[1/8] FAST_RUN: package đã đủ, bỏ qua apt update/install."
        return 0
    fi
    echo "[1/8] Đang cập nhật hệ thống..."
    "${SUDO[@]}" apt update
    if [ $? -ne 0 ]; then
        echo "Lỗi khi cập nhật hệ thống. Vui lòng kiểm tra lại mạng/apt."
        exit 1
    fi

    echo "[1/8] Đang cài đặt các gói cần thiết..."
    # Giữ nguyên 4 gói gốc của bạn, bổ sung thêm gói cần cho các bước sau:
    # qemu-utils (qemu-img convert/resize), ovmf (firmware UEFI),
    # wget/curl/tar (tải image + noVNC), websockify (noVNC server; gói novnc của apt
    # đã cũ nên không cài nữa - script tải noVNC latest trực tiếp từ GitHub),
    # iproute2 (ss kiểm tra port), psmisc (fuser tìm tiến trình giữ port),
    # procps (ps/pkill tối ưu RAM)
    "${SUDO[@]}" apt install -y qemu-kvm qemu-utils ovmf unzip cpulimit python3-pip python3 wget curl tar websockify iproute2 psmisc procps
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
# 3. Chọn hệ điều hành, tải image (disk.img/QCOW2), chuyển QCOW2 -> Raw, resize 450GB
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

# Tải image về đúng tên đích (ở đây là /mnt/disk.img).
# resume=1: tải nối vào file đang có (wget -c / curl -C -) - dùng khi file đã tải dở/đã đủ nhưng chưa convert.
# resume=0: xoá file cũ rồi tải sạch từ đầu - dùng khi tải mới hoặc đổi OS.
download_image() {
    local url="$1" dest="$2" resume="${3:-0}"
    local dl_rc=0

    echo "[3/8] Đang tải image về $dest ..."
    echo "      URL: $url"
    # Bảo mật: chỉ tải từ https, tránh bị MITM chèn image giả qua http thuần
    case "$url" in
        https://*) ;;
        *) echo "Lỗi bảo mật: chỉ cho phép tải image qua https (URL hiện tại: $url)"; return 1 ;;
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
        # wget -c lên file đã tải đủ có thể bị server trả 416 và báo lỗi (exit 8);
        # nếu qemu-img vẫn đọc được file thì coi như đã tải đủ, tiếp tục convert.
        if [ $dl_rc -ne 0 ] && [ "$resume" = "1" ]; then
            if [ -n "$(detect_image_format "$dest")" ]; then
                echo "[3/8] Lưu ý: tải bổ sung báo lỗi (file có thể đã tải đủ từ trước). qemu-img vẫn đọc được, tiếp tục."
                dl_rc=0
            fi
        fi
    elif command -v curl >/dev/null 2>&1; then
        if [ "$resume" = "1" ]; then
            curl -L -C - --fail -o "$dest" "$url"
        else
            curl -L --fail -o "$dest" "$url"
        fi
        dl_rc=$?
        # curl -C - lên file đã tải đủ sẽ bị server trả 416 và báo lỗi;
        # nếu qemu-img vẫn đọc được file thì coi như đã tải đủ, tiếp tục convert.
        if [ $dl_rc -ne 0 ] && [ "$resume" = "1" ]; then
            if [ -n "$(detect_image_format "$dest")" ]; then
                echo "[3/8] Lưu ý: tải bổ sung báo lỗi (file có thể đã tải đủ từ trước). qemu-img vẫn đọc được, tiếp tục."
                dl_rc=0
            fi
        fi
    else
        echo "Lỗi: không có wget hoặc curl để tải image."
        return 1
    fi

    if [ $dl_rc -ne 0 ] || [ ! -s "$dest" ]; then
        echo "Lỗi khi tải image. Vui lòng kiểm tra lại mạng và URL."
        return 1
    fi

    # Ghi lại URL nguồn để lần chạy sau không resume nhầm sang OS khác.
    # File có thể thuộc root từ lần chạy trước: script luôn ở root shell
    # (sudo su) nên ghi thẳng được; tee là lớp dự phòng cuối.
    if ! printf '%s' "$url" >"$DISK_SOURCE_FILE" 2>/dev/null; then
        printf '%s' "$url" | "${SUDO[@]}" tee "$DISK_SOURCE_FILE" >/dev/null 2>&1 || true
    fi
    return 0
}

# Chuyển /mnt/disk.img từ QCOW2 sang Raw bằng qemu-img.
# Chỉ convert MỘT lần duy nhất: từ disk.img (QCOW2) ra file tạm đuôi .img
# ($DISK_CONVERT_TMP) bằng qemu-img convert -O raw. KHÔNG convert ra file
# .raw rồi lại convert/đổi sang .img. Kiểm tra file tạm đúng đuôi .img +
# đúng ruột Raw rồi mới mv thay thế disk.img và kiểm tra lại lần cuối.
# Không convert trực tiếp lên cùng file (input = output sẽ lỗi/hỏng).
# Nếu convert thất bại thì giữ nguyên disk.img (QCOW2) để chạy lại/thử lại được.
convert_disk_img() {
    local img_format=""
    img_format=$(detect_image_format "$DISK_IMG")
    echo "[3/8] Định dạng $DISK_IMG: ${img_format:-không xác định được}"

    if [ "$img_format" = "raw" ]; then
        echo "[3/8] $DISK_IMG đã là Raw, không cần convert."
        return 0
    fi

    # Cảnh báo dung lượng trống (file Raw cần chỗ chứa virtual-size, trừ phần sparse)
    local virt_bytes="" avail_bytes=""
    virt_bytes=$(qemu-img info --output=json "$DISK_IMG" 2>/dev/null | grep -o '"virtual-size": *[0-9]*' | grep -o '[0-9][0-9]*' | head -n 1)
    avail_bytes=$(df -PB1 "$MNT" 2>/dev/null | awk 'NR==2 {print $4}')
    if [ -n "$virt_bytes" ] && [ -n "$avail_bytes" ] && [ "$avail_bytes" -lt "$virt_bytes" ]; then
        echo "[3/8] Cảnh báo: dung lượng trống tại /mnt nhỏ hơn virtual-size của image."
        echo "      qemu-img convert tạo file sparse ở vùng rỗng nên thường vẫn chạy được; nếu báo hết dung lượng, hãy giải phóng chỗ trống rồi chạy lại."
    fi

    echo "[3/8] Đang chuyển QCOW2 sang Raw bằng qemu-img (một lần duy nhất, ra thẳng file đuôi .img)..."
    echo "      $DISK_IMG (QCOW2) -> $DISK_CONVERT_TMP (Raw, đuôi .img) -> $DISK_IMG"
    rm -f "$DISK_CONVERT_TMP" "$MNT/disk.raw.tmp" || true
    # Không ép "-f qcow2": để qemu-img tự nhận diện định dạng đầu vào
    if ! qemu-img convert -O raw -p "$DISK_IMG" "$DISK_CONVERT_TMP"; then
        echo "Lỗi khi convert QCOW2 sang Raw bằng qemu-img. Thông tin image:"
        qemu-img info "$DISK_IMG" || true
        rm -f "$DISK_CONVERT_TMP" || true
        return 1
    fi

    # Kiểm tra file tạm ngay sau convert: đúng đuôi .img VÀ ruột thật là Raw
    case "$DISK_CONVERT_TMP" in
        *.img) ;;
        *) echo "Lỗi: file tạm sau convert phải có đuôi .img (hiện tại: $DISK_CONVERT_TMP)."; rm -f "$DISK_CONVERT_TMP" || true; return 1 ;;
    esac
    local out_format=""
    out_format=$(detect_image_format "$DISK_CONVERT_TMP")
    if [ "$out_format" != "raw" ]; then
        echo "Lỗi: file sau convert không phải Raw (định dạng: ${out_format:-không xác định được}). Giữ nguyên $DISK_IMG gốc, không thay thế."
        rm -f "$DISK_CONVERT_TMP" || true
        return 1
    fi
    # Quy tắc tên file: Raw dùng đuôi .img, file đích phải đúng tên disk.img
    case "$DISK_IMG" in
        *.img) ;;
        *) echo "Lỗi: tên file Raw đích phải có đuôi .img (hiện tại: $DISK_IMG)."; rm -f "$DISK_CONVERT_TMP" || true; return 1 ;;
    esac

    if ! mv -f "$DISK_CONVERT_TMP" "$DISK_IMG"; then
        echo "Lỗi khi thay thế $DISK_IMG bằng file Raw vừa convert ($DISK_CONVERT_TMP)."
        return 1
    fi
    # Bảo mật: ổ đĩa VM chứa toàn bộ dữ liệu guest -> chỉ owner đọc/ghi (600).
    # QEMU chạy bằng root vẫn mở được nhờ quyền root.
    chmod 600 "$DISK_IMG" 2>/dev/null || true
    # Kiểm tra lại lần cuối sau khi đổi tên: disk.img phải đúng đuôi .img
    # và ruột thật được qemu-img nhận diện là Raw
    case "$DISK_IMG" in
        *.img) ;;
        *) echo "Lỗi: sau convert, $DISK_IMG không đúng đuôi .img."; return 1 ;;
    esac
    local final_format=""
    final_format=$(detect_image_format "$DISK_IMG")
    if [ "$final_format" != "raw" ]; then
        echo "Lỗi: sau convert, $DISK_IMG không phải Raw (định dạng: ${final_format:-không xác định được})."
        return 1
    fi
    echo "[3/8] Convert hoàn tất và đã kiểm tra: $DISK_IMG là Raw (.img) ($(du -h "$DISK_IMG" | cut -f1))"
    return 0
}

choose_and_download_os() {
    local preselected_url="" prev_src=""

    # FAST_RUN: disk.img đã là Raw hoàn chỉnh -> bỏ qua chọn OS, tải và convert,
    # chạy QEMU ngay. Muốn đổi OS: xoá disk.img rồi chạy lại, hoặc FAST_RUN=0.
    if [ "$FAST_RUN" = "1" ] && [ -f "$DISK_IMG" ] && [ -s "$DISK_IMG" ]; then
        if disk_img_is_complete_raw "$DISK_IMG"; then
            echo "[3/8] FAST_RUN: đã có $DISK_IMG (Raw hoàn chỉnh), bỏ qua chọn OS/tải/convert để chạy QEMU ngay."
            echo "      Muốn tải lại OS khác: xoá $DISK_IMG rồi chạy lại, hoặc FAST_RUN=0 bash minhneko-ghcsvm.sh (trong root shell sudo su)"
            if [ -f "$MNT/disk.qcow2" ]; then
                echo "[3/8] Xoá file cũ $MNT/disk.qcow2 không còn cần thiết (đã có $DISK_IMG)..."
                rm -f "$MNT/disk.qcow2" || true
            fi
            resize_disk
            return 0
        fi
    fi

    # FAST_RUN + còn file QCOW2 tải dở: dùng lại URL đã lưu thay vì hỏi chọn OS
    if [ "$FAST_RUN" = "1" ] && [ -f "$DISK_SOURCE_FILE" ]; then
        prev_src=$(cat "$DISK_SOURCE_FILE" 2>/dev/null || true)
        case "$prev_src" in
            "$UBUNTU_2204_URL"|"$UBUNTU_2404_URL") preselected_url="$prev_src" ;;
        esac
    fi

    if [ -n "$preselected_url" ]; then
        IMAGE_URL="$preselected_url"
        echo "[3/8] FAST_RUN: dùng lại image đã chọn trước đây, bỏ qua menu chọn OS."
    else
        echo "[3/8] Chọn một trong số hệ điều hành dưới đây (tôi sẽ update dần dần những hệ điều hành khác):"
        echo "1. Ubuntu 22.04 LTS"
        echo "2. Ubuntu 24.04 LTS"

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
            os_choice=$(printf '%s' "$os_choice" | tr -d ' \r\t.')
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
    fi

    # Tự động đổi tên file tải của bản cũ (disk.qcow2) sang disk.img nếu còn sót
    if [ -f "$MNT/disk.qcow2" ]; then
        if [ ! -f "$DISK_IMG" ]; then
            echo "[3/8] Phát hiện file tải cũ $MNT/disk.qcow2, đang đổi tên thành $DISK_IMG..."
            mv "$MNT/disk.qcow2" "$DISK_IMG" || true
        else
            echo "[3/8] Phát hiện file cũ $MNT/disk.qcow2 không còn cần thiết (đã có $DISK_IMG), đang xoá để giải phóng dung lượng..."
            rm -f "$MNT/disk.qcow2" || true
        fi
    fi

    # Đã có disk.img thì xử lý theo định dạng thật bên trong file
    if [ -f "$DISK_IMG" ] && [ -s "$DISK_IMG" ]; then
        existing_format=$(detect_image_format "$DISK_IMG")
        existing_bytes=$(stat -c%s "$DISK_IMG" 2>/dev/null || echo 0)

        # Đã là Raw hoàn chỉnh (đúng đuôi .img + ruột Raw + >1GB) -> bỏ qua tải + convert
        if disk_img_is_complete_raw "$DISK_IMG"; then
            prev_url=$(cat "$DISK_SOURCE_FILE" 2>/dev/null || true)
            if [ -n "$prev_url" ] && [ "$prev_url" != "$IMAGE_URL" ]; then
                echo "[3/8] Cảnh báo: $DISK_IMG hiện tại thuộc về image khác với lựa chọn lần này."
                echo "      Script giữ nguyên disk cũ (không tự xoá ổ đĩa của VM). Muốn đổi OS thì xoá $DISK_IMG rồi chạy lại script."
            fi
            echo "[3/8] Đã có $DISK_IMG (raw, $(du -h "$DISK_IMG" | cut -f1)). Bỏ qua bước tải và convert."
            echo "      (Xoá $DISK_IMG rồi chạy lại script nếu muốn tải lại image.)"
            resize_disk
            return 0
        fi

        # Còn là QCOW2 (tải xong nhưng chưa convert, hoặc tải dở) -> không tải mới, convert ngay
        if [ "$existing_format" = "qcow2" ]; then
            prev_url=$(cat "$DISK_SOURCE_FILE" 2>/dev/null || true)
            if [ -n "$prev_url" ] && [ "$prev_url" != "$IMAGE_URL" ]; then
                echo "[3/8] $DISK_IMG hiện tại thuộc về image khác URL đã chọn, đang xoá để tải lại đúng hệ điều hành..."
                rm -f "$DISK_IMG" "$DISK_SOURCE_FILE" || true
            else
                echo "[3/8] Đã có $DISK_IMG ở định dạng QCOW2. Bỏ qua bước tải mới, sẽ convert sang Raw ngay."
                # Tải bổ sung để hoàn tất nếu lần trước tải dở; mạng lỗi thì vẫn thử convert file hiện có
                if ! download_image "$IMAGE_URL" "$DISK_IMG" 1; then
                    echo "[3/8] Cảnh báo: tải bổ sung thất bại, thử convert file hiện có..."
                fi
                if ! convert_disk_img; then
                    echo "[3/8] Convert thất bại (file có thể tải dở/hỏng). Đang tải lại image từ đầu rồi convert..."
                    rm -f "$DISK_IMG" "$DISK_SOURCE_FILE" || true
                    download_image "$IMAGE_URL" "$DISK_IMG" 0 || exit 1
                    convert_disk_img || exit 1
                fi
                resize_disk
                return 0
            fi
        else
            echo "[3/8] $DISK_IMG hiện tại không đọc được/không rõ định dạng, đang tải lại từ đầu..."
            rm -f "$DISK_IMG" "$DISK_SOURCE_FILE" || true
        fi
    fi

    # Tải mới: tên file là disk.img (nội dung QCOW2), tải xong chuyển QCOW2 -> Raw bằng qemu-img
    download_image "$IMAGE_URL" "$DISK_IMG" 0 || exit 1
    convert_disk_img || exit 1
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
        # File đích luôn là Raw (.img) ở bước này: qemu-img resize không dùng được
        # cho raw thuần (sẽ lỗi) nên chỉ dùng truncate để nới dài file sparse.
        # truncate chỉ tăng kích thước, không ghi đè dữ liệu đầu file.
        if ! "${SUDO[@]}" truncate -s "${DISK_SIZE_GB}G" "$DISK_IMG"; then
            echo "Lỗi khi resize $DISK_IMG lên ${DISK_SIZE_GB}GB."
            exit 1
        fi
        new_size=$(stat -c%s "$DISK_IMG" 2>/dev/null || echo 0)
        if [ "$new_size" -lt "$target_size" ]; then
            echo "Lỗi: resize thất bại, $DISK_IMG vẫn chỉ có $new_size bytes (cần $target_size)."
            exit 1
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

    # FAST_RUN: firmware đã copy sẵn trong /mnt -> dùng luôn, khỏi copy lại
    if [ "$FAST_RUN" = "1" ]; then
        if [ -f "$OVMF_CODE_DST" ] && [ -s "$OVMF_CODE_DST" ] && [ -f "$OVMF_VARS_DST" ] && [ -s "$OVMF_VARS_DST" ]; then
            OVMF_MODE="split"
            echo "[4/8] FAST_RUN: đã có OVMF split trong /mnt, bỏ qua copy."
            return 0
        fi
        if [ -f "$OVMF_SINGLE_DST" ] && [ -s "$OVMF_SINGLE_DST" ]; then
            OVMF_MODE="single"
            echo "[4/8] FAST_RUN: đã có OVMF đơn trong /mnt, bỏ qua copy."
            return 0
        fi
    fi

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
        "${SUDO[@]}" install -m 0644 "$code_src" "$OVMF_CODE_DST"
        # VARS là nơi VM ghi biến EFI/boot order: chỉ copy lần đầu, các lần chạy sau
        # giữ nguyên file đã có để không reset trạng thái EFI của VM.
        if [ -f "$OVMF_VARS_DST" ] && [ -s "$OVMF_VARS_DST" ]; then
            echo "[4/8] Giữ nguyên $OVMF_VARS_DST hiện có (bảo toàn biến EFI/boot order)."
        else
            "${SUDO[@]}" install -m 0644 "$vars_src" "$OVMF_VARS_DST"
            echo "[4/8] OVMF (split): VARS=$vars_src -> $OVMF_VARS_DST"
        fi
        echo "[4/8] OVMF (split): CODE=$code_src -> $OVMF_CODE_DST"
    elif [ -n "$single_src" ]; then
        OVMF_MODE="single"
        # File đơn chứa cả CODE+VARS (ghi được): giữ nguyên nếu đã có để bảo toàn biến EFI
        if [ -f "$OVMF_SINGLE_DST" ] && [ -s "$OVMF_SINGLE_DST" ]; then
            echo "[4/8] Giữ nguyên $OVMF_SINGLE_DST hiện có (bảo toàn biến EFI/boot order)."
        else
            "${SUDO[@]}" install -m 0644 "$single_src" "$OVMF_SINGLE_DST"
            echo "[4/8] OVMF (single): $single_src -> $OVMF_SINGLE_DST"
        fi
    else
        echo "Lỗi: không tìm thấy file OVMF nào trong /usr/share/OVMF, /usr/share/ovmf, /usr/share/qemu."
        echo "     Gói ovmf có thể chưa cài đúng. Chạy lại: apt install -y ovmf (đang ở root shell sudo su)"
        exit 1
    fi
}

# =====================================================================
# 5. Chọn cấu hình VM
# =====================================================================
VM_VCPU=""
VM_CORES=""
VM_RAM=""
apply_vm_spec() {
    case "$1" in
        1) VM_VCPU=2; VM_CORES=2; VM_RAM="7G" ;;
        2) VM_VCPU=4; VM_CORES=4; VM_RAM="15G" ;;
        *) return 1 ;;
    esac
}

choose_vm_spec() {
    # Thứ tự ưu tiên: VM_SPEC=1|2 (biến môi trường) -> cấu hình đã lưu ở lần chạy
    # trước (FAST_RUN) -> hỏi người dùng rồi lưu lại. Nhờ vậy lần chạy lại đủ điều
    # kiện sẽ không dừng ở menu mà chạy QEMU ngay.
    if [ -n "$VM_SPEC" ]; then
        apply_vm_spec "$VM_SPEC"
        echo "[5/8] Dùng cấu hình VM_SPEC=$VM_SPEC (bỏ qua menu): ${VM_VCPU}vCPU | ${VM_RAM} RAM | ${DISK_SIZE_GB}GB Disk"
        printf '%s' "$VM_SPEC" >"$VM_SPEC_FILE" 2>/dev/null || true
        return 0
    fi
    if [ "$FAST_RUN" = "1" ] && [ -f "$VM_SPEC_FILE" ]; then
        local saved_spec=""
        saved_spec=$(cat "$VM_SPEC_FILE" 2>/dev/null | tr -d ' \r\n\t')
        case "$saved_spec" in
            1|2)
                apply_vm_spec "$saved_spec"
                echo "[5/8] FAST_RUN: dùng cấu hình đã lưu (${VM_VCPU}vCPU | ${VM_RAM} RAM | ${DISK_SIZE_GB}GB Disk), bỏ qua menu."
                echo "      Muốn chọn lại: xoá $VM_SPEC_FILE hoặc chạy FAST_RUN=0."
                return 0
                ;;
        esac
    fi

    echo "[5/8] Chọn cấu hình VM:"
    echo "1. 2vCPU | 7GB RAM | 450GB Disk"
    echo "2. 4vCPU | 15GB RAM | 450GB Disk"

    spec_choice=""
    attempts=0
    while true; do
        attempts=$((attempts + 1))
        if [ "$attempts" -gt 10 ]; then
            echo "Lỗi: nhập lựa chọn quá 10 lần (hoặc hết input từ terminal). Vui lòng chạy lại script."
            exit 1
        fi
        read -r -p "Nhập lựa chọn (1/2): " spec_choice <"$TTY" || spec_choice="${spec_choice:-}"
        spec_choice=$(printf '%s' "$spec_choice" | tr -d ' \r\t.')
        case "$spec_choice" in
            1|2) break ;;
            *) echo "Lựa chọn không hợp lệ. Vui lòng nhập 1 hoặc 2." ;;
        esac
    done

    apply_vm_spec "$spec_choice"
    case "$spec_choice" in
        1) echo "Đã chọn: 2vCPU | 7GB RAM | 450GB Disk" ;;
        2) echo "Đã chọn: 4vCPU | 15GB RAM | 450GB Disk" ;;
    esac
    # Lưu lựa chọn để lần chạy sau FAST_RUN dùng lại, không hỏi menu nữa
    printf '%s' "$spec_choice" >"$VM_SPEC_FILE" 2>/dev/null || true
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

    # Tắt tiến trình desktop/tiện ích nặng mà GHCS không cần (chỉ khi đang chạy).
    # Dùng pkill theo tên tiến trình (không -f) để tránh bắn nhầm tiến trình khác
    # chỉ tình cờ chứa chuỗi này trong dòng lệnh của nó.
    for proc in tracker-miner-fs-3 tracker-extract gnome-software evolution-alarm-notify; do
        run_priv pkill -x "$proc" >/dev/null 2>&1 || run_priv pkill "$proc" >/dev/null 2>&1 || true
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
    local self_pid="$$" parent_pid="" old_pid="" pidfile="" proc_comm="" proc_cmd="" expect_comm="" is_ours=0
    parent_pid=$(run_priv ps -o ppid= -p "$$" 2>/dev/null | tr -d ' ' || true)
    for pidfile in "$QEMU_PIDFILE" "$NOVNC_PIDFILE" "$CPULIMIT_PIDFILE"; do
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
        # chỉ kill khi tiến trình còn sống đúng là QEMU/websockify/cpulimit của
        # script này (khớp tên trong /proc/<pid>/comm hoặc cmdline chứa minhneko).
        proc_comm=$(run_priv ps -o comm= -p "$old_pid" 2>/dev/null | tr -d ' ' || true)
        proc_cmd=$(run_priv ps -o args= -p "$old_pid" 2>/dev/null || true)
        case "$pidfile" in
            "$QEMU_PIDFILE") expect_comm="qemu-system-x86_64|kvm" ;;
            "$NOVNC_PIDFILE") expect_comm="websockify|python3" ;;
            "$CPULIMIT_PIDFILE") expect_comm="cpulimit" ;;
            *) expect_comm="" ;;
        esac
        is_ours=0
        if [ -n "$expect_comm" ] && printf '%s' "$proc_comm" | grep -Eq "^($expect_comm)$"; then
            is_ours=1
        fi
        case "$proc_cmd" in
            *minhneko-ghcsvm*|*"$DISK_IMG"*|*"cpulimit"*) is_ours=1 ;;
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
            echo "     Hãy chạy lại trong root shell: sudo su rồi bash minhneko-ghcsvm.sh, hoặc tắt tiến trình đang giữ port rồi chạy lại."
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
            qemu-system-x86_64|kvm|websockify|cpulimit|python*|node*) ;;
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
        echo "     ví dụ: NOVNC_PORT=6081 VNC_PORT=1 RDP_HOST_PORT=3390 bash minhneko-ghcsvm.sh"
        exit 1
    fi
    echo "[*] Đã giải phóng port $port ($label)."
}

start_vm() {
    echo "[7/8] Đang khởi chạy VM...."

    stop_old_processes

    QEMU_BIN=$(command -v qemu-system-x86_64 || command -v kvm || true)
    if [ -z "$QEMU_BIN" ]; then
        echo "Lỗi: không tìm thấy qemu-system-x86_64/kvm. Kiểm tra lại gói qemu-kvm."
        exit 1
    fi

    # Luôn chạy KVM (GHCS luôn có KVM): không check /dev/kvm, không fallback TCG.
    # host đã bao gồm pae/nx; +svm chỉ dùng trên AMD có SVM, GHCS (Intel) không có -> bỏ đi để tránh lỗi
    ACCEL="kvm"
    CPU_MODEL="host,+topoext,hv_relaxed,hv_spinlocks=0x1fff,hv-vapic,hv-time,kvm=on"
    echo "[7/8] Chạy VM bằng KVM (accel=kvm, cpu=host)"

    # Kiểm tra sớm: disk phải tồn tại, đúng đuôi .img và ruột Raw trước khi gọi QEMU
    if [ ! -f "$DISK_IMG" ]; then
        echo "Lỗi: không tìm thấy file ổ đĩa $DISK_IMG. Hãy chạy lại từ đầu (FAST_RUN=0) để tải/convert."
        exit 1
    fi
    case "$DISK_IMG" in
        *.img) ;;
        *) echo "Lỗi: file ổ đĩa Raw phải có đuôi .img (hiện tại: $DISK_IMG)"; exit 1 ;;
    esac
    if [ "$(detect_image_format "$DISK_IMG")" != "raw" ]; then
        echo "Lỗi: $DISK_IMG chưa phải Raw (định dạng: $(detect_image_format "$DISK_IMG" || echo không xác định))."
        echo "     Hãy xoá file và chạy lại, hoặc FAST_RUN=0 để convert lại từ QCOW2."
        exit 1
    fi

    # Port nào bị chiếm thì kill tiến trình giữ port đó (tiến trình cũ đã tắt ở trên)
    ensure_port_free "$VNC_ACTUAL_PORT" "VNC"
    ensure_port_free "$RDP_HOST_PORT" "RDP hostfwd"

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

    # Tham số ổ đĩa: NVMe (mặc định) hoặc virtio-blk.
    # NVMe: gắn drive dạng if=none,id=nvme0 rồi thêm controller nvme (serial cố định
    # để guest nhận diện ổn định). VM_DISK_TYPE=virtio để quay lại virtio-blk cũ.
    DISK_ARGS=()
    if [ "$VM_DISK_TYPE" = "nvme" ]; then
        DISK_ARGS=(
            -drive "file=$DISK_IMG,format=raw,if=none,id=nvme0,cache=writeback"
            -device "nvme,drive=nvme0,serial=minhneko"
        )
        echo "[7/8] Ổ đĩa: NVMe (drive nvme0, serial=minhneko)"
    else
        DISK_ARGS=(
            -drive "file=$DISK_IMG,format=raw,if=virtio,cache=writeback"
        )
        echo "[7/8] Ổ đĩa: virtio-blk (VM_DISK_TYPE=virtio)"
    fi

    # Tham số GPU: virtio-gpu-pci (mặc định) hoặc VGA std nếu guest thiếu driver virtio-gpu
    GPU_ARGS=()
    if [ "$VM_GPU" = "virtio" ]; then
        GPU_ARGS=(-vga none -device virtio-gpu-pci,max_outputs=1)
        echo "[7/8] GPU: virtio-gpu-pci (đặt VM_GPU=std nếu màn hình trắng)"
    else
        GPU_ARGS=(-vga std)
        echo "[7/8] GPU: VGA std (VM_GPU=std)"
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
        "${GPU_ARGS[@]}" \
        -device qemu-xhci,id=usb0 \
        -device usb-tablet,bus=usb0.0 \
        -device virtio-balloon-pci \
        -device virtio-serial-pci \
        -device virtio-rng-pci \
        -device virtio-net-pci,netdev=n0 \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${RDP_HOST_PORT}-:3389" \
        -boot order=c \
        "${DISK_ARGS[@]}" \
        "${OVMF_ARGS[@]}" \
        -uuid "$VM_UUID" \
        -vnc "127.0.0.1:$VNC_DISPLAY" \
        -chardev "file,id=console0,path=$VM_CONSOLE_LOG,logappend=on" \
        -serial chardev:console0

    if [ $? -ne 0 ]; then
        echo "Lỗi: QEMU không khởi động được. Kiểm tra log và file disk (script luôn chạy KVM, không dùng TCG)."
        echo "     Thử chạy thủ công để xem lỗi đầy đủ:"
        echo "     $QEMU_BIN -machine q35,usb=on,accel=$ACCEL -cpu $CPU_MODEL -m $VM_RAM -drive file=$DISK_IMG,format=raw,if=none,id=nvme0 -device nvme,drive=nvme0,serial=minhneko -vnc 127.0.0.1:$VNC_DISPLAY -display none"
        if [ "$VM_DISK_TYPE" = "nvme" ]; then
            echo "     Nếu lỗi liên quan ổ đĩa NVMe, thử lại bằng virtio-blk: VM_DISK_TYPE=virtio bash minhneko-ghcsvm.sh"
        fi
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
    echo "[7/8] VM đang chạy, PID=$VM_PID (pidfile: $QEMU_PIDFILE)"

    # cpulimit theo PID (bản nháp dùng "cpulimit -- sudo kvm -daemonize" sẽ mất track PID).
    # Cờ "-m" của cpulimit là --monitor-forks (hợp lệ, theo dõi cả tiến trình con/fork
    # của QEMU) chứ không phải của timeout. Script luôn ở root shell (sudo su) nên
    # cpulimit theo dõi được QEMU của root. Dùng -b để chạy nền, kiểm tra PID sống rồi ghi pidfile.
    if command -v cpulimit >/dev/null 2>&1; then
        "${SUDO[@]}" cpulimit -b -m -l 80 -p "$VM_PID" -o "$MNT/cpulimit.log" >/dev/null 2>&1 || true
        sleep 1
        CPULIMIT_PID=""
        if command -v pgrep >/dev/null 2>&1; then
            # Thêm ranh giới số sau PID để không khớp nhầm "-p 1234" khi tìm "-p 123".
            # run_priv chạy thẳng (đã là root sudo su) vì cpulimit thuộc root, pgrep thường không thấy.
            CPULIMIT_PID=$(run_priv pgrep -n -f "cpulimit.*-p ${VM_PID}([[:space:]]|$)" 2>/dev/null || true)
        fi
        if [ -n "$CPULIMIT_PID" ] && pid_alive "$CPULIMIT_PID"; then
            echo "$CPULIMIT_PID" >"$CPULIMIT_PIDFILE"
            echo "[7/8] Đã giới hạn CPU cho QEMU bằng cpulimit -l 80 (QEMU PID $VM_PID, cpulimit PID $CPULIMIT_PID), log: $MNT/cpulimit.log"
        else
            echo "[7/8] Cảnh báo: cpulimit không chạy được (có thể thiếu quyền theo dõi PID $VM_PID). Bỏ qua giới hạn CPU."
            rm -f "$CPULIMIT_PIDFILE" || true
        fi
    else
        echo "[7/8] Cảnh báo: không có cpulimit, bỏ qua giới hạn CPU."
    fi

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
            echo "[7/8] VNC đang nghe trên port $VNC_ACTUAL_PORT (display :$VNC_DISPLAY, chỉ localhost)"
        else
            echo "[7/8] Cảnh báo: chưa thấy VNC port $VNC_ACTUAL_PORT sau 10s. Kiểm tra log $VM_CONSOLE_LOG"
        fi
    else
        echo "[7/8] VNC sẽ nghe trên port $VNC_ACTUAL_PORT (display :$VNC_DISPLAY) - không có ss để kiểm tra."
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
    echo "[8/8] Đang cài đặt/chạy noVNC latest âm thầm (port $NOVNC_PORT -> VNC $VNC_ACTUAL_PORT)..."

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
        echo "[8/8] NOVNC_SKIP_DOWNLOAD=1: dùng noVNC đã có tại $NOVNC_DIR (bỏ qua tải)."
    else
        if [ -z "$NOVNC_VERSION" ]; then
            echo "[8/8] Đang lấy phiên bản noVNC latest từ GitHub..."
            if ! resolved_ver=$(resolve_novnc_latest_tag); then
                if [ -n "$installed_ver" ] && [ -f "$NOVNC_DIR/vnc.html" ]; then
                    NOVNC_VERSION="$installed_ver"
                    need_download=0
                    echo "[8/8] Cảnh báo: không lấy được latest (mạng?), dùng bản đã cài $NOVNC_VERSION."
                else
                    NOVNC_VERSION="v1.7.0"
                    echo "[8/8] Cảnh báo: không lấy được latest (mạng?), dùng fallback v1.7.0"
                fi
            else
                NOVNC_VERSION="$resolved_ver"
            fi
        fi
        # Đã cài đúng phiên bản cần dùng -> bỏ qua tải
        if [ "$need_download" -eq 1 ] && [ -f "$NOVNC_DIR/vnc.html" ] && [ "$installed_ver" = "$NOVNC_VERSION" ]; then
            need_download=0
            echo "[8/8] Đã có noVNC $NOVNC_VERSION tại $NOVNC_DIR. Bỏ qua tải."
        elif [ "$need_download" -eq 1 ] && [ -f "$NOVNC_DIR/vnc.html" ]; then
            echo "[8/8] noVNC hiện tại (${installed_ver:-không rõ phiên bản}) khác $NOVNC_VERSION, sẽ tải bản mới."
        fi
    fi

    if [ "$need_download" -eq 1 ]; then
        NOVNC_TARBALL_URL="https://github.com/novnc/noVNC/archive/refs/tags/${NOVNC_VERSION}.tar.gz"
        echo "[8/8] Sẽ dùng noVNC $NOVNC_VERSION ($NOVNC_TARBALL_URL)"
        echo "[8/8] Đang tải noVNC $NOVNC_VERSION về $NOVNC_DIR ..."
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
        echo "[8/8] Đã cài noVNC $NOVNC_VERSION vào $NOVNC_DIR"
    fi

    NOVNC_WEB_ROOT="$NOVNC_DIR"
    if [ ! -f "$NOVNC_WEB_ROOT/vnc.html" ]; then
        echo "Lỗi: không tìm thấy vnc.html trong $NOVNC_WEB_ROOT"
        exit 1
    fi

    WEBSOCKIFY_BIN=$(command -v websockify || true)
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "[8/8] Chưa có websockify, đang cài bằng pip3..."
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

    if [ "$NOVNC_BIND" != "127.0.0.1" ]; then
        echo "[8/8] Cảnh báo bảo mật: noVNC đang nghe trên $NOVNC_BIND:$NOVNC_PORT mà không có xác thực."
        echo "      Bất kỳ ai truy cập được port này đều điều khiển được VM qua VNC. Chỉ dùng khi thực sự cần."
    fi

    # Chạy âm thầm (nền + log ra file), ghi pidfile để dừng lại khi cần.
    # Mặc định chỉ nghe 127.0.0.1 (NOVNC_BIND): GHCS forward port vẫn vào được
    # localhost, nhưng không lộ noVNC ra toàn bộ mạng. Đặt NOVNC_BIND=0.0.0.0
    # nếu cần truy cập từ máy khác (đã cảnh báo ở trên).
    # Log noVNC có thể lộ thông tin phiên -> tạo file 600 trước khi ghi
    "${SUDO[@]}" install -m 0600 /dev/null "$MNT/novnc.log" 2>/dev/null || true
    nohup "$WEBSOCKIFY_BIN" --web "$NOVNC_WEB_ROOT" "${NOVNC_BIND}:$NOVNC_PORT" "127.0.0.1:$VNC_ACTUAL_PORT" >"$MNT/novnc.log" 2>&1 &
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
    echo "[8/8] noVNC $NOVNC_VERSION đang chạy âm thầm, PID=$NOVNC_PID, web root: $NOVNC_WEB_ROOT"
    echo "      Log noVNC: $MNT/novnc.log"
    if [ "$novnc_listening" -ne 1 ]; then
        echo "[8/8] Cảnh báo: tiến trình websockify còn sống nhưng chưa thấy port $NOVNC_PORT đang nghe sau 5s."
        echo "      Kiểm tra log $MNT/novnc.log (có thể port bị chiếm bởi tiến trình khác hoặc websockify lỗi)."
    fi
}

print_done() {
    echo ""
    echo "=============================="
    echo "  HOÀN TẤT - VM ĐÃ ĐƯỢC KHỞI ĐỘNG"
    echo "=============================="
    echo "  Cấu hình VM : ${VM_VCPU}vCPU | ${VM_RAM} RAM | ${DISK_SIZE_GB}GB Disk ($DISK_IMG)"
    echo "  Disk file   : $DISK_IMG (Raw .img, $VM_DISK_TYPE)"
    echo "  Ổ đĩa VM    : $VM_DISK_TYPE (VM_DISK_TYPE=nvme|virtio để đổi)"
    echo "  noVNC bind  : $NOVNC_BIND:$NOVNC_PORT (127.0.0.1 = chỉ localhost, NOVNC_BIND=0.0.0.0 để mở ra ngoài)"
    echo "  noVNC       : http://localhost:$NOVNC_PORT/vnc.html   (mở port $NOVNC_PORT trên GHCS nếu cần) - bản $NOVNC_VERSION"
    echo "  VNC trực tiếp: localhost:$VNC_ACTUAL_PORT (display :$VNC_DISPLAY)"
    echo "  RDP forward : localhost:$RDP_HOST_PORT -> VM:3389 (user-mode networking)"
    echo "  GPU         : $VM_GPU"
    echo "  OVMF        : $OVMF_CODE_DST / $OVMF_VARS_DST / $OVMF_SINGLE_DST (mode: $OVMF_MODE)"
    echo "  PID VM      : $(cat "$QEMU_PIDFILE" 2>/dev/null || echo '?') (file $QEMU_PIDFILE)"
    echo "  PID noVNC   : $(cat "$NOVNC_PIDFILE" 2>/dev/null || echo '?') (file $NOVNC_PIDFILE)"
    echo "  Log VM      : $VM_CONSOLE_LOG"
    echo "  Log noVNC   : $MNT/novnc.log"
    echo ""
    echo "  Dừng VM:  kill \$(cat $QEMU_PIDFILE $NOVNC_PIDFILE $CPULIMIT_PIDFILE 2>/dev/null) 2>/dev/null; true"
    echo "  (Lần chạy sau: port VNC/RDP/noVNC bị chiếm sẽ tự được kill để giải phóng.)"
    echo "=============================="
}

# ---------- Chạy chính ----------
install_packages
mount_large_disk
ensure_mnt_writable
# Dừng VM/noVNC cũ ngay từ đây để không ghi đè disk.img/OVMF đang được VM cũ dùng
# khi tải/convert/resize ở các bước sau
stop_old_processes
choose_and_download_os
setup_ovmf
choose_vm_spec
optimize_ram_ghcs
start_vm
start_novnc
print_done
