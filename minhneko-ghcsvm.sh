#!/bin/bash
# minhneko-ghcsvm.sh - Tao va khoi chay VM tren GHCS (GitHub Codespaces)
# Repo: VM-Scripts/MinhNeko-Group (thuc te tren GitHub: MinhNeko-Group/VM-Script)
# Cach dung: sudo bash minhneko-ghcsvm.sh
#   Co the ghi de bien qua moi truong, vi du:
#   sudo NOVNC_PORT=6080 VNC_PORT=0 bash minhneko-ghcsvm.sh
#
# Luong chay:
#   1. apt update + cai package can thiet (qemu-kvm, cpulimit, python3-pip, ...)
#   2. Mount o >500GB vao /mnt (neu /mnt chua duoc mount)
#   3. Chon OS (Ubuntu 22.04 / 24.04), tai image ve /mnt, chuyen QCOW2 -> Raw (disk.img),
#      resize disk len 450GB
#   4. Cai OVMF va copy firmware vao /mnt
#   5. Chon cau hinh VM: 1) 2vCPU|7GB|450GB  2) 4vCPU|15GB|450GB
#   6. Toi uu RAM tren GHCS (best-effort, khong lam dung script neu loi)
#   7. Khoi chay VM bang KVM/QEMU (Virtio GPU + card mang virtio-net-pci)
#   8. Tai/chay noVNC am tham: noVNC port 6080 -> VNC port 5900 (display :0)
#
# Cac bug da fix so voi ban nhap:
#   - "-spice port=${SPICE_PORT}" -> thay bang "-vnc :${VNC_DISPLAY}" (SPICE_PORT -> VNC_PORT)
#   - Bo chardev "spicevmc" vi khong con SPICE server (giu lai se khien QEMU loi khoi dong)
#   - "-soundhw hda" da bi deprecated/removed o QEMU moi -> "-device intel-hda + hda-duplex"
#   - "-vga virtio" deprecated -> "-vga none" + "-device virtio-gpu-pci" (Virtio GPU)
#   - "-net nic,..." deprecated -> "-device virtio-net-pci,netdev=n0" + "-netdev user,..." (them card mang)
#   - OVMF: Ubuntu 24.04 dung /usr/share/OVMF/OVMF_CODE.fd + OVMF_VARS.fd,
#     Ubuntu 22.04 dung /usr/share/ovmf/OVMF.fd -> script tu detect va copy vao /mnt
#   - Mount: ban nhap gan them so "1" mot cach mu quang ("/dev/${partition}1") -> sai voi
#     nvme0n1p1 / sdb1 / disk khong co partition. Ban fix mount dung "/dev/$partition".
#   - "sudo cpulimit ... -- sudo kvm -daemonize": cpulimit se bao con QEMU (child) chua
#     nhung khi QEMU fork daemonize, PID cua cpulimit khong con khop voi PID QEMU ->
#     start QEMU truoc (co -pidfile), roi cpulimit theo PID cua QEMU
#   - Them "-display none" de QEMU khong loi tren moi truong headless cua GHCS
#   - Bo "+svm,+pae,+nx" khoi -cpu: GHCS dung Intel (khong co SVM) va host da co san pae/nx
#   - Them format=raw/if=virtio cho o dia, -pidfile va serial log de debug khi VM khong len
#   - Detect dinh dang image bang qemu-img thay vi gia dinh luon la qcow2

set -o pipefail

# ---------- Bien cau hinh (co the ghi de bang bien moi truong) ----------
NOVNC_PORT="${NOVNC_PORT:-6080}"   # Port noVNC (mac dinh 6080)
VNC_PORT="${VNC_PORT:-0}"          # 0 = display :0 (port 5900). Neu >= 1000 thi hieu la port that, vd 5900
DISK_SIZE_GB="${DISK_SIZE_GB:-450}" # Dung luong disk VM sau khi resize
VM_UUID="${VM_UUID:-e47ddb84-fb4d-46f9-b531-14bb15156336}"
MNT="/mnt"                          # Moi thu deu bo vao /mnt
DISK_IMG="$MNT/disk.img"            # File o dia sau khi da chuyen sang Raw
QCOW2_TMP="$MNT/disk.qcow2"         # File tai ve (qcow2) truoc khi convert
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

# ---------- sudo (neu da la root thi khong can sudo) ----------
SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Loi: can sudo de chay script nay. Vui long chay bang root hoac cai sudo."
        exit 1
    fi
    SUDO=(sudo)
fi

# Doc tu terminal ke ca khi script duoc chay bang curl | bash
if { : </dev/tty; } 2>/dev/null; then
    TTY=/dev/tty
else
    TTY=/dev/stdin
fi

# Kiem tra bien port la so
case "$NOVNC_PORT" in
    ''|*[!0-9]*) echo "Loi: NOVNC_PORT phai la so (hien tai: $NOVNC_PORT)"; exit 1 ;;
esac
case "$VNC_PORT" in
    ''|*[!0-9]*) echo "Loi: VNC_PORT phai la so (hien tai: $VNC_PORT)"; exit 1 ;;
esac
case "$DISK_SIZE_GB" in
    ''|*[!0-9]*) echo "Loi: DISK_SIZE_GB phai la so (hien tai: $DISK_SIZE_GB)"; exit 1 ;;
esac

# Tinh VNC display/port thuc te tu VNC_PORT
if [ "$VNC_PORT" -ge 1000 ]; then
    VNC_ACTUAL_PORT="$VNC_PORT"
    VNC_DISPLAY=$((VNC_PORT - 5900))
else
    VNC_DISPLAY="$VNC_PORT"
    VNC_ACTUAL_PORT=$((5900 + VNC_PORT))
fi

if [ "$(uname -m)" != "x86_64" ]; then
    echo "Loi: script nay can may x86_64 (hien tai: $(uname -m))."
    exit 1
fi

echo "=============================="
echo "  MinhNeko GHCS VM"
echo "  NOVNC_PORT=$NOVNC_PORT | VNC_PORT=$VNC_PORT (display :$VNC_DISPLAY -> port $VNC_ACTUAL_PORT)"
echo "=============================="

# =====================================================================
# 1. Cap nhat he thong va cai dat goi can thiet
# =====================================================================
install_packages() {
    echo "[1/8] Dang cap nhat he thong..."
    "${SUDO[@]}" apt update
    if [ $? -ne 0 ]; then
        echo "Loi khi cap nhat he thong. Vui long kiem tra lai mang/apt."
        exit 1
    fi

    echo "[1/8] Dang cai dat cac goi can thiet..."
    # Giu nguyen 4 goi goc cua ban, bo sung them goi can cho cac buoc sau:
    # qemu-utils (qemu-img convert/resize), ovmf (firmware UEFI),
    # wget/curl/tar (tai image + noVNC), novnc/websockify (noVNC server),
    # iproute2 (ss kiem tra port), procps (ps/pkill toi uu RAM)
    "${SUDO[@]}" apt install -y qemu-kvm qemu-utils ovmf unzip cpulimit python3-pip python3 wget curl tar novnc websockify iproute2 procps
    if [ $? -ne 0 ]; then
        echo "Loi khi cap nhat he thong va cai dat cac goi can thiet. Vui long kiem tra lai."
        exit 1
    fi
    echo "[1/8] Cai dat goi hoan tat."
}

# =====================================================================
# 2. Mount o 500GB vao /mnt
# =====================================================================
# Tim phan vung >500GB chua mount bang lsblk JSON + python3 (chinh xac hon awk
# vi cot MOUNTPOINT rong lam lech cot cua awk). Fallback ve cach awk goc neu can.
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
            # Uu tien partition co san filesystem (fstype), roi den dung luong lon nhat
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

    # Fallback: cach awk nhu ban nhap (chi dung khi khong co python3/lsblk JSON)
    lsblk -b --output NAME,SIZE,MOUNTPOINT 2>/dev/null | awk '$2 > 500000000000 && $3 == "" {print $1}' | head -n 1
}

mount_large_disk() {
    echo "[2/8] Kiem tra phan vung da duoc mount vao /mnt..."
    "${SUDO[@]}" mkdir -p "$MNT"

    if mountpoint -q "$MNT" 2>/dev/null || mount | grep -q "on $MNT "; then
        echo "Phan vung da duoc mount vao /mnt. Tiep tuc..."
        return 0
    fi

    echo "Phan vung chua duoc mount. Dang tim phan vung lon hon 500GB..."
    partition=$(find_large_unmounted_partition)

    if [ -z "$partition" ]; then
        echo "Khong tim thay phan vung co dung luong lon hon 500GB chua duoc mount. Vui long kiem tra lai."
        echo "Danh sach o dia hien tai:"
        lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE || true
        exit 1
    fi

    # Neu tim thay ca o dia (disk) thi lay partition dau tien ben trong no.
    # Neu tim thay thang partition thi dung thang do, khong gan them so "1".
    target_dev="/dev/$partition"
    dev_type=$(lsblk -dn -o TYPE "/dev/$partition" 2>/dev/null || true)
    if [ "$dev_type" = "disk" ]; then
        child_part=$(lsblk -n -o NAME,TYPE "/dev/$partition" 2>/dev/null | awk '$2 == "part" {print $1; exit}')
        if [ -n "$child_part" ]; then
            target_dev="/dev/$child_part"
        fi
    fi

    echo "Da tim thay phan vung: $target_dev"
    "${SUDO[@]}" mount "$target_dev" "$MNT"
    if [ $? -ne 0 ]; then
        echo "Loi khi mount phan vung $target_dev vao /mnt. Vui long kiem tra lai."
        exit 1
    fi
    echo "Phan vung $target_dev da duoc mount vao /mnt."
}

# Dam bao thu muc /mnt ghi/duoc doc boi user dang chay QEMU (QEMU chay bang SUDO o buoc 7,
# nhung file tai/convert o cac buoc truoc co the thuoc user khac -> chmod 777 de tranh loi quyen)
ensure_mnt_writable() {
    "${SUDO[@]}" chmod 777 "$MNT" 2>/dev/null || true
}

# =====================================================================
# 3. Chon he dieu hanh, tai image, chuyen QCOW2 -> Raw, resize 450GB
# =====================================================================
choose_and_download_os() {
    echo "[3/8] Chon mot trong so he dieu hanh duoi day (se update dan dan nhung he dieu hanh khac):"
    echo "1. Ubuntu 22.04 LTS"
    echo "2. Ubuntu 24.04 LTS"

    os_choice=""
    while true; do
        read -r -p "Nhap lua chon (1/2): " os_choice <"$TTY" || os_choice=""
        case "$os_choice" in
            1|2) break ;;
            *) echo "Lua chon khong hop le. Vui long nhap 1 hoac 2." ;;
        esac
    done

    case "$os_choice" in
        1)
            echo "Da chon Ubuntu 22.04 LTS"
            IMAGE_URL="$UBUNTU_2204_URL"
            ;;
        2)
            echo "Da chon Ubuntu 24.04 LTS"
            IMAGE_URL="$UBUNTU_2404_URL"
            ;;
    esac

    # Neu disk.img da ton tai va hop le thi bo qua tai + convert (chay lai script khong mat thoi gian)
    if [ -f "$DISK_IMG" ] && command -v qemu-img >/dev/null 2>&1; then
        if qemu-img info "$DISK_IMG" >/dev/null 2>&1; then
            disk_bytes=$(stat -c%s "$DISK_IMG" 2>/dev/null || echo 0)
            if [ "$disk_bytes" -gt 1073741824 ]; then
                echo "[3/8] Da co $DISK_IMG (raw, $(du -h "$DISK_IMG" | cut -f1)). Bo qua buoc tai va convert."
                echo "      (Xoa $DISK_IMG roi chay lai script neu muon tai lai image.)"
                resize_disk
                return 0
            fi
        fi
    fi

    echo "[3/8] Dang tai image ve $QCOW2_TMP ..."
    echo "      URL: $IMAGE_URL"
    if command -v wget >/dev/null 2>&1; then
        wget -c --show-progress -O "$QCOW2_TMP" "$IMAGE_URL"
    elif command -v curl >/dev/null 2>&1; then
        curl -L -C - --fail -o "$QCOW2_TMP" "$IMAGE_URL"
    else
        echo "Loi: khong co wget hoac curl de tai image."
        exit 1
    fi
    if [ $? -ne 0 ] || [ ! -s "$QCOW2_TMP" ]; then
        echo "Loi khi tai image. Vui long kiem tra lai mang va URL."
        exit 1
    fi

    # Nhan dang dinh dang that bang qemu-img roi moi convert
    img_format=$(qemu-img info --output=json "$QCOW2_TMP" 2>/dev/null | grep -o '"format": *"[^"]*"' | head -n 1 | cut -d'"' -f4)
    echo "[3/8] Dinh dang image tai ve: ${img_format:-khong xac dinh duoc}"

    echo "[3/8] Dang chuyen QCOW2 sang Raw thanh $DISK_IMG ..."
    if [ "$img_format" = "raw" ]; then
        "${SUDO[@]}" mv -f "$QCOW2_TMP" "$DISK_IMG.tmp"
        "${SUDO[@]}" mv -f "$DISK_IMG.tmp" "$DISK_IMG"
    else
        # Mac dinh convert theo qcow2; neu file thuc su khong phai qcow2 thi loi se hien ro o day
        "${SUDO[@]}" qemu-img convert -f qcow2 -O raw -p "$QCOW2_TMP" "$DISK_IMG.tmp"
        if [ $? -ne 0 ]; then
            echo "Loi khi convert QCOW2 sang Raw. Thong tin image:"
            qemu-img info "$QCOW2_TMP" || true
            exit 1
        fi
        "${SUDO[@]}" mv -f "$DISK_IMG.tmp" "$DISK_IMG"
    fi
    echo "[3/8] Convert hoan tat: $DISK_IMG ($(du -h "$DISK_IMG" | cut -f1))"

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
            echo "[3/8] Canh bao: dung luong trong tai /mnt khong du de mo rong day du ${DISK_SIZE_GB}GB."
            echo "      Van mo rong dang sparse (chi ton dung luong khi VM ghi du lieu)."
        fi
        echo "[3/8] Dang resize disk len ${DISK_SIZE_GB}GB..."
        if ! qemu-img resize "$DISK_IMG" "${DISK_SIZE_GB}G" 2>/dev/null; then
            "${SUDO[@]}" truncate -s "${DISK_SIZE_GB}G" "$DISK_IMG" || {
                echo "Loi khi resize $DISK_IMG len ${DISK_SIZE_GB}GB."
                exit 1
            }
        fi
        echo "[3/8] Resize hoan tat: $DISK_IMG -> ${DISK_SIZE_GB}GB"
    else
        echo "[3/8] Disk da co dung luong >= ${DISK_SIZE_GB}GB, khong can resize."
    fi
}

# =====================================================================
# 4. Cai OVMF va copy firmware vao /mnt
# =====================================================================
OVMF_MODE=""   # "split" (CODE/VARS) hoac "single" (OVMF.fd don)
setup_ovmf() {
    echo "[4/8] Dang cai dat OVMF va copy firmware vao /mnt..."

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
        # VARS phai la ban ghi duoc (VM se ghi bien EFI vao day) -> copy rieng, khong dung chung file goc
        "${SUDO[@]}" cp -f "$vars_src" "$OVMF_VARS_DST"
        echo "[4/8] OVMF (split): CODE=$code_src -> $OVMF_CODE_DST"
        echo "[4/8] OVMF (split): VARS=$vars_src -> $OVMF_VARS_DST"
    elif [ -n "$single_src" ]; then
        OVMF_MODE="single"
        "${SUDO[@]}" cp -f "$single_src" "$OVMF_SINGLE_DST"
        echo "[4/8] OVMF (single): $single_src -> $OVMF_SINGLE_DST"
    else
        echo "Loi: khong tim thay file OVMF nao trong /usr/share/OVMF, /usr/share/ovmf, /usr/share/qemu."
        echo "     Goi ovmf co the chua cai dung. Chay: sudo apt install -y ovmf"
        exit 1
    fi
}

# =====================================================================
# 5. Chon cau hinh VM
# =====================================================================
VM_VCPU=""
VM_CORES=""
VM_RAM=""
choose_vm_spec() {
    echo "[5/8] Chon cau hinh VM:"
    echo "1. 2vCPU | 7GB RAM | 450GB Disk"
    echo "2. 4vCPU | 15GB RAM | 450GB Disk"

    spec_choice=""
    while true; do
        read -r -p "Nhap lua chon (1/2): " spec_choice <"$TTY" || spec_choice=""
        case "$spec_choice" in
            1|2) break ;;
            *) echo "Lua chon khong hop le. Vui long nhap 1 hoac 2." ;;
        esac
    done

    case "$spec_choice" in
        1)
            VM_VCPU=2; VM_CORES=2; VM_RAM="7G"
            echo "Da chon: 2vCPU | 7GB RAM | 450GB Disk"
            ;;
        2)
            VM_VCPU=4; VM_CORES=4; VM_RAM="15G"
            echo "Da chon: 4vCPU | 15GB RAM | 450GB Disk"
            ;;
    esac
}

# =====================================================================
# 6. Toi uu RAM tren GHCS (best-effort: loi o day khong lam dung script)
# =====================================================================
optimize_ram_ghcs() {
    echo "[6/8] Dang toi uu RAM tren GHCS (tat tien trinh khong can thiet, xoa cache)..."

    # Giam swap & cache pressure (chi hieu luc tren may ao/host co sysctl)
    "${SUDO[@]}" sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
    "${SUDO[@]}" sysctl -w vm.vfs_cache_pressure=50 >/dev/null 2>&1 || true

    # Tat cac service khong can thiet neu co ton tai (bo qua neu khong co systemd)
    for svc in apport.service cups.service bluetooth.service snapd.service packagekit.service unattended-upgrades.service; do
        "${SUDO[@]}" systemctl stop "$svc" >/dev/null 2>&1 || true
        "${SUDO[@]}" systemctl disable "$svc" >/dev/null 2>&1 || true
    done

    # Tat tien trinh desktop/tien ich nang ma GHCS khong can (chi khi dang chay)
    for proc in tracker-miner-fs-3 tracker-extract gnome-software evolution-alarm-notify; do
        pkill -f "$proc" >/dev/null 2>&1 || true
    done

    # Xoa page cache (can quyen root, bo qua neu khong duoc)
    sync || true
    "${SUDO[@]}" sh -c 'echo 3 > /proc/sys/vm/drop_caches' >/dev/null 2>&1 || true

    echo "[6/8] Toi uu RAM hoan tat. RAM hien tai:"
    free -h || true
}

# =====================================================================
# 7. Khoi chay VM voi KVM (Virtio GPU + card mang virtio-net-pci)
# =====================================================================
stop_old_processes() {
    for pidfile in "$QEMU_PIDFILE" "$NOVNC_PIDFILE" "$CPULIMIT_PIDFILE"; do
        if [ -f "$pidfile" ]; then
            old_pid=$(cat "$pidfile" 2>/dev/null || true)
            case "$old_pid" in
                ''|*[!0-9]*) continue ;;
            esac
            if kill -0 "$old_pid" >/dev/null 2>&1; then
                echo "[7/8] Dang tat tien trinh cu PID $old_pid ($pidfile) de khoi chay lai sach..."
                "${SUDO[@]}" kill "$old_pid" >/dev/null 2>&1 || true
                sleep 2
                kill -0 "$old_pid" >/dev/null 2>&1 && "${SUDO[@]}" kill -9 "$old_pid" >/dev/null 2>&1 || true
            fi
            rm -f "$pidfile" || true
        fi
    done
}

start_vm() {
    echo "[7/8] Dang khoi chay VM...."

    stop_old_processes

    QEMU_BIN=$(command -v qemu-system-x86_64 || command -v kvm || true)
    if [ -z "$QEMU_BIN" ]; then
        echo "Loi: khong tim thay qemu-system-x86_64/kvm. Kiem tra lai goi qemu-kvm."
        exit 1
    fi

    # Kiem tra KVM: co /dev/kvm thi dung host CPU + KVM, khong co thi fallback TCG (cham hon nhieu)
    if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        ACCEL="kvm"
        # host da bao gom pae/nx; +svm chi dung tren AMD co SVM, GHCS (Intel) khong co -> bo di de tranh loi
        CPU_MODEL="host,+topoext,hv_relaxed,hv_spinlocks=0x1fff,hv-vapic,hv-time,kvm=on"
        echo "[7/8] Phat hien /dev/kvm -> chay KVM (accel=$ACCEL, cpu=host)"
    else
        ACCEL="tcg"
        CPU_MODEL="max,+topoext,hv_relaxed,hv_spinlocks=0x1fff,hv-vapic,hv-time"
        echo "[7/8] Canh bao: khong thay /dev/kvm (GHCS khong co nested virt?) -> fallback TCG, VM se cham."
    fi

    # Tham so OVMF theo dang firmware tim thay o buoc 4 (da copy vao /mnt)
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

    echo "Da khoi dong VM thanh cong, dang chay noVNC"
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
        echo "Loi: QEMU khong khoi dong duoc. Kiem tra log/kiem tra /dev/kvm va file disk."
        echo "     Thu chay thu cong de xem loi day du:"
        echo "     $QEMU_BIN -machine q35,usb=on,accel=$ACCEL -cpu $CPU_MODEL -m $VM_RAM -drive file=$DISK_IMG,format=raw,if=virtio -vnc :$VNC_DISPLAY -display none"
        exit 1
    fi

    sleep 2
    VM_PID=""
    [ -f "$QEMU_PIDFILE" ] && VM_PID=$(cat "$QEMU_PIDFILE" 2>/dev/null || true)
    if [ -z "$VM_PID" ] || ! kill -0 "$VM_PID" >/dev/null 2>&1; then
        echo "Loi: QEMU da thoat ngay sau khi khoi dong. Xem console log:"
        tail -n 50 "$MNT/vm-console.log" 2>/dev/null || true
        exit 1
    fi
    echo "[7/8] VM dang chay, PID=$VM_PID (pidfile: $QEMU_PIDFILE)"

    # cpulimit theo PID (ban nhap dung "cpulimit -- sudo kvm -daemonize" se mat track PID)
    if command -v cpulimit >/dev/null 2>&1; then
        nohup cpulimit -l 80 -p "$VM_PID" -m >"$MNT/cpulimit.log" 2>&1 &
        echo $! >"$CPULIMIT_PIDFILE"
        echo "[7/8] Da gioi han CPU cho QEMU bang cpulimit -l 80 (PID $VM_PID), log: $MNT/cpulimit.log"
    else
        echo "[7/8] Canh bao: khong co cpulimit, bo qua gioi han CPU."
    fi

    # Doi VNC port san sang (toi da ~10 giay)
    for _ in $(seq 1 20); do
        if command -v ss >/dev/null 2>&1; then
            ss -tln 2>/dev/null | grep -q ":$VNC_ACTUAL_PORT " && break
        else
            break
        fi
        sleep 0.5
    done
    echo "[7/8] VNC dang nghe tren port $VNC_ACTUAL_PORT (display :$VNC_DISPLAY)"
}

# =====================================================================
# 8. Tai noVNC ve (neu chua co) va chay am tham: 6080 -> 5900
# =====================================================================
start_novnc() {
    echo "[8/8] Dang cai dat/chay noVNC am tham (port $NOVNC_PORT -> VNC $VNC_ACTUAL_PORT)..."

    NOVNC_WEB_ROOT=""
    if [ -f /usr/share/novnc/vnc.html ]; then
        NOVNC_WEB_ROOT="/usr/share/novnc"
    elif [ -f "$MNT/novnc/vnc.html" ]; then
        NOVNC_WEB_ROOT="$MNT/novnc"
    else
        echo "[8/8] Chua co noVNC, dang tai tu $NOVNC_TARBALL_URL ve $MNT/novnc ..."
        tmp_tgz="$MNT/novnc.tar.gz"
        if command -v wget >/dev/null 2>&1; then
            wget -q --show-progress -O "$tmp_tgz" "$NOVNC_TARBALL_URL" || wget -O "$tmp_tgz" "$NOVNC_TARBALL_URL"
        else
            curl -L --fail -o "$tmp_tgz" "$NOVNC_TARBALL_URL"
        fi
        if [ $? -ne 0 ] || [ ! -s "$tmp_tgz" ]; then
            echo "Loi: tai noVNC that bai. Kiem tra mang, hoac cai goi novnc bang apt roi chay lai."
            exit 1
        fi
        rm -rf "$MNT/novnc" "$MNT/noVNC-${NOVNC_VERSION#v}" 2>/dev/null || true
        tar -xzf "$tmp_tgz" -C "$MNT" || {
            echo "Loi: giai nen noVNC that bai."
            exit 1
        }
        extracted_dir="$MNT/noVNC-${NOVNC_VERSION#v}"
        if [ -d "$extracted_dir" ]; then
            mv "$extracted_dir" "$MNT/novnc"
        fi
        NOVNC_WEB_ROOT="$MNT/novnc"
    fi

    if [ ! -f "$NOVNC_WEB_ROOT/vnc.html" ]; then
        echo "Loi: khong tim thay vnc.html trong $NOVNC_WEB_ROOT"
        exit 1
    fi

    WEBSOCKIFY_BIN=$(command -v websockify || true)
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "[8/8] Chua co websockify, dang cai bang pip3..."
        pip3 install --break-system-packages websockify >/dev/null 2>&1 || pip3 install websockify >/dev/null 2>&1 || true
        WEBSOCKIFY_BIN=$(command -v websockify || true)
        if [ -z "$WEBSOCKIFY_BIN" ] && [ -x "$HOME/.local/bin/websockify" ]; then
            WEBSOCKIFY_BIN="$HOME/.local/bin/websockify"
        fi
    fi
    if [ -z "$WEBSOCKIFY_BIN" ]; then
        echo "Loi: khong cai duoc websockify (can de noVNC noi vao VNC port $VNC_ACTUAL_PORT)."
        exit 1
    fi

    # Chay am tham (nen + log ra file), ghi pidfile de dung lai khi can
    nohup "$WEBSOCKIFY_BIN" --web "$NOVNC_WEB_ROOT" "$NOVNC_PORT" "127.0.0.1:$VNC_ACTUAL_PORT" >"$MNT/novnc.log" 2>&1 &
    echo $! >"$NOVNC_PIDFILE"
    sleep 1

    NOVNC_PID=$(cat "$NOVNC_PIDFILE" 2>/dev/null || true)
    if [ -z "$NOVNC_PID" ] || ! kill -0 "$NOVNC_PID" >/dev/null 2>&1; then
        echo "Loi: noVNC khong chay duoc. Xem log $MNT/novnc.log:"
        cat "$MNT/novnc.log" 2>/dev/null || true
        exit 1
    fi
    echo "[8/8] noVNC dang chay am tham, PID=$NOVNC_PID, web root: $NOVNC_WEB_ROOT"
    echo "      Log noVNC: $MNT/novnc.log"
}

print_done() {
    echo ""
    echo "=============================="
    echo "  HOAN TAT - VM DA DUOC KHOI DONG"
    echo "=============================="
    echo "  Cau hinh VM : ${VM_VCPU}vCPU | ${VM_RAM} RAM | ${DISK_SIZE_GB}GB Disk ($DISK_IMG)"
    echo "  noVNC       : http://localhost:$NOVNC_PORT/vnc.html   (mo port $NOVNC_PORT tren GHCS neu can)"
    echo "  VNC truc tiep: localhost:$VNC_ACTUAL_PORT (display :$VNC_DISPLAY)"
    echo "  RDP forward : localhost:3389 -> VM:3389 (user-mode networking)"
    echo "  OVMF        : $OVMF_CODE_DST / $OVMF_VARS_DST / $OVMF_SINGLE_DST (mode: $OVMF_MODE)"
    echo "  PID VM      : $(cat "$QEMU_PIDFILE" 2>/dev/null || echo '?') (file $QEMU_PIDFILE)"
    echo "  PID noVNC   : $(cat "$NOVNC_PIDFILE" 2>/dev/null || echo '?') (file $NOVNC_PIDFILE)"
    echo "  Log VM      : $MNT/vm-console.log"
    echo "  Log noVNC   : $MNT/novnc.log"
    echo ""
    echo "  Dung VM:  sudo kill \$(cat $QEMU_PIDFILE) \$(cat $NOVNC_PIDFILE) 2>/dev/null; sudo kill \$(cat $CPULIMIT_PIDFILE) 2>/dev/null; true"
    echo "=============================="
}

# ---------- Chay chinh ----------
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
