#!/usr/bin/env python3
# sheng-kvk-rotation-fix.py — binary-patch kylin-virtual-keyboard so a screen
# rotation while the keyboard is HIDDEN still re-applies fresh geometry (fixes
# the stale-size bug that preload-view-enabled=true otherwise causes).
#
# Why a byte patch instead of a source rebuild: the device has no matching Qt5
# dev packages (libxdmcp6 1:1.1.5 installed vs 1:1.1.3 in the repo -> installing
# qtbase5-dev would force a downgrade of the running X11 stack).  The upstream
# one-line source fix is kept at
#   docs/patches/kylin-virtual-keyboard-preload-rotation.patch
# but this NOP patch is equivalent and self-contained.
#
# What it changes (two visibility gates that bail out while the keyboard is
# hidden, leaving a preloaded view frozen at its creation-time size):
#   VirtualKeyboardManager::handleScreensChanged()   virtualkeyboardmanager.cpp:274
#       if (!view_->isVisible()) return;      ->  NOP (always updateGeometry)
#   VirtualKeyboardView::updateGeometry()            virtualkeyboardview.cpp:102
#       if (!isVisible()) return;             ->  NOP (always setGeometry(geometry()))
# After the patch, a rotation emits screensChanged -> handleScreensChanged ->
# updateGeometry -> setGeometry(geometry()), where geometry() reads the LIVE
# QScreen::geometry() (expansiongeometrymanager.cpp:24), so the keyboard tracks
# the new orientation even while hidden.  raiseInputAreaIfNecessary() keeps its
# own isVisible() gate, so nothing is raised while hidden.
#
# Both sites are `bl <isVisible>; and/eor(!!); cmp; b.ne <ret>` -> the b.ne is
# replaced with nop.  Verified against the shipped binary 4.24.0.0-ok0.3
# (build-id 5829369303c450520143950631cc7403b4fd7cef).
#
# Usage: python3 sheng-kvk-rotation-fix.py <rootdir>   (patches <rootdir>/usr/bin/kylin-virtual-keyboard)
import os, struct, sys

# file offset = vaddr - 0x400000 (binary is non-PIE ET_EXEC)
PATCHES = [
    (0x4436c, 0x540007C1, 0xD503201F),  # handleScreensChanged: b.ne 444464 -> nop
    (0x500b4, 0x54000301, 0xD503201F),  # updateGeometry:       b.ne 450114 -> nop
]
NOP = 0xD503201F


def patch(path):
    b = bytearray(open(path, "rb").read())
    changed = 0
    for off, expect, new in PATCHES:
        cur = struct.unpack_from("<I", b, off)[0]
        if cur == new:
            continue  # already patched (idempotent)
        if cur != expect:
            print("  !! %s: offset %#x has %08x, expected %08x — SKIP (different build?)"
                  % (path, off, cur, expect))
            continue
        struct.pack_into("<I", b, off, new)
        changed += 1
    if changed:
        os.rename(path, path + ".sheng-bak")
        open(path, "wb").write(b)
        print("  patched %d gate(s) in %s (backup -> .sheng-bak)" % (changed, path))
    else:
        print("  no change needed in %s" % path)
    return changed


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    p = os.path.join(root, "usr/bin/kylin-virtual-keyboard")
    if not os.path.exists(p):
        print("  !! %s not found — skip kvk rotation patch" % p)
        return 1
    patch(p)


if __name__ == "__main__":
    sys.exit(main())
