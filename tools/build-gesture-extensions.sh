#!/bin/bash
# build-gesture-extensions.sh — 重新编译 sheng 定制的 libqt5-gesture-extensions.so.1.0.0
#
# 产物：tools/sheng-gesture-extensions.so.1.0.0（由 tools/sheng-gesture-scroll-fix.sh 装进 rootfs）
#
# 必须在 **aarch64 openKylin 3.0（Qt 5.15.10）** 上编译（产物须对齐目标的 Qt ABI）。
# 需要 Qt5 开发环境。openKylin huanghe 仓库的 qtbase5-dev 因 libxdmcp-dev 依赖冲突
# （要旧版 libxdmcp6=1.1.3-ok1，系统是 1.1.5-ok1）可能装不上；此时可手动装：
#   apt-get download qtbase5-dev qtbase5-dev-tools qt5-qmake qt5-qmake-bin
#   for d in *.deb; do dpkg-deb -x "$d" /; done       # 头文件 + qmake/moc 到系统路径
#   ln -sf libGL.so.1 /usr/lib/aarch64-linux-gnu/libGL.so   # 补 -lGL 的 dev 软链
#
# 用法：bash tools/build-gesture-extensions.sh
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-/tmp/ges-build-src}"
QMAKE="${QMAKE:-/usr/lib/qt5/bin/qmake}"
[ -x "$QMAKE" ] || QMAKE=qmake

rm -rf "$WORK"; mkdir -p "$WORK"
tar -C "$WORK" -xzf "$HERE/qt5-gesture-extensions-src.tar.gz"
SRC="$WORK/ges-src-clean"            # 上游 openkylin/qt5-gesture-extensions（4.0.0.0，惰性注册）
mkdir -p "$WORK/build"; cd "$WORK/build"
"$QMAKE" "$SRC"
make -j4
cp -a libqt5-gesture-extensions.so.1.0.0 "$HERE/sheng-gesture-extensions.so.1.0.0"
echo "built -> $HERE/sheng-gesture-extensions.so.1.0.0"
