#!/bin/bash
# -*- coding: utf-8 -*-
# sheng-gesture-scroll-fix
# ---------------------------------------------------------------------------
# sheng / openKylin 3.0：把**定制**的 libqt5-gesture-extensions 装进 rootfs。
#
# 背景 / 根因（sheng 实机定位）：
#   openKylin 3.0 自带的 libqt5-gesture-extensions 4.0.1.0 里
#   SlideGesture::registerWidget 对每个 QAbstractScrollArea 的 viewport **立即**
#   QScroller::grabGesture(viewport, TouchGesture)，而 unregisterWidget 又对**错误的
#   对象**（widget 而非 viewport）调 ungrabGesture → 手势 recognizer 只增不减。
#   于是「设置→个性化→主题」切主题触发全局 repolish 时反复 registerWidget /
#   unregisterWidget：
#     - 反复 register/unregister 手势识别器 → Qt 5.15 QGestureManager 遍历
#       m_recognizers 的 QMap 时被并发删改、链表损坏 → 触摸事件 filterEvent 里
#       QMapNodeBase::nextNode() 死循环（88% CPU 卡死）；
#     - recognizer 从没被正确注销 → 指向已销毁 viewport → 悬垂 → 下一次触摸
#       use-after-free SIGSEGV（甚至全桌面加载该库的 Qt 进程连锁崩溃）。
#
# 修法（换实现，不打字节补丁）：
#   用上游 openkylin/qt5-gesture-extensions 4.0.0.0 的实现重编：
#     registerWidget 只 installEventFilter（**不**注册手势）；QScroller::grabGesture
#     在 eventFilter 里**用户真正拖动时才惰性调用**。
#   → 切主题的 repolish 只挂/摘 event filter，完全不碰 Qt 手势表（不死循环、不崩溃）；
#     拖动照常一指滚动（用 LeftMouseButtonGesture，触摸仍合成鼠标，文件管理器
#     双击/滚动都正常）。
#   源码见 tools/qt5-gesture-extensions-src.tar.gz，编译脚本 tools/build-gesture-extensions.sh，
#   编译好的 .so：tools/sheng-gesture-extensions.so.1.0.0（= 装到 rootfs 的这个）。
#
# 用法:
#   sheng-gesture-scroll-fix.sh [ROOTFS_DIR]     # 默认 "/"（实机）
#
# 幂等，可反复跑：既作构建期的一步，也作实机的**自愈守护**（systemd oneshot）
# 与 **apt Post-Invoke 钩子**——防 libqt5-gesture-extensions1 升级/重装把 .so 覆盖回原版。
# ---------------------------------------------------------------------------
set -e
ROOT="${1:-/}"
ROOT="${ROOT%/}"
GEST_DIR="$ROOT/usr/lib/aarch64-linux-gnu"
DST="$GEST_DIR/libqt5-gesture-extensions.so.1.0.0"
LINK="$GEST_DIR/libqt5-gesture-extensions.so.1"

if [ ! -d "$GEST_DIR" ]; then
    echo "sheng-gesture-scroll-fix: 未找到 $GEST_DIR，跳过（镜像里没有该库？）"
    exit 0
fi

# 找定制 .so：优先 rootfs 共享目录（实机自愈），否则脚本同目录（构建期）
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC=""
for c in \
    "$ROOT/usr/local/share/sheng/sheng-gesture-extensions.so.1.0.0" \
    "$SCRIPT_DIR/sheng-gesture-extensions.so.1.0.0" ; do
    if [ -f "$c" ]; then SRC="$c"; break; fi
done
if [ -z "$SRC" ]; then
    echo "sheng-gesture-scroll-fix: 找不到 sheng-gesture-extensions.so.1.0.0，跳过"
    exit 0
fi

# 备份 rootfs 原有的（openKylin 4.0.1.0 "急于注册"版）一次
if [ -f "$DST" ] && [ ! -f "$DST.eager.orig" ] && ! cmp -s "$SRC" "$DST"; then
    cp -a "$DST" "$DST.eager.orig" 2>/dev/null || true
fi

# 安装（幂等：内容相同则不动）
if [ ! -f "$DST" ]; then
    cp -a "$SRC" "$DST"
    echo "sheng-gesture-scroll-fix: 已安装 libqt5-gesture-extensions（惰性注册版）"
elif ! cmp -s "$SRC" "$DST"; then
    cp -a "$SRC" "$DST"
    echo "sheng-gesture-scroll-fix: 已替换 libqt5-gesture-extensions（惰性注册版）"
fi

# soname 软链 .so.1 -> .so.1.0.0（dlopen(".so.1") 才走定制版）
target="$(basename "$DST")"
cur="$(readlink "$LINK" 2>/dev/null || true)"
if [ "$cur" != "$target" ]; then
    rm -f "$LINK"
    ln -s "$target" "$LINK"
    echo "sheng-gesture-scroll-fix: soname 软链 .so.1 修正 -> $target（原 $cur）"
fi
