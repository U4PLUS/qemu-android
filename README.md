# qemu-android

Minimal **static QEMU x86_64 system emulator** for Android **arm64** devices.

Built for [alpine-term](https://github.com/U4PLUS/alpine-term): the app runs a
real x86_64 Linux guest under TCG (no KVM on third-party Android apps), with a
serial console, so `systemd` and Docker finally work.

* host: Android arm64 / `aarch64-linux-musl`, fully static — one binary, no
  bundled `.so`, no loader tricks, executable straight from the app sandbox
* guest: `x86_64-softmmu` only
* size: the whole `out/` tree targets **≈30 MiB** (a soft goal, hard cap 35 MiB)
* no graphics, no audio, no USB: serial console (`-nographic`) is the interface

## Build

Everything happens in CI on a native arm64 runner, inside Alpine:

```
QEMU_VERSION=9.2.3 sh scripts/build.sh   # inside aarch64 Alpine
```

The same script runs in `.github/workflows/build.yml`; every push produces the
`qemu-aarch64-android` artifact, tags `v*` also publish a release asset.

## Use

The artifact layout is:

```
bin/qemu-system-x86_64
bin/qemu-img
share/qemu/           # pc-bios firmware blobs (SeaBIOS, VGA ROM, linuxboot)
COPYING
BUILD-INFO
```

QEMU must find the firmware, so pass `-L <prefix>/share/qemu` (or install the
tree under the compiled-in datadir):

```
qemu-system-x86_64 -L share/qemu \
  -M pc -cpu max -smp 2 -m 2048 \
  -accel tcg,thread=multi \
  -kernel bzImage -initrd initramfs \
  -append "console=ttyS0 root=/dev/vda rw" \
  -drive if=virtio,file=disk.qcow2,format=qcow2 \
  -netdev user,id=n0,hostfwd=tcp::2222-:22 \
  -device virtio-net-pci,netdev=n0 \
  -nographic
```

Booting an ISO explicitly (`-cdrom ... -boot d`) also works, but needs `-L`.

## License

The build scripts are provided as-is. QEMU itself is GPL-2.0; `COPYING` is
included in every artifact.
