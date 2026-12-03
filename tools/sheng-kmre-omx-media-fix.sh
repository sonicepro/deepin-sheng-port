#!/bin/bash
# -*- coding: utf-8 -*-
# sheng-kmre-omx-media-fix
# ---------------------------------------------------------------------------
# sheng / openKylin 3.0：修 kmre 安卓侧「媒体 app 无响应 / 起来就崩」。
#
# 实机现象（bilibili 9.15.0 为样本）：
#   - 早期：点开就「哔哩哔哩没有响应」（ANR，Input dispatching timed out 5s）；
#   - 只修第一层之后：变成起来 ~20s 就闪退、再自动重启，循环（native SIGSEGV）。
#
# 根因（两层，都源自「这台机器上 Android 的 32 位媒体栈跑不了」）：
#
#   0) 底座：SM8550 的核对 AArch32 EL0 无支持 → 所有 ELF32 安卓二进制
#      `exec format error`（内核 CONFIG_COMPAT=y 也没用）。于是
#        /system/bin/mediaserver（ELF32）永远起不来
#        → `service check media.player` / `media.codec` 都是 not found
#        → 这版 MediaCodecList 走「向 media.player 要编解码器列表」的老设计。
#      32 位这个事实改不了（无 64 位 mediaserver），只能让客户端优雅降级。
#
#   1) 第一层（死等）：/vendor/etc/vintf/manifest.xml 把
#      android.hardware.media.omx@1.0::IOmxStore 声明成 <transport>hwbinder</transport>
#      （= lazy 服务），但唯一实现是 32 位 → 永远注册不上 →
#      hwservicemanager 每秒重试 `ctl.interface_start`（dmesg 上万条），
#      客户端 `IOmxStore::getService()` **阻塞版**无限重试永不返回 →
#      MediaCodecList 主线程持锁卡死 → 输入 5s 超时 → ANR。
#      修：该 hal 的 transport 降级为 <transport arch="64">passthrough</transport>
#      （保持 VINTF 兼容矩阵，但不再是「要 lazy 启动的服务」→ getService 快速返回 null）。
#
#   2) 第二层（判死整张表 → 崩溃）：
#      MediaCodecList 构造时 `mInitCheck = builder->buildMediaCodecList(writer)`
#      （libstagefright.so: MediaCodecList::MediaCodecList），而
#      OmxInfoBuilder::buildMediaCodecList 在拿不到 IOmxStore 时
#      `ALOGE("Cannot find an IOmxStore service."); return NO_INIT;`（-19）
#      → mInitCheck != OK → getLocalInstance() **销毁列表并返回 null** →
#      libmedia_jni 的 getCodecList() 抛完 Java 异常**没有 return**，
#      继续拿 null 取 vtable（0x5aec0 `ldr x8,[x0]`，x0=0）→ SIGSEGV。
#      修：libstagefright.so 里 `mov w19, #-19` → `movz w19, #0`
#      （文件偏移 0x152564，字节 `53 02 80 12` → `13 00 80 52`）
#      → 无 OMX 时该 builder 报 OK，MediaCodecList 正常建出**只有 C2 软件编解码器**的表。
#
# 验证方法（实机）：
#   - `service check media.player` 仍是 not found（正常，见 0）；
#   - logcat 里 system_server / SystemUI 的 "Cannot find an IOmxStore service."
#     从「每 5 秒一次」变成「每个进程只 1 次」（= 列表建成功并被缓存）；
#   - app 侧 logcat 出现 MediaCodecsXmlParser 解析、以及「HW encoder for video/avc
#     is not available」这类**真实**列表结论；
#   - /data/tombstones 不再新增该 app 的崩溃、无 input dispatch timeout。
#
# 用法:
#   sheng-kmre-omx-media-fix.sh [TARGET]
#     TARGET 省略 → 容器名 kmre-1000-luser（走 docker cp 进/出，改完需 restart 容器）
#     TARGET 是目录 → 直接改这个已解开的镜像根目录（构建期/离线用）
#
# 幂等：manifest 已是 passthrough 就跳过；.so 已是 `13 00 80 52` 就跳过。
# 备份：容器/目录里各存 *.sheng-orig 一份。
#
# 注：构建期的固化走 `kmre_image_files.tar`（patch_kmre_image() 逐文件 docker cp），
#     里面已含打好的 manifest.xml 与 libstagefright.so；本脚本用于实机修补/重打包。
# ---------------------------------------------------------------------------
set -e

TARGET="${1:-kmre-1000-luser}"
DOCKER_BIN="${DOCKER_BIN:-/var/opt/system/bin/docker}"
command -v "$DOCKER_BIN" >/dev/null 2>&1 || DOCKER_BIN="$(command -v docker || true)"

MODE="dir"
if [ -d "$TARGET" ]; then
    ROOT="${TARGET%/}"
else
    MODE="docker"
    [ -n "$DOCKER_BIN" ] || { echo "找不到 docker，且 $TARGET 不是目录" >&2; exit 1; }
    "$DOCKER_BIN" inspect "$TARGET" >/dev/null 2>&1 || {
        echo "容器 $TARGET 不存在，且参数不是目录" >&2; exit 1; }
fi

get() {  # get <容器内路径> <宿主目标文件>
    if [ "$MODE" = dir ]; then cp -a "$ROOT$1" "$2"; else "$DOCKER_BIN" cp "$TARGET:$1" "$2" >/dev/null; fi
}
put() {  # put <宿主源文件> <容器内路径>
    if [ "$MODE" = dir ]; then cp -a "$1" "$ROOT$2"; else "$DOCKER_BIN" cp "$1" "$TARGET:$2" >/dev/null; fi
}

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------- 1) manifest
MAN=/vendor/etc/vintf/manifest.xml
echo "==> [1/2] $MAN"
get "$MAN" "$TMP/manifest.xml"
if grep -q '<transport arch="64">passthrough</transport>' "$TMP/manifest.xml" && \
   awk '/<name>android.hardware.media.omx<\/name>/{f=1} f&&/arch="64">passthrough/{print "ok";exit}' "$TMP/manifest.xml" | grep -q ok; then
    echo "    已是 passthrough，跳过"
else
    cp -a "$TMP/manifest.xml" "$TMP/manifest.xml.sheng-orig"
    awk '
        /<hal[ >]/           { inblk=1; buf=$0 "\n"; next }
        inblk && /<\/hal>/   {
            if (buf ~ /android\.hardware\.media\.omx/) {
                gsub(/<transport>hwbinder<\/transport>/,
                     "<transport arch=\"64\">passthrough</transport>", buf)
            }
            printf "%s", buf; inblk=0; next
        }
        inblk                { buf = buf $0 "\n"; next }
        { print }
    ' "$TMP/manifest.xml.sheng-orig" > "$TMP/manifest.xml"
    grep -A2 '<name>android.hardware.media.omx</name>' "$TMP/manifest.xml" | head -3
    put "$TMP/manifest.xml.sheng-orig" "$MAN.sheng-orig"
    put "$TMP/manifest.xml" "$MAN"
    echo "    已把 media.omx 降级为 arch=64 passthrough"
fi

# ------------------------------------------------------- 2) libstagefright.so
SO=/system/lib64/libstagefright.so
OFF=$((0x152564))
echo "==> [2/2] $SO @0x152564"
get "$SO" "$TMP/libstagefright.so"
if ! grep -qa "Cannot find an IOmxStore service." "$TMP/libstagefright.so"; then
    echo "    警告: 没找到 'Cannot find an IOmxStore service.' —— 版本不符，跳过 .so 补丁" >&2
else
    cur="$(od -An -tx1 -j "$OFF" -N4 "$TMP/libstagefright.so" | tr -d ' \n')"
    case "$cur" in
        13008052) echo "    已是 movz w19,#0，跳过" ;;
        53028012)
            cp -a "$TMP/libstagefright.so" "$TMP/libstagefright.so.sheng-orig"
            printf '\x13\x00\x80\x52' | dd of="$TMP/libstagefright.so" bs=1 seek="$OFF" conv=notrunc status=none
            put "$TMP/libstagefright.so.sheng-orig" "$SO.sheng-orig"
            put "$TMP/libstagefright.so" "$SO"
            echo "    OmxInfoBuilder: -19(NO_INIT) -> 0(OK)"
            ;;
        *)  echo "    警告: 0x152564 处字节是 $cur，不是预期的 53028012 —— 版本不符，跳过" >&2 ;;
    esac
fi

if [ "$MODE" = docker ]; then
    echo
    echo "改完请重启容器使其生效：$DOCKER_BIN restart $TARGET"
fi
