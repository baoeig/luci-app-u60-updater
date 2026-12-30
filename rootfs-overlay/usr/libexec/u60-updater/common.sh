#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# luci-app-u60-updater 共享函数库
# 被 /usr/sbin/u60-updater、/usr/libexec/rpcd/u60-updater 与 /etc/init.d/u60-updater source。
# 严格 POSIX sh (BusyBox ash 兼容)；所有路径均可通过环境变量覆盖，便于在临时目录中自动化测试。
# shellcheck disable=SC2034

U60_ROOT="${U60_UPDATER_ROOT:-}"
U60_STATE_DIR="${U60_UPDATER_STATE_DIR:-$U60_ROOT/data/openwrt-custom/state/u60-updater}"
U60_VERSION_FILE="$U60_ROOT/etc/u60-updater-version"
U60_CRONTAB_FILE="$U60_ROOT/etc/crontabs/root"
U60_CRON_MARK="# u60-updater-auto"
U60_AUTO_CMD="/usr/sbin/u60-updater auto"
U60_LOCK_DIR="${U60_UPDATER_LOCK_DIR:-/var/lock/u60-updater.lock}"
U60_LOG_FILE="$U60_STATE_DIR/upgrade.log"
U60_UPGRADE_STATUS_FILE="$U60_STATE_DIR/last-upgrade.status"
U60_CHECK_TIME_FILE="$U60_STATE_DIR/last-check.time"
U60_CHECK_TAG_FILE="$U60_STATE_DIR/last-check.tag"
U60_CHECK_PUBLISHED_FILE="$U60_STATE_DIR/last-check.published"
U60_CHECK_NOTES_FILE="$U60_STATE_DIR/last-check.notes"
U60_CHECK_ERROR_FILE="$U60_STATE_DIR/last-check.error"
U60_DEFAULT_REPO="baoeig/openwrt-Mu5250"

# 读取 UCI 配置项，取不到时返回默认值: u60_cfg_get <option> <default>
u60_cfg_get() {
	_u60_val=""
	if command -v uci >/dev/null 2>&1; then
		_u60_val="$(uci -q get "u60_updater.main.$1" 2>/dev/null || :)"
	fi
	if [ -n "$_u60_val" ]; then
		printf '%s\n' "$_u60_val"
	else
		printf '%s\n' "${2:-}"
	fi
}

u60_is_uint() {
	case "${1:-}" in
		'' | *[!0-9]*) return 1 ;;
	esac
	return 0
}

# Release tag 仅允许安全字符（将用于 URL 与命令行参数）
u60_valid_tag() {
	case "${1:-}" in
		'' | *[!A-Za-z0-9._-]*) return 1 ;;
	esac
	return 0
}

# GitHub 仓库名必须形如 owner/repo
u60_valid_repo() {
	case "${1:-}" in
		'' | *[!A-Za-z0-9._/-]* | /* | */ | */*/*) return 1 ;;
		*/*) return 0 ;;
	esac
	return 1
}

# 规范化镜像前缀: 去空白、去末尾斜杠、自动补 https://；非法字符视为未配置
u60_normalize_mirror() {
	_u60_m="$(printf '%s' "${1:-}" | tr -d ' \t\r\n')"
	while [ "${_u60_m%/}" != "$_u60_m" ]; do
		_u60_m="${_u60_m%/}"
	done
	[ -n "$_u60_m" ] || return 0
	case "$_u60_m" in
		*://*) ;;
		*) _u60_m="https://$_u60_m" ;;
	esac
	case "$_u60_m" in
		*[!A-Za-z0-9._:/-]*) return 0 ;;
	esac
	printf '%s' "$_u60_m"
}

# 计算带镜像前缀的有效下载地址: u60_effective_url <https-url>
u60_effective_url() {
	_u60_mirror="$(u60_normalize_mirror "$(u60_cfg_get mirror '')")"
	if [ -n "$_u60_mirror" ]; then
		printf '%s/%s' "$_u60_mirror" "$1"
	else
		printf '%s' "$1"
	fi
}

# 从 /etc/u60-updater-version 读取 key=value，缺失时优雅回退: u60_version_get <key> <default>
u60_version_get() {
	_u60_v=""
	if [ -r "$U60_VERSION_FILE" ]; then
		_u60_v="$(sed -n "s/^$1=//p" "$U60_VERSION_FILE" 2>/dev/null | head -n 1 | tr -d '\r')"
		_u60_v="${_u60_v#\"}"
		_u60_v="${_u60_v%\"}"
	fi
	if [ -n "$_u60_v" ]; then
		printf '%s\n' "$_u60_v"
	else
		printf '%s\n' "${2:-}"
	fi
}

u60_current_tag() {
	u60_version_get RELEASE_TAG unknown
}

# 从 key=value 文件中读取值: u60_read_kv <file> <key>
u60_read_kv() {
	[ -r "$1" ] || return 0
	sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

u60_now() {
	date '+%Y-%m-%d %H:%M:%S'
}

u60_log() {
	mkdir -p "$U60_STATE_DIR" 2>/dev/null || :
	printf '[%s] %s\n' "$(u60_now)" "$*" >> "$U60_LOG_FILE"
}

# 下载文件: u60_fetch <url> <outfile>，curl 优先、wget 兜底
u60_fetch() {
	if command -v curl >/dev/null 2>&1; then
		if curl -fsSL --connect-timeout 10 --max-time 120 -o "$2" "$1" 2>/dev/null && [ -s "$2" ]; then
			return 0
		fi
		rm -f "$2"
	fi
	if command -v wget >/dev/null 2>&1; then
		if wget -q -T 20 -O "$2" "$1" 2>/dev/null && [ -s "$2" ]; then
			return 0
		fi
		rm -f "$2"
	fi
	return 1
}

# 提取 JSON 顶层字符串字段（首个匹配）: u60_json_scalar <file> <key>
# 设备上优先用 jsonfilter；无 jsonfilter 时用 POSIX awk 解析器兜底（\uXXXX 简化为 ?）。
u60_json_scalar() {
	if command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -i "$1" -e "@.$2" 2>/dev/null || :
		return 0
	fi
	awk -v key="$2" '
		{ buf = buf $0 "\n" }
		END {
			pat = "\"" key "\""
			n = length(buf)
			i = index(buf, pat)
			while (i > 0) {
				j = i + length(pat)
				while (j <= n && substr(buf, j, 1) ~ /[ \t\r\n]/) j++
				if (substr(buf, j, 1) == ":") {
					j++
					while (j <= n && substr(buf, j, 1) ~ /[ \t\r\n]/) j++
					if (substr(buf, j, 1) == "\"") {
						j++
						out = ""
						while (j <= n) {
							c = substr(buf, j, 1)
							if (c == "\\") {
								d = substr(buf, j + 1, 1)
								if (d == "n") out = out "\n"
								else if (d == "t") out = out "\t"
								else if (d == "r") out = out ""
								else if (d == "u") { j += 4; out = out "?" }
								else out = out d
								j += 2
								continue
							}
							if (c == "\"") break
							out = out c
							j++
						}
						printf "%s", out
						exit
					}
				}
				rest = substr(buf, i + 1)
				m = index(rest, pat)
				if (m > 0) i = i + m; else i = 0
			}
		}
	' "$1" 2>/dev/null || :
}

# 写入最近一次升级状态: u60_set_upgrade_status <result> <tag>
u60_set_upgrade_status() {
	mkdir -p "$U60_STATE_DIR" 2>/dev/null || :
	{
		printf 'result=%s\n' "$1"
		printf 'tag=%s\n' "${2:-}"
		printf 'time=%s\n' "$(u60_now)"
	} > "$U60_UPGRADE_STATUS_FILE"
}

u60_check_fail() {
	printf '%s\n' "$1" > "$U60_CHECK_ERROR_FILE"
	return 1
}

# 检查 GitHub 最新 Release，结果写入状态目录；成功返回 0
u60_do_check() {
	mkdir -p "$U60_STATE_DIR" 2>/dev/null || :
	u60_now > "$U60_CHECK_TIME_FILE"
	_u60_repo="$(u60_cfg_get github_repo "$U60_DEFAULT_REPO")"
	if ! u60_valid_repo "$_u60_repo"; then
		u60_check_fail "GitHub 仓库名不合法: $_u60_repo"
		return 1
	fi
	_u60_api="https://api.github.com/repos/$_u60_repo/releases/latest"
	_u60_tmp="$U60_STATE_DIR/.release.$$.json"
	_u60_ok=0
	if u60_fetch "$_u60_api" "$_u60_tmp"; then
		_u60_ok=1
	else
		_u60_api_m="$(u60_effective_url "$_u60_api")"
		if [ "$_u60_api_m" != "$_u60_api" ] && u60_fetch "$_u60_api_m" "$_u60_tmp"; then
			_u60_ok=1
		fi
	fi
	if [ "$_u60_ok" != "1" ]; then
		rm -f "$_u60_tmp"
		u60_check_fail "无法连接 GitHub 获取最新 Release 信息（可尝试配置加速镜像）"
		return 1
	fi
	_u60_tag="$(u60_json_scalar "$_u60_tmp" tag_name)"
	_u60_pub="$(u60_json_scalar "$_u60_tmp" published_at)"
	if ! u60_valid_tag "$_u60_tag"; then
		rm -f "$_u60_tmp"
		u60_check_fail "未能解析最新 Release 版本号（仓库可能尚无发布版本）"
		return 1
	fi
	printf '%s\n' "$_u60_tag" > "$U60_CHECK_TAG_FILE"
	printf '%s\n' "$_u60_pub" > "$U60_CHECK_PUBLISHED_FILE"
	u60_json_scalar "$_u60_tmp" body > "$U60_CHECK_NOTES_FILE"
	rm -f "$_u60_tmp" "$U60_CHECK_ERROR_FILE"
	return 0
}

# 校验 5 字段 cron 表达式
u60_valid_cron() {
	_u60_expr="${1:-}"
	[ -n "$_u60_expr" ] || return 1
	_u60_bad="$(printf '%s' "$_u60_expr" | tr -d '0-9*,/ -')"
	[ -z "$_u60_bad" ] || return 1
	[ "$(printf '%s\n' "$_u60_expr" | awk '{ print NF }')" = "5" ] || return 1
	return 0
}

# 依据 UCI 配置同步 /etc/crontabs/root 中带标记的定时升级条目（幂等，保留其他条目）
u60_sync_cron() {
	_u60_en="$(u60_cfg_get auto_update 0)"
	mkdir -p "$(dirname "$U60_CRONTAB_FILE")" 2>/dev/null || :
	_u60_tmp="$U60_CRONTAB_FILE.tmp.$$"
	if [ -f "$U60_CRONTAB_FILE" ]; then
		grep -v "$U60_CRON_MARK\$" "$U60_CRONTAB_FILE" > "$_u60_tmp" || :
	else
		: > "$_u60_tmp"
	fi
	if [ "$_u60_en" = "1" ]; then
		_u60_sched=""
		if [ "$(u60_cfg_get schedule_type daily)" = "cron" ]; then
			_u60_expr="$(u60_cfg_get cron_expr '')"
			if u60_valid_cron "$_u60_expr"; then
				_u60_sched="$_u60_expr"
			fi
		fi
		if [ -z "$_u60_sched" ]; then
			_u60_hour="$(u60_cfg_get hour 4)"
			_u60_min="$(u60_cfg_get minute 0)"
			if ! u60_is_uint "$_u60_hour" || [ "$_u60_hour" -gt 23 ]; then
				_u60_hour=4
			fi
			if ! u60_is_uint "$_u60_min" || [ "$_u60_min" -gt 59 ]; then
				_u60_min=0
			fi
			_u60_sched="$_u60_min $_u60_hour * * *"
		fi
		printf '%s %s >/dev/null 2>&1 %s\n' "$_u60_sched" "$U60_AUTO_CMD" "$U60_CRON_MARK" >> "$_u60_tmp"
	fi
	mv -f "$_u60_tmp" "$U60_CRONTAB_FILE"
	chmod 0600 "$U60_CRONTAB_FILE" 2>/dev/null || :
	if [ -x "$U60_ROOT/etc/init.d/cron" ]; then
		"$U60_ROOT/etc/init.d/cron" restart >/dev/null 2>&1 || :
	fi
}
