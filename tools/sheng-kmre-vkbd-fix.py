#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# sheng-kmre-vkbd-fix.py
# ---------------------------------------------------------------------------
# sheng / openKylin 3.0：修 kmre 屏幕键盘「只能输入中文，字母/数字/符号/删除无效」。
#
# 根因（gdb 逐跳实测）：屏幕键盘 = kylin-virtual-keyboard → fcitx5 的
#   DBus 虚拟键盘后端 ProcessKeyEvent → 输入法引擎 → fcitx5 经 DBus/portal 前端用
#   ForwardKey 信号转发。该信号只有 (keysym, 修饰键, isRelease)，**不带键码**；
#   fcitx5-qt 插件据此注入 QKeyEvent 时 nativeScanCode=0。kylin-kmre-window 的
#   DisplayWidget::eventFilter 用 QKeyEvent::nativeScanCode()（偏移 44）去转键码
#   → 0 查表无果 → 键被丢。物理键盘 nativeScanCode=真实 XKB 键码所以正常；中文走
#   commitString 文本通道所以正常。
#
# 修法：在 DisplayWidget::eventFilter 读 nativeScanCode 的那行（vaddr 0x4c3b84，
#   指令 `ldr w24,[x19,#44]` = 0xB9402E78）改 `bl <trampoline>`。trampoline 里：
#   若 nativeScanCode==0，用 XKeysymToKeycode(display, nativeVirtualKey=keysym)
#   反查 XKB 键码（evdev+8，与物理键 nativeScanCode 同源）；否则原样返回。
#   kmre-window 已 import XOpenDisplay/XKeysymToKeycode/XCloseDisplay（XTest 路径
#   在用），故无需引入新符号。
#
# 关键坑（务必保留）：
#   1) 别把要跨 `bl` 用的值放 x16/x17 —— AArch64 PLT 存根会 clobber x16/x17，
#      导致 XCloseDisplay(垃圾指针) segfault → kmre-window 闪退。跨调用用栈/callee-saved。
#   2) ldr/str 后/前索引的 imm 编码易错；这里全用 stp/ldp 对（16 字节、栈对齐）。
#
# 用法:
#   sheng-kmre-vkbd-fix.py [ROOTFS_DIR]     # 默认 "/"（实机）
#   （ROOTFS_DIR = 构建时解出的 rootfs 路径；脚本会找 ROOTFS_DIR/opt/system/bin/kylin-kmre-window）
#
# 幂等，可反复跑。若二进制版本变了（caller 字节不匹配）则跳过并告警。
# ---------------------------------------------------------------------------
import struct, sys, os, shutil

ROOT = sys.argv[1] if len(sys.argv) > 1 else "/"
BIN = os.path.join(ROOT.rstrip("/"), "opt/system/bin/kylin-kmre-window")
if not os.path.exists(BIN):
    print("sheng-kmre-vkbd-fix: 未找到 %s，跳过（镜像里没有 kmre-window？）" % BIN)
    sys.exit(0)

data = bytearray(open(BIN, "rb").read())

BASE = 0x400000  # ET_EXEC，R-X 段 file offset 0 <-> vaddr 0x400000
def v2o(va): return va - BASE

CALLER_VA = 0x4c3b84
CALLER_OFF = v2o(CALLER_VA)

# PLT 地址（本 kmre 版本固定；若版本变了 caller 字节也会不匹配 → 会跳过）
XOPEN  = 0x49a8a0   # XOpenDisplay@plt
XK2KC  = 0x49b700   # XKeysymToKeycode@plt
XCLOSE = 0x4a06b0   # XCloseDisplay@plt

# ---- 幂等检查：caller 应为 ldr w24,[x19,#44] = 0xB9402E78（小端 78 2e 40 b9）----
caller = bytes(data[CALLER_OFF:CALLER_OFF + 4])
if caller == bytes.fromhex("782e40b9"):
    pass  # 需要补丁
elif caller[3] == 0x97:  # 已是 bl（已补丁）
    print("sheng-kmre-vkbd-fix: 已补丁（caller 已是 bl），跳过")
    sys.exit(0)
else:
    print("sheng-kmre-vkbd-fix: 警告：caller @0x%x 字节不匹配（%s），kmre 版本可能不同，跳过" % (CALLER_VA, caller.hex()))
    sys.exit(0)

# ---- 找空闲空间：R-X 段里 ≥64 字节的 nop 或 0x00 连续区 ----
rxs = 0x282b67  # R-X 段 file 大小（本版本固定）
def find_free(need):
    # 优先 nop 跑（肯定是代码对齐填充）
    i = 0
    nop = b'\x1f\x20\x03\xd5'
    while i < rxs - 4:
        if data[i:i+4] == nop:
            j = i
            while j < rxs - 4 and data[j:j+4] == nop:
                j += 4
            if j - i >= need:
                return i
            i = j
        else:
            i += 4
    # 其次 0x00 跑（对齐填充）
    i = 0
    while i < rxs:
        if data[i] == 0:
            j = i
            while j < rxs and data[j] == 0:
                j += 1
            if j - i >= need:
                return i
            i = j
        else:
            i += 1
    return None

TRAMP_OFF = find_free(64)
if TRAMP_OFF is None:
    print("sheng-kmre-vkbd-fix: 警告：找不到 ≥64 字节空闲空间，跳过")
    sys.exit(0)
TRAMP_VA = BASE + TRAMP_OFF

def bl(pc, target):
    off = (target - pc) >> 2
    assert -2**25 <= off < 2**25, "bl out of range"
    return 0x94000000 | (off & 0x3FFFFFF)

def cbnz(rt, pc, target):
    off = (target - pc) >> 2
    return 0x35000000 | ((off & 0x7FFFF) << 5) | rt

def cbz(rt, pc, target):
    off = (target - pc) >> 2
    return 0xB4000000 | ((off & 0x7FFFF) << 5) | rt

t = TRAMP_VA
words = [
    (0,  0xA9BF7BFD),              # stp x29,x30,[sp,#-16]!
    (4,  0xB9402E78),              # ldr w24,[x19,#44]  nativeScanCode
    (8,  cbnz(24, t+8, t+56)),     # cbnz w24 -> .done@56
    (12, 0xA9BF07E0),              # stp x0,x1,[sp,#-16]!  (保 x1=nativeModifiers)
    (16, 0xD2800000),              # mov x0,#0
    (20, bl(t+20, XOPEN)),         # bl XOpenDisplay
    (24, cbz(0, t+24, t+52)),      # cbz x0 -> .restore@52
    (28, 0xA9BF7FE0),              # stp x0,xzr,[sp,#-16]!  (Display* 存栈，勿用 x16)
    (32, 0xB9403261),              # ldr w1,[x19,#48]  keysym
    (36, bl(t+36, XK2KC)),         # bl XKeysymToKeycode (x0=Display*, x1=keysym)
    (40, 0x2A0003F8),              # mov w24,w0
    (44, 0xA8C17FE0),              # ldp x0,xzr,[sp],#16  (取回 Display*)
    (48, bl(t+48, XCLOSE)),        # bl XCloseDisplay
    (52, 0xA8C107E0),              # .restore: ldp x0,x1,[sp],#16
    (56, 0xA8C17BFD),              # .done: ldp x29,x30,[sp],#16
    (60, 0xD65F03C0),              # ret
]

# ---- 备份 + 写 trampoline + patch caller ----
bak = BIN + ".vkbd.orig"
if not os.path.exists(bak):
    shutil.copy2(BIN, bak)

for off, w in words:
    data[TRAMP_OFF + off : TRAMP_OFF + off + 4] = struct.pack("<I", w)

data[CALLER_OFF:CALLER_OFF + 4] = struct.pack("<I", bl(CALLER_VA, TRAMP_VA))

open(BIN, "wb").write(data)
print("sheng-kmre-vkbd-fix: 已补丁 caller@0x%x -> bl 0x%x（trampoline 64B，空闲区@file 0x%x）" % (CALLER_VA, TRAMP_VA, TRAMP_OFF))
print("sheng-kmre-vkbd-fix: 备份在 %s" % bak)
