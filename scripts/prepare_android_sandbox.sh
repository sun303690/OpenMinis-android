#!/usr/bin/env bash
#
# Prepare Android sandbox assets in src/android/app/src/main/assets/:
#   1. Download the Alpine Linux aarch64 minirootfs
#   2. Check that the PRoot binary is present
#
# The PRoot binary (assets/proot-aarch64) is produced by deps/build_proot.sh,
# which must run first. This script used to fall back to downloading a Termux
# proot .deb, but that package version has been rotated out of
# packages.termux.dev (404), so the fallback could only fail.
#
# Usage: ./deps/build_proot.sh && ./scripts/prepare_android_sandbox.sh
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ASSETS_DIR="$PROJECT_ROOT/src/android/app/src/main/assets"

ALPINE_VERSION="3.21"
ALPINE_RELEASE="3.21.3"
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VERSION}/releases/aarch64/alpine-minirootfs-${ALPINE_RELEASE}-aarch64.tar.gz"

mkdir -p "$ASSETS_DIR"

ROOTFS_FILE="$ASSETS_DIR/alpine-minirootfs.tar.gz"
PROOT_FILE="$ASSETS_DIR/proot-aarch64"

# --- Alpine rootfs ---
if [ -f "$ROOTFS_FILE" ]; then
    echo "✓ Alpine rootfs already exists: $ROOTFS_FILE"
else
    echo "Downloading Alpine Linux ${ALPINE_RELEASE} aarch64 minirootfs..."
    curl -fSL -o "$ROOTFS_FILE" "$ALPINE_URL"
    echo "✓ Downloaded: $ROOTFS_FILE ($(du -h "$ROOTFS_FILE" | cut -f1))"
fi

# --- PRoot binary ---
if [ -f "$PROOT_FILE" ]; then
    echo "✓ PRoot binary present: $PROOT_FILE"
else
    echo "Error: $PROOT_FILE is missing." >&2
    echo "       It is built from source by ./deps/build_proot.sh — run that first," >&2
    echo "       then rerun this script." >&2
    exit 1
fi

echo ""
echo "Assets ready in: $ASSETS_DIR"
ls -lh "$ASSETS_DIR"

install_craft_anything() {
    # craft-anything 集成（OpenMinis-craft-anything 方案）
    # CI 里先把 src/build/craft-anything-cli 交叉编译为 aarch64-musl 静态版，
    # 目标路径：assets/craft-anything/craft-anything-cli
    mkdir -p "$ASSETS_DIR/craft-anything"
    if [ -f "$ASSETS_DIR/craft-anything/craft-anything-cli" ]; then
        echo "✓ craft-anything CLI already staged: $ASSETS_DIR/craft-anything/craft-anything-cli"
    else
        echo "✗ craft-anything CLI not staged. Build it first:"
        echo "    cd craft-anything && cargo build --release --target aarch64-unknown-linux-musl"
        echo "    cp target/aarch64-unknown-linux-musl/release/craft-anything-cli \\"
        echo "       $ASSETS_DIR/craft-anything/craft-anything-cli"
        echo "  (CI does this automatically; local builds skip and warn.)"
    fi
}
install_craft_anything
