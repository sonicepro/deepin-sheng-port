#!/bin/bash
# Build ashmem_linux.ko for the sheng (sm8550) kernel, matching the RUNNING
# kernel's vermagic exactly. Run ON the device as root.
#
# Usage: sheng-ashmem-build.sh [kernel_src_dir]   (default /root/sm8550)
#
# Requires: a configured kernel source tree for the running kernel. If you only
# have /boot/config-<ver> + fresh upstream sources, set the version stub as in
# the virt_wifi recipe (scripts/setlocalversion) so include/config/kernel.release
# equals `uname -r`.
set -e

KSRC="${1:-/root/sm8550}"
DIR="$(cd "$(dirname "$0")" && pwd)"
PAYLOAD="$DIR/../ashmem_payload"

[ -d "$KSRC" ]        || { echo "no kernel tree at $KSRC" >&2; exit 1; }
[ -f "$PAYLOAD/ashmem.c" ] || { echo "no ashmem source in $PAYLOAD" >&2; exit 1; }

BIN="$(mktemp -d)"
trap 'rm -rf "$BIN"' EXIT
cp -f "$PAYLOAD/ashmem.c" "$PAYLOAD/ashmem.h" "$BIN/"
mkdir -p "$BIN/uapi"
cp -f "$PAYLOAD/uapi/ashmem.h" "$BIN/uapi/"
cat > "$BIN/Makefile" <<'EOF'
obj-m := ashmem_linux.o
ashmem_linux-y := ashmem.o
ccflags-y += -I$(src)
EOF

# Make the tree report exactly the running kernel's release (vermagic).
if [ "$(cat "$KSRC/include/config/kernel.release" 2>/dev/null)" != "$(uname -r)" ]; then
    echo ">> aligning kernelrelease to $(uname -r)"
    [ -f "$KSRC/.config" ] || cp "/boot/config-$(uname -r)" "$KSRC/.config"
    printf '#!/bin/sh\nprintf "%%s" "%s"\n' "$(uname -r)" > "$KSRC/scripts/setlocalversion"
    chmod +x "$KSRC/scripts/setlocalversion"
    make -C "$KSRC" -j"$(nproc)" olddefconfig >/dev/null
fi

make -C "$KSRC" -j"$(nproc)" modules_prepare >/dev/null 2>&1 || true
make -C "$KSRC" -j"$(nproc)" KBUILD_MODPOST_WARN=1 M="$BIN" modules

cp -f "$BIN/ashmem_linux.ko" "$PAYLOAD/ashmem_linux.ko"
echo ">> built $PAYLOAD/ashmem_linux.ko"
modinfo "$PAYLOAD/ashmem_linux.ko" | grep -E '^name|^vermagic|^depends'
echo ">> want vermagic: $(uname -r)"
