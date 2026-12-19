#!/system/bin/sh
# ==============================================================================
# Hardened Live Magisk Setup Script (Locked-Bootloader Edition)
# Target : Google Pixel 4 (flame/coral) - Android 13 - Kernel 4.14 (arm64-v8a)
# Usage  :
#   Dry-run : nsenter -t 1 -m -- /system/bin/sh /data/local/tmp/magisk/live_setup_safe.sh check
#   Install : nsenter -t 1 -m -- /system/bin/sh /data/local/tmp/magisk/live_setup_safe.sh
#   Revert  : nsenter -t 1 -m -- /system/bin/sh /data/local/tmp/magisk/live_setup_safe.sh revert
# ==============================================================================

WORKDIR="/data/local/tmp/magisk"
MAGISK_TMP="/debug_ramdisk"
MIRROR_BIN="$MAGISK_TMP/.magisk/mirror/system_bin"
OVERLAY_BIN="$MAGISK_TMP/sysbin_overlay"
SYSBIN_OK_FILE="$MAGISK_TMP/.sysbin_ok"
WATCHDOG_PID_FILE="$MAGISK_TMP/.watchdog_sleep.pid"
LOCKFILE="$MAGISK_TMP/.live_success"

# Dam bao quyen mac dinh khi tao thu muc la 0755 (tranh umask 077 khoa app khac)
umask 022

# Lay SELinux context bang pure shell + ls -Zd (khong phu thuoc awk - von khong co tren Android 13 stock)
get_selinux_ctx() {
    _ctx_line="$(ls -Zd "$1" 2>/dev/null || true)"
    [ -z "$_ctx_line" ] && return 0
    set -- $_ctx_line
    echo "$1"
}

# ==========================================================
# HAM HO TRO KIEM TRA QUYEN ROOT & MOUNT NAMESPACE (PID 1)
# ==========================================================
require_root_and_pid1_ns() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Loi: Chua co quyen root (uid != 0)."
        exit 1
    fi

    INIT_NS="$(readlink /proc/1/ns/mnt 2>/dev/null || true)"
    CURR_NS="$(readlink /proc/self/ns/mnt 2>/dev/null || true)"
    if [ -z "$INIT_NS" ] || [ -z "$CURR_NS" ]; then
        echo "Loi An Toan: Khong the xac minh Mount Namespace cua PID 1 (/proc/1/ns/mnt)."
        echo "Hay dam bao ban dang chay voi quyen root day du qua:"
        echo "  nsenter -t 1 -m -- /system/bin/sh $0 $1"
        exit 1
    fi
    if [ "$INIT_NS" != "$CURR_NS" ]; then
        echo "Loi An Toan: Ban chua chay trong Mount Namespace cua init (PID 1)!"
        echo "Hay chay bang lenh:"
        echo "  nsenter -t 1 -m -- /system/bin/sh $0 $1"
        exit 1
    fi
}

# ==========================================================
# CHE DO GO BO AN TOAN (REVERT MODE)
# ==========================================================
if [ "$1" = "revert" ]; then
    require_root_and_pid1_ns "revert"
    echo "[Revert] Dang go bo Magisk Live va khoi phuc he thong..."

    if [ -x "$MAGISK_TMP/magisk" ]; then
        "$MAGISK_TMP/magisk" --stop 2>/dev/null || true
    fi

    # Dung han magiskd neu --stop chua ket thuc
    for p in $(pidof magiskd 2>/dev/null || true); do
        kill "$p" 2>/dev/null || true
    done
    sleep 1

    UMOUNT_SYS="umount"
    [ -x "$MIRROR_BIN/umount" ] && UMOUNT_SYS="$MIRROR_BIN/umount"

    if grep -q " /system/bin " /proc/mounts; then
        "$UMOUNT_SYS" -l /system/bin 2>/dev/null || true
    fi
    if grep -q " $MIRROR_BIN " /proc/mounts; then
        /system/bin/umount -l "$MIRROR_BIN" 2>/dev/null || true
    fi
    if grep -q " $MAGISK_TMP " /proc/mounts; then
        /system/bin/umount -l "$MAGISK_TMP" 2>/dev/null || true
    fi

    # Xac minh lai trang thai thuc te trong /proc/mounts
    REVERT_FAIL=0
    if grep -q " /system/bin " /proc/mounts; then
        echo "[Revert] Canh bao: /system/bin van con mount!"
        REVERT_FAIL=1
    fi
    if grep -q " $MIRROR_BIN " /proc/mounts; then
        echo "[Revert] Canh bao: $MIRROR_BIN van con mount!"
        REVERT_FAIL=1
    fi
    if grep -q " $MAGISK_TMP " /proc/mounts; then
        echo "[Revert] Canh bao: $MAGISK_TMP van con mount!"
        REVERT_FAIL=1
    fi

    if [ "$REVERT_FAIL" -eq 0 ]; then
        echo "[Revert] Da khoi phuc nguyen trang 100% va xac minh sach /proc/mounts!"
        exit 0
    else
        echo "[Revert] Khong the go sach hoan toan. Hay khoi dong lai may (Reboot) de ve stock 100%."
        exit 1
    fi
fi

DRY_RUN=0
if [ "$1" = "check" ] || [ "$1" = "--dry-run" ]; then
    DRY_RUN=1
fi

# ==========================================================
# CO CHE 1: TU DONG ROLLBACK KHI CO BAT KY LOI NAO (TRAP)
# ==========================================================
MOUNTED_SYSBIN=0
MOUNTED_MIRROR=0
MOUNTED_TMPFS=0
STARTED_DAEMON=0
WATCHDOG_PID=""
CLEANED_UP=0

disarm_watchdog() {
    touch "$SYSBIN_OK_FILE" 2>/dev/null || true
    if [ -f "$WATCHDOG_PID_FILE" ]; then
        SLEEP_PID="$(cat "$WATCHDOG_PID_FILE" 2>/dev/null || true)"
        [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null || true
        rm -f "$WATCHDOG_PID_FILE" 2>/dev/null || true
    fi
    if [ -n "$WATCHDOG_PID" ]; then
        kill "$WATCHDOG_PID" 2>/dev/null || true
        WATCHDOG_PID=""
    fi
}

cleanup_on_failure() {
    ExitCode=$?
    set +e
    [ "$CLEANED_UP" -eq 1 ] && return 0
    CLEANED_UP=1

    if [ "$ExitCode" -ne 0 ] && [ ! -f "$LOCKFILE" ]; then
        echo ""
        echo "[! AN TOAN !] Phat hien loi (ma: $ExitCode). Dang tu dong Rollback..."
        disarm_watchdog

        if [ "$STARTED_DAEMON" -eq 1 ]; then
            [ -x "$MAGISK_TMP/magisk" ] && "$MAGISK_TMP/magisk" --stop 2>/dev/null
            for p in $(pidof magiskd 2>/dev/null); do
                kill "$p" 2>/dev/null
            done
        fi

        UMOUNT_CMD="umount"
        [ -x "$MIRROR_BIN/umount" ] && UMOUNT_CMD="$MIRROR_BIN/umount"

        [ "$MOUNTED_SYSBIN" -eq 1 ] && "$UMOUNT_CMD" -l /system/bin 2>/dev/null
        [ "$MOUNTED_MIRROR" -eq 1 ] && /system/bin/umount -l "$MIRROR_BIN" 2>/dev/null
        [ "$MOUNTED_TMPFS" -eq 1 ]  && /system/bin/umount -l "$MAGISK_TMP" 2>/dev/null
        echo "[! AN TOAN !] Da Rollback xong. He thong an toan (reboot luon ve stock 100%)."
    fi
}

on_signal_int() {
    exit 130
}
on_signal_term() {
    exit 143
}

trap cleanup_on_failure EXIT
trap on_signal_int INT
trap on_signal_term TERM

set -e

# ==========================================================
# CO CHE 2: PRE-FLIGHT CHECK (THIET BI, QUYEN, NAMESPACE, ELF, SELINUX)
# ==========================================================
echo "[1/8] Kiem tra thiet bi, quyen root, Namespace, ELF va SELinux..."

require_root_and_pid1_ns "$1"

# Kiem tra kien truc CPU (bat buoc aarch64)
ARCH="$(uname -m 2>/dev/null || echo unknown)"
if [ "$ARCH" != "aarch64" ]; then
    echo "Loi An Toan: Kien truc CPU la '$ARCH' (chi ho tro aarch64 / arm64-v8a)!"
    exit 1
fi

DEVICE="$(getprop ro.product.device 2>/dev/null || echo unknown)"
ANDROID_VER="$(getprop ro.build.version.release 2>/dev/null || echo unknown)"
KERNEL_VER="$(uname -r 2>/dev/null || echo unknown)"
BOOT_LOCKED="$(getprop ro.boot.flash.locked 2>/dev/null || echo 1)"
VB_STATE="$(getprop ro.boot.verifiedbootstate 2>/dev/null || echo unknown)"
SLOT_SUFFIX="$(getprop ro.boot.slot_suffix 2>/dev/null || echo unknown)"

echo "  Thiet bi   : $DEVICE | Android $ANDROID_VER | Kernel $KERNEL_VER | Slot $SLOT_SUFFIX"
echo "  Bootloader : locked=$BOOT_LOCKED | VerifiedBoot=$VB_STATE"
if [ "$DEVICE" != "flame" ] && [ "$DEVICE" != "coral" ]; then
    echo "  Canh bao: Script nay duoc thiet ke cho Pixel 4 (flame/coral), dang chay tren '$DEVICE'."
fi

# Tranh mount chong cheo
if [ -f "$LOCKFILE" ] || grep -q " /system/bin " /proc/mounts || grep -q " $MAGISK_TMP " /proc/mounts; then
    echo "Thong bao: Magisk Live hoac mount tai $MAGISK_TMP / /system/bin da ton tai."
    echo "Dung '$0 revert' neu muon go bo truoc khi chay lai."
    exit 0
fi

# Kiem tra $MAGISK_TMP neu da ton tai thi phai trong (tranh che khuat file he thong)
if [ -d "$MAGISK_TMP" ]; then
    for existing in "$MAGISK_TMP"/* "$MAGISK_TMP"/.[!.]* "$MAGISK_TMP"/..?*; do
        if [ -e "$existing" ] || [ -L "$existing" ]; then
            echo "Loi An Toan: Thu muc $MAGISK_TMP khong trong (phat hien: $existing). Huy de tranh ghi de!"
            exit 1
        fi
    done
fi

# Kiem tra day du file va chay thu TUNG binary doc lap de chac chan dung arm64-v8a
for f in magisk magiskpolicy busybox; do
    if [ ! -f "$WORKDIR/$f" ]; then
        echo "Loi: Thieu file $WORKDIR/$f"
        exit 1
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        chmod 755 "$WORKDIR/$f"
    fi
done

if [ ! -x "$WORKDIR/busybox" ] || ! "$WORKDIR/busybox" true 2>/dev/null; then
    echo "Loi: File busybox khong chay duoc (sai kien truc CPU, file loi, hoac chua chmod 755)!"
    exit 1
fi

# Kiem tra header ELF64 AArch64 (7f 45 4c 46 02 01 ... b7 00) neu busybox co od
if "$WORKDIR/busybox" od -An -tx1 -N 4 "$WORKDIR/busybox" >/dev/null 2>&1; then
    for f in magisk magiskpolicy busybox; do
        ELF_HDR="$("$WORKDIR/busybox" od -An -tx1 -N 20 "$WORKDIR/$f" 2>/dev/null | "$WORKDIR/busybox" tr -d ' \n\r')"
        ELF_MAGIC="$(echo "$ELF_HDR" | "$WORKDIR/busybox" cut -c1-12)"
        ELF_MACH="$(echo "$ELF_HDR" | "$WORKDIR/busybox" cut -c37-40)"
        if [ "$ELF_MAGIC" != "7f454c460201" ] || [ "$ELF_MACH" != "b700" ]; then
            echo "Loi An Toan: File $WORKDIR/$f khong phai binary ELF64 AArch64 hop le (hdr=$ELF_MAGIC, mach=$ELF_MACH)!"
            exit 1
        fi
    done
fi

# Kiem tra thuc thi doc lap ca magisk va magiskpolicy (khong dung magisk -v vi daemon chua chay)
if ! "$WORKDIR/magisk" -c >/dev/null 2>&1; then
    if ! "$WORKDIR/magisk" --help 2>&1 | grep -qiE "usage:|--daemon|--post-fs-data"; then
        echo "Loi: Binary magisk khong chay duoc tren Pixel 4 (arm64)!"
        exit 1
    fi
fi
if ! "$WORKDIR/magiskpolicy" --help 2>&1 | grep -qiE "usage:|--live|--magisk"; then
    echo "Loi: Binary magiskpolicy khong chay duoc tren Pixel 4 (arm64)!"
    exit 1
fi

# Xac dinh SELinux theo nguyen tac FAIL-CLOSED (neu khong doc duoc -> coi nhu Enforcing)
SELINUX_STATE="$(getenforce 2>/dev/null || true)"
if [ "$SELINUX_STATE" != "Enforcing" ] && [ "$SELINUX_STATE" != "Permissive" ]; then
    if [ -r /sys/fs/selinux/enforce ]; then
        ENF_VAL="$(cat /sys/fs/selinux/enforce 2>/dev/null || echo 1)"
        if [ "$ENF_VAL" = "0" ]; then
            SELINUX_STATE="Permissive"
        else
            SELINUX_STATE="Enforcing"
        fi
    else
        SELINUX_STATE="Enforcing"
    fi
fi
echo "  SELinux    : $SELINUX_STATE"

if [ "$SELINUX_STATE" = "Enforcing" ]; then
    if [ ! -w /sys/fs/selinux/load ]; then
        echo "Canh bao Ngung: SELinux dang Enforcing nhung root shell KHONG co quyen ghi /sys/fs/selinux/load!"
        echo "Neu chay tiep Magisk App se khong ket noi duoc Daemon. Hay kiem tra lai exploit temp root."
        exit 1
    fi
fi

# Lay SELinux context goc cua /system/bin (toybox chcon khong co --reference)
SYSBIN_CTX="$(get_selinux_ctx /system/bin)"
case "$SYSBIN_CTX" in
    u:object_r:*:s0*) ;;
    *) SYSBIN_CTX="u:object_r:system_file:s0" ;;
esac
echo "  SysBin Ctx : $SYSBIN_CTX"

if [ "$DRY_RUN" -eq 1 ]; then
    echo ""
    echo "===================================================="
    echo "[DRY-RUN OK] Tat ca kiem tra an toan deu DAT!"
    echo "Chua co bat ky thay doi nao duoc ghi len he thong."
    echo "Bo tham so 'check' de tien hanh kich hoat Live Magisk."
    echo "===================================================="
    exit 0
fi

# ==========================================================
# CO CHE 3: KHOA CHONG GHI PHAN VUNG HE THONG (LOCKED BOOTLOADER SHIELD)
# ==========================================================
echo "[2/8] Kich hoat la chan chong ghi nham phan vung boot/vbmeta/dtbo (RAM-only)..."
PROTECTED_PARTS=0
USE_BLOCKDEV=""
if command -v blockdev >/dev/null 2>&1; then
    USE_BLOCKDEV="sys"
elif "$WORKDIR/busybox" blockdev --help >/dev/null 2>&1; then
    USE_BLOCKDEV="bb"
fi

if [ -n "$USE_BLOCKDEV" ]; then
    for part in \
        boot_a boot_b \
        dtbo_a dtbo_b \
        vbmeta_a vbmeta_b \
        vbmeta_system_a vbmeta_system_b \
        abl_a abl_b \
        xbl_a xbl_b \
        xbl_config_a xbl_config_b \
        super; do
        DEV_PATH="/dev/block/by-name/$part"
        if [ -e "$DEV_PATH" ]; then
            if [ "$USE_BLOCKDEV" = "sys" ]; then
                blockdev --setro "$DEV_PATH" 2>/dev/null && PROTECTED_PARTS=$((PROTECTED_PARTS + 1)) || true
            else
                "$WORKDIR/busybox" blockdev --setro "$DEV_PATH" 2>/dev/null && PROTECTED_PARTS=$((PROTECTED_PARTS + 1)) || true
            fi
        fi
    done
    echo "  Da khoa Read-Only (BLKROSET) cho $PROTECTED_PARTS phan vung quan trong (reset khi reboot)."
else
    echo "  Canh bao: Khong tim thay lenh blockdev de khoa RO phan vung boot/vbmeta."
fi

# ==========================================================
# CO CHE 4: DUNG TMPFS GIOI HAN DUNG LUONG (TRANH TRAN RAM)
# ==========================================================
echo "[3/8] Khoi tao tmpfs co gioi han RAM tai $MAGISK_TMP..."
mkdir -p "$MAGISK_TMP"
mount -t tmpfs -o mode=755,size=64M tmpfs "$MAGISK_TMP"
MOUNTED_TMPFS=1
mount --make-private "$MAGISK_TMP" 2>/dev/null || "$WORKDIR/busybox" mount --make-private "$MAGISK_TMP" 2>/dev/null || true

mkdir -p "$MAGISK_TMP/.magisk/busybox" \
         "$MAGISK_TMP/.magisk/pts" \
         "$MIRROR_BIN" \
         "$OVERLAY_BIN"

# .magisk/config PHAI LA FILE (khong phai thu muc!)
cat <<'EOF' > "$MAGISK_TMP/.magisk/config"
KEEPVERITY=true
KEEPFORCEENCRYPT=true
EOF

# Dam bao quyen duyet thu muc 0755 tren toan bo duong dan mirror & overlay
chown 0:0 "$MAGISK_TMP" "$MAGISK_TMP/.magisk" "$MAGISK_TMP/.magisk/mirror" "$OVERLAY_BIN"
chmod 755 "$MAGISK_TMP" "$MAGISK_TMP/.magisk" "$MAGISK_TMP/.magisk/mirror" "$MAGISK_TMP/.magisk/pts" "$MAGISK_TMP/.magisk/busybox" "$OVERLAY_BIN"
chmod 644 "$MAGISK_TMP/.magisk/config"

# ==========================================================
# CO CHE 5: CHUAN BI BINARY & VO HIEU HOA MODULE/SCRIPT CU
# ==========================================================
echo "[4/8] Chuan bi binary va vo hieu hoa module/script cu de tranh loi UI..."
cp "$WORKDIR/magisk" "$MAGISK_TMP/magisk"
cp "$WORKDIR/magiskpolicy" "$MAGISK_TMP/magiskpolicy"
if [ -f "$WORKDIR/magiskinit" ]; then
    cp "$WORKDIR/magiskinit" "$MAGISK_TMP/magiskinit"
fi
cp "$WORKDIR/busybox" "$MAGISK_TMP/.magisk/busybox/busybox"

chmod 755 "$MAGISK_TMP/magisk" "$MAGISK_TMP/magiskpolicy" "$MAGISK_TMP/.magisk/busybox/busybox"
if [ -f "$MAGISK_TMP/magiskinit" ]; then
    chmod 755 "$MAGISK_TMP/magiskinit"
fi
ln -s ./magisk "$MAGISK_TMP/su"
ln -s ./magisk "$MAGISK_TMP/resetprop"
ln -s ./magiskpolicy "$MAGISK_TMP/supolicy"

mkdir -p /data/adb /data/adb/magisk /data/adb/modules
chmod 700 /data/adb
chcon u:object_r:adb_data_file:s0 /data/adb 2>/dev/null || true

# Khong copy boot_patch.sh / addon.d.sh khi bootloader dang khoa!
for asset in magisk magiskinit magiskpolicy busybox util_functions.sh stub.apk; do
    if [ -f "$WORKDIR/$asset" ]; then
        cp "$WORKDIR/$asset" "/data/adb/magisk/$asset"
    fi
done
if [ "$BOOT_LOCKED" = "1" ]; then
    cat <<'EOF' > /data/adb/magisk/boot_patch.sh
#!/system/bin/sh
echo "CHAN AN TOAN: Bootloader dang KHOA (locked=1)! Tu choi patch boot de tranh brick may!" >&2
exit 1
EOF
else
    if [ -f "$WORKDIR/boot_patch.sh" ]; then
        cp "$WORKDIR/boot_patch.sh" "/data/adb/magisk/boot_patch.sh"
    fi
    if [ -f "$WORKDIR/addon.d.sh" ]; then
        cp "$WORKDIR/addon.d.sh" "/data/adb/magisk/addon.d.sh"
    fi
fi
chmod -R 755 /data/adb/magisk

# Tu dong vo hieu hoa moi module co san va module dang cho cap nhat
for mod_dir in /data/adb/modules /data/adb/modules_update; do
    for mod in "$mod_dir"/*; do
        if [ -d "$mod" ]; then
            touch "$mod/disable"
            rm -f "$mod/remove"
        fi
    done
done

# Vo hieu hoa quyen thuc thi cua cac script boot-time cu trong post-fs-data.d / service.d
for script_dir in /data/adb/post-fs-data.d /data/adb/service.d; do
    if [ -d "$script_dir" ]; then
        for s in "$script_dir"/*; do
            if [ -f "$s" ] && [ -x "$s" ]; then
                chmod 644 "$s"
                echo "  Da tam tat quyen thuc thi script cu: $s"
            fi
        done
    fi
done

# ==========================================================
# CO CHE 6: VA SELINUX LIVE & DONG BO CONTEXT TREN TOAN BO DUONG DAN MIRROR
# ==========================================================
echo "[5/8] Va SELinux Live va dong bo nhan bao mat cho mirror/overlay..."
if [ "$SELINUX_STATE" = "Enforcing" ]; then
    "$MAGISK_TMP/magiskpolicy" --live --magisk "allow * magisk_file * *"
fi

# QUAN TRONG: Gan nhan system_file cho TAT CA thu muc cha tren duong dan mirror!
# Neu .magisk hoac .magisk/mirror con nhan tmpfs, SELinux Enforcing se chan moi app goi /system/bin/*
chcon "$SYSBIN_CTX" \
    "$MAGISK_TMP" \
    "$MAGISK_TMP/.magisk" \
    "$MAGISK_TMP/.magisk/mirror" \
    "$OVERLAY_BIN"

chcon u:object_r:magisk_file:s0 "$MAGISK_TMP/magisk" "$MAGISK_TMP/magiskpolicy" "$MAGISK_TMP/.magisk/busybox/busybox" 2>/dev/null || \
    chcon "$SYSBIN_CTX" "$MAGISK_TMP/magisk" "$MAGISK_TMP/magiskpolicy" "$MAGISK_TMP/.magisk/busybox/busybox"

# ==========================================================
# CO CHE 7: MIRROR READ-ONLY + OVERLAY + KIEM DINH TOAN VEN 100%
# ==========================================================
echo "[6/8] Tao Mirror RO /system/bin va kiem tra toan ven file he thong..."
mount -o bind /system/bin "$MIRROR_BIN"
MOUNTED_MIRROR=1
# Linux kernel yeu cau remount 2 buoc de bind-mount thuc su read-only
mount -o remount,ro,bind "$MIRROR_BIN" 2>/dev/null || \
    "$WORKDIR/busybox" mount -o remount,ro,bind "$MIRROR_BIN" 2>/dev/null || true

ORIG_COUNT=0
LINK_COUNT=0
for bin in "$MIRROR_BIN"/* "$MIRROR_BIN"/.[!.]* "$MIRROR_BIN"/..?*; do
    [ -e "$bin" ] || [ -L "$bin" ] || continue
    ORIG_COUNT=$((ORIG_COUNT + 1))
    name="${bin##*/}"
    if [ -L "$bin" ]; then
        # Giu nguyen dich symlink goc (dam bao link tuong doi ../ khong bi vo)
        orig_target="$(readlink "$bin")"
        ln -s "$orig_target" "$OVERLAY_BIN/$name"
    else
        ln -s "$MIRROR_BIN/$name" "$OVERLAY_BIN/$name"
    fi
    chcon -h "$SYSBIN_CTX" "$OVERLAY_BIN/$name" 2>/dev/null || true
    LINK_COUNT=$((LINK_COUNT + 1))
done

if [ "$ORIG_COUNT" -lt 100 ] || [ "$ORIG_COUNT" -ne "$LINK_COUNT" ]; then
    echo "Loi An Toan: So luong binary trong overlay ($LINK_COUNT/$ORIG_COUNT) bat thuong! Huy thao tac."
    exit 1
fi

# Chen binary cua Magisk va gan dung SELinux context cho symlink
ln -sf "$MAGISK_TMP/magisk" "$OVERLAY_BIN/su"
ln -sf "$MAGISK_TMP/magisk" "$OVERLAY_BIN/magisk"
ln -sf "$MAGISK_TMP/magisk" "$OVERLAY_BIN/resetprop"
ln -sf "$MAGISK_TMP/magiskpolicy" "$OVERLAY_BIN/supolicy"
chcon -h "$SYSBIN_CTX" \
    "$OVERLAY_BIN/su" \
    "$OVERLAY_BIN/magisk" \
    "$OVERLAY_BIN/resetprop" \
    "$OVERLAY_BIN/supolicy" 2>/dev/null || true

# Xac minh khong co thu muc/symlink quan trong nao con sot nhan 'tmpfs' khi SELinux Enforcing
if [ "$SELINUX_STATE" = "Enforcing" ]; then
    for chk_path in \
        "$MAGISK_TMP" \
        "$MAGISK_TMP/.magisk" \
        "$MAGISK_TMP/.magisk/mirror" \
        "$OVERLAY_BIN" \
        "$OVERLAY_BIN/sh" \
        "$OVERLAY_BIN/su"; do
        CHK_CTX="$(get_selinux_ctx "$chk_path")"
        case "$CHK_CTX" in
            *:tmpfs:*|""|"?")
                echo "Loi An Toan SELinux: '$chk_path' van mang nhan '$CHK_CTX'!"
                echo "Huy truoc khi mount /system/bin de tranh crash toan bo ung dung!"
                exit 1
                ;;
        esac
    done
fi

# Kiem tra cac binary song con cua Android qua Overlay truoc khi mount that
for critical_bin in sh toybox mount umount linker64 app_process64; do
    if [ -e "$MIRROR_BIN/$critical_bin" ] && [ ! -x "$OVERLAY_BIN/$critical_bin" ]; then
        echo "Loi An Toan: Thieu hoac khong thuc thi duoc '$critical_bin' trong overlay!"
        exit 1
    fi
done
"$OVERLAY_BIN/sh" -c "$OVERLAY_BIN/toybox true"
"$MIRROR_BIN/toybox" sleep 0

# ==========================================================
# CO CHE 8: DEAD MAN'S SWITCH (WATCHDOG TU GO NEU TREO > 10s)
# ==========================================================
echo "[7/8] Kich hoat Watchdog cuu ho 10 giay va Bind-Mount /system/bin..."
(
    set +e
    "$MIRROR_BIN/toybox" sleep 10 &
    SLEEP_PID=$!
    echo "$SLEEP_PID" > "$WATCHDOG_PID_FILE" 2>/dev/null || true
    wait "$SLEEP_PID" 2>/dev/null || exit 0
    if [ ! -f "$SYSBIN_OK_FILE" ]; then
        "$MIRROR_BIN/umount" -l /system/bin 2>/dev/null || true
        /system/bin/umount -l "$MIRROR_BIN" 2>/dev/null || true
        /system/bin/umount -l "$MAGISK_TMP" 2>/dev/null || true
    fi
) </dev/null >/dev/null 2>&1 &
WATCHDOG_PID=$!

mount -o bind "$OVERLAY_BIN" /system/bin
MOUNTED_SYSBIN=1
# Khoa bind-mount /system/bin ve read-only giong stock Android
mount -o remount,ro,bind /system/bin 2>/dev/null || \
    "$WORKDIR/busybox" mount -o remount,ro,bind /system/bin 2>/dev/null || true

# Kiem tra ngay lap tuc xem /system/bin sau khi mount co hoat dong binh thuong khong
/system/bin/sh -c "/system/bin/toybox id >/dev/null"
[ -r /system/bin/linker64 ]

# /system/bin da song khoe -> Tat rieng Watchdog (VAN GIU trap rollback cho buoc 8!)
disarm_watchdog

# ==========================================================
# KHOI CHAY MAGISK DAEMON, CHAN ZYGISK & XAC MINH SOCKET
# ==========================================================
echo "[8/8] Khoi chay Magisk Daemon va kiem tra ket noi..."
"$MAGISK_TMP/magisk" --daemon
STARTED_DAEMON=1

# Doi toi da 5 giay de daemon san sang
DAEMON_READY=0
for i in 1 2 3 4 5; do
    if "$MAGISK_TMP/magisk" -v >/dev/null 2>&1; then
        DAEMON_READY=1
        break
    fi
    sleep 1
done

if [ "$DAEMON_READY" -ne 1 ]; then
    echo "Loi: Magisk Daemon khong khoi dong thanh cong trong 5 giay!"
    exit 1
fi

# Chan Zygisk trong magisk.db truoc khi chay --post-fs-data (tranh restart zygote/treo UI)
if [ -f /data/adb/magisk.db ]; then
    ZYGISK_STATE="$("$MAGISK_TMP/magisk" --sqlite "SELECT value FROM settings WHERE key='zygisk';" 2>/dev/null || true)"
    case "$ZYGISK_STATE" in
        *value=1*)
            echo "  [An Toan] Phat hien Zygisk dang bat trong magisk.db -> Tu dong tat de tranh crash zygote!"
            "$MAGISK_TMP/magisk" --sqlite "UPDATE settings SET value=0 WHERE key='zygisk';" 2>/dev/null || true
            ;;
    esac
fi

"$MAGISK_TMP/magisk" --post-fs-data
sleep 1
"$MAGISK_TMP/magisk" --service
"$MAGISK_TMP/magisk" --boot-complete 2>/dev/null || true

# Xac minh daemon thuc su phan hoi VA chay duoc lenh qua /system/bin/su
if /system/bin/su -v >/dev/null 2>&1 && /system/bin/su -c "id" >/dev/null 2>&1; then
    touch "$LOCKFILE"
    echo "===================================================="
    echo "THANH CONG AN TOAN! Phien ban: $(/system/bin/su -v)"
    echo "1. Hay Force Stop (Buoc dung) Magisk App roi mo lai."
    echo "2. CANH BAO BOOTLOADER KHOA (locked=$BOOT_LOCKED):"
    echo "   - TUYET DOI KHONG bam 'Install -> Direct Install' trong Magisk App!"
    echo "   - TUYET DOI KHONG flash/ghi vao phan vung boot/vbmeta/dtbo/super!"
    echo "   - Neu treo/loi: giu nut Nguon 15s de Reboot -> may ve stock 100%."
    echo "3. Go bo truc tiep khong can reboot:"
    echo "   nsenter -t 1 -m -- /system/bin/sh $0 revert"
    echo "===================================================="
else
    echo "Loi: Daemon hoac /system/bin/su khong phan hoi sau khi khoi chay!"
    exit 1
fi
