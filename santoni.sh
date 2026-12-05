#!/usr/bin/env bash
set -e

LOOPDEV=""
on_err() {
    echo "=== GAGAL DI BARIS: ${BASH_LINENO[0]} | PERINTAH: ${BASH_COMMAND} ==="
}
trap on_err ERR

WORKDIR="$HOME/santoni"
PMROOT="$HOME/.local/var/pmbootstrap/chroot_rootfs_qcom-msm89x7"
PMAPORTS="$HOME/.local/var/pmbootstrap/cache_git/pmaports"
mkdir -p "${WORKDIR:?}/mnt" "$WORKDIR/release"
cd "$WORKDIR"

echo "=== [1/7] Siapkan Wadah Boot, rmtfs, qrtr & lk2nd dari pmOS (qcom-msm89x7) ==="
if [ ! -f "$PMROOT/boot/initramfs" ]; then
    mkdir -p "$HOME/.config"
    for CFGFILE in "$HOME/.config/pmbootstrap.cfg" "$HOME/.config/pmbootstrap_v3.cfg"; do
        cat << CFG > "$CFGFILE"
[pmbootstrap]
aports = $HOME/.local/var/pmbootstrap/cache_git/pmaports
device = qcom-msm89x7
extra_packages = none
hostname = santoni
is_default_channel = False
jobs = 4
kernel = stable
keymap =
locale = C.UTF-8
mirror_alpine = http://dl-cdn.alpinelinux.org/alpine/
mirrors_postmarketos = http://mirror.postmarketos.org/postmarketos/
nonfree_firmware = True
nonfree_userland = False
ssh_keys = False
systemd = never
timezone = Asia/Jakarta
ui = none
ui_extras = False
user = user
work = $HOME/.local/var/pmbootstrap
CFG
    done
    yes "" | pmbootstrap init
    pmbootstrap chroot -r -- apk add \
      postmarketos-base device-qcom-msm89x7 postmarketos-mkinitfs \
      linux-postmarketos-qcom-msm89x7 rmtfs qrtr \
      msm-firmware-loader wireless-regdb
fi

LK2ND_SRC=$(find "$PMROOT" -name "lk2nd*.img" 2>/dev/null | head -n1)
if [ -z "$LK2ND_SRC" ]; then
    echo "ERROR: File lk2nd tidak ditemukan di chroot pmOS."
    exit 1
fi
cp "$LK2ND_SRC" "$WORKDIR/lk2nd-santoni.img"

echo "=== [2/7] Ambil Config Kernel Mainline qcom-msm89x7 ==="
FOUND_CFG=$(find "$PMAPORTS" -name "config-postmarketos-qcom-msm89x7.aarch64" 2>/dev/null | head -n1)
if [ -n "$FOUND_CFG" ]; then
    cp "$FOUND_CFG" "$WORKDIR/config-msm89x7"
else
    for PM_BRANCH in master/device/community v24.12/device/testing; do
        if curl -fSL "https://gitlab.postmarketos.org/postmarketOS/pmaports/-/raw/${PM_BRANCH}/linux-postmarketos-qcom-msm89x7/config-postmarketos-qcom-msm89x7.aarch64" -o "$WORKDIR/config-msm89x7"; then
            break
        fi
    done
fi
if [ ! -s "$WORKDIR/config-msm89x7" ]; then
    echo "ERROR: Gagal mengunduh config-postmarketos-qcom-msm89x7.aarch64."
    exit 1
fi

echo "=== [3/7] Compile Kernel Mainline Khusus santoni & Regenerate mkinitfs ==="
if [ ! -d "$WORKDIR/kernel-src/.git" ]; then
    rm -rf "${WORKDIR:?}/kernel-src"
    git clone --depth=1 --progress https://github.com/msm89x7-mainline/linux.git "$WORKDIR/kernel-src"
fi
cd "$WORKDIR/kernel-src"
cp "$WORKDIR/config-msm89x7" .config

# Matikan subsistem layar/panel HP lain, audio, kamera, sensor, joystick, & FS desktop
# agar hanya meng-compile modul yang dibutuhkan router OpenWrt di santoni
./scripts/config \
  --disable CONFIG_WERROR \
  --disable CONFIG_DEBUG_INFO \
  --disable CONFIG_DEBUG_INFO_BTF \
  --disable CONFIG_DEBUG_INFO_DWARF4 \
  --disable CONFIG_DEBUG_INFO_DWARF5 \
  --enable CONFIG_DEBUG_INFO_NONE \
  --disable CONFIG_DRM \
  --disable CONFIG_FB \
  --disable CONFIG_BACKLIGHT_CLASS_DEVICE \
  --disable CONFIG_SOUND \
  --disable CONFIG_MEDIA_SUPPORT \
  --disable CONFIG_INPUT_TOUCHSCREEN \
  --disable CONFIG_INPUT_JOYSTICK \
  --disable CONFIG_INPUT_TABLET \
  --disable CONFIG_INPUT_MISC \
  --disable CONFIG_HID \
  --disable CONFIG_USB_HID \
  --disable CONFIG_IIO \
  --disable CONFIG_LEDS_CLASS \
  --disable CONFIG_ACCESSIBILITY \
  --disable CONFIG_BTRFS_FS \
  --disable CONFIG_XFS_FS \
  --disable CONFIG_F2FS_FS \
  --disable CONFIG_NETWORK_FILESYSTEMS \
  --disable CONFIG_WLAN_VENDOR_BROADCOM \
  --disable CONFIG_WLAN_VENDOR_INTEL \
  --disable CONFIG_WLAN_VENDOR_MEDIATEK \
  --disable CONFIG_WLAN_VENDOR_REALTEK \
  --disable CONFIG_WLAN_VENDOR_RALINK \
  --disable CONFIG_WLAN_VENDOR_MARVELL \
  --disable CONFIG_MODULE_COMPRESS \
  --disable CONFIG_MODULE_COMPRESS_ZSTD \
  --disable CONFIG_MODULE_COMPRESS_XZ \
  --disable CONFIG_MODULE_COMPRESS_GZIP \
  --enable CONFIG_MODULE_COMPRESS_NONE \
  --enable CONFIG_BLK_DEV_INITRD \
  --enable CONFIG_RD_ZSTD \
  --enable CONFIG_RD_GZIP \
  --enable CONFIG_DEVTMPFS \
  --enable CONFIG_DEVTMPFS_MOUNT \
  --enable CONFIG_MD \
  --enable CONFIG_BLK_DEV_DM \
  --enable CONFIG_DM_CRYPT \
  --enable CONFIG_MMC \
  --enable CONFIG_MMC_BLOCK \
  --enable CONFIG_MMC_SDHCI \
  --enable CONFIG_MMC_SDHCI_PLTFM \
  --enable CONFIG_MMC_SDHCI_MSM \
  --enable CONFIG_EXT4_FS \
  --enable CONFIG_EXT4_USE_FOR_EXT2 \
  --enable CONFIG_VFAT_FS \
  --enable CONFIG_FAT_FS \
  --enable CONFIG_MSDOS_FS \
  --enable CONFIG_NLS_CODEPAGE_437 \
  --enable CONFIG_NLS_ISO8859_1 \
  --enable CONFIG_BRIDGE \
  --enable CONFIG_VLAN_8021Q \
  --enable CONFIG_TUN \
  --enable CONFIG_NF_CONNTRACK \
  --enable CONFIG_NF_NAT \
  --enable CONFIG_NF_NAT_MASQUERADE \
  --enable CONFIG_NF_TABLES \
  --enable CONFIG_NF_TABLES_INET \
  --enable CONFIG_NF_TABLES_IPV4 \
  --enable CONFIG_NF_TABLES_IPV6 \
  --enable CONFIG_NFT_CT \
  --enable CONFIG_NFT_COUNTER \
  --enable CONFIG_NFT_LIMIT \
  --enable CONFIG_NFT_LOG \
  --enable CONFIG_NFT_NAT \
  --enable CONFIG_NFT_CHAIN_NAT \
  --enable CONFIG_NFT_MASQ \
  --enable CONFIG_NFT_REDIR \
  --enable CONFIG_NFT_REJECT \
  --enable CONFIG_NFT_REJECT_INET \
  --enable CONFIG_USB_GADGET \
  --enable CONFIG_USB_CONFIGFS \
  --enable CONFIG_USB_CONFIGFS_RNDIS \
  --enable CONFIG_USB_CONFIGFS_NCM \
  --enable CONFIG_USB_CONFIGFS_MASS_STORAGE \
  --disable CONFIG_QCOM_IPA \
  --module CONFIG_QCOM_BAM_DMUX \
  --module CONFIG_WWAN \
  --module CONFIG_RPMSG_WWAN_CTRL \
  --enable CONFIG_REMOTEPROC \
  --enable CONFIG_QCOM_SMEM \
  --enable CONFIG_QCOM_SMD_RPM \
  --enable CONFIG_QCOM_RPROC_COMMON \
  --enable CONFIG_QCOM_PIL_INFO \
  --enable CONFIG_QCOM_MDT_LOADER \
  --enable CONFIG_QCOM_RMTFS_MEM \
  --enable CONFIG_QRTR \
  --enable CONFIG_QRTR_SMD \
  --enable CONFIG_QRTR_TUN \
  --module CONFIG_QCOM_Q6V5_MSS \
  --module CONFIG_QCOM_WCNSS_PIL \
  --module CONFIG_CFG80211 \
  --module CONFIG_MAC80211 \
  --enable CONFIG_WLAN \
  --enable CONFIG_WLAN_VENDOR_ATH \
  --module CONFIG_WCN36XX \
  --enable CONFIG_BT \
  --enable CONFIG_BT_BREDR \
  --enable CONFIG_BT_LE \
  --enable CONFIG_BT_RFCOMM \
  --enable CONFIG_BT_BNEP \
  --enable CONFIG_BT_HIDP \
  --module CONFIG_BT_QCOMSMD \
  --module CONFIG_BT_HCIUART \
  --enable CONFIG_BT_HCIUART_QCA

if command -v aarch64-linux-gnu-gcc-12 >/dev/null 2>&1; then
    GCC_BIN="aarch64-linux-gnu-gcc-12"
else
    GCC_BIN="aarch64-linux-gnu-gcc"
fi

make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC="$GCC_BIN" olddefconfig
make -j"$(nproc)" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC="$GCC_BIN" Image.gz qcom/msm8940-xiaomi-santoni.dtb modules
rm -rf "${WORKDIR:?}/out-modules"
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC="$GCC_BIN" INSTALL_MOD_PATH="$WORKDIR/out-modules" modules_install

KVER=$(find "$WORKDIR/out-modules/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -n1)
DTB_PATH=$(find arch/arm64/boot/dts/qcom -name "msm8940-xiaomi-santoni.dtb" | head -n1)
if [ -z "$DTB_PATH" ]; then
    echo "ERROR: msm8940-xiaomi-santoni.dtb gagal ter-compile!"
    exit 1
fi

cat arch/arm64/boot/Image.gz "$DTB_PATH" > "$WORKDIR/Image.gz-dtb"
echo "Kernel santoni selesai di-compile: $KVER ($(du -h "$WORKDIR/Image.gz-dtb" | cut -f1))"

# Ganti modul kernel lama di $PMROOT dengan $KVER lalu jalankan mkinitfs resmi pmOS
OLD_PM_KVER=$(find "$PMROOT/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -n1)
sudo rm -rf "${PMROOT:?}/lib/modules/"*
sudo cp -a "$WORKDIR/out-modules/lib/modules/$KVER" "$PMROOT/lib/modules/"
if [ -n "$OLD_PM_KVER" ] && [ -d "$PMROOT/usr/share/mkinitfs" ]; then
    sudo find "$PMROOT/usr/share/mkinitfs" -type f -exec sed -i "s|$OLD_PM_KVER|$KVER|g" {} +
fi
echo "Menjalankan depmod & mkinitfs di chroot pmOS..."
pmbootstrap chroot -r -- depmod -a "$KVER"
pmbootstrap chroot -r -- mkinitfs

echo "=== [4/7] Rakit Rootfs OpenWrt 24.10.0 (armsr/armv8, ROOTFS_PARTSIZE=512) ==="
cd "$WORKDIR"
IB_VER="24.10.0"
IB_NAME="openwrt-imagebuilder-${IB_VER}-armsr-armv8.Linux-x86_64"
if [ ! -d "$WORKDIR/$IB_NAME" ]; then
    wget --progress=dot:giga "https://downloads.openwrt.org/releases/${IB_VER}/targets/armsr/armv8/${IB_NAME}.tar.zst"
    tar -I zstd -xf "${IB_NAME}.tar.zst"
fi
cd "$WORKDIR/$IB_NAME"

if ! make image PROFILE="generic" ROOTFS_PARTSIZE=512 \
  PACKAGES="luci luci-app-ttyd hostapd-common wpad-mbedtls -wpad-basic-mbedtls iw-full -iw ip-full usbutils htop bash nano openssh-sftp-server qmi-utils modemmanager luci-proto-modemmanager" \
  > "$WORKDIR/imagebuilder.log" 2>&1; then
    echo "=== ERROR IMAGEBUILDER (40 BARIS TERAKHIR) ==="
    tail -n 40 "$WORKDIR/imagebuilder.log"
    exit 1
fi
cp bin/targets/armsr/armv8/*-rootfs.tar.gz "$WORKDIR/openwrt-santoni-rootfs.tar.gz"

echo "=== [5/7] Buat Image Partisi (pmOS_boot & pmOS_root) & Racik boot.img ==="
cd "$WORKDIR"
rm -f "$WORKDIR/xiaomi-santoni.img"
dd if=/dev/zero of="$WORKDIR/xiaomi-santoni.img" bs=1M count=1536 status=progress
sfdisk "$WORKDIR/xiaomi-santoni.img" << 'SFDISK'
label: dos
size=512M, type=83, bootable
type=83
SFDISK

LOOPDEV=$(sudo losetup -f --show "$WORKDIR/xiaomi-santoni.img")
sudo kpartx -av "$LOOPDEV"
sudo udevadm settle 2>/dev/null || sleep 1
LOOPNAME=$(basename "$LOOPDEV")

cleanup() {
    sudo umount "$WORKDIR/mnt/boot" 2>/dev/null || true
    sudo umount "$WORKDIR/mnt" 2>/dev/null || true
    if [ -n "$LOOPDEV" ]; then
        sudo kpartx -dv "$LOOPDEV" 2>/dev/null || true
        sudo losetup -d "$LOOPDEV" 2>/dev/null || true
    fi
}
trap cleanup EXIT

sudo mkfs.ext2 -F -L pmOS_boot "/dev/mapper/${LOOPNAME}p1"
sudo mkfs.ext4 -F -L pmOS_root "/dev/mapper/${LOOPNAME}p2"

sudo mount "/dev/mapper/${LOOPNAME}p2" "$WORKDIR/mnt"
sudo mkdir -p "$WORKDIR/mnt/boot"
sudo mount "/dev/mapper/${LOOPNAME}p1" "$WORKDIR/mnt/boot"

sudo cp -a "$PMROOT/boot/." "$WORKDIR/mnt/boot/"

RAMDISK_FILE=$(find "$WORKDIR/mnt/boot" -maxdepth 1 \( -name "initramfs" -o -name "initramfs-*" \) ! -name "*extra*" | head -n1)
if [ -z "$RAMDISK_FILE" ]; then
    echo "ERROR: File initramfs tidak ditemukan di $WORKDIR/mnt/boot!"
    exit 1
fi

mkbootimg \
  --kernel "$WORKDIR/Image.gz-dtb" \
  --ramdisk "$RAMDISK_FILE" \
  --base 0x80000000 \
  --kernel_offset 0x00008000 \
  --ramdisk_offset 0x01000000 \
  --tags_offset 0x00000100 \
  --pagesize 2048 \
  --cmdline "console=ttyMSM0,115200 clk_ignore_unused pd_ignore_unused" \
  -o "$WORKDIR/boot-baru.img"

sudo cp "$WORKDIR/boot-baru.img" "$WORKDIR/mnt/boot/boot.img"
sudo rm -f "$WORKDIR/mnt/boot/vmlinuz"*
sudo cp "$WORKDIR/kernel-src/arch/arm64/boot/Image.gz" "$WORKDIR/mnt/boot/vmlinuz-$KVER"
sudo mkdir -p "$WORKDIR/mnt/boot/dtbs/qcom"
sudo cp "$WORKDIR/kernel-src/$DTB_PATH" "$WORKDIR/mnt/boot/"
sudo cp "$WORKDIR/kernel-src/$DTB_PATH" "$WORKDIR/mnt/boot/dtbs/"
sudo cp "$WORKDIR/kernel-src/$DTB_PATH" "$WORKDIR/mnt/boot/dtbs/qcom/"

if [ -f "$WORKDIR/mnt/boot/extlinux/extlinux.conf" ]; then
    sudo sed -i "s|kernel /vmlinuz.*|kernel /vmlinuz-$KVER|g" "$WORKDIR/mnt/boot/extlinux/extlinux.conf"
fi

echo "=== [6/7] Tanam Rootfs OpenWrt, Flat Symlink .ko, Firmware pmOS & Auto-Config ==="
sudo umount "$WORKDIR/mnt/boot"
sudo rm -rf "${WORKDIR:?}/mnt/"*
sudo tar -xzf "$WORKDIR/openwrt-santoni-rootfs.tar.gz" -C "$WORKDIR/mnt/"

sudo rm -rf "${WORKDIR:?}/mnt/lib/modules/"*
sudo mkdir -p "$WORKDIR/mnt/lib/modules" \
  "$WORKDIR/mnt/lib/firmware" \
  "$WORKDIR/mnt/usr/sbin" \
  "$WORKDIR/mnt/usr/lib" \
  "$WORKDIR/mnt/etc/uci-defaults"

sudo cp -a "$WORKDIR/out-modules/lib/modules/$KVER" "$WORKDIR/mnt/lib/modules/"
sudo sh -c 'cd "$1" && rm -f build source ./*.ko && find . -mindepth 2 -type f -name "*.ko" -exec ln -sf {} ./ \;' _ "$WORKDIR/mnt/lib/modules/$KVER"
sudo depmod -a -b "$WORKDIR/mnt" "$KVER"

if [ -d "$PMROOT/lib/firmware" ]; then
    sudo cp -a "$PMROOT/lib/firmware/." "$WORKDIR/mnt/lib/firmware/"
    sudo mkdir -p "$WORKDIR/mnt/lib/firmware/postmarketos"
    for ITEM in "$WORKDIR/mnt/lib/firmware/"*; do
        [ -e "$ITEM" ] || continue
        [ "$(basename "$ITEM")" = "postmarketos" ] && continue
        sudo cp -rn "$ITEM" "$WORKDIR/mnt/lib/firmware/postmarketos/"
    done
fi
if [ -d "$WORKDIR/mnt/lib/firmware/postmarketos/wlan/prima" ]; then
    sudo mkdir -p "$WORKDIR/mnt/lib/firmware/wlan/prima"
    sudo cp -rn "$WORKDIR/mnt/lib/firmware/postmarketos/wlan/prima/." "$WORKDIR/mnt/lib/firmware/wlan/prima/"
fi

for BIN in "$PMROOT/usr/bin/rmtfs" "$PMROOT/usr/sbin/rmtfs" "$PMROOT/usr/bin/qrtr-ns" "$PMROOT/usr/bin/qrtr-lookup" "$PMROOT/usr/bin/tqftpserv" "$PMROOT/usr/sbin/tqftpserv"; do
    if [ -f "$BIN" ]; then
        BNAME=$(basename "$BIN")
        if [ ! -f "$WORKDIR/mnt/usr/sbin/$BNAME" ] && [ ! -f "$WORKDIR/mnt/usr/bin/$BNAME" ]; then
            sudo cp -a "$BIN" "$WORKDIR/mnt/usr/sbin/"
        fi
        for NEEDED in $(aarch64-linux-gnu-readelf -d "$BIN" 2>/dev/null | awk -F'[][]' '/NEEDED/ {print $2}'); do
            for LDIR in "$PMROOT/lib" "$PMROOT/usr/lib"; do
                if [ -e "$LDIR/$NEEDED" ] && [ ! -e "$WORKDIR/mnt/lib/$NEEDED" ] && [ ! -e "$WORKDIR/mnt/usr/lib/$NEEDED" ]; then
                    sudo cp -aL "$LDIR/$NEEDED" "$WORKDIR/mnt/usr/lib/$NEEDED"
                fi
            done
        done
    fi
done

if [ -f "$WORKDIR/mnt/etc/init.d/boot" ]; then
    sudo sed -i '/kmodloader/i\\tmkdir -p /tmp/upgrade\n\tulimit -n 131072' "$WORKDIR/mnt/etc/init.d/boot"
fi

sudo tee "$WORKDIR/mnt/etc/uci-defaults/99-santoni-network" << 'NETEOF' > /dev/null
uci -q delete network.lan.device
uci set network.br_lan=device
uci set network.br_lan.name='br-lan'
uci set network.br_lan.type='bridge'
uci add_list network.br_lan.ports='usb0'
uci set network.lan=interface
uci set network.lan.device='br-lan'
uci set network.lan.proto='static'
uci set network.lan.ipaddr='192.168.1.1'
uci set network.lan.netmask='255.255.255.0'
MODEM_SYSFS=$(find /sys/devices/platform -maxdepth 3 -name "4080000.*" 2>/dev/null | head -n1)
if [ -n "$MODEM_SYSFS" ]; then
    uci set network.wan=interface
    uci set network.wan.proto='modemmanager'
    uci set network.wan.device="$MODEM_SYSFS"
    uci set network.wan.apn='internet'
    uci set network.wan.iptype='ipv4'
fi
uci commit network
exit 0
NETEOF
sudo chmod +x "$WORKDIR/mnt/etc/uci-defaults/99-santoni-network"

sudo tee "$WORKDIR/mnt/etc/init.d/santoni-hw" << 'HWEOF' > /dev/null
#!/bin/sh /etc/rc.common
START=05

find_part() {
    for uev in /sys/class/block/mmcblk0p*/uevent; do
        [ -f "$uev" ] || continue
        if grep -q "^PARTNAME=$1$" "$uev" 2>/dev/null; then
            echo "/dev/$(basename "$(dirname "$uev")")"
            return
        fi
    done
}

link_dir_to_fw() {
    SRC="$1"
    [ -d "$SRC" ] || return 0
    for f in "$SRC"/*; do
        [ -f "$f" ] || continue
        bname=$(basename "$f")
        for DEST in /lib/firmware /lib/firmware/postmarketos /lib/firmware/qcom/msm8940 /lib/firmware/qcom/msm8937 /lib/firmware/qcom/msm89x7 /lib/firmware/wlan/prima /lib/firmware/postmarketos/wlan/prima; do
            mkdir -p "$DEST"
            [ -e "$DEST/$bname" ] || ln -sf "$f" "$DEST/$bname"
        done
    done
}

start() {
    mkdir -p /dev/disk/by-partlabel /lib/firmware/.mnt /lib/firmware/postmarketos
    for uev in /sys/class/block/mmcblk0p*/uevent; do
        [ -f "$uev" ] || continue
        PNAME=$(grep "^PARTNAME=" "$uev" 2>/dev/null | cut -d= -f2)
        DEVNAME="/dev/$(basename "$(dirname "$uev")")"
        [ -n "$PNAME" ] && [ -b "$DEVNAME" ] && ln -sf "$DEVNAME" "/dev/disk/by-partlabel/$PNAME"
    done

    if [ -e /sys/module/firmware_class/parameters/path ]; then
        printf '/lib/firmware/postmarketos' > /sys/module/firmware_class/parameters/path 2>/dev/null || true
    fi

    for PART in modem persist dsp; do
        PDEV=$(find_part "$PART")
        [ -z "$PDEV" ] && [ "$PART" = "modem" ] && PDEV="/dev/mmcblk0p1"
        [ -z "$PDEV" ] && [ "$PART" = "persist" ] && PDEV="/dev/mmcblk0p26"
        if [ -n "$PDEV" ] && [ -b "$PDEV" ]; then
            mkdir -p "/lib/firmware/.mnt/$PART"
            grep -q " /lib/firmware/.mnt/$PART " /proc/mounts 2>/dev/null || mount -o ro "$PDEV" "/lib/firmware/.mnt/$PART" 2>/dev/null || true
            link_dir_to_fw "/lib/firmware/.mnt/$PART"
            [ -d "/lib/firmware/.mnt/$PART/image" ] && link_dir_to_fw "/lib/firmware/.mnt/$PART/image"
        fi
    done

    find /proc/device-tree -name "firmware-name" 2>/dev/null | while IFS= read -r fn; do
        tr '\0' '\n' < "$fn" | while IFS= read -r rel; do
            [ -n "$rel" ] || continue
            bname=$(basename "$rel")
            for src in /lib/firmware/.mnt/modem/image/"$bname" /lib/firmware/.mnt/modem/"$bname" /lib/firmware/.mnt/persist/"$bname" /lib/firmware/.mnt/dsp/"$bname"; do
                if [ -f "$src" ]; then
                    mkdir -p "/lib/firmware/$(dirname "$rel")" "/lib/firmware/postmarketos/$(dirname "$rel")"
                    ln -sf "$src" "/lib/firmware/$rel"
                    ln -sf "$src" "/lib/firmware/postmarketos/$rel"
                    break
                fi
            done
        done
    done

    (
        sleep 2
        if command -v qrtr-ns >/dev/null 2>&1; then
            /usr/sbin/qrtr-ns -f 1 &
        else
            /usr/sbin/qrtr-lookup -f 1 &
        fi
        sleep 1
        /usr/sbin/rmtfs -P -r -s &
        [ -x /usr/sbin/tqftpserv ] && /usr/sbin/tqftpserv &
        sleep 1
        for MOD in qcom_q6v5_mss qcom_bam_dmux wwan rpmsg_wwan_ctrl qcom_wcnss_pil; do
            modprobe "$MOD" 2>/dev/null || true
        done
        for rp in /sys/class/remoteproc/remoteproc*; do
            [ -f "$rp/state" ] && [ "$(cat "$rp/state")" = "offline" ] && echo start > "$rp/state" 2>/dev/null || true
        done
        sleep 1
        for MOD in cfg80211 mac80211 wcn36xx bluetooth btqcomsmd hci_uart; do
            modprobe "$MOD" 2>/dev/null || true
        done

        killall unudhcpd 2>/dev/null || true
        modprobe libcomposite 2>/dev/null || true
        mount -t configfs none /sys/kernel/config 2>/dev/null || true
        G1="/sys/kernel/config/usb_gadget/g1"
        mkdir -p "$G1/strings/0x409" "$G1/configs/c.1" "$G1/functions/rndis.usb0"
        if [ -f "$G1/UDC" ] && [ -n "$(cat "$G1/UDC")" ]; then
            echo "" > "$G1/UDC" 2>/dev/null || true
        fi
        for LUN in "$G1"/functions/mass_storage.*/lun.*/file; do
            [ -f "$LUN" ] && echo "" > "$LUN" 2>/dev/null || true
        done
        find "$G1/configs/c.1" -maxdepth 1 -type l -exec rm -f {} +
        echo 0x1d6b > "$G1/idVendor"
        echo 0x0104 > "$G1/idProduct"
        echo "santoni-openwrt" > "$G1/strings/0x409/product"
        ln -sf "$G1/functions/rndis.usb0" "$G1/configs/c.1/"
        UDC_DEV=$(ls /sys/class/udc | head -n1)
        [ -n "$UDC_DEV" ] && echo "$UDC_DEV" > "$G1/UDC"
        sleep 1
        ip link set usb0 up 2>/dev/null || true
        ip link set usb0 master br-lan 2>/dev/null || true
        [ ! -s /etc/config/wireless ] && wifi config 2>/dev/null || true

        mkdir -p /run/udev/data
        for dev in /sys/bus/platform/devices/4080000.*; do
            [ -e "$dev" ] && printf 'E:ID_MM_PLATFORM_DRIVER_PROBE=1\n' > "/run/udev/data/+platform:${dev##*/}"
        done
        for i in $(seq 1 15); do
            qmicli -pd qrtr://0 --uim-get-card-status >/dev/null 2>&1 && break
            sleep 1
        done
        qmicli -pd qrtr://0 --uim-change-provisioning-session="session-type=primary-gw-provisioning,activate=yes,slot=1,aid=A0000000871002" >/dev/null 2>&1 || true
        qmicli -pd qrtr://0 --dms-set-operating-mode=online >/dev/null 2>&1 || true
        mmcli --scan-modems >/dev/null 2>&1 || true
    ) &
}
HWEOF
sudo chmod +x "$WORKDIR/mnt/etc/init.d/santoni-hw"
sudo ln -sf ../init.d/santoni-hw "$WORKDIR/mnt/etc/rc.d/S05santoni-hw"

cleanup
trap - EXIT

echo "=== [7/7] Konversi Sparse Android & Kompresi Hasil Build santoni ==="
cp "$WORKDIR/lk2nd-santoni.img" "$WORKDIR/release/"
img2simg "$WORKDIR/xiaomi-santoni.img" "$WORKDIR/xiaomi-santoni-sparse.img"
xz -T0 -3 -c "$WORKDIR/xiaomi-santoni-sparse.img" > "$WORKDIR/release/xiaomi-santoni-openwrt.img.xz"
ls -lh "$WORKDIR/release/"
echo "SELESAI SANTONI! File siap di $WORKDIR/release/"