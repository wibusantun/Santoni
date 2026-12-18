#!/usr/bin/env bash
# ==============================================================================
# build-santoni.sh — Xiaomi Redmi 4X (xiaomi-santoni / MSM8940) Hybrid Builder
# Target Board  : xiaomi-santoni (Qualcomm Snapdragon 435 / MSM8940)
# Kernel Target : msm89x7/7.1.3 (fallback msm89x7/7.0.9)
# Profile       : Headless + Cool Cap 768MHz + Bypass Charging + WFI + NO_HZ_IDLE
#                 + Auto-Panic Reboot (10s) + Thermal Grace Delay (5s)
# Output Files  : 1) out/lk2nd-santoni.img                    -> fastboot flash boot
#                 2) out/xiaomi-santoni-userdata-openwrt.img  -> fastboot flash userdata
# ==============================================================================
set -euo pipefail

on_err() {
    printf '\033[1;31m[ERR ]\033[0m Gagal di baris %s | Perintah: %s\n' "${BASH_LINENO[0]}" "${BASH_COMMAND}" >&2
}
trap on_err ERR

# ------------------------------------------------------------------------------
# 0. PARAMETER KONFIGURASI UTAMA (Terkunci ke Board santoni & Kernel 7.1.3)
# ------------------------------------------------------------------------------
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${HOME}/.local/bin"

TARGET_BOARD="xiaomi-santoni"
TARGET_SOC="msm8940"
TARGET_BRANCH="msm89x7/7.1.3"
FALLBACK_BRANCH="msm89x7/7.0.9"
EXPECTED_SERIES="7.1"
TARGET_DTB_REL="qcom/msm8940-xiaomi-santoni.dtb"

WORK_DIR="${WORK_DIR:-$(pwd)/santoni-build}"
SRC_DIR="${WORK_DIR}/src"
OUT_DIR="${WORK_DIR}/out"
MOD_STAGING="${WORK_DIR}/modules-staging"
INITRD_DIR="${WORK_DIR}/initramfs-work"
ROOTFS_DIR="${WORK_DIR}/openwrt-rootfs"
MNT_ROOT="${WORK_DIR}/mnt-root"
MNT_BOOT="${MNT_ROOT}/boot"

export ARCH="arm64"
export CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"

# Parameter router headless 24/7 (CHG_LIMIT_UA dihapus; bypass charging murni di kernel probe):
COOL_MAX_KHZ="${COOL_MAX_KHZ:-768000}"
WAN_APN="${WAN_APN:-internet}"
WAN_IPTYPE="${WAN_IPTYPE:-ipv4}"
WIFI_CHANNEL="${WIFI_CHANNEL:-1}"
WIFI_SSID="${WIFI_SSID:-Santoni-OpenWrt}"
WIFI_KEY="${WIFI_KEY:-SantoniAP2026}"
FORCE_FETCH="${FORCE_FETCH:-0}"

# Sumber Kernel (prioritaskan checkout lokal linux-santoni-7.1.3 di workspace)
if [ -z "${KERNEL_DIR:-}" ]; then
    if [ -d "$(pwd)/linux-santoni-7.1.3/.git" ]; then
        KERNEL_DIR="$(pwd)/linux-santoni-7.1.3"
    else
        KERNEL_DIR="${SRC_DIR}/linux-santoni-7.1.3"
    fi
fi
KERNEL_REPO="${KERNEL_REPO:-https://github.com/msm89x7-mainline/linux.git}"
OPENWRT_VER="${OPENWRT_VER:-24.10.0}"
OPENWRT_IB_NAME="openwrt-imagebuilder-${OPENWRT_VER}-armsr-armv8.Linux-x86_64"
OPENWRT_IB_URL="https://downloads.openwrt.org/releases/${OPENWRT_VER}/targets/armsr/armv8/${OPENWRT_IB_NAME}.tar.zst"

# Artefak tahap-1 postmarketOS (port resmi qcom-msm89x7)
PMOS_WORK="${HOME}/.local/var/pmbootstrap"
PMOS_CHROOT="${PMOS_CHROOT:-${PMOS_WORK}/chroot_rootfs_qcom-msm89x7}"
PMAPORTS_DIR="${PMAPORTS_DIR:-${PMOS_WORK}/cache_git/pmaports}"
LK2ND_IN="${LK2ND_IN:-${SRC_DIR}/lk2nd-santoni.img}"
PMOS_INITRAMFS_IN="${PMOS_INITRAMFS_IN:-${SRC_DIR}/initramfs-qcom-msm89x7.cpio.gz}"
KERNEL_BASE_CFG="${KERNEL_BASE_CFG:-${SRC_DIR}/config-postmarketos-qcom-msm89x7.aarch64}"

# Ukuran disk image nested-MBR (MB): p1 (256MB pmOS_boot) + p2 (1152MB pmOS_root)
DISK_TOTAL_MB="${DISK_TOTAL_MB:-1408}"
BOOT_PART_MB="${BOOT_PART_MB:-256}"

# Parameter Boot Kernel: tanpa clk_ignore_unused/pd_ignore_unused agar GDSC mati fisik,
# dan tanpa earlycon polling UART agar tidak membebani CPU saat idle 24/7
BOOTIMG_BASE="0x80000000"
BOOTIMG_KERNEL_OFFSET="0x00008000"
BOOTIMG_RAMDISK_OFFSET="0x01000000"
BOOTIMG_TAGS_OFFSET="0x00000100"
BOOTIMG_PAGESIZE="2048"
BOOTIMG_CMDLINE="console=ttyMSM0,115200n8"

LOOP_DEV=""
LOOP_NAME=""

log()  { printf '\033[1;32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
    sync || true
    if mountpoint -q "${MNT_BOOT}" 2>/dev/null; then
        sudo umount "${MNT_BOOT}" || true
    fi
    if mountpoint -q "${MNT_ROOT}" 2>/dev/null; then
        sudo umount "${MNT_ROOT}" || true
    fi
    if [ -n "${LOOP_NAME}" ]; then
        sudo kpartx -dv "/dev/${LOOP_NAME}" >/dev/null 2>&1 || true
    fi
    if [ -n "${LOOP_DEV}" ]; then
        sudo losetup -d "${LOOP_DEV}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

[ "${#WIFI_KEY}" -ge 8 ] || err "WIFI_KEY minimal 8 karakter untuk WPA2-PSK2!"

mkdir -p "${SRC_DIR}" "${OUT_DIR}" "${MOD_STAGING}" "${INITRD_DIR}" "${ROOTFS_DIR}" "${MNT_ROOT}"

# ==============================================================================
# [1/7] VALIDASI & INSTALASI TOOLCHAIN KOMPILASI HOST
# ==============================================================================
log "[1/7] Memeriksa dependensi host & cross-compiler aarch64..."

NEED_APT=0
for tool in "${CROSS_COMPILE}gcc" "${CROSS_COMPILE}readelf" bc bison flex dtc cpp mkbootimg img2simg sfdisk kpartx losetup mkfs.ext2 mkfs.ext4 depmod modprobe cpio zstd python3 wget curl git make tar gzip xz; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        NEED_APT=1
        break
    fi
done

if [ "${NEED_APT}" -eq 1 ]; then
    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential bc bison flex libssl-dev libelf-dev libncurses-dev \
        gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu device-tree-compiler \
        mkbootimg android-sdk-libsparse-utils kpartx fdisk mount e2fsprogs dosfstools \
        cpio zstd xz-utils gzip tar wget curl git python3 ca-certificates kmod
fi

if ! /usr/bin/mkbootimg --help >/dev/null 2>&1; then
    warn "mkbootimg host gagal jalan (bug modul 'gki' Ubuntu 24.04). Memasang stub gki..."
    sudo mkdir -p /usr/lib/python3/dist-packages/gki
    sudo touch /usr/lib/python3/dist-packages/gki/__init__.py
    printf 'def generate_gki_certificate(*args, **kwargs):\n    pass\n' | sudo tee /usr/lib/python3/dist-packages/gki/generate_gki_certificate.py >/dev/null
    /usr/bin/mkbootimg --help >/dev/null 2>&1 || err "mkbootimg tetap gagal dijalankan setelah patch gki!"
fi

GCC_BIN="$(command -v "${CROSS_COMPILE}gcc" || true)"
[ -n "${GCC_BIN}" ] || err "Cross-compiler ${CROSS_COMPILE}gcc tidak ditemukan!"
log "Compiler aktif: $(${GCC_BIN} --version | head -n1)"

# ==============================================================================
# [2/7] RESOLUSI SOURCE KERNEL 7.1.3, LK2ND, INITRAMFS PMOS, & IPC MUSL
# ==============================================================================
log "[2/7] Memverifikasi sumber kernel (${KERNEL_DIR}) & artefak tahap-1 pmOS..."

read_kver() {
    local d="$1"
    local v p s
    v="$(awk -F= '/^VERSION[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "${d}/Makefile")"
    p="$(awk -F= '/^PATCHLEVEL[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "${d}/Makefile")"
    s="$(awk -F= '/^SUBLEVEL[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "${d}/Makefile")"
    echo "${v}.${p}.${s}"
}

ACTIVE_BRANCH="${TARGET_BRANCH}"
if [ -d "${KERNEL_DIR}/.git" ] && [ -f "${KERNEL_DIR}/Makefile" ] && [ "${FORCE_FETCH}" != "1" ]; then
    LOCAL_VER="$(read_kver "${KERNEL_DIR}")"
    if [ "${LOCAL_VER%.*}" = "${EXPECTED_SERIES}" ]; then
        ACTIVE_BRANCH="$(git -C "${KERNEL_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "${TARGET_BRANCH}")"
        log "Memakai checkout lokal yang sudah siap: ${KERNEL_DIR} (v${LOCAL_VER}, branch: ${ACTIVE_BRANCH})."
    else
        FORCE_FETCH="1"
    fi
fi

if [ ! -d "${KERNEL_DIR}/.git" ] || [ "${FORCE_FETCH}" = "1" ]; then
    if git ls-remote --exit-code --heads "${KERNEL_REPO}" "${TARGET_BRANCH}" >/dev/null 2>&1; then
        ACTIVE_BRANCH="${TARGET_BRANCH}"
    elif git ls-remote --exit-code --heads "${KERNEL_REPO}" "${FALLBACK_BRANCH}" >/dev/null 2>&1; then
        warn "Branch ${TARGET_BRANCH} tidak ditemukan di remote; menggunakan fallback ${FALLBACK_BRANCH}."
        ACTIVE_BRANCH="${FALLBACK_BRANCH}"
        EXPECTED_SERIES="7.0"
    else
        err "Tidak menemukan branch ${TARGET_BRANCH} maupun ${FALLBACK_BRANCH} di ${KERNEL_REPO}."
    fi

    if [ ! -d "${KERNEL_DIR}/.git" ]; then
        log "Mengkloning ${KERNEL_REPO} (single-branch: ${ACTIVE_BRANCH})..."
        git clone --depth=1 --single-branch --branch "${ACTIVE_BRANCH}" "${KERNEL_REPO}" "${KERNEL_DIR}"
    else
        log "Memperbarui checkout lokal ke branch ${ACTIVE_BRANCH}..."
        git -C "${KERNEL_DIR}" fetch --depth=1 origin "${ACTIVE_BRANCH}"
        git -C "${KERNEL_DIR}" checkout -B "${ACTIVE_BRANCH}" FETCH_HEAD
    fi
fi

ACTUAL_FULL="$(read_kver "${KERNEL_DIR}")"
ACTUAL_SERIES="${ACTUAL_FULL%.*}"

[ "${ACTUAL_SERIES}" = "${EXPECTED_SERIES}" ] || \
    err "Seri kernel tidak cocok! Ditemukan ${ACTUAL_FULL}, diharapkan seri ${EXPECTED_SERIES}."
log "OK: Sumber kernel terverifikasi versi ${ACTUAL_FULL} (branch: ${ACTIVE_BRANCH})."

NEED_PMOS_IPC=0
if [ ! -x "${PMOS_CHROOT}/usr/bin/pd-mapper" ] || { [ ! -f "${PMOS_CHROOT}/usr/bin/rmtfs" ] && [ ! -f "${PMOS_CHROOT}/usr/sbin/rmtfs" ]; }; then
    NEED_PMOS_IPC=1
fi

if [ ! -f "${LK2ND_IN}" ] || [ ! -f "${PMOS_INITRAMFS_IN}" ] || [ "${NEED_PMOS_IPC}" -eq 1 ]; then
    if ! command -v pmbootstrap >/dev/null 2>&1; then
        log "Mengunduh pmbootstrap untuk menyiapkan lk2nd & initramfs qcom-msm89x7..."
        if [ ! -d "${HOME}/.local/share/pmbootstrap-src" ]; then
            git clone --depth=1 https://gitlab.postmarketos.org/postmarketOS/pmbootstrap.git "${HOME}/.local/share/pmbootstrap-src"
        else
            git -C "${HOME}/.local/share/pmbootstrap-src" pull --ff-only >/dev/null 2>&1 || true
        fi
        mkdir -p "${HOME}/.local/bin"
        ln -sf "${HOME}/.local/share/pmbootstrap-src/pmbootstrap.py" "${HOME}/.local/bin/pmbootstrap"
        sudo ln -sf "${HOME}/.local/share/pmbootstrap-src/pmbootstrap.py" /usr/local/bin/pmbootstrap
    fi

    if [ ! -f "${PMOS_CHROOT}/boot/initramfs" ]; then
        mkdir -p "${HOME}/.config"
        CUR_USER="$(whoami)"
        for cfg in "${HOME}/.config/pmbootstrap.cfg" "${HOME}/.config/pmbootstrap_v3.cfg"; do
            cat << EOF > "${cfg}"
[pmbootstrap]
aports = ${PMAPORTS_DIR}
device = qcom-msm89x7
extra_packages = none
hostname = santoni
is_default_channel = False
jobs = ${JOBS}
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
user = ${CUR_USER}
work = ${PMOS_WORK}
EOF
        done
        (yes "" 2>/dev/null || true) | pmbootstrap init
        pmbootstrap chroot -r -- apk add postmarketos-base device-qcom-msm89x7 postmarketos-mkinitfs linux-postmarketos-qcom-msm89x7 rmtfs qrtr
        pmbootstrap chroot -r -- mkinitfs || true
    else
        pmbootstrap chroot -r -- apk add rmtfs qrtr 2>/dev/null || true
    fi

    if [ ! -x "${PMOS_CHROOT}/usr/bin/pd-mapper" ]; then
        if ! pmbootstrap chroot -r -- apk add pd-mapper 2>/dev/null; then
            pmbootstrap chroot -r -- apk add gcc musl-dev make git qrtr-dev xz-dev
            pmbootstrap chroot -r -- sh -c '
                rm -rf /tmp/pd-mapper
                git clone --depth=1 https://github.com/linux-msm/pd-mapper.git /tmp/pd-mapper
                make -C /tmp/pd-mapper
                install -m 0755 /tmp/pd-mapper/pd-mapper /usr/bin/pd-mapper
            '
        fi
    fi
fi

if [ ! -f "${LK2ND_IN}" ] && [ -d "${PMOS_CHROOT}" ]; then
    FOUND_LK2ND="$(find "${PMOS_CHROOT}" "${PMOS_WORK}" -name "lk2nd*msm8952*.img" 2>/dev/null | head -n1 || true)"
    [ -z "${FOUND_LK2ND}" ] && FOUND_LK2ND="$(find "${PMOS_CHROOT}" "${PMOS_WORK}" -name "lk2nd*.img" 2>/dev/null | head -n1 || true)"
    if [ -z "${FOUND_LK2ND}" ] && command -v pmbootstrap >/dev/null 2>&1; then
        pmbootstrap chroot -r -- apk add lk2nd-msm8952 2>/dev/null || true
        FOUND_LK2ND="$(find "${PMOS_CHROOT}" "${PMOS_WORK}" -name "lk2nd*msm8952*.img" 2>/dev/null | head -n1 || true)"
        [ -z "${FOUND_LK2ND}" ] && FOUND_LK2ND="$(find "${PMOS_CHROOT}" "${PMOS_WORK}" -name "lk2nd*.img" 2>/dev/null | head -n1 || true)"
    fi
    [ -n "${FOUND_LK2ND}" ] && cp -f "${FOUND_LK2ND}" "${LK2ND_IN}"
fi
[ -f "${LK2ND_IN}" ] || err "File lk2nd-msm8952 tidak ditemukan: ${LK2ND_IN}"

if [ ! -f "${PMOS_INITRAMFS_IN}" ] && [ -d "${PMOS_CHROOT}/boot" ]; then
    FOUND_INITRD="$(find "${PMOS_CHROOT}/boot" -maxdepth 1 -name "initramfs*" ! -name "*-extra" | sort | head -n1 || true)"
    [ -n "${FOUND_INITRD}" ] && cp -f "${FOUND_INITRD}" "${PMOS_INITRAMFS_IN}"
fi
[ -f "${PMOS_INITRAMFS_IN}" ] || err "File initramfs pmOS tidak ditemukan: ${PMOS_INITRAMFS_IN}"

if [ ! -f "${KERNEL_BASE_CFG}" ]; then
    FOUND_CFG="$(find "${PMAPORTS_DIR}" -name "config-postmarketos-qcom-msm89x7.aarch64" 2>/dev/null | head -n1 || true)"
    if [ -n "${FOUND_CFG}" ]; then
        cp -f "${FOUND_CFG}" "${KERNEL_BASE_CFG}"
    else
        for _tier in main community testing; do
            curl -fsSL "https://gitlab.postmarketos.org/postmarketOS/pmaports/-/raw/master/device/${_tier}/linux-postmarketos-qcom-msm89x7/config-postmarketos-qcom-msm89x7.aarch64" \
                -o "${KERNEL_BASE_CFG}" && break || rm -f "${KERNEL_BASE_CFG}"
        done
    fi
fi

# ==============================================================================
# [3/7] KONFIGURASI KERNEL HEADLESS & IPA2-LITE KHUSUS SANTONI (MSM8940)
# ==============================================================================
log "[3/7] Mengonfigurasi .config kernel ${ACTUAL_FULL} khusus ${TARGET_BOARD}..."

cd "${KERNEL_DIR}"
git checkout -- arch/arm64/boot/dts/qcom/ drivers/net/wireless/ath/wcn36xx/ drivers/rpmsg/ drivers/power/supply/qcom-smbchg.c drivers/cpuidle/cpuidle-psci.c 2>/dev/null || true

# MSM8940 tidak memiliki BAM-DMUX; wajib pakai drivers/net/ipa2-lite (CONFIG_QCOM_IPA2_LITE)
if [ ! -d "drivers/net/ipa2-lite" ] || ! grep -q "^config QCOM_IPA2_LITE$" drivers/net/ipa2-lite/Kconfig 2>/dev/null; then
    err "MSM8940 (santoni) wajib memiliki drivers/net/ipa2-lite (CONFIG_QCOM_IPA2_LITE)! Source ${KERNEL_DIR} tidak sesuai."
fi
log "Audit Kernel: Driver IPA2-Lite terdeteksi."

if [ -s "${KERNEL_BASE_CFG}" ]; then
    log "Memakai base config: ${KERNEL_BASE_CFG}"
    cp -f "${KERNEL_BASE_CFG}" .config
elif [ ! -f ".config" ]; then
    warn "Base config pmOS tidak tersedia; memakai arm64 defconfig sebagai dasar."
    make ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" CC="${GCC_BIN}" defconfig
fi

SC="./scripts/config"
[ -x "${SC}" ] || chmod +x "${SC}"

# Modul tetap .ko mentah (kompatibel symlink 6B & kmodloader OpenWrt);
# FW_LOADER_COMPRESS_ZSTD tetap aktif bila ada firmware .zst.
sed -i '/CONFIG_MODULE_COMPRESS/d' .config
${SC} --disable CONFIG_MODULE_COMPRESS
${SC} --disable CONFIG_MODULE_COMPRESS_ALL
${SC} --disable CONFIG_MODULE_COMPRESS_ZSTD
${SC} --disable CONFIG_MODULE_COMPRESS_XZ
${SC} --disable CONFIG_MODULE_COMPRESS_GZIP
${SC} --enable CONFIG_FW_LOADER_COMPRESS
${SC} --enable CONFIG_FW_LOADER_COMPRESS_ZSTD

# Matikan opsi Clang-only / BTF (build memakai GCC tanpa pahole)
${SC} --disable CONFIG_DEBUG_INFO_BTF || true
${SC} --disable CONFIG_CFI_CLANG || true
${SC} --disable CONFIG_SHADOW_CALL_STACK || true

# --- 3A. Pangkas Subsistem Layar, GPU, Kamera, Audio, & Touch (Headless Murni) ---
for headless_off in \
    CONFIG_DRM \
    CONFIG_BACKLIGHT_QCOM_WLED \
    CONFIG_SOUND \
    CONFIG_MEDIA_SUPPORT \
    CONFIG_RC_CORE \
    CONFIG_ACCESSIBILITY \
    CONFIG_NFC \
    CONFIG_BT \
    CONFIG_GNSS \
    CONFIG_INPUT_TOUCHSCREEN \
    CONFIG_INPUT_JOYSTICK \
    CONFIG_INPUT_TABLET \
    CONFIG_LEDS_AW2013; do
    ${SC} --disable "${headless_off}" || true
done

# --- 3B. Core Platform MSM8940, Mailbox, RPMSG, SMD-RPM, CPR, RPMPD, & QCOM-RNG ---
${SC} --enable CONFIG_ARCH_QCOM
${SC} --enable CONFIG_ARM_PSCI_FW
${SC} --enable CONFIG_MAILBOX
${SC} --enable CONFIG_PINCTRL_MSM
${SC} --enable CONFIG_PINCTRL_MSM8917
${SC} --enable CONFIG_COMMON_CLK_QCOM
${SC} --enable CONFIG_MSM_GCC_8917
${SC} --enable CONFIG_QCOM_CLK_SMD_RPM
${SC} --enable CONFIG_QCOM_A53PLL
${SC} --enable CONFIG_QCOM_CLK_APCS_MSM8916
${SC} --enable CONFIG_QCOM_SMD_RPM
${SC} --enable CONFIG_REGULATOR
${SC} --enable CONFIG_REGULATOR_QCOM_SMD_RPM
${SC} --enable CONFIG_QCOM_RPMPD
${SC} --enable CONFIG_QCOM_CPR
${SC} --enable CONFIG_PM_OPP
${SC} --enable CONFIG_QCOM_HFPLL
${SC} --enable CONFIG_QCOM_SMEM
${SC} --enable CONFIG_QCOM_SCM
${SC} --enable CONFIG_NVMEM
${SC} --enable CONFIG_NVMEM_QCOM_QFPROM
${SC} --enable CONFIG_RPMSG
${SC} --enable CONFIG_RPMSG_CHAR
${SC} --enable CONFIG_RPMSG_CTRL
${SC} --enable CONFIG_RPMSG_QCOM_SMD
${SC} --enable CONFIG_RPMSG_QCOM_GLINK
${SC} --enable CONFIG_RPMSG_QCOM_GLINK_SMEM
${SC} --enable CONFIG_RPMSG_QCOM_GLINK_RPM
${SC} --enable CONFIG_HW_RANDOM
${SC} --enable CONFIG_CRYPTO
${SC} --enable CONFIG_CRYPTO_ALGAPI
${SC} --enable CONFIG_CRYPTO_ALGAPI2
${SC} --enable CONFIG_CRYPTO_RNG
${SC} --enable CONFIG_CRYPTO_RNG2
${SC} --enable CONFIG_CRYPTO_HW
${SC} --module CONFIG_CRYPTO_DEV_QCOM_RNG
${SC} --enable CONFIG_INPUT_EVDEV

# --- 3C. Pendinginan, Stabilitas 24/7, & Daya: WFI, NO_HZ_IDLE, HZ_300, Conservative ---
${SC} --set-val CONFIG_PANIC_TIMEOUT 10
${SC} --set-val CONFIG_THERMAL_EMERGENCY_POWEROFF_DELAY_MS 5000
${SC} --enable CONFIG_PM_GENERIC_DOMAINS
${SC} --enable CONFIG_PM_GENERIC_DOMAINS_OF
${SC} --enable CONFIG_CPU_IDLE
${SC} --enable CONFIG_CPU_IDLE_MULTIPLE_DRIVERS
${SC} --enable CONFIG_CPU_IDLE_GOV_MENU
${SC} --enable CONFIG_CPU_IDLE_GOV_TEO
${SC} --enable CONFIG_ARM_PSCI_CPUIDLE
${SC} --enable CONFIG_ARM_PSCI_CPUIDLE_DOMAIN
${SC} --disable CONFIG_ARM_QCOM_SPM_CPUIDLE || true
${SC} --enable CONFIG_DT_IDLE_STATES
${SC} --enable CONFIG_DT_IDLE_GENPD
${SC} --enable CONFIG_WQ_POWER_EFFICIENT_DEFAULT
${SC} --disable CONFIG_HZ_PERIODIC
${SC} --disable CONFIG_NO_HZ_FULL
${SC} --enable CONFIG_NO_HZ_IDLE
${SC} --disable CONFIG_HZ_100
${SC} --disable CONFIG_HZ_250
${SC} --disable CONFIG_HZ_1000
${SC} --enable CONFIG_HZ_300
${SC} --enable CONFIG_CPU_FREQ
${SC} --disable CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL
${SC} --enable CONFIG_CPU_FREQ_DEFAULT_GOV_CONSERVATIVE
${SC} --enable CONFIG_CPU_FREQ_GOV_SCHEDUTIL
${SC} --enable CONFIG_CPU_FREQ_GOV_CONSERVATIVE
${SC} --enable CONFIG_CPU_FREQ_GOV_POWERSAVE
${SC} --enable CONFIG_CPU_FREQ_GOV_ONDEMAND
${SC} --enable CONFIG_CPUFREQ_DT
${SC} --enable CONFIG_CPUFREQ_DT_PLATDEV
${SC} --enable CONFIG_ARM_QCOM_CPUFREQ_NVMEM
${SC} --enable CONFIG_HWMON
${SC} --enable CONFIG_THERMAL
${SC} --enable CONFIG_THERMAL_HWMON
${SC} --enable CONFIG_THERMAL_OF
${SC} --enable CONFIG_CPU_THERMAL
${SC} --enable CONFIG_DEVFREQ_THERMAL
${SC} --enable CONFIG_THERMAL_GOV_STEP_WISE
${SC} --enable CONFIG_THERMAL_GOV_POWER_ALLOCATOR
${SC} --enable CONFIG_QCOM_TSENS
${SC} --enable CONFIG_QCOM_SPMI_TEMP_ALARM
${SC} --enable CONFIG_INTERCONNECT
${SC} --enable CONFIG_INTERCONNECT_QCOM
${SC} --enable CONFIG_INTERCONNECT_QCOM_MSM8937
${SC} --enable CONFIG_INTERCONNECT_QCOM_SMD_RPM
${SC} --disable CONFIG_QCOM_ICC_BWMON
${SC} --enable CONFIG_PM_DEVFREQ
${SC} --enable CONFIG_DEVFREQ_GOV_SIMPLE_ONDEMAND

# --- 3D. Storage eMMC, Device Mapper Built-In (Nested MBR), & Filesystems ---
${SC} --enable CONFIG_MSDOS_PARTITION
${SC} --enable CONFIG_EFI_PARTITION
${SC} --enable CONFIG_MD
${SC} --enable CONFIG_BLK_DEV_DM
${SC} --enable CONFIG_MMC
${SC} --enable CONFIG_MMC_BLOCK
${SC} --enable CONFIG_MMC_SDHCI
${SC} --enable CONFIG_MMC_SDHCI_PLTFM
${SC} --enable CONFIG_MMC_SDHCI_MSM
${SC} --enable CONFIG_EXT2_FS
${SC} --enable CONFIG_EXT4_FS
${SC} --enable CONFIG_VFAT_FS
${SC} --enable CONFIG_FAT_FS
${SC} --enable CONFIG_MSDOS_FS
${SC} --enable CONFIG_NLS_CODEPAGE_437
${SC} --enable CONFIG_NLS_ISO8859_1
${SC} --enable CONFIG_OVERLAY_FS
${SC} --enable CONFIG_SQUASHFS
${SC} --enable CONFIG_TMPFS
${SC} --enable CONFIG_ZRAM

# --- 3E. PMIC PM8937 / PMI8950 (Aktif di DTS santoni 7.1.3) ---
${SC} --enable CONFIG_SPMI
${SC} --enable CONFIG_SPMI_MSM_PMIC_ARB
${SC} --enable CONFIG_MFD_SPMI_PMIC
${SC} --enable CONFIG_REGMAP_SPMI
${SC} --enable CONFIG_REGULATOR_QCOM_SPMI
${SC} --enable CONFIG_IIO
${SC} --enable CONFIG_QCOM_VADC_COMMON
${SC} --enable CONFIG_QCOM_SPMI_VADC
${SC} --enable CONFIG_POWER_SUPPLY
${SC} --enable CONFIG_EXTCON
${SC} --enable CONFIG_EXTCON_QCOM_SPMI_MISC
# qcom-smbchg=y dipertahankan (OTG + bypass charging PMI8950, nol patch DTS); SMB2 & FG dimatikan
${SC} --enable CONFIG_CHARGER_QCOM_SMBCHG
${SC} --disable CONFIG_CHARGER_QCOM_SMB2
${SC} --disable CONFIG_BATTERY_PMI8994_FG
${SC} --enable CONFIG_POWER_RESET_QCOM_PON
${SC} --enable CONFIG_QCOM_WDT
${SC} --enable CONFIG_PM8916_WATCHDOG
${SC} --enable CONFIG_RTC_CLASS
${SC} --enable CONFIG_RTC_DRV_PM8XXX

# --- 3F. USB ChipIdea MSM Dual-Role (OTG + NCM Gadget) ---
${SC} --enable CONFIG_USB_SUPPORT
${SC} --enable CONFIG_USB
${SC} --enable CONFIG_USB_EHCI_HCD
${SC} --enable CONFIG_USB_OTG
${SC} --enable CONFIG_USB_CHIPIDEA
${SC} --enable CONFIG_USB_CHIPIDEA_UDC
${SC} --enable CONFIG_USB_CHIPIDEA_HOST
${SC} --enable CONFIG_USB_CHIPIDEA_MSM
${SC} --enable CONFIG_PHY_QCOM_USB_HS
${SC} --enable CONFIG_USB_GADGET
${SC} --enable CONFIG_USB_CONFIGFS
${SC} --enable CONFIG_USB_CONFIGFS_NCM
${SC} --enable CONFIG_USB_F_NCM
${SC} --disable CONFIG_USB_CONFIGFS_RNDIS
${SC} --disable CONFIG_USB_F_RNDIS
${SC} --enable CONFIG_USB_NET_DRIVERS
${SC} --enable CONFIG_USB_USBNET
${SC} --enable CONFIG_USB_NET_CDCETHER
${SC} --enable CONFIG_USB_NET_CDC_NCM

# --- 3G. QRTR IPC, Remoteproc MPSS/WCNSS/ADSP, Wi-Fi WCN36xx, & IPA2-Lite (Built-In =y) ---
# Rantai dependensi tristate (RFKILL -> CFG80211 -> MAC80211, QCOM_WCNSS_CTRL, RPMSG,
# RPMSG_QCOM_SMD/GLINK, QCOM_SYSMON) wajib =y agar WCN36XX/Q6V5 tidak diturunkan ke =m.
# QCOM_AOSS_QMP dimatikan (MSM8940 memakai RPM). QCOM_PD_MAPPER dimatikan agar tidak
# bentrok dengan daemon userspace /usr/bin/pd-mapper.
${SC} --enable CONFIG_QCOM_RMTFS_MEM
${SC} --enable CONFIG_QRTR
${SC} --enable CONFIG_QRTR_SMD
${SC} --enable CONFIG_QRTR_TUN
${SC} --enable CONFIG_REMOTEPROC
${SC} --enable CONFIG_QCOM_RPROC_COMMON
${SC} --enable CONFIG_QCOM_Q6V5_COMMON
${SC} --enable CONFIG_QCOM_Q6V5_MSS
${SC} --enable CONFIG_QCOM_Q6V5_ADSP
${SC} --enable CONFIG_QCOM_WCNSS_PIL
${SC} --enable CONFIG_QCOM_WCNSS_CTRL
${SC} --enable CONFIG_QCOM_SYSMON
${SC} --enable CONFIG_QCOM_MDT_LOADER
${SC} --disable CONFIG_QCOM_AOSS_QMP
${SC} --disable CONFIG_QCOM_PD_MAPPER
${SC} --enable CONFIG_WWAN
${SC} --enable CONFIG_RPMSG_WWAN_CTRL
${SC} --enable CONFIG_WIRELESS
${SC} --enable CONFIG_WLAN
${SC} --enable CONFIG_WLAN_VENDOR_ATH
${SC} --enable CONFIG_RFKILL
${SC} --enable CONFIG_CFG80211
${SC} --enable CONFIG_MAC80211
${SC} --enable CONFIG_WCN36XX
${SC} --enable CONFIG_QCOM_IPA2_LITE
${SC} --enable CONFIG_ETHERNET
${SC} --enable CONFIG_NET_VENDOR_QUALCOMM
${SC} --enable CONFIG_RMNET
${SC} --disable CONFIG_QCOM_IPA
${SC} --disable CONFIG_QCOM_BAM_DMUX

# --- 3H. OpenWrt Networking, Bridge, nftables (firewall4), BBR, & SQM ---
${SC} --enable CONFIG_NETDEVICES
${SC} --enable CONFIG_TUN
${SC} --enable CONFIG_BRIDGE
${SC} --enable CONFIG_VLAN_8021Q
${SC} --enable CONFIG_IPV6
${SC} --enable CONFIG_IPV6_SUBTREES
${SC} --enable CONFIG_NETFILTER
${SC} --enable CONFIG_NETFILTER_INGRESS
${SC} --enable CONFIG_NF_CONNTRACK
${SC} --enable CONFIG_NF_TABLES
${SC} --enable CONFIG_NF_TABLES_INET
${SC} --enable CONFIG_NF_TABLES_IPV4
${SC} --enable CONFIG_NF_TABLES_IPV6
${SC} --enable CONFIG_NFT_CT
${SC} --enable CONFIG_NFT_LOG
${SC} --enable CONFIG_NFT_LIMIT
${SC} --enable CONFIG_NFT_MASQ
${SC} --enable CONFIG_NFT_REDIR
${SC} --enable CONFIG_NFT_NAT
${SC} --enable CONFIG_NFT_TUNNEL
${SC} --enable CONFIG_NFT_QUOTA
${SC} --enable CONFIG_NFT_REJECT
${SC} --enable CONFIG_NFT_REJECT_INET
${SC} --enable CONFIG_NFT_COMPAT
${SC} --enable CONFIG_NFT_HASH
${SC} --enable CONFIG_NFT_FIB
${SC} --enable CONFIG_NFT_FIB_INET
${SC} --enable CONFIG_NFT_FIB_IPV4
${SC} --enable CONFIG_NFT_FIB_IPV6
${SC} --enable CONFIG_NFT_SOCKET
${SC} --enable CONFIG_NFT_TPROXY
${SC} --enable CONFIG_NETFILTER_XT_TARGET_TPROXY
${SC} --enable CONFIG_NETFILTER_XT_MATCH_SOCKET
${SC} --enable CONFIG_NFT_FLOW_OFFLOAD
${SC} --enable CONFIG_NF_FLOW_TABLE
${SC} --enable CONFIG_NF_FLOW_TABLE_INET
${SC} --enable CONFIG_TCP_CONG_ADVANCED
${SC} --enable CONFIG_TCP_CONG_BBR
${SC} --set-str CONFIG_DEFAULT_TCP_CONG "bbr"
${SC} --enable CONFIG_NET_SCH_FQ
${SC} --enable CONFIG_NET_SCH_FQ_CODEL
${SC} --enable CONFIG_NET_SCH_CAKE
${SC} --module CONFIG_WIREGUARD

make ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" CC="${GCC_BIN}" olddefconfig

# --- Validasi Diagnostik Menyeluruh ---
check_cfg_fail=0
req_y=(
    CONFIG_BLK_DEV_DM
    CONFIG_MMC_SDHCI_MSM
    CONFIG_FW_LOADER_COMPRESS_ZSTD
    CONFIG_NO_HZ_IDLE
    CONFIG_HZ_300
    CONFIG_CPU_FREQ_DEFAULT_GOV_CONSERVATIVE
    CONFIG_QCOM_RPMPD
    CONFIG_QCOM_SMEM
    CONFIG_RPMSG
    CONFIG_RPMSG_QCOM_SMD
    CONFIG_RPMSG_QCOM_GLINK_SMEM
    CONFIG_RPMSG_QCOM_GLINK_RPM
    CONFIG_QCOM_RMTFS_MEM
    CONFIG_QRTR
    CONFIG_QRTR_SMD
    CONFIG_QRTR_TUN
    CONFIG_WQ_POWER_EFFICIENT_DEFAULT
    CONFIG_THERMAL_HWMON
    CONFIG_USB_CHIPIDEA_HOST
    CONFIG_USB_CHIPIDEA_UDC
    CONFIG_USB_F_NCM
    CONFIG_CHARGER_QCOM_SMBCHG
    CONFIG_QCOM_RPROC_COMMON
    CONFIG_QCOM_Q6V5_COMMON
    CONFIG_QCOM_Q6V5_MSS
    CONFIG_QCOM_Q6V5_ADSP
    CONFIG_QCOM_WCNSS_PIL
    CONFIG_QCOM_WCNSS_CTRL
    CONFIG_QCOM_SYSMON
    CONFIG_QCOM_MDT_LOADER
    CONFIG_QCOM_IPA2_LITE
    CONFIG_WWAN
    CONFIG_RPMSG_WWAN_CTRL
    CONFIG_CFG80211
    CONFIG_MAC80211
    CONFIG_WCN36XX
    CONFIG_RMNET
    CONFIG_TUN
    CONFIG_BRIDGE
    CONFIG_VLAN_8021Q
    CONFIG_NF_TABLES
    CONFIG_NFT_TPROXY
    CONFIG_NFT_FLOW_OFFLOAD
    CONFIG_NF_FLOW_TABLE
    CONFIG_NET_SCH_FQ_CODEL
    CONFIG_NET_SCH_CAKE
    CONFIG_TCP_CONG_BBR
)
for sym in "${req_y[@]}"; do
    if ! grep -q "^${sym}=y$" .config; then
        actual="$(grep -E "^(# )?${sym}( |=)" .config | head -n1 || true)"
        warn "ASSERT GAGAL (wajib =y): ${sym} -> ${actual:-TIDAK ADA}"
        check_cfg_fail=1
    fi
done

for kv in "CONFIG_PANIC_TIMEOUT=10" "CONFIG_THERMAL_EMERGENCY_POWEROFF_DELAY_MS=5000"; do
    if ! grep -q "^${kv}$" .config; then
        sym="${kv%%=*}"
        actual="$(grep -E "^(# )?${sym}( |=)" .config | head -n1 || true)"
        warn "ASSERT GAGAL (nilai wajib ${kv}): ${actual:-TIDAK ADA}"
        check_cfg_fail=1
    fi
done

req_ym=(CONFIG_CRYPTO_DEV_QCOM_RNG CONFIG_WIREGUARD)
for sym in "${req_ym[@]}"; do
    if ! grep -Eq "^${sym}=(y|m)$" .config; then
        actual="$(grep -E "^(# )?${sym}( |=)" .config | head -n1 || true)"
        warn "ASSERT GAGAL (wajib =y/=m): ${sym} -> ${actual:-TIDAK ADA}"
        check_cfg_fail=1
    fi
done

for sym in CONFIG_MODULE_COMPRESS CONFIG_DRM CONFIG_MEDIA_SUPPORT CONFIG_ARM_QCOM_SPM_CPUIDLE CONFIG_QCOM_ICC_BWMON CONFIG_CHARGER_QCOM_SMB2 CONFIG_BATTERY_PMI8994_FG CONFIG_QCOM_IPA CONFIG_QCOM_BAM_DMUX CONFIG_QCOM_PD_MAPPER; do
    if grep -Eq "^${sym}=(y|m)$" .config; then
        actual="$(grep -E "^${sym}=" .config | head -n1 || true)"
        warn "ASSERT GAGAL (wajib mati): ${sym} -> ${actual}"
        check_cfg_fail=1
    fi
done

for sym in CONFIG_ARM_PSCI_CPUIDLE CONFIG_ARM_PSCI_CPUIDLE_DOMAIN; do
    if ! grep -Eq "^${sym}=y$" .config; then
        actual="$(grep -E "^(# )?${sym}" .config | head -n1 || true)"
        warn "ASSERT GAGAL (wajib =y): ${sym} -> ${actual:-TIDAK ADA}"
        check_cfg_fail=1
    fi
done

if ! grep -q '^CONFIG_DEFAULT_TCP_CONG="bbr"$' .config; then
    actual="$(grep -E "^(# )?CONFIG_DEFAULT_TCP_CONG" .config | head -n1 || true)"
    warn "Info TCP congestion default bukan bbr: ${actual:-TIDAK ADA} (sysctl masih bisa ganti ke bbr)"
fi

if [ "${check_cfg_fail}" -eq 1 ]; then
    echo "=== DIAGNOSTIK RANTAI DEPENDENSI .CONFIG ==="
    grep -E "^(# )?CONFIG_(ARM_PSCI|MAILBOX|WIRELESS|WLAN|WLAN_VENDOR_ATH|RFKILL|CFG80211|MAC80211|WCN36XX|QCOM_WCNSS|QCOM_SMEM|QCOM_AOSS_QMP|QCOM_SYSMON|QCOM_PDR_MSG|QCOM_MDT_LOADER|QCOM_PD_MAPPER|QCOM_RPROC_COMMON|QCOM_Q6V5|RPMSG|GNSS|WWAN|ETHERNET|NET_VENDOR_QUALCOMM|RMNET|QCOM_IPA|QCOM_BAM_DMUX|QCOM_RMTFS_MEM|QRTR|REGULATOR|EXTCON|CHARGER_QCOM_SMB|BATTERY_PMI8994_FG|CRYPTO_DEV_QCOM_RNG|QCOM_ICC_BWMON|TCP_CONG_BBR|DEFAULT_TCP_CONG)" .config || true
    err "Validasi .config gagal — periksa daftar ASSERT GAGAL dan blok diagnostik di atas."
fi
log "OK: Seluruh validasi .config lulus."

# ==============================================================================
# [4/7] PATCH DTS HEADLESS SANTONI, PATCH BYPASS CHARGING qcom-smbchg, & COMPILE
# ==============================================================================
log "[4/7] Menyelaraskan DTS headless santoni (7.1.3), bypass charging, & mengompilasi..."

python3 << 'PYEOF'
import os
import re
import subprocess
import sys

board_dts = "arch/arm64/boot/dts/qcom/msm8940-xiaomi-santoni.dts"


def can_compile_dts(dts_text):
    pp = subprocess.run(
        [
            "cpp", "-nostdinc",
            "-I", "include",
            "-I", "arch/arm64/boot/dts",
            "-I", "arch/arm64/boot/dts/qcom",
            "-undef", "-D__DTS__", "-x", "assembler-with-cpp", "-",
        ],
        input=dts_text,
        text=True,
        capture_output=True,
    )
    if pp.returncode != 0:
        return False
    dtc = subprocess.run(
        ["dtc", "-I", "dts", "-O", "dtb", "-o", "/dev/null", "-"],
        input=pp.stdout,
        text=True,
        capture_output=True,
    )
    return dtc.returncode == 0


# 1. Patch DTS Headless Santoni
if not os.path.exists(board_dts):
    print(f"ERROR: DTS tidak ditemukan -> {board_dts}", file=sys.stderr)
    sys.exit(1)

src = open(board_dts).read()
if "/* santoni-headless-override */" not in src:
    def disable_aw2013(m):
        body = re.sub(r'^\s*status\s*=\s*"[^"]*"\s*;\n?', "", m.group(3), flags=re.M)
        return f'{m.group(1)}{m.group(2)}\n\t\tstatus = "disabled";{body}'

    src_mod = re.sub(
        r'(led-controller@45\s*\{)([^{}]*?compatible\s*=\s*"awinic,aw2013";)([^{}]*)',
        disable_aw2013,
        src,
        count=1,
        flags=re.S,
    )
    led_disabled = False
    if src_mod != src and can_compile_dts(src_mod):
        src = src_mod
        led_disabled = True

    disable_labels = [
        "framebuffer0", "mdss", "mdss_dsi0", "mdss_dsi0_phy",
        "pmi8950_wled", "gpu", "blsp1_i2c3", "camss", "cci",
        "venus", "venus_mem", "pmi8950_flash", "pmi8950_haptics",
        "sound", "lpass_codec", "wcd_codec", "apr", "pmi8950_fg", "ibb", "lab",
    ]
    candidates = [(f"&{lbl}=disabled", f'&{lbl} {{ status = "disabled"; }};') for lbl in disable_labels]
    cluster_idle_dts = (
        "&{/cpus/domain-idle-states} {\n"
        "\tcluster_gdhs: cluster-gdhs {\n"
        '\t\tcompatible = "domain-idle-state";\n'
        "\t\tarm,psci-suspend-param = <0x41000043>;\n"
        "\t\tentry-latency-us = <240>;\n"
        "\t\texit-latency-us = <280>;\n"
        "\t\tmin-residency-us = <806>;\n"
        "\t};\n\n"
        "\tcluster_retention: cluster-retention {\n"
        '\t\tcompatible = "domain-idle-state";\n'
        "\t\tarm,psci-suspend-param = <0x41000023>;\n"
        "\t\tentry-latency-us = <700>;\n"
        "\t\texit-latency-us = <650>;\n"
        "\t\tmin-residency-us = <1972>;\n"
        "\t};\n"
        "};\n\n"
        "&cluster_pd {\n"
        "\tdomain-idle-states = <&cluster_gdhs &cluster_retention &cluster_sleep_0>;\n"
        "};"
    )
    candidates.append(("cluster-gdhs+retention=enabled", cluster_idle_dts))

    working_dts = src.rstrip() + "\n\n/* santoni-headless-override */\n"
    applied, skipped = [], []
    for tag, line in candidates:
        trial = working_dts + line + "\n"
        if can_compile_dts(trial):
            working_dts = trial
            applied.append(tag)
        else:
            skipped.append(tag)

    if led_disabled:
        applied.insert(0, "led-controller@45=disabled")
    open(board_dts, "w").write(working_dts)
    skip_txt = f" | skipped: {', '.join(skipped)}" if skipped else ""
    print(f"OK: DTS headless -> {', '.join(applied)}{skip_txt}")
else:
    print("INFO: DTS headless sudah terpasang.")

# 2. Patch bypass charging tegas di qcom-smbchg.c (fail-fast bila anchor berubah)
smbchg_c = "drivers/power/supply/qcom-smbchg.c"
if not os.path.exists(smbchg_c):
    print(f"ERROR: File tidak ditemukan -> {smbchg_c}", file=sys.stderr)
    sys.exit(1)

s_src = open(smbchg_c).read()
old_chg = "ret = smbchg_charging_enable(chip, true);"
new_chg = "ret = smbchg_charging_enable(chip, false);"
if new_chg in s_src and old_chg not in s_src:
    print("INFO: Patch bypass charging qcom-smbchg.c sudah terpasang.")
elif s_src.count(old_chg) == 1:
    open(smbchg_c, "w").write(s_src.replace(old_chg, new_chg, 1))
    print("OK: Patch bypass charging diterapkan -> smbchg_charging_enable(chip, false) di qcom-smbchg.c")
else:
    print(f"ERROR: anchor bypass charging ketemu {s_src.count(old_chg)}x di {smbchg_c} (wajib tepat 1x).", file=sys.stderr)
    sys.exit(1)

# 3. Patch wcn36xx AP multicast (cegah crash firmware WCN3620 pada mode AP bridge)
wcn_smd = "drivers/net/wireless/ath/wcn36xx/smd.c"
if not os.path.exists(wcn_smd):
    print(f"ERROR: File tidak ditemukan -> {wcn_smd}", file=sys.stderr)
    sys.exit(1)

src = open(wcn_smd).read()
m_fn = re.search(r'(int\s+wcn36xx_smd_set_mc_list\s*\([^)]*\)\s*\{[\s\S]*?\n\tint\s+ret;\n)', src)
if not m_fn:
    print("ERROR: Fungsi wcn36xx_smd_set_mc_list tidak ditemukan!", file=sys.stderr)
    sys.exit(1)
after_decl = src[m_fn.end(1):m_fn.end(1) + 250]
if "NL80211_IFTYPE_AP" in m_fn.group(1) or "NL80211_IFTYPE_AP" in after_decl:
    print("INFO: Patch wcn36xx AP multicast sudah terpasang.")
else:
    ins_pos = m_fn.end(1)
    if src[ins_pos:ins_pos + 1] == "\n":
        ins_pos += 1
    patch_txt = "\tif (vif && vif->type == NL80211_IFTYPE_AP)\n\t\treturn 0;\n\n"
    src = src[:ins_pos] + patch_txt + src[ins_pos:]
    open(wcn_smd, "w").write(src)
    print("OK: Patch wcn36xx AP multicast diterapkan -> drivers/net/wireless/ath/wcn36xx/smd.c")

# 4. Patch qcom_smd.c (guard dev->of_node "mboxes" untuk rpm/smd-edge tanpa ubah DTS rpm)
#    Patch hantu smsm.c dihapus: node smsm memang sudah memiliki mboxes di msm8937.dtsi:587.
smd_c = "drivers/rpmsg/qcom_smd.c"
if not os.path.exists(smd_c):
    print(f"ERROR: File tidak ditemukan -> {smd_c}", file=sys.stderr)
    sys.exit(1)

s_smd = open(smd_c).read()
guard = 'of_property_present(dev->of_node, "mboxes")'
if guard in s_smd:
    print(f"INFO: Guard mboxes sudah terpasang -> {smd_c}")
else:
    pat = re.compile(r'^([ \t]+)edge->mbox_chan = mbox_request_channel\(&edge->mbox_client, 0\);$', re.M)
    matches = list(pat.finditer(s_smd))
    if len(matches) != 1:
        print(f"ERROR: Ditemukan {len(matches)} baris target mbox_request_channel di {smd_c} (wajib tepat 1x).", file=sys.stderr)
        sys.exit(1)
    m = matches[0]
    ind = m.group(1)
    repl = (
        f'{ind}if ({guard})\n'
        f'{ind}\tedge->mbox_chan = mbox_request_channel(&edge->mbox_client, 0);\n'
        f'{ind}else\n'
        f'{ind}\tedge->mbox_chan = ERR_PTR(-ENOENT);'
    )
    open(smd_c, "w").write(s_smd[:m.start()] + repl + s_smd[m.end():])
    print(f"OK: Guard mboxes (-ENOENT) diterapkan -> {smd_c}")

# 5. Patch cpuidle-psci.c (skip cpu0..3 tanpa DT idle state agar cpu4..7 tetap masuk sleep)
psci_c = "drivers/cpuidle/cpuidle-psci.c"
if not os.path.exists(psci_c):
    print(f"ERROR: File tidak ditemukan -> {psci_c}", file=sys.stderr)
    sys.exit(1)

p_src = open(psci_c).read()
marker = "has no PSCI idle states, skipping"
if marker in p_src:
    print(f"INFO: Patch skip -ENODEV sudah terpasang -> {psci_c}")
else:
    pat_probe = re.compile(
        r"static int psci_cpuidle_probe\(struct faux_device \*fdev\)\n"
        r"\{\n"
        r"\tint cpu, ret;\n"
        r"\tstruct cpuidle_driver \*drv;\n"
        r"\tstruct cpuidle_device \*dev;\n\n"
        r"\tfor_each_present_cpu\(cpu\) \{\n"
        r"\t\tret = psci_idle_init_cpu\(&fdev->dev, cpu\);\n"
        r"\t\tif \(ret\)\n"
        r"\t\t\tgoto out_fail;\n"
        r"\t\}\n\n"
        r"\tpsci_idle_init_syscore\(\);\n"
        r"\tpsci_idle_init_cpuhp\(\);\n"
        r"\treturn 0;\n\n"
        r"out_fail:\n"
        r"\twhile \(--cpu >= 0\) \{\n"
        r"\t\tdev = per_cpu\(cpuidle_devices, cpu\);\n"
        r"\t\tdrv = cpuidle_get_cpu_driver\(dev\);\n"
        r"\t\tcpuidle_unregister\(drv\);\n"
        r"\t\tpsci_cpu_deinit_idle\(cpu\);\n"
        r"\t\}\n\n"
        r"\treturn ret;\n"
        r"\}"
    )
    matches = list(pat_probe.finditer(p_src))
    if len(matches) != 1:
        print(f"ERROR: anchor psci_cpuidle_probe ketemu {len(matches)}x di {psci_c}", file=sys.stderr)
        sys.exit(1)
    new_probe = (
        "static int psci_cpuidle_probe(struct faux_device *fdev)\n"
        "{\n"
        "\tint cpu, ret, registered = 0;\n"
        "\tstruct cpuidle_driver *drv;\n"
        "\tstruct cpuidle_device *dev;\n\n"
        "\tfor_each_present_cpu(cpu) {\n"
        "\t\tret = psci_idle_init_cpu(&fdev->dev, cpu);\n"
        "\t\tif (ret == -ENODEV) {\n"
        '\t\t\tpr_info("cpuidle-psci: CPU %d has no PSCI idle states, skipping\\n", cpu);\n'
        "\t\t\tcontinue;\n"
        "\t\t}\n"
        "\t\tif (ret)\n"
        "\t\t\tgoto out_fail;\n"
        "\t\tregistered++;\n"
        "\t}\n\n"
        "\tif (!registered)\n"
        "\t\treturn -ENODEV;\n\n"
        '\tpr_info("cpuidle-psci: Registered PSCI cpuidle on %d CPUs\\n", registered);\n'
        "\tpsci_idle_init_syscore();\n"
        "\tpsci_idle_init_cpuhp();\n"
        "\treturn 0;\n\n"
        "out_fail:\n"
        "\twhile (--cpu >= 0) {\n"
        "\t\tdev = per_cpu(cpuidle_devices, cpu);\n"
        "\t\tif (!dev)\n"
        "\t\t\tcontinue;\n"
        "\t\tdrv = cpuidle_get_cpu_driver(dev);\n"
        "\t\tif (drv)\n"
        "\t\t\tcpuidle_unregister(drv);\n"
        "\t\tpsci_cpu_deinit_idle(cpu);\n"
        "\t}\n\n"
        "\treturn ret;\n"
        "}"
    )
    m = matches[0]
    open(psci_c, "w").write(p_src[:m.start()] + new_probe + p_src[m.end():])
    print(f"OK: Patch skip -ENODEV & null-guard diterapkan -> {psci_c}")
PYEOF

if ! make -j"${JOBS}" ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" CC="${GCC_BIN}" Image.gz "${TARGET_DTB_REL}" modules; then
    echo "=== DETEKSI ERROR KOMPILASI (-j1) ==="
    make -j1 ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" CC="${GCC_BIN}" Image.gz "${TARGET_DTB_REL}" modules
    exit 1
fi

KERNELRELEASE="$(make -s kernelrelease)"
case "${KERNELRELEASE}" in
    "${EXPECTED_SERIES}"*)
        log "OK: Kernel release terkompilasi sesuai seri: ${KERNELRELEASE}"
        ;;
    *)
        err "Kernel release (${KERNELRELEASE}) tidak sesuai EXPECTED_SERIES=${EXPECTED_SERIES}!"
        ;;
esac

RAW_DTB="${KERNEL_DIR}/arch/arm64/boot/dts/${TARGET_DTB_REL}"
[ -f "${RAW_DTB}" ] || err "DTB santoni tidak ditemukan: ${RAW_DTB}"

python3 - "${RAW_DTB}" << 'PYEOF'
import os
import re
import subprocess
import sys

dtb_path = sys.argv[1]
if not os.path.exists(dtb_path):
    print(f"ERROR: File DTB tidak ditemukan -> {dtb_path}", file=sys.stderr)
    sys.exit(1)

res = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", dtb_path], text=True, capture_output=True)
if res.returncode != 0:
    print(f"ERROR: Gagal dekompilasi DTB -> {res.stderr}", file=sys.stderr)
    sys.exit(1)

txt = res.stdout


def get_node_block(pat, text):
    m = re.search(pat, text)
    if not m:
        return None
    i = m.end() - 1
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
    return None


def get_direct_status(blk):
    depth = 0
    for line in blk.splitlines():
        if depth == 1:
            m = re.match(r'^\s*status\s*=\s*"([^"]+)"\s*;', line)
            if m:
                return m.group(1)
        depth += line.count("{") - line.count("}")
    return "okay"


def is_disabled(pat, text):
    blk = get_node_block(pat, text)
    if blk is None:
        return None
    return get_direct_status(blk) == "disabled"


failed = []
must_disable = [
    ("framebuffer0", r"framebuffer@90001000\s*\{"),
    ("mdss", r"display-subsystem@1a00000\s*\{"),
    ("mdss_dsi0", r"dsi@1a94000\s*\{"),
    ("mdss_dsi0_phy", r"phy@1a94400\s*\{"),
    ("gpu", r"gpu@1c00000\s*\{"),
    ("blsp1_i2c3", r"i2c@78b7000\s*\{"),
    ("aw2013_led", r"led-controller@45\s*\{"),
    ("venus", r"venus@1d00000\s*\{"),
    ("pmi8950_flash", r"led-controller@d300\s*\{"),
    ("pmi8950_haptics", r"haptics@c000\s*\{"),
    ("sound", r"sound-card@c051000\s*\{"),
    ("lpass_codec", r"codec@c0f0000\s*\{"),
    ("wcd_codec", r"codec@f000\s*\{"),
]
for name, pat in must_disable:
    if is_disabled(pat, txt) is not True:
        failed.append(f"{name} (bukan disabled)")

for name, pat in [
    ("camss", r"camss@1b00000\s*\{"),
    ("cci", r"cci@1b0c000\s*\{"),
    ("pmi8950_wled", r"leds@d800\s*\{"),
]:
    if is_disabled(pat, txt) is False:
        failed.append(f"{name} (masih okay)")

if is_disabled(r"rng@e3000\s*\{", txt) is True:
    failed.append("rng@e3000 (wajib okay)")

usb_blk = get_node_block(r"usb@78db000\s*\{", txt)
if not usb_blk or 'dr_mode = "otg";' not in usb_blk:
    failed.append("usb@78db000 (dr_mode bukan otg)")

psci_blk = get_node_block(r"psci\s*\{", txt)
if not psci_blk or 'compatible = "arm,psci-1.0";' not in psci_blk:
    failed.append("psci (arm,psci-1.0 rusak)")

if get_node_block(r"bam-dmux\s*\{", txt) is not None:
    failed.append("bam-dmux masih ada di DTB (wajib terhapus pada MSM8940)")

ipa_blk = get_node_block(r"ipa@7900000\s*\{", txt)
if not ipa_blk:
    failed.append("ipa@7900000 tidak ditemukan di DTB")
else:
    if "qcom,ipa-lite-v2.6" not in ipa_blk:
        failed.append("ipa@7900000 compatible bukan qcom,ipa-lite-v2.6")
    if get_direct_status(ipa_blk) != "okay":
        failed.append("ipa@7900000 bukan okay")

modem_blk = get_node_block(r"remoteproc@4080000\s*\{", txt)
if not modem_blk:
    failed.append("remoteproc@4080000 (modem) tidak ditemukan di DTB")
else:
    if "qcom,msm8940-mss-pil" not in modem_blk:
        failed.append("remoteproc@4080000 compatible bukan qcom,msm8940-mss-pil")
    if get_direct_status(modem_blk) != "okay":
        failed.append("remoteproc@4080000 (modem) bukan okay")

if is_disabled(r"remoteproc@a204000\s*\{", txt) is not False:
    failed.append("remoteproc@a204000 (wcnss) bukan okay")

for m_cpu in re.finditer(r"cpu@[0-9a-f]+\s*\{[^}]*\}", txt):
    if "cpu-idle-states" in m_cpu.group(0):
        node_name = m_cpu.group(0).split("{", 1)[0].strip()
        failed.append(f"{node_name} tercemar cpu-idle-states")

if failed:
    print("ERROR: Verifikasi DTB gagal -> " + ", ".join(failed), file=sys.stderr)
    sys.exit(1)

print("OK: Verifikasi DTB santoni lulus 100% (headless, USB OTG, ipa@7900000, modem@4080000, wcnss, tanpa bam-dmux).")
PYEOF

rm -rf "${MOD_STAGING:?}"/*
make ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" CC="${GCC_BIN}" INSTALL_MOD_PATH="${MOD_STAGING}" modules_install

COMPRESSED_KO="$(find "${MOD_STAGING}/lib/modules/${KERNELRELEASE}" \( -name "*.ko.zst" -o -name "*.ko.zstd" -o -name "*.ko.xz" -o -name "*.ko.gz" \) | head -n1 || true)"
[ -z "${COMPRESSED_KO}" ] || err "Modul terkompresi tidak terduga ditemukan (CONFIG_MODULE_COMPRESS wajib mati): ${COMPRESSED_KO}"
rm -f "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/build" \
      "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/source"
if [ -f "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/modules.builtin" ]; then
    awk '
    {
        name = $0
        sub(/^.*\//, "", name)
        sub(/\.ko(\.[^.]+)?$/, "", name)
        gsub(/_/, "-", name)
        if (seen[name]++) {
            printf "[WARN] Dedup modules.builtin (%s): %s (duplikat dari %s)\n", name, $0, first[name] > "/dev/stderr"
            next
        }
        first[name] = $0
        print
    }' "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/modules.builtin" \
        > "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/modules.builtin.tmp"
    mv "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/modules.builtin.tmp" \
       "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/modules.builtin"
fi
depmod -b "${MOD_STAGING}" "${KERNELRELEASE}"

cat "${KERNEL_DIR}/arch/arm64/boot/Image.gz" "${RAW_DTB}" > "${WORK_DIR}/Image.gz-dtb"

# ==============================================================================
# [5/7] RAKIT ROOTFS OPENWRT ARMSR/ARMV8 VIA IMAGEBUILDER RESMI
# ==============================================================================
log "[5/7] Merakit rootfs OpenWrt ${OPENWRT_VER} (armsr/armv8) dengan paket modem, Wi-Fi, & monitor..."

cd "${SRC_DIR}"
if [ ! -d "${SRC_DIR}/${OPENWRT_IB_NAME}" ]; then
    wget -q --show-progress "${OPENWRT_IB_URL}" -O "${OPENWRT_IB_NAME}.tar.zst"
    tar -I zstd -xf "${OPENWRT_IB_NAME}.tar.zst"
fi

cd "${SRC_DIR}/${OPENWRT_IB_NAME}"
rm -rf packages/*
GSPOT_BASE="https://github.com/gSpotx2f/packages-openwrt/raw/master/24.10"
for ipk in luci-app-temp-status_0.8.1-r1_all.ipk luci-app-cpu-status_0.6.3-r1_all.ipk; do
    wget -q "${GSPOT_BASE}/${ipk}" -O "packages/${ipk}" || warn "Paket opsional ${ipk} tidak terunduh; lanjut tanpa paket tersebut."
done

EXTRA_LUCI_PKGS=""
[ -s "packages/luci-app-temp-status_0.8.1-r1_all.ipk" ] && EXTRA_LUCI_PKGS="${EXTRA_LUCI_PKGS} luci-app-temp-status"
[ -s "packages/luci-app-cpu-status_0.6.3-r1_all.ipk" ] && EXTRA_LUCI_PKGS="${EXTRA_LUCI_PKGS} luci-app-cpu-status"

if ! make image PROFILE="generic" \
    PACKAGES="luci luci-app-ttyd ucode-mod-fs rpcd-mod-iwinfo ${EXTRA_LUCI_PKGS} wifi-scripts wireless-regdb hostapd-common iwinfo wpad-mbedtls -wpad-basic-mbedtls iw-full -iw ip-full usbutils losetup htop openssh-sftp-server qmi-utils modemmanager luci-proto-modemmanager" \
    > "${WORK_DIR}/imagebuilder.log" 2>&1; then
    echo "=== DETAIL ERROR OPENWRT IMAGEBUILDER ==="
    grep -iE "unknown package|cannot install|satisfy_dependencies|error:" "${WORK_DIR}/imagebuilder.log" || true
    tail -n 30 "${WORK_DIR}/imagebuilder.log"
    exit 1
fi

OPENWRT_ROOTFS_TAR="$(find bin/targets/armsr/armv8 -maxdepth 1 -name '*-rootfs.tar.gz' | head -n1)"
[ -f "${OPENWRT_ROOTFS_TAR}" ] || err "Tarball rootfs hasil ImageBuilder tidak ditemukan."

# ==============================================================================
# [6/7] REPACK INITRAMFS STAGE-1 & KUSTOMISASI ROOTFS OPENWRT SANTONI
# ==============================================================================
log "[6/7] Membongkar initramfs stage-1 & menyuntikkan layanan khusus ${TARGET_BOARD}..."

rm -rf "${INITRD_DIR:?}"/*
INITRD_MAGIC="$(od -An -tx1 -N4 "${PMOS_INITRAMFS_IN}" | tr -d ' \n')"
(
    cd "${INITRD_DIR}"
    case "${INITRD_MAGIC}" in
        1f8b*)     gzip -dc "${PMOS_INITRAMFS_IN}" | cpio -idmu --quiet ;;
        28b52ffd*) zstd -dc "${PMOS_INITRAMFS_IN}" | cpio -idmu --quiet ;;
        04224d18*) lz4 -dc "${PMOS_INITRAMFS_IN}"  | cpio -idmu --quiet ;;
        fd377a58*) xz -dc "${PMOS_INITRAMFS_IN}"   | cpio -idmu --quiet ;;
        *)         cpio -idmu --quiet < "${PMOS_INITRAMFS_IN}" ;;
    esac
)

if [ -L "${INITRD_DIR}/lib" ]; then
    INITRD_MOD_DIR="${INITRD_DIR}/usr/lib/modules"
else
    INITRD_MOD_DIR="${INITRD_DIR}/lib/modules"
fi

INITRD_LOAD_SAVED=""
# Filter tepat sesuai daftar modules-initfs qcom-msm89x7 (display/touch/panel/LED/audio/rndis),
# tanpa ikut membuang sdhci-msm, qcom_q6v5_*, qcom_pbs, atau qcom-rng.
if [ -f "${INITRD_MOD_DIR}/initramfs.load" ]; then
    INITRD_LOAD_SAVED="${WORK_DIR}/initramfs.load.tmp"
    sed -E '/^[[:space:]]*(#|$)/d; /(^|[-_])(panel|drm_panel|goodix|ft5x06|ilitek|touchscreen|novatek|himax|adreno|snd|venus|camss|rndis|atmel_mxt_ts|cyttsp5|edt_ft5x06|novatek_nvt_ts|rmi_core|rmi_i2c|tps65132_regulator|led_class_multicolor|leds_qcom_lpg)($|[-_])|^msm$|^drm_msm$|^q6(asm|afe|adm|routing|core|dsp)/Id' \
        "${INITRD_MOD_DIR}/initramfs.load" > "${INITRD_LOAD_SAVED}"
fi

rm -rf "${INITRD_MOD_DIR}"
mkdir -p "${INITRD_MOD_DIR}/${KERNELRELEASE}"

for meta_f in modules.order modules.builtin modules.builtin.modinfo; do
    [ -f "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/${meta_f}" ] && \
        cp -f "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/${meta_f}" "${INITRD_MOD_DIR}/${KERNELRELEASE}/"
done

# dm-mod, usb_f_ncm, dan libcomposite sudah built-in (=y); salin hanya modul eksternal tersisa
STAGE1_REQ_MODS=""
if [ -n "${INITRD_LOAD_SAVED}" ] && [ -s "${INITRD_LOAD_SAVED}" ]; then
    STAGE1_REQ_MODS="$(tr '\n' ' ' < "${INITRD_LOAD_SAVED}")"
    rm -f "${INITRD_LOAD_SAVED}"
fi

: > "${INITRD_MOD_DIR}/initramfs.load"
for req_mod in ${STAGE1_REQ_MODS}; do
    DEPS_OUT="$(modprobe -S "${KERNELRELEASE}" -d "${MOD_STAGING}" --show-depends "${req_mod}" 2>/dev/null || true)"
    [ -n "${DEPS_OUT}" ] || continue
    if ! grep -qxF "${req_mod}" "${INITRD_MOD_DIR}/initramfs.load"; then
        echo "${req_mod}" >> "${INITRD_MOD_DIR}/initramfs.load"
    fi
    while read -r dep_kind ko_path; do
        [ "${dep_kind}" = "insmod" ] || continue
        if [ -f "${ko_path}" ]; then
            rel_ko="${ko_path#"${MOD_STAGING}"/lib/modules/"${KERNELRELEASE}"/}"
            mkdir -p "${INITRD_MOD_DIR}/${KERNELRELEASE}/$(dirname "${rel_ko}")"
            cp -f "${ko_path}" "${INITRD_MOD_DIR}/${KERNELRELEASE}/${rel_ko}"
        fi
    done <<< "${DEPS_OUT}"
done

depmod -b "${INITRD_DIR}" "${KERNELRELEASE}"

find "${INITRD_DIR}" -maxdepth 3 -type f -exec grep -Il 'modprobe ext4' {} + 2>/dev/null | while read -r scf; do
    sed -i 's/modprobe ext4/modprobe -q ext4 2>\/dev\/null || true/g' "${scf}"
done

if [ -f "${INITRD_DIR}/etc/deviceinfo" ]; then
    sed -i '/^deviceinfo_usb_network_function=/d' "${INITRD_DIR}/etc/deviceinfo"
    echo 'deviceinfo_usb_network_function="ncm.usb0"' >> "${INITRD_DIR}/etc/deviceinfo"
fi

HYBRID_INITRAMFS="${WORK_DIR}/initramfs-santoni-hybrid.cpio.gz"
(
    cd "${INITRD_DIR}"
    find . -print0 | cpio --null -ov --format=newc --quiet | gzip -9 > "${HYBRID_INITRAMFS}"
)
log "Ukuran initramfs stage-1 hybrid: $(du -h "${HYBRID_INITRAMFS}" | awk '{print $1}')"

# 6B. Ekstrak rootfs OpenWrt & sinkronkan seluruh modul kernel Stage-2
rm -rf "${ROOTFS_DIR:?}"/*
tar --no-same-owner -xzf "${OPENWRT_ROOTFS_TAR}" -C "${ROOTFS_DIR}"

rm -rf "${ROOTFS_DIR}/lib/modules"
mkdir -p "${ROOTFS_DIR}/lib/modules/${KERNELRELEASE}"
cp -a "${MOD_STAGING}/lib/modules/${KERNELRELEASE}/." "${ROOTFS_DIR}/lib/modules/${KERNELRELEASE}/"
(
    cd "${ROOTFS_DIR}/lib/modules/${KERNELRELEASE}"
    find ./kernel -type f -name '*.ko' -exec ln -sf {} ./ \; 2>/dev/null || true
)
depmod -b "${ROOTFS_DIR}" "${KERNELRELEASE}"

# 6C. Salin binary IPC musl (rmtfs, pd-mapper, qrtr-ns/cfg/lookup) + verifikasi HANYA file yang disalin
MUSL_COPIED_LIST="${WORK_DIR}/musl_copied.list"
: > "${MUSL_COPIED_LIST}"

resolve_musl_deps() {
    local target_elf="$1"
    local lib_dir="${ROOTFS_DIR}/usr/lib"
    [ -f "${target_elf}" ] || return 0
    mkdir -p "${lib_dir}"

    while read -r needed; do
        [ -z "${needed}" ] && continue
        case "${needed}" in libc.musl-*|ld-musl-*) continue ;; esac
        local base="${needed%%.so*}.so"
        for sdir in "${PMOS_CHROOT}/lib" "${PMOS_CHROOT}/usr/lib"; do
            if [ -e "${sdir}/${needed}" ] || [ -L "${sdir}/${needed}" ]; then
                if [ ! -e "${lib_dir}/${needed}" ] && [ ! -e "${ROOTFS_DIR}/lib/${needed}" ]; then
                    for src_so in "${sdir}/${base}"*; do
                        [ -e "${src_so}" ] || [ -L "${src_so}" ] || continue
                        local dst_so; dst_so="${lib_dir}/$(basename "${src_so}")"
                        if [ ! -e "${dst_so}" ] && [ ! -L "${dst_so}" ]; then
                            cp -a "${src_so}" "${dst_so}"
                            if [ -f "${dst_so}" ] && [ ! -L "${dst_so}" ]; then
                                echo "${dst_so}" >> "${MUSL_COPIED_LIST}"
                            fi
                        fi
                    done
                    for copied in "${lib_dir}/${base}"*; do
                        if [ -f "${copied}" ] && ! [ -L "${copied}" ]; then
                            resolve_musl_deps "${copied}"
                        fi
                    done
                fi
            fi
        done
    done < <("${CROSS_COMPILE}readelf" -d "${target_elf}" 2>/dev/null | awk '/NEEDED/ {gsub(/[\[\]]/, "", $5); print $5}')
}

copy_musl_bin() {
    local src_bin="$1"
    local dst_dir="${ROOTFS_DIR}/usr/bin"
    [ -f "${src_bin}" ] || return 0
    mkdir -p "${dst_dir}"
    local dst_bin="${dst_dir}/$(basename "${src_bin}")"
    cp -f "${src_bin}" "${dst_bin}"
    chmod 0755 "${dst_bin}"
    echo "${dst_bin}" >> "${MUSL_COPIED_LIST}"
    resolve_musl_deps "${dst_bin}"
}

if [ -d "${PMOS_CHROOT}" ]; then
    for cand in "${PMOS_CHROOT}/usr/bin/rmtfs" "${PMOS_CHROOT}/usr/sbin/rmtfs"; do
        if [ -f "${cand}" ]; then
            copy_musl_bin "${cand}"
            mkdir -p "${ROOTFS_DIR}/usr/sbin"
            ln -sf ../bin/rmtfs "${ROOTFS_DIR}/usr/sbin/rmtfs"
            break
        fi
    done

    for cand in "${PMOS_CHROOT}/usr/bin/pd-mapper" \
                "${PMOS_CHROOT}/usr/bin/qrtr-ns" \
                "${PMOS_CHROOT}/usr/bin/qrtr-cfg" \
                "${PMOS_CHROOT}/usr/bin/qrtr-lookup"; do
        if [ -f "${cand}" ]; then
            copy_musl_bin "${cand}"
        fi
    done
    if [ -f "${ROOTFS_DIR}/usr/bin/pd-mapper" ]; then
        mkdir -p "${ROOTFS_DIR}/usr/sbin"
        ln -sf ../bin/pd-mapper "${ROOTFS_DIR}/usr/sbin/pd-mapper"
    fi
fi

for reqbin in /usr/bin/rmtfs /usr/bin/pd-mapper; do
    [ -x "${ROOTFS_DIR}${reqbin}" ] || err "Binary IPC wajib hilang di rootfs: ${reqbin}"
done

sort -u "${MUSL_COPIED_LIST}" | while read -r target_elf; do
    [ -f "${target_elf}" ] && [ ! -L "${target_elf}" ] || continue
    while read -r nlib; do
        case "${nlib}" in ""|libc.musl-*|ld-musl-*) continue ;; esac
        if [ ! -e "${ROOTFS_DIR}/usr/lib/${nlib}" ] && [ ! -e "${ROOTFS_DIR}/lib/${nlib}" ]; then
            err "Shared library ${nlib} (dibutuhkan $(basename "${target_elf}")) hilang di rootfs!"
        fi
    done < <("${CROSS_COMPILE}readelf" -d "${target_elf}" 2>/dev/null | awk '/NEEDED/ {gsub(/[\[\]]/, "", $5); print $5}')
done

# 6D. Regulatory DB & WCNSS_qcom_cfg.ini (Mode AP Router 24/7: IMPS/BMPS/Suspend=0, HT20 20MHz)
mkdir -p "${ROOTFS_DIR}/lib/firmware/wlan/prima" "${ROOTFS_DIR}/lib/firmware/qcom/msm8940"
wget -q "https://git.kernel.org/pub/scm/linux/kernel/git/sforshee/wireless-regdb.git/plain/regulatory.db" \
    -O "${WORK_DIR}/regulatory.db" || true
wget -q "https://git.kernel.org/pub/scm/linux/kernel/git/sforshee/wireless-regdb.git/plain/regulatory.db.p7s" \
    -O "${WORK_DIR}/regulatory.db.p7s" || true
if [ ! -s "${WORK_DIR}/regulatory.db.p7s" ] && [ -s "/lib/firmware/regulatory.db.p7s" ]; then
    cp -f "/lib/firmware/regulatory.db" "${WORK_DIR}/regulatory.db" 2>/dev/null || true
    cp -f "/lib/firmware/regulatory.db.p7s" "${WORK_DIR}/regulatory.db.p7s" 2>/dev/null || true
fi
if [ -s "${WORK_DIR}/regulatory.db" ]; then
    cp -f "${WORK_DIR}/regulatory.db" "${ROOTFS_DIR}/lib/firmware/regulatory.db"
    chmod 0644 "${ROOTFS_DIR}/lib/firmware/regulatory.db"
fi
if [ -s "${WORK_DIR}/regulatory.db.p7s" ]; then
    cp -f "${WORK_DIR}/regulatory.db.p7s" "${ROOTFS_DIR}/lib/firmware/regulatory.db.p7s"
    chmod 0644 "${ROOTFS_DIR}/lib/firmware/regulatory.db.p7s"
fi
[ -s "${ROOTFS_DIR}/lib/firmware/regulatory.db" ] || err "regulatory.db tidak ditemukan di rootfs."
[ -s "${ROOTFS_DIR}/lib/firmware/regulatory.db.p7s" ] || err "regulatory.db.p7s tidak ditemukan di rootfs."

FOUND_INI="$(find "${PMOS_CHROOT}/lib/firmware" "${PMAPORTS_DIR}" -name "WCNSS_qcom_cfg.ini" 2>/dev/null | head -n1 || true)"
if [ -n "${FOUND_INI}" ]; then
    cp -f "${FOUND_INI}" "${ROOTFS_DIR}/lib/firmware/wlan/prima/WCNSS_qcom_cfg.ini"
else
    : > "${ROOTFS_DIR}/lib/firmware/wlan/prima/WCNSS_qcom_cfg.ini"
fi
sed -i '/^END$/d; /^gEnableImps=/d; /^gEnableBmps=/d; /^gEnableSuspend=/d; /^gChannelBondingMode24GHz=/d; /^gEnablePacketLog=/d' \
    "${ROOTFS_DIR}/lib/firmware/wlan/prima/WCNSS_qcom_cfg.ini"
cat << 'EOF' >> "${ROOTFS_DIR}/lib/firmware/wlan/prima/WCNSS_qcom_cfg.ini"
gEnableImps=0
gEnableBmps=0
gEnableSuspend=0
gChannelBondingMode24GHz=0
gEnablePacketLog=0
END
EOF

# 6E. Serial console ttyMSM0 & ulimit file descriptor pada /etc/init.d/boot
[ -f "${ROOTFS_DIR}/etc/inittab" ] && sed -i 's/ttyAMA0/ttyMSM0/g' "${ROOTFS_DIR}/etc/inittab"
if [ -f "${ROOTFS_DIR}/etc/init.d/boot" ] && ! grep -q "ulimit -n 32768" "${ROOTFS_DIR}/etc/init.d/boot"; then
    awk '/kmodloader/ && !done { printf "\tulimit -n 32768\n"; done=1 } { print }' \
        "${ROOTFS_DIR}/etc/init.d/boot" > "${ROOTFS_DIR}/etc/init.d/boot.tmp"
    mv "${ROOTFS_DIR}/etc/init.d/boot.tmp" "${ROOTFS_DIR}/etc/init.d/boot"
    chmod 0755 "${ROOTFS_DIR}/etc/init.d/boot"
fi

# 6F. Patch Hotplug ModemManager OpenWrt 24.10 (TANPA 'exit 0' agar hotplug-call tidak terputus)
for mm_hp in \
    "${ROOTFS_DIR}/etc/hotplug.d/net/25-modemmanager"* \
    "${ROOTFS_DIR}/etc/hotplug.d/tty/25-modemmanager"* \
    "${ROOTFS_DIR}/etc/hotplug.d/wwan/25-modemmanager"*; do
    [ -f "${mm_hp}" ] || continue
    if ! grep -qF '# santoni-mm-hotplug-guard' "${mm_hp}"; then
        {
            printf '# santoni-mm-hotplug-guard\n'
            printf 'case "${ACTION:-}:${INTERFACE:-}${DEVICENAME:-}" in\n'
            printf '\tadd:wlan*|add:phy*|add:br-lan|add:usb0|add:lo) ;;\n'
            printf '\tremove:wlan*|remove:phy*|remove:br-lan|remove:usb0|remove:lo) ;;\n'
            printf '\tadd:*|remove:*)\n'
            printf '\t(\n'
            sed '1{/^#!/d;}' "${mm_hp}"
            printf '\n\t)\n'
            printf '\t;;\n'
            printf 'esac\n'
        } > "${mm_hp}.new"
        mv "${mm_hp}.new" "${mm_hp}"
        chmod 0755 "${mm_hp}"
        sh -n "${mm_hp}" || err "Sintaks hotplug ${mm_hp} rusak setelah patch!"
    fi
done

if [ -f "${ROOTFS_DIR}/usr/share/ModemManager/modemmanager.common" ]; then
    python3 - "${ROOTFS_DIR}/usr/share/ModemManager/modemmanager.common" << 'PYMM'
import re
import sys

p = sys.argv[1]
out = []
for line in open(p):
    if not line.lstrip().startswith("#") and "usbmisc" in line and "2>" not in line:
        line = re.sub(r'\bls\s+(?=[^\n;|]*usbmisc)', 'ls 2>/dev/null ', line)
    out.append(line)
open(p, "w").write("".join(out))
PYMM
fi

for mm_bin in "${ROOTFS_DIR}/usr/bin/ModemManager-monitor" "${ROOTFS_DIR}/usr/sbin/ModemManager-monitor"; do
    if [ -f "${mm_bin}" ] && grep -q '\[ -n "\${sysfspath}" \] || {' "${mm_bin}" && ! grep -q 'sysfspath="\${device}"' "${mm_bin}"; then
        sed -i 's/\[ -n "\${sysfspath}" \] || {/\[ -n "\${sysfspath}" \] || sysfspath="\${device}"\n\t\[ -n "\${sysfspath}" \] || {/' "${mm_bin}"
    fi
done

if [ -f "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh" ]; then
    awk '
    BEGIN {
      clean_qmap = "for _qi in /sys/class/net/qmapmux*_*; do [ -e \"$_qi\" ] && /sbin/ip link del \"${_qi##*/}\" 2>/dev/null || true; done"
    }
    /^proto_modemmanager_teardown\(\)/ { in_td = 1 }
    in_td && /^\}/ { in_td = 0 }
    {
      if ($0 ~ /proto_block_restart "\$\{interface\}"/ && (prev ~ /MM_3GPP_OPERATOR_REGISTRATION_FAILED/ || prev ~ /MM_CONNECT_FAILED/)) {
        print "\t\t\tsleep 8"
        print "\t\t\tproto_notify_error \"${interface}\" MM_INTERFACE_RESTART"
        prev = $0
        next
      }
      if ($0 ~ /\[ -n "\$\{mtu\}" \] && \/sbin\/ip link set dev "\$\{wwan\}" mtu "\$\{mtu\}"/) {
        print "\tif [ -n \"${mtu}\" ]; then"
        print "\t\t_cur_mtu=$(cat \"/sys/class/net/${wwan}/mtu\" 2>/dev/null || echo 0)"
        print "\t\tif [ \"${_cur_mtu:-0}\" -eq 0 ] || [ \"${mtu}\" -le \"${_cur_mtu}\" ]; then"
        print "\t\t\t/sbin/ip link set dev \"${wwan}\" mtu \"${mtu}\""
        print "\t\tfi"
        print "\tfi"
        prev = $0
        next
      }
      if ($0 ~ /mmcli --modem="\$\{device\}" --timeout [0-9]+ --simple-connect=/) {
        print "\tfor _w in $(seq 1 15); do mmcli -m \"${device}\" -K 2>/dev/null | grep -Eq \"modem\\.generic\\.state[[:space:]]*:[[:space:]]*(registered|connected)\" && break; sleep 1; done"
        print "\t" clean_qmap
      }
      if ($0 ~ /^[[:space:]]*mmcli --modem="\$\{device\}" --disable[[:space:]]*$/) {
        print "\t[ \"$(uci_get network \"${interface}\" disable_modem \"0\")\" = \"1\" ] && mmcli --modem=\"${device}\" --disable"
        prev = $0
        next
      }
      print
      if ($0 ~ /proto_config_add_boolean force_connection/) {
        print "\tproto_config_add_boolean disable_modem"
      }
      if ($0 ~ /beareriface=\$\(modemmanager_get_field "\$\{bearerstatus\}" "bearer\.status\.interface"\)/) {
        print "\tcase \"${beareriface}\" in *.*) _newiface=$(echo \"${beareriface}\" | tr \".\" \"_\"); ip link del \"${_newiface}\" 2>/dev/null || true; ip link set \"${beareriface}\" down 2>/dev/null; ip link set \"${beareriface}\" name \"${_newiface}\" 2>/dev/null && beareriface=\"${_newiface}\" ;; esac"
      }
      if (in_td && $0 ~ /mmcli --modem="\$\{device\}" --simple-disconnect[[:space:]]*>\/dev\/null/) {
        print "\t\t" clean_qmap
      }
      if (after_err && $0 !~ /\\[[:space:]]*$/) {
        print "\t" clean_qmap
        after_err = 0
      }
      if (in_td && $0 ~ /mmcli --modem="\$\{device\}" --simple-disconnect[[:space:]]*\|\|/) {
        after_err = 1
      }
      prev = $0
    }
    ' "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh" > "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh.new"
    mv "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh.new" "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh"
    chmod 0755 "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh"
    sh -n "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh" || err "Sintaks modemmanager.sh rusak setelah patch!"
    QMAP_CNT="$(grep -c 'qmapmux\*_\*' "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh" || true)"
    MTU_CNT="$(grep -c 'cat "/sys/class/net/\${wwan}/mtu"' "${ROOTFS_DIR}/lib/netifd/proto/modemmanager.sh" || true)"
    log "Audit modemmanager.sh: qmap_clean=${QMAP_CNT} (harap 3), mtu_guard=${MTU_CNT}"
    [ "${QMAP_CNT}" -eq 3 ] || warn "Jumlah qmap_clean=${QMAP_CNT} berbeda dari 3 — cek diff modemmanager.sh."
fi

# 6G. Daftar modul loadable (=m) valid — tanpa icc-bwmon
mkdir -p "${ROOTFS_DIR}/etc/modules.d"
: > "${ROOTFS_DIR}/etc/modules.d/99-santoni"
if grep -q "^CONFIG_CRYPTO_DEV_QCOM_RNG=m$" "${KERNEL_DIR}/.config"; then
    echo "qcom-rng" >> "${ROOTFS_DIR}/etc/modules.d/99-santoni"
fi

# 6H. Ekstraksi Firmware Read-Only khusus MSM8940 santoni (/etc/init.d/santoni-fw, START=10)
mkdir -p "${ROOTFS_DIR}/etc/init.d"
cat << 'EOF' > "${ROOTFS_DIR}/etc/init.d/santoni-fw"
#!/bin/sh /etc/rc.common
START=10
STOP=90

STAMP="/lib/firmware/.fw_extracted"
FW_ROOT="/lib/firmware"
FW_SOC="/lib/firmware/qcom/msm8940"
FW_PRIMA="/lib/firmware/wlan/prima"

log() { logger -t santoni-fw "$*"; }

find_part() {
    for uev in /sys/class/block/mmcblk*p*/uevent; do
        [ -f "$uev" ] || continue
        if grep -q "^PARTNAME=$1$" "$uev" 2>/dev/null; then
            echo "/dev/$(basename "$(dirname "$uev")")"
            return
        fi
    done
}

# Salin sekali ke FW_SOC lalu symlink ke FW_ROOT (hemat ruang 50% & bebas ketergantungan BusyBox 'cp -n')
copy_and_link() {
    local src="$1"
    [ -e "$src" ] || return 0
    local base
    base="$(basename "$src")"
    local dst="${FW_SOC}/${base}"
    if [ ! -e "$dst" ]; then
        if ! cp -r "$src" "$dst"; then
            log "ERR: gagal menyalin ${src} -> ${dst}"
            return 1
        fi
    fi
    if [ ! -e "${FW_ROOT}/${base}" ] && [ ! -L "${FW_ROOT}/${base}" ]; then
        ln -sf "qcom/msm8940/${base}" "${FW_ROOT}/${base}"
    fi
}

start() {
    [ -f "${STAMP}" ] && return 0

    mkdir -p /tmp/mnt_modem /tmp/mnt_persist "${FW_SOC}" "${FW_PRIMA}"

    MODEM_DEV=""
    for _i in $(seq 1 10); do
        MODEM_DEV="$(find_part modem)"
        [ -n "${MODEM_DEV}" ] && [ -b "${MODEM_DEV}" ] && break
        sleep 1
    done
    [ -z "${MODEM_DEV}" ] && MODEM_DEV="/dev/mmcblk0p1"

    if mount -t vfat -o ro,shortname=lower,uid=0,gid=0,fmask=0133,dmask=0022 "${MODEM_DEV}" /tmp/mnt_modem 2>/dev/null || \
       mount -o ro "${MODEM_DEV}" /tmp/mnt_modem 2>/dev/null; then
        for base_dir in /tmp/mnt_modem/image /tmp/mnt_modem; do
            [ -d "${base_dir}" ] || continue
            for prefix in modem mba wcnss ipa_fws cmnlib keymaster adsp; do
                for f in "${base_dir}/${prefix}."*; do
                    copy_and_link "$f" || true
                done
            done
            copy_and_link "${base_dir}/qdsp6m.qdb" || true
            copy_and_link "${base_dir}/modem_pr" || true
            for f in "${base_dir}/"*.jsn; do
                copy_and_link "$f" || true
            done
        done
        umount /tmp/mnt_modem 2>/dev/null || log "WARN: gagal umount /tmp/mnt_modem"
    else
        log "ERR: gagal mount partisi modem (${MODEM_DEV})"
    fi

    PERSIST_DEV=""
    for _i in $(seq 1 10); do
        PERSIST_DEV="$(find_part persist)"
        [ -n "${PERSIST_DEV}" ] && [ -b "${PERSIST_DEV}" ] && break
        sleep 1
    done
    [ -z "${PERSIST_DEV}" ] && PERSIST_DEV="/dev/mmcblk0p26"

    if mount -o ro "${PERSIST_DEV}" /tmp/mnt_persist 2>/dev/null; then
        NV_SRC="$(find /tmp/mnt_persist -maxdepth 3 -name "WCNSS_qcom_wlan_nv.bin" | head -n1 || true)"
        if [ -n "${NV_SRC}" ]; then
            if cp -f "${NV_SRC}" "${FW_PRIMA}/WCNSS_qcom_wlan_nv.bin"; then
                ln -sf "wlan/prima/WCNSS_qcom_wlan_nv.bin" "${FW_ROOT}/WCNSS_qcom_wlan_nv.bin"
            else
                log "ERR: gagal menyalin WCNSS_qcom_wlan_nv.bin"
            fi
        else
            log "WARN: WCNSS_qcom_wlan_nv.bin tidak ditemukan di persist"
        fi
        MAC_SRC="$(find /tmp/mnt_persist -maxdepth 3 -name "wlan_mac.bin" | head -n1 || true)"
        if [ -n "${MAC_SRC}" ]; then
            cp -f "${MAC_SRC}" "${FW_PRIMA}/wlan_mac.bin" || log "WARN: gagal menyalin wlan_mac.bin"
        fi
        umount /tmp/mnt_persist 2>/dev/null || log "WARN: gagal umount /tmp/mnt_persist"
    else
        log "ERR: gagal mount partisi persist (${PERSIST_DEV})"
    fi

    rmdir /tmp/mnt_modem /tmp/mnt_persist 2>/dev/null || true

    if [ ! -s "${FW_SOC}/ipa_fws.mdt" ]; then
        log "WARN: ipa_fws.mdt tidak ditemukan di ${FW_SOC}"
    fi
    if [ -s "${FW_SOC}/modem.mdt" ] && [ -s "${FW_SOC}/wcnss.mdt" ] && [ -s "${FW_PRIMA}/WCNSS_qcom_wlan_nv.bin" ]; then
        touch "${STAMP}"
        log "OK: ekstraksi firmware santoni selesai (single-copy + symlink)."
    else
        log "ERR: firmware inti belum lengkap (cek modem.mdt, wcnss.mdt, WCNSS_qcom_wlan_nv.bin)."
    fi
}
EOF
chmod 0755 "${ROOTFS_DIR}/etc/init.d/santoni-fw"

# 6I. Layanan IPC Qualcomm: rmtfs & pd-mapper (/etc/init.d/qcom-ipc, START=11)
cat << 'EOF' > "${ROOTFS_DIR}/etc/init.d/qcom-ipc"
#!/bin/sh /etc/rc.common
START=11
STOP=89
USE_PROCD=1

start_service() {
    mkdir -p /dev/disk/by-partlabel
    for uev in /sys/class/block/mmcblk*p*/uevent; do
        [ -f "$uev" ] || continue
        DEV=$(basename "$(dirname "$uev")")
        PNAME=$(grep '^PARTNAME=' "$uev" 2>/dev/null | cut -d= -f2)
        [ -n "$PNAME" ] && ln -sf "/dev/$DEV" "/dev/disk/by-partlabel/$PNAME"
    done

    if [ -x /usr/bin/rmtfs ]; then
        procd_open_instance rmtfs
        procd_set_param command /usr/bin/rmtfs -P -r -s
        procd_set_param oom_score_adj -17
        procd_set_param respawn 3600 5 0
        procd_close_instance
    fi

    if [ -x /usr/bin/pd-mapper ] && { ls /lib/firmware/*.jsn >/dev/null 2>&1 || ls /lib/firmware/qcom/msm8940/*.jsn >/dev/null 2>&1; }; then
        procd_open_instance pd-mapper
        procd_set_param command /usr/bin/pd-mapper
        procd_set_param respawn 3600 5 0
        procd_close_instance
    fi
}
EOF
chmod 0755 "${ROOTFS_DIR}/etc/init.d/qcom-ipc"

# 6J. One-Shot Profil Dingin CPU (Default 768MHz; governor conservative sudah default kernel)
mkdir -p "${ROOTFS_DIR}/usr/sbin" "${ROOTFS_DIR}/etc/default"
cat << EOF > "${ROOTFS_DIR}/etc/default/santoni-guard"
COOL_MAX_KHZ="${COOL_MAX_KHZ}"
EOF

cat << 'EOF' > "${ROOTFS_DIR}/usr/sbin/santoni-guardd"
#!/bin/sh
COOL_MAX_KHZ="${COOL_MAX_KHZ:-768000}"
[ -r /etc/default/santoni-guard ] && . /etc/default/santoni-guard

# Tunggu cpufreq policy muncul (maks 10 detik) agar tidak lolos kosong di S12
for _n in 1 2 3 4 5 6 7 8 9 10; do
    [ -f /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies ] && break
    sleep 1
done

for pol in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -f "${pol}/scaling_available_frequencies" ] || continue
    COOL_MAX=$(tr ' ' '\n' < "${pol}/scaling_available_frequencies" | awk -v lim="${COOL_MAX_KHZ}" '$1 > 0 && $1 <= lim {m=$1} END {print m}')
    if [ -z "${COOL_MAX}" ]; then
        COOL_MAX=$(tr ' ' '\n' < "${pol}/scaling_available_frequencies" | awk '$1 > 0 {print $1; exit}')
    fi
    [ -n "${COOL_MAX}" ] && [ -w "${pol}/scaling_max_freq" ] && echo "${COOL_MAX}" > "${pol}/scaling_max_freq" 2>/dev/null || true
done
EOF
chmod 0755 "${ROOTFS_DIR}/usr/sbin/santoni-guardd"

cat << 'EOF' > "${ROOTFS_DIR}/etc/init.d/santoni-guard"
#!/bin/sh /etc/rc.common
START=12
STOP=10
USE_PROCD=1

start_service() {
    [ -x /usr/sbin/santoni-guardd ] || return 1
    procd_open_instance santoni-guard
    procd_set_param command /usr/sbin/santoni-guardd
    procd_close_instance
}
EOF
chmod 0755 "${ROOTFS_DIR}/etc/init.d/santoni-guard"

# 6K. Inisialisasi Hardware, Remoteproc, USB OTG/NCM, USIM, & Wi-Fi AP Statis
cat << EOF > "${ROOTFS_DIR}/etc/init.d/santoni-hw"
#!/bin/sh /etc/rc.common
START=13
STOP=88

WIFI_CHANNEL="${WIFI_CHANNEL}"
WIFI_SSID="${WIFI_SSID}"
WIFI_KEY="${WIFI_KEY}"

log() { logger -t santoni-hw "\$*"; }

start() {
    log "Memulai inisialisasi hardware Xiaomi Redmi 4X (santoni | IPA2-Lite)..."

    # Hentikan sisa udhcpd dari initramfs stage-1 agar tidak bentrok dengan dnsmasq/netifd
    killall udhcpd 2>/dev/null || true

    # Gunakan step_wise secara konsisten
    for tz in /sys/class/thermal/thermal_zone*; do
        [ -d "\$tz" ] || continue
        [ -w "\$tz/policy" ] && echo "step_wise" > "\$tz/policy" 2>/dev/null || true
    done

    if [ -b /dev/zram0 ] && ! grep -q '/dev/zram0' /proc/swaps; then
        echo 536870912 > /sys/block/zram0/disksize 2>/dev/null || true
        mkswap /dev/zram0 >/dev/null 2>&1 && swapon /dev/zram0 2>/dev/null || true
    fi

    if [ -d /sys/bus/platform/devices/7900000.ipa ]; then
        log "IPA2-Lite node terdeteksi: 7900000.ipa"
    else
        log "PERINGATAN: Node 7900000.ipa belum terlihat di sysfs!"
    fi
    mount -t configfs none /sys/kernel/config 2>/dev/null || true
    UDC_DEV=\$(ls /sys/class/udc | head -n1)
    if [ ! -d /sys/kernel/config/usb_gadget/g1 ]; then
        (
            mkdir -p /sys/kernel/config/usb_gadget/g1
            cd /sys/kernel/config/usb_gadget/g1 || exit 0
            echo 0x1d6b > idVendor
            echo 0x0104 > idProduct
            mkdir -p strings/0x409
            echo "santoni-openwrt" > strings/0x409/product
            mkdir -p configs/c.1 functions/ncm.usb0
            echo "02:11:22:33:44:55" > functions/ncm.usb0/dev_addr
            echo "02:11:22:33:44:56" > functions/ncm.usb0/host_addr
            ln -sf functions/ncm.usb0 configs/c.1/
        )
    fi
    for g_udc in /sys/kernel/config/usb_gadget/*/UDC; do
        [ "\$g_udc" != "/sys/kernel/config/usb_gadget/g1/UDC" ] && echo "" > "\$g_udc" 2>/dev/null || true
    done
    if [ -d /sys/kernel/config/usb_gadget/g1 ] && [ -n "\$UDC_DEV" ]; then
        CUR_UDC=\$(cat /sys/kernel/config/usb_gadget/g1/UDC 2>/dev/null || true)
        [ -z "\$CUR_UDC" ] && echo "\$UDC_DEV" > /sys/kernel/config/usb_gadget/g1/UDC 2>/dev/null || true
    fi
    [ -d /sys/class/net/usb0 ] && ip link set usb0 up 2>/dev/null || true
    ip addr del 172.16.42.1/24 dev usb0 2>/dev/null || true

    # Aktifkan direct-io tepat pada loop device backing device-mapper (tanpa menebak /dev/loop0)
    if command -v losetup >/dev/null 2>&1; then
        for uev in /sys/class/block/dm-*/dm/name; do
            [ -f "\$uev" ] || continue
            DM_DIR="\$(dirname "\$(dirname "\$uev")")"
            for sl in "\${DM_DIR}/slaves/"loop*; do
                [ -e "\$sl" ] || continue
                LOOP_B="/dev/\$(basename "\$sl")"
                [ -b "\$LOOP_B" ] && losetup --direct-io=on "\$LOOP_B" 2>/dev/null || true
            done
        done
    fi

    (
        # Tunggu MPSS (4080000) & WCNSS (a204000) ter-probe berdasarkan alamat perangkat (bebas nomor urut)
        for _i in \$(seq 1 20); do
            HAS_MSS=0; HAS_WCN=0
            for rp in /sys/class/remoteproc/remoteproc*; do
                [ -e "\$rp/device" ] || continue
                RP_DEV="\$(readlink -f "\$rp/device" 2>/dev/null || true)"
                case "\$RP_DEV" in
                    *4080000*) HAS_MSS=1 ;;
                    *a204000*) HAS_WCN=1 ;;
                esac
            done
            [ "\$HAS_MSS" -eq 1 ] && [ "\$HAS_WCN" -eq 1 ] && break
            sleep 1
        done
        for rp in /sys/class/remoteproc/remoteproc*; do
            [ -f "\$rp/state" ] || continue
            if [ "\$(cat "\$rp/state")" = "offline" ]; then
                echo start > "\$rp/state" 2>/dev/null || log "WARN: gagal start \$(basename "\$rp")"
            fi
            [ -w "\$rp/device/power/control" ] && echo auto > "\$rp/device/power/control" 2>/dev/null || true
            log "\$(basename "\$rp") (\$(cat "\$rp/name" 2>/dev/null || echo unknown)): \$(cat "\$rp/state" 2>/dev/null || echo unknown)"
        done

        # Daftarkan rmnet_ipa0 ke events.cache SETELAH remoteproc dinyalakan (cegah race condition)
        for _n in \$(seq 1 25); do
            [ -e /sys/class/net/rmnet_ipa0 ] && break
            sleep 1
        done
        if [ -e /sys/class/net/rmnet_ipa0 ] && [ -f /etc/hotplug.d/net/25-modemmanager-net ] && \
           ! grep -q ",rmnet_ipa0," /var/run/modemmanager/events.cache 2>/dev/null; then
            _ipa_dp=\$(readlink -f /sys/class/net/rmnet_ipa0 2>/dev/null)
            _ipa_dp="\${_ipa_dp#/sys}"
            [ -z "\$_ipa_dp" ] && _ipa_dp="/devices/platform/soc@0/7900000.ipa/net/rmnet_ipa0"
            ACTION=add INTERFACE=rmnet_ipa0 DEVPATH="\$_ipa_dp" sh /etc/hotplug.d/net/25-modemmanager-net
            log "rmnet_ipa0 didaftarkan ke events.cache (\${_ipa_dp})"
        elif [ ! -e /sys/class/net/rmnet_ipa0 ]; then
            log "PERINGATAN: rmnet_ipa0 belum muncul 25 detik setelah remoteproc start!"
        fi

        # Wi-Fi AP: Gunakan channel statis (bukan 'auto') agar WCN3620 tidak gagal survei ACS
        for _i in \$(seq 1 25); do
            [ -d /sys/class/ieee80211/phy0 ] && break
            sleep 1
        done
        if [ -d /sys/class/ieee80211/phy0 ] && [ ! -f /etc/config/.wifi_init ]; then
            [ ! -s /etc/config/wireless ] && wifi config
            if uci -q get wireless.radio0 >/dev/null 2>&1; then
                uci set wireless.radio0.disabled='0'
                uci set wireless.radio0.channel="\${WIFI_CHANNEL}"
                uci set wireless.radio0.htmode='HT20'
                uci set wireless.default_radio0.network='lan'
                uci set wireless.default_radio0.ssid="\${WIFI_SSID}"
                uci set wireless.default_radio0.encryption='psk2'
                uci set wireless.default_radio0.key="\${WIFI_KEY}"
                uci commit wireless
                for _w in \$(seq 1 20); do
                    ubus list network.wireless >/dev/null 2>&1 && break
                    sleep 1
                done
                wifi reload >/dev/null 2>&1 || true
                touch /etc/config/.wifi_init
            fi
        fi

        if command -v qmicli >/dev/null 2>&1 && ! pgrep -x ModemManager >/dev/null 2>&1; then
            for _i in \$(seq 1 15); do
                qmicli -d qrtr://0 --dms-get-ids >/dev/null 2>&1 && break
                sleep 1
            done
            qmicli -d qrtr://0 --dms-set-operating-mode=online >/dev/null 2>&1 || true

            SIM_INFO=\$(qmicli -d qrtr://0 --uim-get-card-status 2>/dev/null | awk '
                /^Slot \[1\]:/ { slot=1; present=0; next }
                /^Slot \[2\]:/ { slot=2; present=0; next }
                /Card state:.*present/ { present=1; next }
                present && /Application ID:/ {
                    if (getline > 0) {
                        gsub(/[^0-9A-Fa-f:]/, "", \$0);
                        if (length(\$0) > 0) { print slot ":" \$0; exit; }
                    }
                }
            ')
            if [ -n "\${SIM_INFO}" ]; then
                SIM_SLOT="\${SIM_INFO%%:*}"
                SIM_AID="\${SIM_INFO#*:}"
                qmicli -d qrtr://0 --uim-change-provisioning-session="session-type=primary-gw-provisioning,activate=yes,slot=\${SIM_SLOT},aid=\${SIM_AID}" >/dev/null 2>&1 || true
            fi
        fi

        MM_PATH=""
        for _i in \$(seq 1 30); do
            MM_PATH=\$(mmcli -L 2>/dev/null | awk '/\/Modem\/[0-9]+/ {print \$1; exit}')
            [ -n "\${MM_PATH}" ] && break
            sleep 1
        done
        if [ -n "\${MM_PATH}" ]; then
            MM_DEV=\$(mmcli -m "\${MM_PATH}" -K 2>/dev/null | awk -F': ' '/modem\.generic\.device[[:space:]]*:/ {print \$2}')
            [ -z "\${MM_DEV}" ] && MM_DEV="qcom-soc"
            CUR_DEV=\$(uci -q get network.wan.device 2>/dev/null || true)
            if [ "\${CUR_DEV}" != "\${MM_DEV}" ]; then
                uci set network.wan.device="\${MM_DEV}"
                uci commit network
                /etc/init.d/network reload >/dev/null 2>&1 || true
            fi
        fi
    ) 2>&1 | logger -t santoni-hw &
}
EOF
chmod 0755 "${ROOTFS_DIR}/etc/init.d/santoni-hw"
sh -n "${ROOTFS_DIR}/etc/init.d/santoni-hw" || err "Sintaks santoni-hw rusak!"
sh -n "${ROOTFS_DIR}/etc/init.d/santoni-fw" || err "Sintaks santoni-fw rusak!"
sh -n "${ROOTFS_DIR}/usr/sbin/santoni-guardd" || err "Sintaks santoni-guardd rusak!"

mkdir -p "${ROOTFS_DIR}/etc/rc.d"
ln -sf ../init.d/santoni-fw    "${ROOTFS_DIR}/etc/rc.d/S10santoni-fw"
ln -sf ../init.d/qcom-ipc      "${ROOTFS_DIR}/etc/rc.d/S11qcom-ipc"
ln -sf ../init.d/santoni-guard "${ROOTFS_DIR}/etc/rc.d/S12santoni-guard"
ln -sf ../init.d/santoni-hw    "${ROOTFS_DIR}/etc/rc.d/S13santoni-hw"

# 6L. Konfigurasi Jaringan (Lock LTE 4G + IPv4 Stabil), Firewall, & Fstab
mkdir -p "${ROOTFS_DIR}/etc/uci-defaults"
cat << EOF > "${ROOTFS_DIR}/etc/uci-defaults/99-santoni-network"
#!/bin/sh

while uci -q delete network.@device[0]; do :; done
uci -q delete network.br_lan
uci -q delete network.usb0_dev
uci -q delete network.lan.device

uci set network.usb0_dev='device'
uci set network.usb0_dev.name='usb0'
uci set network.usb0_dev.macaddr='02:11:22:33:44:55'

uci set network.br_lan='device'
uci set network.br_lan.name='br-lan'
uci set network.br_lan.type='bridge'
uci set network.br_lan.stp='0'
uci set network.br_lan.igmp_snooping='0'
uci add_list network.br_lan.ports='usb0'

uci set network.lan='interface'
uci set network.lan.device='br-lan'
uci set network.lan.proto='static'
uci set network.lan.ipaddr='192.168.1.1'
uci set network.lan.netmask='255.255.255.0'

uci -q delete network.wan || true
uci set network.wan='interface'
uci set network.wan.proto='modemmanager'
uci set network.wan.device='qcom-soc'
uci set network.wan.apn='${WAN_APN}'
uci set network.wan.iptype='${WAN_IPTYPE}'
uci set network.wan.init_epsbearer='default'
uci set network.wan.allowedmode='2g|3g|4g'
uci set network.wan.preferredmode='4g'
uci set network.wan.disable_modem='0'
uci set network.wan.force_connection='0'
uci set network.wan.auto='1'
uci set network.wan.metric='10'
uci commit network

WAN_ZONE=\$(uci show firewall | awk -F. '/\.name=.wan./ {print \$2; exit}')
if [ -n "\${WAN_ZONE}" ]; then
    uci -q delete "firewall.\${WAN_ZONE}.network" || true
    uci add_list "firewall.\${WAN_ZONE}.network=wan"
    uci add_list "firewall.\${WAN_ZONE}.network=wan_4"
    uci add_list "firewall.\${WAN_ZONE}.network=wan_6"
    uci set "firewall.\${WAN_ZONE}.masq=1"
    uci set "firewall.\${WAN_ZONE}.mtu_fix=1"
    # Matikan flow_offloading agar TProxy (sing-box/Clash) dan SQM CAKE tidak ter-bypass
    uci set "firewall.@defaults[0].flow_offloading=0"
    uci commit firewall
fi

uci -q delete fstab.pmos_boot || true
uci set fstab.pmos_boot='mount'
uci set fstab.pmos_boot.label='pmOS_boot'
uci set fstab.pmos_boot.target='/boot'
uci set fstab.pmos_boot.fstype='ext2'
uci set fstab.pmos_boot.options='rw,noatime'
uci set fstab.pmos_boot.enabled='1'
uci commit fstab

opkg flag hold modemmanager >/dev/null 2>&1 || true
exit 0
EOF
chmod 0755 "${ROOTFS_DIR}/etc/uci-defaults/99-santoni-network"
sh -n "${ROOTFS_DIR}/etc/uci-defaults/99-santoni-network" || err "Sintaks 99-santoni-network rusak!"

# ==============================================================================
# [7/7] PEMAKETAN 2 FILE FINAL: LK2ND + ANDROID SPARSE NESTED-MBR USERDATA
# ==============================================================================
log "[7/7] Memaketkan 2 file final untuk ${TARGET_BOARD} (Kernel ${KERNELRELEASE})..."

FALLBACK_BOOTIMG="${WORK_DIR}/boot-fallback.img"
mkbootimg \
    --kernel "${WORK_DIR}/Image.gz-dtb" \
    --ramdisk "${HYBRID_INITRAMFS}" \
    --cmdline "${BOOTIMG_CMDLINE}" \
    --base "${BOOTIMG_BASE}" \
    --kernel_offset "${BOOTIMG_KERNEL_OFFSET}" \
    --ramdisk_offset "${BOOTIMG_RAMDISK_OFFSET}" \
    --tags_offset "${BOOTIMG_TAGS_OFFSET}" \
    --pagesize "${BOOTIMG_PAGESIZE}" \
    -o "${FALLBACK_BOOTIMG}"

RAW_DISK_IMG="${WORK_DIR}/xiaomi-santoni-nested-raw.img"
rm -f "${RAW_DISK_IMG}"
dd if=/dev/zero of="${RAW_DISK_IMG}" bs=1M count="${DISK_TOTAL_MB}" status=none

sfdisk "${RAW_DISK_IMG}" << EOF
label: dos
size=${BOOT_PART_MB}M, type=83, bootable
type=83
EOF

LOOP_DEV="$(sudo losetup -f --show "${RAW_DISK_IMG}")"
sudo kpartx -av "${LOOP_DEV}" >/dev/null
sudo udevadm settle 2>/dev/null || sleep 2
LOOP_NAME="$(basename "${LOOP_DEV}")"

sudo mkfs.ext2 -F -m 1 -L "pmOS_boot" "/dev/mapper/${LOOP_NAME}p1" >/dev/null
sudo mkfs.ext4 -F -L "pmOS_root" "/dev/mapper/${LOOP_NAME}p2" >/dev/null

sudo mount "/dev/mapper/${LOOP_NAME}p2" "${MNT_ROOT}"
sudo cp -a "${ROOTFS_DIR}/." "${MNT_ROOT}/"
sudo chown -R 0:0 "${MNT_ROOT}"

if [ -d "${MNT_ROOT}/usr/lib/ModemManager/connection.d" ]; then
    sudo chmod 0755 "${MNT_ROOT}/usr/lib/ModemManager/connection.d/"* 2>/dev/null || true
fi


sudo mkdir -p "${MNT_BOOT}"
sudo mount "/dev/mapper/${LOOP_NAME}p1" "${MNT_BOOT}"

# Tempatkan DTB di root / maupun /dtbs/qcom/ agar kompatibel penuh dengan lk2nd & extlinux
sudo mkdir -p "${MNT_BOOT}/dtbs/qcom" "${MNT_BOOT}/extlinux"
sudo cp -f "${KERNEL_DIR}/arch/arm64/boot/Image.gz" "${MNT_BOOT}/vmlinuz"
sudo cp -f "${HYBRID_INITRAMFS}" "${MNT_BOOT}/initramfs"
sudo cp -f "${RAW_DTB}" "${MNT_BOOT}/msm8940-xiaomi-santoni.dtb"
sudo cp -f "${RAW_DTB}" "${MNT_BOOT}/dtbs/qcom/msm8940-xiaomi-santoni.dtb"
sudo cp -f "${FALLBACK_BOOTIMG}" "${MNT_BOOT}/boot.img"

sudo tee "${MNT_BOOT}/extlinux/extlinux.conf" > /dev/null << EOF
timeout 1
default santoni-openwrt

label santoni-openwrt
    menu label Xiaomi Redmi 4X OpenWrt (${KERNELRELEASE})
    kernel /vmlinuz
    fdtdir /
    initrd /initramfs
    append ${BOOTIMG_CMDLINE}
EOF

sudo chown -R 0:0 "${MNT_BOOT}"

df -h "${MNT_BOOT}" "${MNT_ROOT}"
sync
sudo umount "${MNT_BOOT}"
sudo umount "${MNT_ROOT}"
sudo kpartx -dv "/dev/${LOOP_NAME}" >/dev/null
sudo losetup -d "${LOOP_DEV}"
LOOP_NAME=""
LOOP_DEV=""

cp -f "${LK2ND_IN}" "${OUT_DIR}/lk2nd-santoni.img"
SPARSE_USERDATA_IMG="${OUT_DIR}/xiaomi-santoni-userdata-openwrt.img"
img2simg "${RAW_DISK_IMG}" "${SPARSE_USERDATA_IMG}"

(
    cd "${OUT_DIR}"
    sha256sum "lk2nd-santoni.img" "xiaomi-santoni-userdata-openwrt.img" > "SHA256SUMS"
)

log "SELESAI (${TARGET_BOARD} | Kernel ${KERNELRELEASE})! 2 File siap flash di: ${OUT_DIR}"
ls -lh "${OUT_DIR}/lk2nd-santoni.img" "${OUT_DIR}/xiaomi-santoni-userdata-openwrt.img"
cat "${OUT_DIR}/SHA256SUMS"
