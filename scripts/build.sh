#!/bin/sh
# Build a minimal static QEMU (x86_64 system emulator) for Android arm64.
#
# Runs inside an aarch64 Alpine container: musl + static glib/pixman give a
# single self-contained binary, which is what Android needs (no /lib musl,
# no ld.so dance) when the app execs it from its private directory.
set -eu

QEMU_VERSION="${QEMU_VERSION:-9.2.3}"
OUT_DIR="${OUT_DIR:-/src/out}"
SRC_DIR="/tmp/qemu-$QEMU_VERSION"

echo "==> QEMU $QEMU_VERSION"

apk add --no-cache \
    build-base meson ninja python3 perl bash flex bison pkgconf \
    glib-dev glib-static gettext-static pixman-dev pixman-static \
    zlib-dev zlib-static pcre2-dev libffi-dev \
    linux-headers diffutils file tar xz curl ca-certificates git dtc-dev

rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
echo "==> fetching source"
curl -fsSL "https://download.qemu.org/qemu-$QEMU_VERSION.tar.xz" -o /tmp/qemu.tar.xz
tar -xJf /tmp/qemu.tar.xz -C "$SRC_DIR" --strip-components=1

cd "$SRC_DIR"

# Keep the feature set small: system emulation only, one target, no UI, no
# network block backends. Anything that needs a library we do not install is
# auto-disabled by configure.
echo "==> configure"
./configure \
    --target-list=x86_64-softmmu \
    --static \
    --disable-docs \
    --disable-guest-agent \
    --disable-gtk \
    --disable-sdl \
    --disable-vnc \
    --disable-spice \
    --disable-opengl \
    --disable-virglrenderer \
    --disable-curl \
    --disable-curses \
    --disable-capstone

echo "==> build"
make -j"$(nproc)" qemu-system-x86_64 qemu-img

echo "==> install"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/bin"
strip qemu-system-x86_64 qemu-img
cp qemu-system-x86_64 qemu-img "$OUT_DIR/bin/"
cp COPYING "$OUT_DIR/COPYING"

{
    echo "qemu_version: $QEMU_VERSION"
    echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "build_host: $(uname -m) alpine $(cat /etc/alpine-release)"
    echo "libc: musl (static)"
    echo "configure: --target-list=x86_64-softmmu --static --disable-docs --disable-guest-agent --disable-gtk --disable-sdl --disable-vnc --disable-spice --disable-opengl --disable-virglrenderer --disable-curl --disable-curses --disable-capstone"
} > "$OUT_DIR/BUILD-INFO"

{ cd "$OUT_DIR" && sha256sum bin/qemu-system-x86_64 bin/qemu-img; } >> "$OUT_DIR/BUILD-INFO"

echo "==> sizes"
du -sh "$OUT_DIR" "$OUT_DIR"/bin/*
cat "$OUT_DIR/BUILD-INFO"

SIZE_KIB=$(du -sk "$OUT_DIR" | cut -f1)
if [ "$SIZE_KIB" -gt 30720 ]; then
    echo "ERROR: package is ${SIZE_KIB} KiB, budget is 30 MiB" >&2
    exit 1
fi
echo "==> OK (${SIZE_KIB} KiB <= 30720 KiB)"
