#!/bin/bash
# -*- coding: utf-8 -*-
# sheng-wlcom-blur-fix
# ---------------------------------------------------------------------------
# sheng / openKylin 3.0：修 kylin-wlcom 弹出面板（快捷设置/日历/控制中心）里的
#   「白块」——一块边缘笔直、纯白、不透明的矩形，覆盖在卡片/图标/滑块之上。
#
# 现象 / 复现（sheng 实机定位）：
#   单纯等待不会出现，必须发生一次**局部重绘**：手指点开面板、鼠标悬停到面板
#   项目上（hover 高亮）、或面板滑入/淡入动画的最后一帧。白块位置与尺寸不固定，
#   但边界总是与刚刚重绘过的那块区域重合。
#
# 根因（kylin-wlcom 1.3.1-ok36 的 src/effect/blur.c，blur_task 实现）：
#   1) blur_frame_render_begin() 在每帧开始把 **output buffer** 包成纹理，存进
#      current_output_texture——这份内容是**上一帧**的整屏；
#   2) blur_render() 的 SCENE_BLUR_REALTIME 分支直接拿它当模糊输入，而上一帧里
#      还带着「正在被模糊的面板自己」（白底）；
#   3) 于是模糊结果 = 模糊后的面板自己，再被合成回面板原区域 → 硬边白块；
#   4) 模糊只作用于 damage ∩ blur region，而 damage 区在帧开始时已由
#      scene_render_target_clear_buffer() 清黑并重画下层内容；输入纹理却是清屏前
#      抓的，所以白块边界正好等于本次局部重绘的边界。
#   （实验证伪：把 blur 的 damage 扩散从 1x 半径改成 2x，白块只是同比变大，
#     根因不在扩散量。）
#
# 修法（源码级，见 docs/patches/kylin-wlcom-blur-realtime-source.patch）：
#   realtime 模糊改用**当前帧**目标帧缓冲作输入——此时场景已清屏并画好壁纸与该
#   节点之下的所有节点，正是正确背景。实现：glCopyTexSubImage2D 把目标 FBO 拷进
#   缓存纹理（blur_output_data::blur_source，尺寸变化重建、输出销毁释放），并保存/
#   恢复 FBO、active texture、2D 纹理绑定；无 output buffer 时保留原路径兜底。
#   只改 src/effect/blur.c。
#
# 产物：tools/kylin-wlcom-1.3.1-ok36-blurfix（release + strip，已校验 sha256），
#   由本脚本装到 rootfs 的 /usr/bin/kylin-wlcom。
#
# 用法:
#   sheng-wlcom-blur-fix.sh [ROOTFS_DIR]           # 默认 "/"（实机）
#   sheng-wlcom-blur-fix.sh --revert [ROOTFS_DIR]  # 恢复原厂二进制
#
# 幂等，可反复跑：既是构建期的一步，也可在实机重跑——apt 升级
# kylin-wayland-compositor 会把 /usr/bin/kylin-wlcom 覆盖回原版。
# 原厂二进制备份到 <ROOT>/var/backups/kylin-wlcom.orig.1.3.1-ok36。
# ---------------------------------------------------------------------------
set -e

FIX_SHA256="5a1cd127d0422dd7ae5fd0cae09cc5dfa3a06fd5d5f36373ffe6e21d2bf90825"
NAME="kylin-wlcom-1.3.1-ok36-blurfix"

REVERT=0
if [ "${1:-}" = "--revert" ]; then
    REVERT=1
    shift
fi
ROOT="${1:-/}"
ROOT="${ROOT%/}"

BIN="$ROOT/usr/bin/kylin-wlcom"
BACKUP="$ROOT/var/backups/kylin-wlcom.orig.1.3.1-ok36"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ "$REVERT" = 1 ]; then
    if [ ! -f "$BACKUP" ]; then
        echo "sheng-wlcom-blur-fix: 没有原厂备份 $BACKUP" >&2
        exit 1
    fi
    cp -a "$BACKUP" "$BIN"
    chmod 0755 "$BIN"
    echo "sheng-wlcom-blur-fix: 已恢复原厂 kylin-wlcom（$BACKUP）"
    echo "   重启会话生效：systemctl restart lightdm"
    exit 0
fi

if [ ! -d "$ROOT/usr/bin" ]; then
    echo "sheng-wlcom-blur-fix: 未找到 $ROOT/usr/bin，跳过（不是 rootfs？）"
    exit 0
fi

# 找修复版二进制：优先 rootfs 共享目录（实机重跑），否则脚本同目录（构建期）
SRC=""
for c in \
    "$ROOT/usr/local/share/sheng/$NAME" \
    "$SCRIPT_DIR/$NAME" ; do
    if [ -f "$c" ]; then SRC="$c"; break; fi
done
if [ -z "$SRC" ]; then
    echo "sheng-wlcom-blur-fix: 找不到 $NAME，跳过（未提供编译产物？）"
    exit 0
fi

# 校验产物（防止搬错文件/半截文件被装进系统）
got="$(sha256sum "$SRC" | awk '{print $1}')"
if [ "$got" != "$FIX_SHA256" ]; then
    if [ "${SHENG_WLCOM_FIX_SKIP_VERIFY:-0}" = "1" ]; then
        echo "sheng-wlcom-blur-fix: WARN sha256 不匹配（$got），按 SKIP_VERIFY 继续" >&2
    else
        echo "sheng-wlcom-blur-fix: sha256 不匹配：期望 $FIX_SHA256，实际 $got；跳过" >&2
        exit 0
    fi
fi

if [ ! -f "$BIN" ]; then
    echo "sheng-wlcom-blur-fix: 未找到 $BIN，跳过（镜像里没有合成器？）"
    exit 0
fi

# 已经是修复版 → 什么都不做
if cmp -s "$SRC" "$BIN"; then
    exit 0
fi

# 原厂二进制只备份一次（不能覆盖成修复版，否则 --revert 失效）
if [ ! -f "$BACKUP" ]; then
    mkdir -p "$(dirname "$BACKUP")"
    cp -a "$BIN" "$BACKUP" 2>/dev/null || true
fi

install -m 0755 "$SRC" "$BIN"
echo "sheng-wlcom-blur-fix: 已安装修复版 kylin-wlcom（弹出面板白块）"
echo "   原厂备份：$BACKUP（--revert 可回滚）"
