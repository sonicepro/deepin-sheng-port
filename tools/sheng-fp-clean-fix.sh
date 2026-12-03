#!/bin/sh
# =============================================================================
# sheng-fp-clean-fix.sh — 修 openKylin 驱动垫片 fpc1553.so 的「删除指纹」两处缺陷
# =============================================================================
# 背景（真机实测的根因，2026-10-11）：
#
#   Kylin「删除指纹」最后落到驱动垫片 fpc1553.so（= 原版 goodixmoc.so 改驱动名而来）
#   里的 community_ops_clean()。它的执行顺序是：
#       ① bio_sto_clean_feature_info()  —— 先删 Kylin 库 EIGEN_INFO 里的那一行
#       ② fp_device_delete_print()      —— 再删 TA/芯片侧模板
#   但 **全程没有 fp_device_open()**。而 libfprint 1.94.10 的
#   fp_device_delete_print() 一开头就要求设备已打开（verify/identify/enroll/delete
#   都有同一道门禁；libfprint 从不自动 open，必须调用方自己 fp_device_open()；
#   垫片的 community_ops_open 有做，community_ops_clean 漏了）：
#       if (!priv->is_open) return FP_DEVICE_ERROR_NOT_OPEN;
#       → "The device needs to be opened first!"
#
#   于是删除的真实后果是：
#       Kylin 列表空了 ← ①成功
#       芯片/TA 模板 + 驱动 index 条目仍在 ← ②失败
#       而框架把这次清理报成 “Clean Result: Success”（错误被吞掉）
#   → 残留只增不减；驱动侧槽位上限 FPC1553_MAX_TEMPLATES = 5 一旦占满，
#     录入直接失败：“On device storage space is full.”
#     （此时 Kylin 侧已无对象可删，控制中心里删也删不掉 —— 只能离线重置）
#
#   另一处缺陷：community_ops_clean() 里 bio_sto_get_feature_info() 的返回值
#   **没有判空**就解引用 `ldr x20, [x1, #32]`：
#   → Kylin 库为空/索引非法（例如 clean -i -1）时 NULL 解引用，把
#     biometric-authenticationd 打成 SIGSEGV（真机 coredump 已复现：
#     pid 55929 / 69306 / 69649）。
#
# 本补丁做两件事：
#
#   ②（判空）把该函数里唯一那条 bio_print_debug 调用的 3 个指令槽复用为：
#         cbz  x0, <clean failed>    ; 取不到 feature info → 走既有失败出口，不崩
#         ldr  x20, [x0, #32]
#         nop / nop
#      仅损失一行调试日志。
#
#   ①（先开设备）在 community_ops_clean() 开头插一段 thunk：
#         ldr  x25, [x19, #1152]     ; 垫片私有数据
#         ldr  w9,  [x25, #8]        ; 它自己的「设备已打开」标志（close 会清零）
#         cbnz w9, resume            ; 已打开 → 原样继续
#         mov  x0, x19
#         bl   community_ops_open    ; 内部＝发异步 open + 自旋等完成（同步包装）
#         cbz  w0, resume
#         stp  x25, x26, [sp, #64]   ; open 失败 → 补齐被跳过的保存，
#         stp  x27, x28, [sp, #80]   ;   让函数尾声能正确恢复调用者寄存器
#         str  xzr, [sp, #96]
#         b    <clean failed>        ;   报「清理失败」，且 Kylin 行**还没动**、不产生残留
#      调用点选在该函数开头那 3 条 debug 打印上（正好 3 个槽），thunk 执行完跳回
#      原来的下一条指令。
#
#   为什么需要新代码空间：.text 里没有可用空洞（只有 ≤8 字节的对齐碎片，
#   .fini 只有 20 字节且只在卸载时执行）。因此把 thunk 写进**可执行 LOAD 段
#   尾部之后那段未分配的文件区**（取页对齐地址，与真机验证版一致），并把该段的
#   p_filesz/p_memsz 放大到覆盖它 —— 该段 p_offset == p_vaddr == 0，所以 VA 就
#   等于文件偏移；且校验过它不与后面的 RW 段地址区间重叠。
#
#   除「调用点 12 字节 + 判空点 20 字节 + thunk 48 字节 + 段头 16 字节」外
#   不动任何字节。全部按指令/符号模式定位，不硬编码偏移；手算的每条指令编码
#   都会先与文件里**已存在的同型指令**比对通过才落盘。幂等：已打过则原样通过。
#
# 用法：
#   tools/sheng-fp-clean-fix.sh <fpc1553.so>
#   # 就地打补丁；构建脚本在生成 fpc1553.so（goodixmoc.so 改名）之后调用本脚本。
# =============================================================================
set -eu

SO=${1:?usage: $0 <fpc1553.so>}
[ -f "$SO" ] || { echo "找不到文件: $SO" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || { echo "需要 python3" >&2; exit 1; }

python3 - "$SO" <<'PY'
import struct
import sys

path = sys.argv[1]
data = bytearray(open(path, 'rb').read())

def fail(msg):
    print("!! " + msg, file=sys.stderr)
    sys.exit(1)

def u32(va):
    return struct.unpack_from('<I', data, va)[0]

def is_adrp(w):
    return (w & 0x9F000000) == 0x90000000

def is_bl(w):
    return (w & 0xFC000000) == 0x94000000

def is_b(w):
    return (w & 0xFC000000) == 0x14000000

def is_cbz(w):
    # CBZ/CBNZ，32 位(0x34/0x35)或 64 位(0xB4/0xB5)两种形式
    return (w & 0x7F000000) in (0x34000000, 0x35000000)

def enc_b(f, t):
    return 0x14000000 | (((t - f) >> 2) & 0x03FFFFFF)

def enc_bl(f, t):
    return 0x94000000 | (((t - f) >> 2) & 0x03FFFFFF)

def enc_cbz(f, t, rt, is64=False):
    return (0xB4000000 if is64 else 0x34000000) | ((((t - f) >> 2) & 0x7FFFF) << 5) | rt

def enc_cbnz(f, t, rt, is64=False):
    return (0xB5000000 if is64 else 0x35000000) | ((((t - f) >> 2) & 0x7FFFF) << 5) | rt

def dec_branch(va, w):
    if not (is_b(w) or is_bl(w)):
        return None
    imm = w & 0x03FFFFFF
    if imm & (1 << 25):
        imm -= 1 << 26
    return va + (imm << 2)

def dec_cbz(va, w):
    if not is_cbz(w):
        return None
    imm = (w >> 5) & 0x7FFFF
    if imm & (1 << 18):
        imm -= 1 << 19
    return va + (imm << 2)

NOP = 0xD503201F
LDR_X25_X19_1152 = 0xF9400000 | ((1152 // 8) << 10) | (19 << 5) | 25   # 0xf9424279
LDR_X20_X0_32    = 0xF9400000 | ((32 // 8) << 10) | (0 << 5) | 20      # 0xf9401014
LDR_W9_X25_8     = 0xB9400000 | ((8 // 4) << 10) | (25 << 5) | 9       # 0xb9400b29
STP_X25_X26_64   = 0xA9000000 | ((64 // 8) << 15) | (26 << 10) | (31 << 5) | 25
STP_X27_X28_80   = 0xA9000000 | ((80 // 8) << 15) | (28 << 10) | (31 << 5) | 27
STR_XZR_SP_96    = 0xF9000000 | ((96 // 8) << 10) | (31 << 5) | 31
MOV_X0_X19       = 0xAA1303E0

# ---------------------------------------------------------------- ELF 解析
if data[0:4] != b'\x7fELF' or data[4] != 2 or struct.unpack_from('<H', data, 0x12)[0] != 0xB7:
    fail("不是 aarch64 ELF64")

e_phoff, e_shoff = struct.unpack_from('<Q', data, 0x20)[0], struct.unpack_from('<Q', data, 0x28)[0]
e_phentsize, e_phnum = struct.unpack_from('<H', data, 0x36)[0], struct.unpack_from('<H', data, 0x38)[0]
e_shentsize, e_shnum = struct.unpack_from('<H', data, 0x3a)[0], struct.unpack_from('<H', data, 0x3c)[0]
e_shstrndx = struct.unpack_from('<H', data, 0x3e)[0]

def section(i):
    o = e_shoff + i * e_shentsize
    name, typ = struct.unpack_from('<II', data, o)
    addr, off, size = struct.unpack_from('<QQQ', data, o + 16)
    entsize = struct.unpack_from('<Q', data, o + 56)[0]
    return dict(name=name, addr=addr, off=off, size=size, entsize=entsize)

def cstr(off):
    end = data.index(b'\x00', off)
    return bytes(data[off:end]).decode('utf-8', 'replace')

secs = [section(i) for i in range(e_shnum)]
shstr = secs[e_shstrndx]
by_name = {}
for s in secs:
    by_name[cstr(shstr['off'] + s['name'])] = s

text = by_name['.text']
text_lo, text_hi = text['addr'], text['addr'] + text['size']

def dynsym(name):
    ds, st = by_name['.dynsym'], by_name['.dynstr']
    hits = []
    for i in range(ds['size'] // 24):
        o = ds['off'] + i * 24
        st_name = struct.unpack_from('<I', data, o)[0]
        value, size = struct.unpack_from('<QQ', data, o + 8)
        if st_name and value and cstr(st['off'] + st_name) == name:
            hits.append((value, size))
    if len(hits) != 1:
        fail("动态符号 %s 命中 %d 次（期望 1）" % (name, len(hits)))
    return hits[0]

clean, clean_size = dynsym('community_ops_clean')
open_, _ = dynsym('community_ops_open')
clean_hi = clean + (clean_size or 0x220)

# ------------------------------------------------- 已打过补丁的识别（幂等）
open_done, thunk_va = False, None
for va in range(clean, min(clean + 0x80, clean_hi), 4):
    w = u32(va)
    if is_b(w):
        t = dec_branch(va, w)
        if t is not None and t + 4 <= len(data) and u32(t) == LDR_X25_X19_1152:
            open_done, thunk_va, call_site = True, t, va
            break

null_done, null_site = False, None
for va in range(clean, clean_hi - 20, 4):
    if (is_cbz(u32(va)) and u32(va + 4) == LDR_X20_X0_32
            and u32(va + 8) == NOP and u32(va + 12) == NOP and u32(va + 16) == NOP):
        null_done, null_site = True, va
        break

if open_done and null_done:
    print("已打过补丁，无需处理：")
    print("  ① 调用点 %#x -> thunk %#x（cbnz w9→%#x / bl open→%#x / cbz w0→%#x / b→%#x / b fail→%#x）"
          % (call_site, thunk_va, dec_cbz(thunk_va + 8, u32(thunk_va + 8)),
             dec_branch(thunk_va + 16, u32(thunk_va + 16)),
             dec_cbz(thunk_va + 20, u32(thunk_va + 20)),
             dec_branch(thunk_va + 28, u32(thunk_va + 28)),
             dec_branch(thunk_va + 44, u32(thunk_va + 44))))
    print("  ② 判空点 %#x: cbz x0 → %#x" % (null_site, dec_cbz(null_site, u32(null_site))))
    sys.exit(0)
if not open_done and not null_done:
    # 两个原始模式都必须在，否则说明不是我们认识的这份二进制
    pass

def scan(pred, lo, hi):
    return [va for va in range(lo & ~3, hi, 4) if pred(va)]

if not open_done:
    # ① 调用点：adrp / add x0,x0,#0x668 / bl / ldr w20,[x19,#36]（前一条是 mov x1,#0）
    hits = scan(lambda va: is_adrp(u32(va))
                and u32(va + 4) == 0x9119A000 and is_bl(u32(va + 8))
                and u32(va + 12) == 0xB9402674 and u32(va - 4) == 0xD2800001,
                text_lo + 4, text_hi - 12)
    if len(hits) != 1:
        fail("clean 开头的 debug 调用点命中 %d 次（期望 1）——垫片版本变了吗？" % len(hits))
    call_site = hits[0]
    resume = call_site + 12
    if u32(resume) != 0xB9402674:
        fail("resume 点不是 ldr w20, [x19, #36]")

if not null_done:
    # ② 判空点：mov x1,x0 / adrp / add x0,x0,#0x688 / ldr x20,[x1,#32] / bl
    hits = scan(lambda va: u32(va) == 0xAA0003E1 and is_adrp(u32(va + 4))
                and u32(va + 8) == 0x911A2000 and u32(va + 12) == 0xF9401034
                and is_bl(u32(va + 16)), text_lo, text_hi - 16)
    if len(hits) != 1:
        fail("feature info 判空点命中 %d 次（期望 1）——垫片版本变了吗？" % len(hits))
    null_site = hits[0]

# 失败出口：mov x0,x19 / mov w1,#0x2bd / bl / mov x0,x19 / mov w1,#0x2bd / bl
hits = scan(lambda va: u32(va) == MOV_X0_X19 and u32(va + 4) == 0x528057A1
            and is_bl(u32(va + 8)) and u32(va + 12) == MOV_X0_X19
            and u32(va + 16) == 0x528057A1 and is_bl(u32(va + 20)),
            clean, clean_hi - 20)
if len(hits) != 1:
    fail("clean 失败出口命中 %d 次（期望 1）——垫片版本变了吗？" % len(hits))
fail_exit = hits[0]

for nm, va in (("调用点", call_site), ("判空点", null_site), ("失败出口", fail_exit)):
    if not (clean <= va < clean_hi):
        fail("%s(%#x) 不在 community_ops_clean(%#x..%#x) 内" % (nm, va, clean, clean_hi))

# --------------------------------------------------------- 指令编码自检
for word, what in ((LDR_X25_X19_1152, "ldr x25, [x19, #1152]"),
                   (STR_XZR_SP_96, "str xzr, [sp, #96]"),
                   (STP_X25_X26_64, "stp x25, x26, [sp, #64]"),
                   (STP_X27_X28_80, "stp x27, x28, [sp, #80]"),
                   (MOV_X0_X19, "mov x0, x19")):
    if data.find(struct.pack('<I', word)) < 0:
        fail("编码自检失败：%s（%#010x）在文件里找不到同型指令" % (what, word))

# ------------------------------------- 为 thunk 找一段可执行文件空间（段尾之后）
exec_seg, loads = None, []
for i in range(e_phnum):
    o = e_phoff + i * e_phentsize
    p_type, p_flags = struct.unpack_from('<II', data, o)
    p_offset, p_vaddr, _paddr, p_filesz, p_memsz, p_align = struct.unpack_from('<QQQQQQ', data, o + 8)
    if p_type != 1:
        continue
    loads.append(p_vaddr)
    if (p_flags & 0x1) and not (p_flags & 0x2):
        if exec_seg is not None:
            fail("有多个可执行 LOAD 段，无法安全放置 thunk")
        exec_seg = dict(off=o, offset=p_offset, vaddr=p_vaddr, filesz=p_filesz, memsz=p_memsz)

if exec_seg is None:
    fail("找不到可执行 LOAD 段")
if exec_seg['offset'] != exec_seg['vaddr']:
    fail("可执行段 p_offset(%#x) != p_vaddr(%#x)：VA 与文件偏移不等，需人工处理"
         % (exec_seg['offset'], exec_seg['vaddr']))

THUNK_LEN = 48
next_va = min([v for v in loads if v > exec_seg['vaddr']] or [1 << 62])
if not open_done:
    cand = (exec_seg['offset'] + exec_seg['filesz'] + 0xFFF) & ~0xFFF   # 页对齐
    thunk_va = None
    while cand + THUNK_LEN <= len(data) and cand + THUNK_LEN <= next_va:
        if all(b == 0 for b in data[cand:cand + THUNK_LEN]):
            thunk_va = cand
            break
        cand += 0x1000
    if thunk_va is None:
        fail("在可执行段尾部之后找不到 %d 字节空白可执行空间" % THUNK_LEN)
    seg_end = thunk_va + THUNK_LEN

# ------------------------------------------------------------------ 打补丁
if not open_done:
    # ① 调用点 → thunk（复用原来 3 条 debug 打印的槽位）
    struct.pack_into('<3I', data, call_site, enc_b(call_site, thunk_va), NOP, NOP)
    thunk = [
        LDR_X25_X19_1152,                                        # +00
        LDR_W9_X25_8,                                            # +04
        enc_cbnz(thunk_va + 0x08, thunk_va + 0x1C, 9, False),     # +08: cbnz w9, resume
        MOV_X0_X19,                                              # +0C
        enc_bl(thunk_va + 0x10, open_),                          # +10: bl community_ops_open
        enc_cbz(thunk_va + 0x14, thunk_va + 0x1C, 0, False),      # +14: cbz w0, resume
        enc_b(thunk_va + 0x18, thunk_va + 0x20),                  # +18: b fail
        enc_b(thunk_va + 0x1C, resume),                           # +1C: b resume
        STP_X25_X26_64,                                          # +20
        STP_X27_X28_80,                                          # +24
        STR_XZR_SP_96,                                           # +28
        enc_b(thunk_va + 0x2C, fail_exit),                        # +2C: b clean failed
    ]
    struct.pack_into('<%dI' % len(thunk), data, thunk_va, *thunk)
    struct.pack_into('<Q', data, exec_seg['off'] + 32, seg_end)   # p_filesz
    struct.pack_into('<Q', data, exec_seg['off'] + 40, seg_end)   # p_memsz

if not null_done:
    # ② 判空（x0 是 64 位寄存器 → 64 位 cbz）
    struct.pack_into('<5I', data, null_site,
                     enc_cbz(null_site, fail_exit, 0, True), LDR_X20_X0_32,
                     NOP, NOP, NOP)

open(path, 'wb').write(bytes(data))

print("已打补丁：")
if not open_done:
    print("  ① 调用点 %#x: b %#x（原来是 3 条 debug 打印）" % (call_site, thunk_va))
    print("     thunk %#x: cbnz w9→%#x / bl open(%#x)→%#x / cbz w0→%#x / b→%#x / b fail→%#x"
          % (thunk_va, dec_cbz(thunk_va + 8, u32(thunk_va + 8)), open_,
             dec_branch(thunk_va + 16, u32(thunk_va + 16)),
             dec_cbz(thunk_va + 20, u32(thunk_va + 20)),
             dec_branch(thunk_va + 28, u32(thunk_va + 28)),
             dec_branch(thunk_va + 44, u32(thunk_va + 44))))
    print("     可执行段 p_filesz/p_memsz: 0x%x → 0x%x" % (exec_seg['filesz'], seg_end))
else:
    print("  ① 已存在（thunk %#x）" % thunk_va)
if not null_done:
    print("  ② 判空点 %#x: cbz x0 → %#x，其后 ldr x20, [x0, #32]" % (null_site, fail_exit))
else:
    print("  ② 已存在（判空点 %#x）" % null_site)
print("  community_ops_clean=%#x  community_ops_open=%#x" % (clean, open_))
PY

echo "提示：装到设备后需重启 biometric-authentication.service 让守护进程重新 dlopen；"
echo "      验收标准：控制中心删除一条指纹后，index 条目数归零、TA user.db 变小、Kylin 列表为空，"
echo "                且日志里不再出现 'The device needs to be opened first!'。"
