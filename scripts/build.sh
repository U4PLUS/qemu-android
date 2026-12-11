#!/bin/sh
# Build a static QEMU system emulator for Android arm64.
#
# QEMU_TARGET selects the guest architecture: x86_64-softmmu (PC + SeaBIOS) or
# aarch64-softmmu (virt machine, -kernel direct boot, no firmware at all).
#
# Runs inside an aarch64 Alpine container: musl + static glib/pixman give a
# single self-contained binary, which is what Android needs (no /lib musl,
# no ld.so dance) when the app execs it from its private directory.
set -eu

QEMU_VERSION="${QEMU_VERSION:-11.1.4}"
QEMU_TARGET="${QEMU_TARGET:-x86_64-softmmu}"
SYS_ARCH="${QEMU_TARGET%-softmmu}"
SYSTEM_BIN="qemu-system-$SYS_ARCH"
OUT_DIR="${OUT_DIR:-/src/out}"
SRC_DIR="/tmp/qemu-$QEMU_VERSION"

echo "==> QEMU $QEMU_VERSION for $QEMU_TARGET"

apk add --no-cache \
    build-base meson ninja python3 perl bash flex bison pkgconf \
    glib-dev glib-static gettext-static pixman-dev pixman-static \
    zlib-dev zlib-static pcre2-dev libffi-dev \
    bzip2-static util-linux-static \
    linux-headers diffutils file tar xz curl ca-certificates git dtc-dev

# Alpine has no static libfdt package; build it so the final -static link does
# not try to pull in libfdt.so.
echo "==> building static libfdt"
rm -rf /tmp/dtc-1.7.2
curl -fsSL "https://github.com/dgibson/dtc/archive/refs/tags/v1.7.2.tar.gz" -o /tmp/dtc.tar.gz
tar -xzf /tmp/dtc.tar.gz -C /tmp
make -C /tmp/dtc-1.7.2 NO_PYTHON=1 NO_VALGRIND=1 libfdt
cp /tmp/dtc-1.7.2/libfdt/libfdt.a /usr/lib/

# Alpine only ships libslirp as a shared library, so QEMU would silently build
# without user-mode networking (-netdev user) and every VM start would fail
# with "network backend 'user' is not compiled into this binary". Build a
# static libslirp and let meson find it.
echo "==> building static libslirp"
SLIRP_VERSION=4.9.1
rm -rf "/tmp/libslirp-$SLIRP_VERSION"
curl -fsSL "https://gitlab.freedesktop.org/slirp/libslirp/-/archive/v$SLIRP_VERSION/libslirp-v$SLIRP_VERSION.tar.gz" -o /tmp/libslirp.tar.gz
tar -xzf /tmp/libslirp.tar.gz -C /tmp

# Android/Termux has no /etc/resolv.conf at all, so slirp's DNS proxy ends up with
# no upstream nameserver and every lookup inside the guest fails with
# "wget: bad address ..." / "DNS: transient error". Patch libslirp so the app can
# hand the nameservers in through $SLIRP_DNS (comma separated), which is checked
# before the (missing) resolv.conf.
echo "==> patching libslirp for SLIRP_DNS"
python3 - "/tmp/libslirp-v$SLIRP_VERSION/src/slirp.c" <<'PY'
import sys

path = sys.argv[1]
src = open(path).read()
anchor = '    f = fopen(RESOLV_CONF_PATH, "r");'
patch = '''    /* Android/Termux: no /etc/resolv.conf, so take the upstream from the env. */
    {
        const char *env_dns = getenv("SLIRP_DNS");
        if (env_dns && *env_dns) {
            char *dup = strdup(env_dns);
            char *save = NULL;
            char *tok;

            if (!dup)
                return -1;
            for (tok = strtok_r(dup, ",", &save); tok && found <= 3;
                 tok = strtok_r(NULL, ",", &save)) {
                if (!try_and_setdns_server(af, found, 0, tok, pdns_addr,
                                           cached_addr, addrlen, scope_id,
                                           cached_scope_id, cached_time))
                    continue;
                found++;
            }
            free(dup);
            return found ? 0 : -1;
        }
    }

'''
if anchor not in src:
    raise SystemExit("libslirp patch anchor not found")
if "SLIRP_DNS" not in src:
    src = src.replace(anchor, patch + anchor, 1)
    open(path, "w").write(src)
print("libslirp patched")
PY

(
    cd "/tmp/libslirp-v$SLIRP_VERSION"
    meson setup build --buildtype=release --default-library=static --prefix=/usr
    ninja -C build
    ninja -C build install
)
# meson's default prefix is /usr/local, which QEMU's pkg-config search may not
# cover; --prefix=/usr puts both the archive and slirp.pc where it looks.
test -f /usr/lib/libslirp.a

# Alpine's pcre2-static archive is built without -fPIC, which makes the final
# -static link fail with "read-only segment has dynamic relocations". Build a
# PIC static pcre2 for glib instead.
echo "==> building static pcre2 (PIC)"
PCRE2_VERSION=10.45
rm -rf "/tmp/pcre2-$PCRE2_VERSION"
curl -fsSL "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$PCRE2_VERSION/pcre2-$PCRE2_VERSION.tar.gz" -o /tmp/pcre2.tar.gz
tar -xzf /tmp/pcre2.tar.gz -C /tmp
(
    cd "/tmp/pcre2-$PCRE2_VERSION"
    ./configure --disable-shared --enable-static --with-pic --prefix=/usr
    make -j"$(nproc)"
    make install
)
test -f /usr/lib/libpcre2-8.a

rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
echo "==> fetching source"
curl -fsSL "https://download.qemu.org/qemu-$QEMU_VERSION.tar.xz" -o /tmp/qemu.tar.xz
tar -xJf /tmp/qemu.tar.xz -C "$SRC_DIR" --strip-components=1

cd "$SRC_DIR"

# Diagnostic: a static library whose objects are not built with -fPIC makes the
# final "-static" link die with "read-only segment has dynamic relocations".
# Probe each candidate so the log names the offender instead of failing late.
echo "==> static link probe"
printf 'int main(void){return 0;}\n' > /tmp/probe.c
for lib in /usr/lib/libglib-2.0.a /usr/lib/libintl.a /usr/lib/libpcre2-8.a \
           /usr/lib/libpixman-1.a /usr/lib/libz.a /usr/lib/libbz2.a \
           /usr/lib/libslirp.a /usr/lib/libfdt.a; do
    [ -f "$lib" ] || continue
    if cc -static -o /tmp/probe /tmp/probe.c "$lib" -lm -pthread -lpthread 2>/tmp/probe.err; then
        echo "  ok    $lib"
    else
        echo "  FAIL  $lib: $(tail -1 /tmp/probe.err)"
    fi
done
rm -f /tmp/probe /tmp/probe.c /tmp/probe.err

# Trim only what this app cannot use (GUI front-ends, docs, disassembler in the
# monitor, libcurl/tpm) instead of cutting device models: a stripped-down build
# is what made the 9.2.3 package fragile in the first place. Everything else
# stays at QEMU's defaults so PC machines, storage and networking behave exactly
# like upstream.
echo "==> configure"
./configure \
    --target-list="$QEMU_TARGET" \
    --static \
    --disable-pie \
    --enable-slirp \
    --disable-docs \
    --disable-guest-agent \
    --disable-gtk \
    --disable-sdl \
    --disable-vnc \
    --disable-spice \
    --disable-curses \
    --disable-capstone \
    --disable-curl \
    --disable-tpm \
    --disable-werror

echo "==> build"
make -j"$(nproc)" "$SYSTEM_BIN" qemu-img

echo "==> install"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/bin"
strip "build/$SYSTEM_BIN" build/qemu-img
cp "build/$SYSTEM_BIN" build/qemu-img "$OUT_DIR/bin/"
cp COPYING "$OUT_DIR/COPYING"

# Option ROMs. The x86_64 package needs SeaBIOS and the VGA ROMs to start a PC
# machine; the aarch64 package boots -M virt with -kernel and needs none of
# that, but virtio-net-pci still asks for efi-virtio.rom (its PXE option ROM)
# even when nothing network-boots, so those blobs have to travel as well.
#
# The release tarball ships them prebuilt in pc-bios/ (build/pc-bios is an
# empty meson artefact and must not be preferred).
BIOS_SRC=""
if [ "$SYS_ARCH" = x86_64 ]; then
    for d in "$SRC_DIR/pc-bios" build/pc-bios; do
        if [ -e "$d/bios-256k.bin" ]; then BIOS_SRC="$d"; break; fi
    done
else
    for d in "$SRC_DIR/pc-bios" build/pc-bios; do
        if [ -e "$d/efi-virtio.rom" ]; then BIOS_SRC="$d"; break; fi
    done
fi
if [ -z "$BIOS_SRC" ]; then
    echo "ERROR: no pc-bios directory found in $SRC_DIR/pc-bios or build/pc-bios" >&2
    exit 1
fi
echo "==> firmware from $BIOS_SRC"
mkdir -p "$OUT_DIR/share/qemu"
if [ "$SYS_ARCH" = x86_64 ]; then
    for f in bios-256k.bin bios.bin vgabios-stdvga.bin vgabios.bin vgabios-virtio.bin \
             vgabios-cirrus.bin vgabios-qxl.bin vgabios-vmware.bin vgabios-bochs-display.bin \
             linuxboot.bin linuxboot_dma.bin multiboot.bin multiboot_dma.bin pvh.bin \
             kvmvapic.bin sgabios.bin \
             efi-e1000.rom efi-e1000e.rom efi-rtl8139.rom efi-virtio.rom efi-vmxnet3.rom; do
        [ -e "$BIOS_SRC/$f" ] && cp -a "$BIOS_SRC/$f" "$OUT_DIR/share/qemu/"
    done
else
    for f in efi-e1000.rom efi-e1000e.rom efi-rtl8139.rom efi-virtio.rom efi-vmxnet3.rom; do
        [ -e "$BIOS_SRC/$f" ] && cp -a "$BIOS_SRC/$f" "$OUT_DIR/share/qemu/"
    done
fi
ls -l "$OUT_DIR/share/qemu/"

{
    echo "qemu_version: $QEMU_VERSION"
    echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "build_host: $(uname -m) alpine $(cat /etc/alpine-release)"
    echo "libc: musl (static)"
    echo "target: $QEMU_TARGET"
    echo "configure: --target-list=$QEMU_TARGET --static --disable-pie --enable-slirp --disable-docs --disable-guest-agent --disable-gtk --disable-sdl --disable-vnc --disable-spice --disable-curses --disable-capstone --disable-curl --disable-tpm --disable-werror"
} > "$OUT_DIR/BUILD-INFO"

{ cd "$OUT_DIR" && sha256sum "bin/$SYSTEM_BIN" bin/qemu-img; } >> "$OUT_DIR/BUILD-INFO"

echo "==> sizes"
du -sh "$OUT_DIR" "$OUT_DIR"/bin/*
cat "$OUT_DIR/BUILD-INFO"

SIZE_KIB=$(du -sk "$OUT_DIR" | cut -f1)
# A full-featured build is bigger than the old stripped one; that is a trade the
# project accepts so the emulator behaves like upstream QEMU.
if [ "$SIZE_KIB" -gt 49152 ]; then
    echo "ERROR: package is ${SIZE_KIB} KiB, hard limit is 48 MiB" >&2
    exit 1
fi
if [ "$SIZE_KIB" -gt 40960 ]; then
    echo "WARNING: package is ${SIZE_KIB} KiB, above the 40 MiB goal" >&2
else
    echo "==> OK (${SIZE_KIB} KiB <= 40960 KiB)"
fi
