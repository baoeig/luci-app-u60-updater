#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# luci-app-u60-updater 独立安装脚本:
# 在已运行定制 OpenWrt 25.12.6 的 ZTE U60 Pro (MU5250) 上直接安装本插件，
# 或把文件安装进离线 rootfs（构建时 DESTDIR=... 或传入目标根目录）。
# 用法:
#   sh install.sh                  # 安装到正在运行的路由器 /
#   sh install.sh /path/to/rootfs  # 安装到离线 rootfs
#   DESTDIR=/path/to/rootfs sh install.sh
set -eu

SELF_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
OVERLAY="$SELF_DIR/rootfs-overlay"

if [ -n "${1:-}" ]; then
	DEST="$1"
elif [ -n "${DESTDIR:-}" ]; then
	DEST="$DESTDIR"
else
	DEST="/"
fi

if [ ! -d "$OVERLAY" ]; then
	echo "错误: 未找到 $OVERLAY，请在完整的仓库目录中运行本脚本。" >&2
	exit 1
fi

case "$DEST" in
	/) ;;
	*)
		DEST="${DEST%/}"
		mkdir -p "$DEST"
		;;
esac

if [ "$DEST" = "/" ] && [ ! -d /data/openwrt-custom ]; then
	echo "警告: 未检测到 /data/openwrt-custom，当前系统可能不是 U60 Pro 定制 OpenWrt，仍将继续安装。" >&2
fi

# 已有配置时保留用户设置，不被默认配置覆盖
KEEP_CFG=""
if [ -f "$DEST/etc/config/u60_updater" ]; then
	KEEP_CFG="$DEST/etc/config/u60_updater.u60keep.$$"
	cp -p "$DEST/etc/config/u60_updater" "$KEEP_CFG"
fi

echo "正在复制 rootfs-overlay 到 $DEST ..."
( cd "$OVERLAY" && tar -cf - . ) | ( cd "$DEST" && tar -xf - )

if [ -n "$KEEP_CFG" ]; then
	mv -f "$KEEP_CFG" "$DEST/etc/config/u60_updater"
	echo "已保留原有 /etc/config/u60_updater 配置。"
fi

for f in \
	"$DEST/etc/init.d/u60-updater" \
	"$DEST/usr/sbin/u60-updater" \
	"$DEST/usr/libexec/rpcd/u60-updater" \
	"$DEST/usr/libexec/u60-updater/common.sh"; do
	chmod 0755 "$f"
done

mkdir -p "$DEST/data/openwrt-custom/state/u60-updater" 2>/dev/null || :

if [ "$DEST" = "/" ]; then
	if [ -x /etc/init.d/u60-updater ]; then
		/etc/init.d/u60-updater enable 2>/dev/null || :
		/etc/init.d/u60-updater start 2>/dev/null || :
	fi
	echo "正在重启 rpcd 与 uhttpd，并清除 LuCI 缓存 ..."
	if [ -x /etc/init.d/rpcd ]; then
		/etc/init.d/rpcd restart 2>/dev/null || :
	fi
	if [ -x /etc/init.d/uhttpd ]; then
		/etc/init.d/uhttpd restart 2>/dev/null || :
	fi
	rm -f /tmp/luci-indexcache 2>/dev/null || :
	rm -rf /tmp/luci-modulecache 2>/dev/null || :
	echo ""
	echo "安装完成！请刷新 LuCI 后台，在「系统 → U60 固件升级」与「系统 → 关机」中使用。"
else
	echo "安装完成（目标目录: $DEST）。"
fi
