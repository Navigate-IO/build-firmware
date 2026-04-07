#!/bin/bash
# build-morse-firmware.sh
# Automates kernel patching and wpa_supplicant_s1g build for SX-SDMAH 802.11s mesh
# Requires: Raspberry Pi 4 running SX-SDMAH-EVK(US)_v1_0_1.img (Bullseye 32-bit, kernel 5.15.84)
#
# Usage: ./build-morse-firmware.sh [--skip-kernel] [--skip-wpa]

set -euo pipefail

###############################################################################
# Configuration
###############################################################################
FIRMWARE_REPO="https://github.com/Navigate-IO/Morse-Micro-Firmware.git"
KERNEL_REPO="https://github.com/raspberrypi/linux.git"
KERNEL_TAG="1.20230106"
KERNEL_PATCH_DIR_NAME="morsemicro_kernel_patches_rel_1_10_2_2023_Nov_22"
KERNEL_PATCH_VERSION="5.15.x"
WPA_ZIP_NAME="wpa_supplicant-rel_1_10_2_2023_Nov_22.zip"
WPA_TAR_NAME="wpa_supplicant-rel_1_10_2_2023_Nov_22.tar.gz"
WPA_DIR_NAME="wpa_supplicant-rel_1_10_2_2023_Nov_22"

WORK_DIR="/home/pi/morse-build"
FIRMWARE_DIR="${WORK_DIR}/Morse-Micro-Firmware"
KERNEL_DIR="${WORK_DIR}/linux"

SKIP_KERNEL=false
SKIP_WPA=false

for arg in "$@"; do
    case $arg in
        --skip-kernel) SKIP_KERNEL=true ;;
        --skip-wpa)    SKIP_WPA=true ;;
        *)             echo "Unknown arg: $arg"; exit 1 ;;
    esac
done

###############################################################################
# Helper functions
###############################################################################
log()  { echo -e "\n\033[1;32m=== $1 ===\033[0m"; }
warn() { echo -e "\033[1;33mWARN: $1\033[0m"; }
err()  { echo -e "\033[1;31mERROR: $1\033[0m"; exit 1; }

###############################################################################
# Step 0: GitHub credentials
###############################################################################
log "Step 0: GitHub authentication"

if [ -f /home/pi/.github-token ]; then
    GITHUB_TOKEN=$(cat /home/pi/.github-token)
    echo "Using saved GitHub token from /home/pi/.github-token"
else
    echo "The Morse-Micro-Firmware repo is private."
    echo "Enter your GitHub Personal Access Token (classic, with repo scope):"
    read -rs GITHUB_TOKEN
    echo ""
    if [ -z "$GITHUB_TOKEN" ]; then
        err "No token provided."
    fi
    echo "$GITHUB_TOKEN" > /home/pi/.github-token
    chmod 600 /home/pi/.github-token
    echo "Token saved to /home/pi/.github-token"
fi

# Build the authenticated URL
AUTH_FIRMWARE_REPO="https://${GITHUB_TOKEN}@github.com/Navigate-IO/Morse-Micro-Firmware.git"

###############################################################################
# Step 1: Install build dependencies
###############################################################################
log "Step 1: Installing build dependencies"

sudo apt update
sudo apt install -y \
    build-essential bc bison flex libssl-dev libncurses-dev \
    libssl-dev libnl-3-dev libnl-genl-3-dev libdbus-1-dev \
    git unzip

###############################################################################
# Step 2: Clone the private firmware repo
###############################################################################
log "Step 2: Cloning Morse-Micro-Firmware repo"

mkdir -p "$WORK_DIR"

if [ -d "$FIRMWARE_DIR" ]; then
    echo "Firmware repo already exists at $FIRMWARE_DIR, pulling latest..."
    cd "$FIRMWARE_DIR"
    git pull || warn "Pull failed, using existing copy"
else
    git clone "$AUTH_FIRMWARE_REPO" "$FIRMWARE_DIR" || err "Clone failed. Check your token and repo access."
fi

###############################################################################
# Step 3: Extract kernel patches
###############################################################################
if [ "$SKIP_KERNEL" = false ]; then
    log "Step 3: Extracting kernel patches"

    # Find the kernel patches zip
    KPATCH_ZIP=$(find "$FIRMWARE_DIR" -name "morsemicro_kernel_patches_rel_1_10_2_2023_Nov_22.zip" 2>/dev/null | head -1)
    if [ -z "$KPATCH_ZIP" ]; then
        err "Cannot find kernel patches zip in firmware repo. Check repo structure."
    fi
    echo "Found kernel patches: $KPATCH_ZIP"

    KPATCH_EXTRACT="${WORK_DIR}/morse-patches"
    rm -rf "$KPATCH_EXTRACT"
    mkdir -p "$KPATCH_EXTRACT"
    unzip -o "$KPATCH_ZIP" -d "$KPATCH_EXTRACT"

    # Locate the actual patch directory (handle nested dirs)
    PATCH_DIR=$(find "$KPATCH_EXTRACT" -type d -name "$KERNEL_PATCH_VERSION" 2>/dev/null | head -1)
    if [ -z "$PATCH_DIR" ]; then
        err "Cannot find $KERNEL_PATCH_VERSION directory inside kernel patches."
    fi
    echo "Patch directory: $PATCH_DIR"

    ###########################################################################
    # Step 4: Clone kernel source
    ###########################################################################
    log "Step 4: Cloning kernel source (tag $KERNEL_TAG)"

    if [ -d "$KERNEL_DIR" ]; then
        echo "Kernel source already exists at $KERNEL_DIR, skipping clone."
    else
        git clone --depth 1 --branch "$KERNEL_TAG" "$KERNEL_REPO" "$KERNEL_DIR" \
            || err "Failed to clone kernel source."
    fi

    cd "$KERNEL_DIR"

    ###########################################################################
    # Step 5: Apply kernel patches
    ###########################################################################
    log "Step 5: Applying kernel patches"

    PATCHES=("$PATCH_DIR"/*.patch)
    if [ ${#PATCHES[@]} -eq 0 ]; then
        err "No .patch files found in $PATCH_DIR"
    fi

    for p in "${PATCHES[@]}"; do
        PNAME=$(basename "$p")

        # Special handling for 0010-sdio_18v_quirk.patch
        # Bit 14 is already taken by MMC_QUIRK_BROKEN_SD_DISCARD in this kernel,
        # so we apply to all files except include/linux/mmc/card.h, then manually
        # add the quirk define on bit 15.
        if [[ "$PNAME" == *"0010-sdio_18v_quirk"* ]]; then
            echo "=== Applying (with fixup): $PNAME ==="
            if git apply --check --exclude='include/linux/mmc/card.h' "$p" 2>/dev/null; then
                git apply --exclude='include/linux/mmc/card.h' "$p"
                # Add MMC_QUIRK_NO_18V on bit 15 (bit 14 is BROKEN_SD_DISCARD)
                if ! grep -q "MMC_QUIRK_NO_18V" include/linux/mmc/card.h; then
                    sed -i '/MMC_QUIRK_BROKEN_SD_DISCARD/a #define MMC_QUIRK_NO_18V\t(1<<15)\t\t/* Ignore voltage negotiation and don'"'"'t use 1.8v */' include/linux/mmc/card.h
                    echo "  -> Added MMC_QUIRK_NO_18V on bit 15"
                else
                    echo "  -> MMC_QUIRK_NO_18V already present"
                fi
            else
                warn "0010 patch failed to apply (may already be applied). Skipping."
            fi
            continue
        fi

        # Normal patches
        echo "=== Applying: $PNAME ==="
        if git apply --check "$p" 2>/dev/null; then
            git apply "$p"
        else
            warn "$PNAME failed to apply (may already be applied). Skipping."
        fi
    done

    echo ""
    echo "Verifying patches..."
    grep -q "MMC_QUIRK_NO_18V" include/linux/mmc/card.h && echo "  [OK] MMC_QUIRK_NO_18V present" || warn "MMC_QUIRK_NO_18V missing!"

    ###########################################################################
    # Step 6: Configure kernel
    ###########################################################################
    log "Step 6: Configuring kernel"

    sudo modprobe configs 2>/dev/null || true
    if [ -f /proc/config.gz ]; then
        zcat /proc/config.gz > .config
        echo "Extracted running kernel config from /proc/config.gz"
    else
        err "Cannot get running kernel config. /proc/config.gz not available."
    fi

    make olddefconfig

    # Verify MAC80211_MESH is enabled
    if grep -q "CONFIG_MAC80211_MESH=y" .config; then
        echo "  [OK] CONFIG_MAC80211_MESH=y"
    else
        echo "CONFIG_MAC80211_MESH=y" >> .config
        make olddefconfig
        if grep -q "CONFIG_MAC80211_MESH=y" .config; then
            echo "  [OK] CONFIG_MAC80211_MESH=y (added manually)"
        else
            warn "CONFIG_MAC80211_MESH could not be enabled. Check CONFIG_MAC80211."
        fi
    fi

    ###########################################################################
    # Step 7: Build kernel
    ###########################################################################
    log "Step 7: Building kernel (this will take 4-6 hours on Pi 4)"

    NPROC=$(nproc)
    echo "Building with -j${NPROC}..."
    make -j"$NPROC" zImage modules dtbs

    ###########################################################################
    # Step 8: Install kernel
    ###########################################################################
    log "Step 8: Installing patched kernel"

    sudo make modules_install

    sudo cp /boot/kernel7l.img /boot/kernel7l.img.bak
    echo "  Backed up /boot/kernel7l.img -> /boot/kernel7l.img.bak"

    sudo cp arch/arm/boot/zImage /boot/kernel7l.img
    sudo cp arch/arm/boot/dts/*.dtb /boot/
    sudo cp arch/arm/boot/dts/overlays/*.dtb* /boot/overlays/

    echo ""
    echo "Kernel installed. Reboot required before building wpa_supplicant."
    echo "After reboot, run this script again with --skip-kernel to build wpa_supplicant."

    if [ "$SKIP_WPA" = true ]; then
        echo "Done (kernel only)."
        exit 0
    fi

    echo ""
    echo "Rebooting in 5 seconds... (Ctrl+C to cancel)"
    sleep 5
    sudo reboot
    exit 0
fi

###############################################################################
# Step 9: Build patched wpa_supplicant_s1g
###############################################################################
if [ "$SKIP_WPA" = false ]; then
    log "Step 9: Extracting wpa_supplicant source"

    # Find the wpa_supplicant zip in the firmware repo
    WPA_ZIP=$(find "$FIRMWARE_DIR" -name "$WPA_ZIP_NAME" 2>/dev/null | head -1)
    if [ -z "$WPA_ZIP" ]; then
        err "Cannot find $WPA_ZIP_NAME in firmware repo."
    fi
    echo "Found: $WPA_ZIP"

    WPA_EXTRACT="${WORK_DIR}/wpa-build"
    rm -rf "$WPA_EXTRACT"
    mkdir -p "$WPA_EXTRACT"

    # Layer 1: zip -> tar.gz
    unzip -o "$WPA_ZIP" -d "$WPA_EXTRACT"

    # Layer 2: tar.gz -> source directory
    WPA_TAR=$(find "$WPA_EXTRACT" -name "*.tar.gz" 2>/dev/null | head -1)
    if [ -z "$WPA_TAR" ]; then
        err "No .tar.gz found inside the wpa_supplicant zip."
    fi
    tar xzf "$WPA_TAR" -C "$WPA_EXTRACT"

    # Find the source directory
    WPA_SRC=$(find "$WPA_EXTRACT" -name "wpa_supplicant.c" -path "*/wpa_supplicant/*" 2>/dev/null | head -1)
    if [ -z "$WPA_SRC" ]; then
        err "Cannot find wpa_supplicant.c in extracted source."
    fi
    WPA_SRC_DIR=$(dirname "$(dirname "$WPA_SRC")")
    echo "Source directory: $WPA_SRC_DIR"

    ###########################################################################
    # Step 10: Apply mesh country code patch
    ###########################################################################
    log "Step 10: Applying mesh country code patch"

    cd "$WPA_SRC_DIR"

    # Find the exact line number
    MESH_LINE=$(grep -n "wpa_dbg.*Setting up a new Mesh" wpa_supplicant/wpa_supplicant.c | head -1 | cut -d: -f1)
    if [ -z "$MESH_LINE" ]; then
        err "Cannot find mesh setup line in wpa_supplicant.c"
    fi

    # Check if patch already applied
    PATCH_LINE=$((MESH_LINE - 1))
    if sed -n "${PATCH_LINE}p" wpa_supplicant/wpa_supplicant.c | grep -q "ssid->country"; then
        echo "Patch already applied."
    else
        # Insert the country code line before the wpa_dbg line
        # The ssid assignment is one line above wpa_dbg, so insert after it
        SSID_LINE=$((MESH_LINE - 1))
        sed -i "${SSID_LINE} a\\\\t\\tssid->country = wpa_s->conf->country;" wpa_supplicant/wpa_supplicant.c
        echo "Inserted ssid->country patch after line $SSID_LINE"
    fi

    # Verify
    echo ""
    echo "Verification:"
    grep -n -A 3 -B 3 "wpa_dbg.*Setting up a new Mesh" wpa_supplicant/wpa_supplicant.c

    ###########################################################################
    # Step 11: Build wpa_supplicant_s1g
    ###########################################################################
    log "Step 11: Building wpa_supplicant_s1g with CONFIG_MESH=y"

    cd wpa_supplicant
    cp defconfig .config
    echo "CONFIG_MESH=y" >> .config
    make clean
    make -j"$(nproc)"

    # Find the built binary (it may be named wpa_supplicant or wpa_supplicant_s1g)
    BUILT_BIN=""
    if [ -f "wpa_supplicant_s1g" ]; then
        BUILT_BIN="wpa_supplicant_s1g"
    elif [ -f "wpa_supplicant" ]; then
        BUILT_BIN="wpa_supplicant"
    else
        err "Build completed but cannot find output binary."
    fi
    echo "Built binary: $BUILT_BIN"

    ###########################################################################
    # Step 12: Install wpa_supplicant_s1g
    ###########################################################################
    log "Step 12: Installing wpa_supplicant_s1g"

    if [ -f /usr/local/sbin/wpa_supplicant_s1g ]; then
        sudo cp /usr/local/sbin/wpa_supplicant_s1g /usr/local/sbin/wpa_supplicant_s1g.bak
        echo "  Backed up existing wpa_supplicant_s1g"
    fi

    sudo cp "$BUILT_BIN" /usr/local/sbin/wpa_supplicant_s1g
    sudo chmod +x /usr/local/sbin/wpa_supplicant_s1g
    echo "  Installed to /usr/local/sbin/wpa_supplicant_s1g"

    # Verify
    echo ""
    wpa_supplicant_s1g -v || true

    ###########################################################################
    # Step 13: Create mesh config if not present
    ###########################################################################
    log "Step 13: Ensuring mesh config exists"

    MESH_CONF="/home/pi/sx-sdmah/conf/US/mesh_halow_open.conf"
    if [ -f "$MESH_CONF" ]; then
        echo "Mesh config already exists at $MESH_CONF"
    else
        mkdir -p "$(dirname "$MESH_CONF")"
        cat > "$MESH_CONF" << 'MESHEOF'
ctrl_interface=/var/run/wpa_supplicant_s1g
user_mpm=1
network={
        ssid="mesh-open-test"
        mode=5
        op_class=4
        channel=28
        key_mgmt=NONE
        beacon_int=100
}
country=US
op_class=4
p2p_disabled=1
MESHEOF
        echo "Created mesh config at $MESH_CONF"
    fi
fi

###############################################################################
# Done
###############################################################################
log "Build complete!"
echo ""
echo "Summary:"
echo "  - Patched kernel installed (if built this run)"
echo "  - wpa_supplicant_s1g built with CONFIG_MESH=y and country code patch"
echo "  - Mesh config at /home/pi/sx-sdmah/conf/US/mesh_halow_open.conf"
echo ""
echo "Next steps:"
echo "  1. Load Morse driver:  cd ~/sx-sdmah && sudo ./load_driver.sh"
echo "  2. Start mesh:         sudo wpa_supplicant_s1g -i wlan0 -c ~/sx-sdmah/conf/US/mesh_halow_open.conf -B"
echo "  3. Add batman:         sudo batctl if add wlan0 && sudo ip link set bat0 up"
echo "  4. Set IP:             sudo ip addr add 192.168.50.X/24 dev bat0"
echo "  5. Test:               iperf3 -c 192.168.50.Y -t 30"
