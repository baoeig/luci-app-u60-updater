#!/bin/sh
# luci-app-u60-updater 自动化测试:
#   1. 静态校验: shellcheck / JS 语法 / JSON 语法（工具存在时）
#   2. 行为测试: 在临时根目录 + mock 命令(uci/curl/wget)下验证
#      镜像地址规范化、版本文件解析、Release 检查、版本比较(auto)、
#      升级流程(含锁与失败路径)、cron 同步、rpcd JSON 接口与转义、
#      rpcd 关机(含升级锁拒绝与 mock 电源程序)、install.sh。
# shellcheck disable=SC1090
set -u

REPO_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
OVERLAY="$REPO_DIR/rootfs-overlay"
CLI="$OVERLAY/usr/sbin/u60-updater"
RPCD="$OVERLAY/usr/libexec/rpcd/u60-updater"
LIB="$OVERLAY/usr/libexec/u60-updater/common.sh"
FIXTURE="$REPO_DIR/tests/fixtures/release.json"

TDIR="$(mktemp -d)"
trap 'rm -rf "$TDIR"' EXIT

TESTS=0
FAILS=0

assert_eq() { # desc expected actual
	TESTS=$((TESTS + 1))
	if [ "$2" = "$3" ]; then
		printf 'ok %d - %s\n' "$TESTS" "$1"
	else
		FAILS=$((FAILS + 1))
		printf 'FAIL %d - %s\n    期望: [%s]\n    实际: [%s]\n' "$TESTS" "$1" "$2" "$3"
	fi
}

assert_true() { # desc (previous command status passed as $2)
	TESTS=$((TESTS + 1))
	if [ "$2" = "0" ]; then
		printf 'ok %d - %s\n' "$TESTS" "$1"
	else
		FAILS=$((FAILS + 1))
		printf 'FAIL %d - %s (退出码 %s)\n' "$TESTS" "$1" "$2"
	fi
}

assert_file_contains() { # desc file needle
	TESTS=$((TESTS + 1))
	if [ -f "$2" ] && grep -F -q "$3" "$2"; then
		printf 'ok %d - %s\n' "$TESTS" "$1"
	else
		FAILS=$((FAILS + 1))
		printf 'FAIL %d - %s\n    文件 %s 中未找到: [%s]\n' "$TESTS" "$1" "$2" "$3"
	fi
}

assert_not_exists() { # desc path
	TESTS=$((TESTS + 1))
	if [ ! -e "$2" ]; then
		printf 'ok %d - %s\n' "$TESTS" "$1"
	else
		FAILS=$((FAILS + 1))
		printf 'FAIL %d - %s (不应存在: %s)\n' "$TESTS" "$1" "$2"
	fi
}

assert_valid_json() { # desc json-string
	TESTS=$((TESTS + 1))
	if printf '%s' "$2" | python3 -m json.tool >/dev/null 2>&1; then
		printf 'ok %d - %s\n' "$TESTS" "$1"
	else
		FAILS=$((FAILS + 1))
		printf 'FAIL %d - %s (非法 JSON): %s\n' "$TESTS" "$1" "$2"
	fi
}

jget() { # json-string key [key...]
	_j="$1"
	shift
	printf '%s' "$_j" | python3 -c '
import json, sys
d = json.load(sys.stdin)
for k in sys.argv[1:]:
    d = d[k]
if isinstance(d, bool):
    print("true" if d else "false")
else:
    print(d)
' "$@"
}

# ==========================================================================
# 第 1 部分: 静态校验
# ==========================================================================
echo "=== 静态校验 ==="

SH_FILES="$REPO_DIR/install.sh
$REPO_DIR/tests/run-tests.sh
$OVERLAY/etc/init.d/u60-updater
$OVERLAY/usr/sbin/u60-updater
$OVERLAY/usr/libexec/rpcd/u60-updater
$OVERLAY/usr/libexec/u60-updater/common.sh"

if command -v shellcheck >/dev/null 2>&1; then
	_rc=0
	echo "$SH_FILES" | while IFS= read -r f; do
		shellcheck "$f" || exit 1
	done || _rc=1
	assert_true "shellcheck 全部通过 (零警告)" "$_rc"
else
	echo "skip - 未安装 shellcheck"
fi

_rc=0
echo "$SH_FILES" | while IFS= read -r f; do
	sh -n "$f" || exit 1
done || _rc=1
assert_true "POSIX sh -n 语法校验通过" "$_rc"

if command -v busybox >/dev/null 2>&1; then
	_rc=0
	echo "$SH_FILES" | while IFS= read -r f; do
		busybox ash -n "$f" || exit 1
	done || _rc=1
	assert_true "BusyBox ash -n 语法校验通过" "$_rc"
else
	echo "skip - 未安装 busybox"
fi

if command -v node >/dev/null 2>&1; then
	_rc=0
	for js in \
		"$OVERLAY/www/luci-static/resources/view/u60/updater.js" \
		"$OVERLAY/www/luci-static/resources/view/u60/poweroff.js"; do
		node -e 'new Function(require("fs").readFileSync(process.argv[1], "utf8"))' \
			"$js" || _rc=1
	done
	assert_true "LuCI 视图 JS 语法校验通过" "$_rc"
else
	echo "skip - 未安装 node"
fi

_rc=0
for j in \
	"$OVERLAY/usr/share/luci/menu.d/luci-app-u60-updater.json" \
	"$OVERLAY/usr/share/rpcd/acl.d/luci-app-u60-updater.json" \
	"$FIXTURE"; do
	python3 -m json.tool < "$j" >/dev/null || _rc=1
done
assert_true "全部 JSON 文件语法合法" "$_rc"

# ==========================================================================
# 第 2 部分: 测试环境搭建 (临时根目录 + mock 命令)
# ==========================================================================
ROOT="$TDIR/root"
BINDIR="$TDIR/bin"
UCI_MOCK_DIR="$TDIR/uci"
MOCK_LOG="$TDIR/curl-urls.log"
INSTALLER_LOG="$TDIR/installer.log"
mkdir -p "$ROOT/etc/crontabs" "$BINDIR" "$UCI_MOCK_DIR"

export UCI_MOCK_DIR MOCK_LOG
export MOCK_RELEASE_JSON="$FIXTURE"
export MOCK_INSTALLER="$TDIR/mock-installer-ok.sh"
export MOCK_FAIL_ALL="$TDIR/marker-fail-all"
export MOCK_FAIL_DIRECT_API="$TDIR/marker-fail-direct-api"
export U60_UPDATER_ROOT="$ROOT"
export U60_UPDATER_LIB="$LIB"
export U60_UPDATER_BIN="$CLI"
export U60_UPDATER_LOCK_DIR="$TDIR/u60.lock"
export U60_UPDATER_NO_REBOOT=1
export U60_BOOTCTL="$BINDIR/u60-bootctl"
export U60_POWEROFF_BIN="$BINDIR/mock-poweroff"
export POWEROFF_MARKER="$TDIR/poweroff-called"

STATE="$ROOT/data/openwrt-custom/state/u60-updater"

cat > "$BINDIR/uci" <<'EOF'
#!/bin/sh
# 测试 mock: 仅支持 `uci -q get u60_updater.main.<key>`
key=""
for a in "$@"; do key="$a"; done
key="${key##*.}"
f="${UCI_MOCK_DIR:?}/$key"
[ -f "$f" ] || exit 1
cat "$f"
EOF

cat > "$BINDIR/curl" <<'EOF'
#!/bin/sh
# 测试 mock: 模拟 GitHub API 与 Release 资产下载
out=""
url=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-o) out="$2"; shift 2 ;;
		--connect-timeout | --max-time) shift 2 ;;
		-*) shift ;;
		*) url="$1"; shift ;;
	esac
done
printf '%s\n' "$url" >> "${MOCK_LOG:?}"
[ -f "${MOCK_FAIL_ALL:?}" ] && exit 22
case "$url" in
	*api.github.com/repos/*/releases/latest)
		if [ -f "${MOCK_FAIL_DIRECT_API:?}" ]; then
			case "$url" in
				https://api.github.com/*) exit 22 ;;
			esac
		fi
		cat "${MOCK_RELEASE_JSON:?}" > "$out"
		;;
	*/u60-install.sh)
		cat "${MOCK_INSTALLER:?}" > "$out"
		;;
	*)
		exit 22
		;;
esac
exit 0
EOF

cat > "$BINDIR/wget" <<'EOF'
#!/bin/sh
exit 4
EOF

cat > "$BINDIR/logger" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$BINDIR/reboot" <<'EOF'
#!/bin/sh
touch "${TDIR_REBOOT_MARKER:?}"
EOF
export TDIR_REBOOT_MARKER="$TDIR/reboot-called"

cat > "$BINDIR/mock-poweroff" <<'EOF'
#!/bin/sh
# 测试 mock: 记录关机调用，绝不触碰真实电源
touch "${POWEROFF_MARKER:?}"
EOF

cat > "$BINDIR/u60-bootctl" <<'EOF'
#!/bin/sh
case "${1:-}" in
	status)
		printf 'active_userspace=openwrt-25.12.6\n'
		printf 'boot_mode=persistent\n'
		printf 'boot_fail_count=0\n'
		printf 'last_boot_status=healthy\n'
		printf 'current_rootfs=/data/openwrt-custom/versions/25.12.6-universal\n'
		printf 'previous_rootfs=/data/openwrt-custom/versions/25.12.6-universal-b (ready)\n'
		;;
	rollback)
		echo "Rolled back current -> /data/openwrt-custom/versions/25.12.6-universal-b (reboot to activate)."
		;;
	*)
		exit 2
		;;
esac
EOF

cat > "$TDIR/mock-installer-ok.sh" <<EOF
#!/bin/sh
printf 'ARGS:%s\n' "\$*" >> "$INSTALLER_LOG"
echo "模拟安装器执行成功"
exit 0
EOF

cat > "$TDIR/mock-installer-fail.sh" <<EOF
#!/bin/sh
printf 'FAILARGS:%s\n' "\$*" >> "$INSTALLER_LOG"
echo "模拟安装器执行失败" >&2
exit 1
EOF

chmod 0755 "$BINDIR"/* "$TDIR/mock-installer-ok.sh" "$TDIR/mock-installer-fail.sh"
PATH="$BINDIR:$PATH"
export PATH

set_cfg() { printf '%s\n' "$2" > "$UCI_MOCK_DIR/$1"; }
clear_cfg() { rm -f "$UCI_MOCK_DIR/$1"; }

set_version() { # tag
	printf 'UPSTREAM_SHA=%s\nUPSTREAM_SHORT=%s\nRELEASE_TAG=%s\nBUILD_TIME=%s\n' \
		"0123456789abcdef0123456789abcdef01234567" "0123456" "$1" "2026-12-30 10:00:00 UTC" \
		> "$ROOT/etc/u60-updater-version"
}

reset_state() {
	rm -rf "$ROOT/data" "$U60_UPDATER_LOCK_DIR" "$INSTALLER_LOG" "$TDIR_REBOOT_MARKER" "$POWEROFF_MARKER"
	rm -f "$MOCK_LOG" "$MOCK_FAIL_ALL" "$MOCK_FAIL_DIRECT_API" "$UCI_MOCK_DIR"/*
	: > "$MOCK_LOG"
	export MOCK_INSTALLER="$TDIR/mock-installer-ok.sh"
}

# ==========================================================================
# 第 3 部分: 镜像地址规范化
# ==========================================================================
echo "=== 镜像地址规范化 ==="
reset_state

norm() { ( . "$LIB"; u60_normalize_mirror "$1" ); }

assert_eq "去除末尾斜杠" "https://gh-proxy.com" "$(norm 'https://gh-proxy.com/')"
assert_eq "去除多个末尾斜杠与空白" "https://gh-proxy.com" "$(norm ' https://gh-proxy.com// ')"
assert_eq "无协议时自动补 https://" "https://gh-proxy.com" "$(norm 'gh-proxy.com')"
assert_eq "带路径的镜像保留路径" "https://mirror.example.com/gh" "$(norm 'https://mirror.example.com/gh/')"
assert_eq "空镜像返回空" "" "$(norm '')"
assert_eq "包含非法字符视为未配置" "" "$(norm 'bad mirror;rm -rf /')"

set_cfg mirror 'gh-proxy.com/'
assert_eq "effective_url 拼接镜像前缀" \
	"https://gh-proxy.com/https://github.com/baoeig/openwrt-Mu5250/releases/download/u60-x" \
	"$( ( . "$LIB"; u60_effective_url 'https://github.com/baoeig/openwrt-Mu5250/releases/download/u60-x' ) )"
clear_cfg mirror
assert_eq "无镜像时 effective_url 原样返回" \
	"https://github.com/a/b/releases/download/t" \
	"$( ( . "$LIB"; u60_effective_url 'https://github.com/a/b/releases/download/t' ) )"

# ==========================================================================
# 第 4 部分: 版本文件解析
# ==========================================================================
echo "=== 版本文件解析 ==="
reset_state
rm -f "$ROOT/etc/u60-updater-version"
assert_eq "版本文件缺失时优雅回退 unknown" "unknown" "$( ( . "$LIB"; u60_current_tag ) )"
set_version "u60-b0999db"
assert_eq "读取 RELEASE_TAG" "u60-b0999db" "$( ( . "$LIB"; u60_current_tag ) )"
assert_eq "读取 UPSTREAM_SHORT" "0123456" "$( ( . "$LIB"; u60_version_get UPSTREAM_SHORT '' ) )"

# ==========================================================================
# 第 5 部分: Release 检查
# ==========================================================================
echo "=== Release 检查 ==="
reset_state
set_version "u60-old0001"

"$CLI" check >/dev/null 2>&1
assert_true "check 命令成功" "$?"
assert_eq "解析最新 tag" "u60-fixture" "$(cat "$STATE/last-check.tag")"
assert_eq "解析发布时间" "2026-12-30T10:34:53Z" "$(cat "$STATE/last-check.published")"
assert_not_exists "成功后无错误标记" "$STATE/last-check.error"
python3 -c '
import json, sys
fix = json.load(open(sys.argv[1]))
notes = open(sys.argv[2], encoding="utf-8").read()
sys.exit(0 if notes.strip() == fix["body"].strip() else 1)
' "$FIXTURE" "$STATE/last-check.notes"
assert_true "发布说明解析正确(含转义字符)" "$?"

# 直连失败时自动走镜像
reset_state
set_version "u60-old0001"
set_cfg mirror 'https://gh-proxy.com'
touch "$MOCK_FAIL_DIRECT_API"
"$CLI" check >/dev/null 2>&1
assert_true "API 直连失败时镜像兜底成功" "$?"
assert_file_contains "实际请求了镜像 API 地址" "$MOCK_LOG" \
	"https://gh-proxy.com/https://api.github.com/repos/baoeig/openwrt-Mu5250/releases/latest"

# 完全失败时记录错误
reset_state
set_version "u60-old0001"
touch "$MOCK_FAIL_ALL"
"$CLI" check >/dev/null 2>&1 && _rc=0 || _rc=1
assert_eq "网络完全失败时 check 返回非零" "1" "$_rc"
assert_file_contains "失败时写入错误信息" "$STATE/last-check.error" "无法连接 GitHub"

# ==========================================================================
# 第 6 部分: 版本比较与定时升级 (auto)
# ==========================================================================
echo "=== 版本比较与定时升级 (auto) ==="
reset_state
set_version "u60-fixture"
"$CLI" auto >/dev/null 2>&1
assert_true "auto: 版本相同时正常退出" "$?"
assert_not_exists "auto: 版本相同时绝不重刷 (安装器未执行)" "$INSTALLER_LOG"

reset_state
set_version "u60-old0001"
"$CLI" auto >/dev/null 2>&1
assert_true "auto: 版本不同触发升级" "$?"
assert_file_contains "auto: 安装器以正确参数执行" "$INSTALLER_LOG" \
	"ARGS:--base-url https://github.com/baoeig/openwrt-Mu5250/releases/download/u60-fixture --no-reboot -y"
assert_eq "auto: 升级状态为 success" "success" \
	"$( ( . "$LIB"; u60_read_kv "$U60_UPGRADE_STATUS_FILE" result ) )"
assert_not_exists "auto: 测试模式未触发 reboot" "$TDIR_REBOOT_MARKER"

# 镜像模式下的升级地址
reset_state
set_version "u60-old0001"
set_cfg mirror 'https://gh-proxy.com/'
"$CLI" upgrade u60-fixture >/dev/null 2>&1
assert_true "upgrade: 镜像模式执行成功" "$?"
assert_file_contains "upgrade: base-url 带镜像前缀" "$INSTALLER_LOG" \
	"ARGS:--base-url https://gh-proxy.com/https://github.com/baoeig/openwrt-Mu5250/releases/download/u60-fixture --no-reboot -y"

# ==========================================================================
# 第 7 部分: 升级保护 (同版本 / 锁 / 失败路径)
# ==========================================================================
echo "=== 升级保护 ==="
reset_state
set_version "u60-fixture"
"$CLI" upgrade u60-fixture >/dev/null 2>&1
assert_true "upgrade: 同版本时直接跳过(退出码 0)" "$?"
assert_eq "upgrade: 同版本状态为 skipped" "skipped" \
	"$( ( . "$LIB"; u60_read_kv "$U60_UPGRADE_STATUS_FILE" result ) )"
assert_not_exists "upgrade: 同版本未执行安装器" "$INSTALLER_LOG"

reset_state
set_version "u60-old0001"
mkdir -p "$U60_UPDATER_LOCK_DIR"
"$CLI" upgrade u60-fixture >/dev/null 2>&1 && _rc=0 || _rc=1
assert_eq "upgrade: 锁存在时拒绝并发执行" "1" "$_rc"
rmdir "$U60_UPDATER_LOCK_DIR"

reset_state
set_version "u60-old0001"
export MOCK_INSTALLER="$TDIR/mock-installer-fail.sh"
"$CLI" upgrade u60-fixture >/dev/null 2>&1 && _rc=0 || _rc=1
assert_eq "upgrade: 安装器失败时返回非零" "1" "$_rc"
assert_eq "upgrade: 失败状态为 failed" "failed" \
	"$( ( . "$LIB"; u60_read_kv "$U60_UPGRADE_STATUS_FILE" result ) )"
assert_not_exists "upgrade: 失败后锁已释放" "$U60_UPDATER_LOCK_DIR"
assert_file_contains "upgrade: 失败详情写入日志" "$STATE/upgrade.log" "升级失败"

# ==========================================================================
# 第 8 部分: cron 同步
# ==========================================================================
echo "=== cron 同步 ==="
reset_state
CRONTAB="$ROOT/etc/crontabs/root"
printf '5 5 * * * /usr/bin/other-job\n' > "$CRONTAB"

set_cfg auto_update 0
"$CLI" sync-cron
TESTS=$((TESTS + 1))
if grep -q "u60-updater-auto" "$CRONTAB"; then
	FAILS=$((FAILS + 1)); printf 'FAIL %d - 关闭时不应有定时条目\n' "$TESTS"
else
	printf 'ok %d - 关闭自动升级时无定时条目\n' "$TESTS"
fi
assert_file_contains "其他 cron 条目保留" "$CRONTAB" "/usr/bin/other-job"

set_cfg auto_update 1
set_cfg schedule_type daily
set_cfg hour 4
set_cfg minute 0
"$CLI" sync-cron
EXPECTED='0 4 * * * /usr/sbin/u60-updater auto >/dev/null 2>&1 # u60-updater-auto'
TESTS=$((TESTS + 1))
if grep -F -x -q "$EXPECTED" "$CRONTAB"; then
	printf 'ok %d - 每日 04:00 定时条目正确\n' "$TESTS"
else
	FAILS=$((FAILS + 1)); printf 'FAIL %d - 定时条目不正确:\n' "$TESTS"; cat "$CRONTAB"
fi

"$CLI" sync-cron
assert_eq "重复同步保持幂等(仅 1 条)" "1" "$(grep -c 'u60-updater-auto' "$CRONTAB")"
assert_file_contains "幂等同步后其他条目仍保留" "$CRONTAB" "/usr/bin/other-job"

set_cfg schedule_type cron
set_cfg cron_expr '*/30 2,14 * * *'
"$CLI" sync-cron
assert_file_contains "自定义 cron 表达式生效" "$CRONTAB" \
	'*/30 2,14 * * * /usr/sbin/u60-updater auto'

set_cfg cron_expr 'not a cron; rm -rf /'
"$CLI" sync-cron
assert_file_contains "非法表达式回退为每日计划" "$CRONTAB" \
	'0 4 * * * /usr/sbin/u60-updater auto'

set_cfg schedule_type daily
set_cfg hour 99
set_cfg minute 88
"$CLI" sync-cron
assert_file_contains "非法时间回退为默认 04:00" "$CRONTAB" \
	'0 4 * * * /usr/sbin/u60-updater auto'

set_cfg auto_update 0
"$CLI" sync-cron
assert_eq "关闭后定时条目被移除" "0" "$(grep -c 'u60-updater-auto' "$CRONTAB")"

# ==========================================================================
# 第 9 部分: rpcd ubus 后端
# ==========================================================================
echo "=== rpcd ubus 后端 ==="
reset_state
set_version "u60-old0001"
"$CLI" check >/dev/null 2>&1

OUT="$("$RPCD" list)"
assert_valid_json "list 输出合法 JSON" "$OUT"

OUT="$(printf '{}' | "$RPCD" call status)"
assert_valid_json "status 输出合法 JSON" "$OUT"
assert_eq "status: 当前版本" "u60-old0001" "$(jget "$OUT" version release_tag)"
assert_eq "status: bootctl 启动模式" "persistent" "$(jget "$OUT" bootctl boot_mode)"
assert_eq "status: 回退槽位含 (ready)" \
	"/data/openwrt-custom/versions/25.12.6-universal-b (ready)" \
	"$(jget "$OUT" bootctl previous_rootfs)"
assert_eq "status: 最新 tag" "u60-fixture" "$(jget "$OUT" check tag)"
assert_eq "status: update_available=true" "true" "$(jget "$OUT" check update_available)"
python3 -c '
import json, sys
fix = json.load(open(sys.argv[1]))
st = json.loads(sys.argv[2])
sys.exit(0 if st["check"]["notes"].strip() == fix["body"].strip() else 1)
' "$FIXTURE" "$OUT"
assert_true "status: 发布说明 JSON 转义往返一致" "$?"

set_version "u60-fixture"
OUT="$(printf '{}' | "$RPCD" call status)"
assert_eq "status: 版本相同时 update_available=false" "false" "$(jget "$OUT" check update_available)"

OUT="$(printf '{}' | "$RPCD" call check)"
assert_valid_json "check 输出合法 JSON" "$OUT"
assert_eq "check: ok=true" "true" "$(jget "$OUT" ok)"

# upgrade: 同版本拒绝
OUT="$(printf '{"tag":"u60-fixture"}' | "$RPCD" call upgrade)"
assert_eq "upgrade(rpcd): 同版本拒绝" "false" "$(jget "$OUT" ok)"

# upgrade: 非法 tag 拒绝
OUT="$(printf '{"tag":"bad tag; rm -rf /"}' | "$RPCD" call upgrade)"
assert_eq "upgrade(rpcd): 非法 tag 拒绝" "false" "$(jget "$OUT" ok)"

# upgrade: 后台异步执行
set_version "u60-old0001"
OUT="$(printf '{"tag":"u60-fixture"}' | "$RPCD" call upgrade)"
assert_valid_json "upgrade(rpcd) 输出合法 JSON" "$OUT"
assert_eq "upgrade(rpcd): 接受并后台启动" "true" "$(jget "$OUT" ok)"
_i=0
while [ "$_i" -lt 50 ] && [ ! -f "$INSTALLER_LOG" ]; do
	sleep 0.2
	_i=$((_i + 1))
done
assert_file_contains "upgrade(rpcd): 后台任务真实执行了安装器" "$INSTALLER_LOG" \
	"ARGS:--base-url https://github.com/baoeig/openwrt-Mu5250/releases/download/u60-fixture --no-reboot -y"
_i=0
while [ "$_i" -lt 50 ] && [ -d "$U60_UPDATER_LOCK_DIR" ]; do
	sleep 0.2
	_i=$((_i + 1))
done

OUT="$(printf '{}' | "$RPCD" call log)"
assert_valid_json "log 输出合法 JSON" "$OUT"
assert_eq "log: 升级结果 success" "success" "$(jget "$OUT" result)"
TESTS=$((TESTS + 1))
case "$(jget "$OUT" log)" in
	*"升级成功"*) printf 'ok %d - log: 日志内容含升级成功\n' "$TESTS" ;;
	*) FAILS=$((FAILS + 1)); printf 'FAIL %d - log: 日志内容缺失\n' "$TESTS" ;;
esac

# upgrade: 运行中(锁存在)时拒绝
mkdir -p "$U60_UPDATER_LOCK_DIR"
OUT="$(printf '{"tag":"u60-zzz"}' | "$RPCD" call upgrade)"
assert_eq "upgrade(rpcd): 运行中拒绝新任务" "false" "$(jget "$OUT" ok)"
OUT="$(printf '{}' | "$RPCD" call status)"
assert_eq "status: 锁存在时 running=true" "true" "$(jget "$OUT" upgrade running)"
rmdir "$U60_UPDATER_LOCK_DIR"

# rollback
OUT="$(printf '{}' | "$RPCD" call rollback)"
assert_eq "rollback: 未确认时拒绝" "false" "$(jget "$OUT" ok)"
OUT="$(printf '{"confirm":"yes"}' | "$RPCD" call rollback)"
assert_valid_json "rollback 输出合法 JSON" "$OUT"
assert_eq "rollback: 确认后执行成功" "true" "$(jget "$OUT" ok)"
TESTS=$((TESTS + 1))
case "$(jget "$OUT" output)" in
	*"Rolled back"*) printf 'ok %d - rollback: 返回 bootctl 输出\n' "$TESTS" ;;
	*) FAILS=$((FAILS + 1)); printf 'FAIL %d - rollback: bootctl 输出缺失\n' "$TESTS" ;;
esac

# ==========================================================================
# 第 10 部分: rpcd 关机
# ==========================================================================
echo "=== rpcd 关机 ==="
reset_state

OUT="$("$RPCD" list)"
assert_valid_json "list 含 poweroff 且 JSON 合法" "$OUT"
TESTS=$((TESTS + 1))
case "$OUT" in
	*poweroff*) printf 'ok %d - list: 声明 poweroff 方法\n' "$TESTS" ;;
	*) FAILS=$((FAILS + 1)); printf 'FAIL %d - list: 未声明 poweroff\n' "$TESTS" ;;
esac

# 缺少可执行关机程序时拒绝
_saved_pbin="$U60_POWEROFF_BIN"
U60_POWEROFF_BIN="$TDIR/missing-poweroff"
export U60_POWEROFF_BIN
OUT="$(printf '{}' | "$RPCD" call poweroff)"
assert_valid_json "poweroff: 缺少程序时输出合法 JSON" "$OUT"
assert_eq "poweroff: 缺少程序时拒绝" "false" "$(jget "$OUT" ok)"
assert_not_exists "poweroff: 缺少程序时未调用 mock" "$POWEROFF_MARKER"
U60_POWEROFF_BIN="$_saved_pbin"
export U60_POWEROFF_BIN

# 升级锁存在时拒绝，防止刷写中途断电
mkdir -p "$U60_UPDATER_LOCK_DIR"
OUT="$(printf '{}' | "$RPCD" call poweroff)"
assert_valid_json "poweroff: 升级锁存在时输出合法 JSON" "$OUT"
assert_eq "poweroff: 升级锁存在时拒绝" "false" "$(jget "$OUT" ok)"
TESTS=$((TESTS + 1))
case "$(jget "$OUT" error)" in
	*"升级"*) printf 'ok %d - poweroff: 升级锁拒绝信息明确\n' "$TESTS" ;;
	*) FAILS=$((FAILS + 1)); printf 'FAIL %d - poweroff: 升级锁拒绝信息缺失\n' "$TESTS" ;;
esac
sleep 3
assert_not_exists "poweroff: 升级锁存在时未执行关机程序" "$POWEROFF_MARKER"
rmdir "$U60_UPDATER_LOCK_DIR"

# 正常接受: 立即返回，延迟后调用 mock 关机程序
_start="$(date +%s)"
OUT="$(printf '{}' | "$RPCD" call poweroff)"
_elapsed=$(( $(date +%s) - _start ))
assert_valid_json "poweroff 输出合法 JSON" "$OUT"
assert_eq "poweroff: 接受关机请求" "true" "$(jget "$OUT" ok)"
assert_eq "poweroff: 返回关机提示" "正在安全关机，页面连接即将断开…" "$(jget "$OUT" message)"
TESTS=$((TESTS + 1))
if [ "$_elapsed" -lt 2 ]; then
	printf 'ok %d - poweroff: ubus 调用立即返回(未阻塞等待关机)\n' "$TESTS"
else
	FAILS=$((FAILS + 1))
	printf 'FAIL %d - poweroff: 调用耗时 %s 秒，疑似未后台分离\n' "$TESTS" "$_elapsed"
fi
assert_not_exists "poweroff: 返回时 mock 尚未执行(延迟关机)" "$POWEROFF_MARKER"
_i=0
while [ "$_i" -lt 40 ] && [ ! -f "$POWEROFF_MARKER" ]; do
	sleep 0.2
	_i=$((_i + 1))
done
TESTS=$((TESTS + 1))
if [ -f "$POWEROFF_MARKER" ]; then
	printf 'ok %d - poweroff: 延迟后执行了 mock 关机程序\n' "$TESTS"
else
	FAILS=$((FAILS + 1))
	printf 'FAIL %d - poweroff: mock 关机程序未被调用\n' "$TESTS"
fi

if command -v busybox >/dev/null 2>&1; then
	reset_state
	OUT="$(printf '{}' | busybox ash "$RPCD" call poweroff)"
	assert_valid_json "poweroff: BusyBox ash 调用输出合法 JSON" "$OUT"
	assert_eq "poweroff: BusyBox ash 接受关机请求" "true" "$(jget "$OUT" ok)"
	_i=0
	while [ "$_i" -lt 40 ] && [ ! -f "$POWEROFF_MARKER" ]; do
		sleep 0.2
		_i=$((_i + 1))
	done
	TESTS=$((TESTS + 1))
	if [ -f "$POWEROFF_MARKER" ]; then
		printf 'ok %d - poweroff: BusyBox ash 延迟后执行 mock 关机程序\n' "$TESTS"
	else
		FAILS=$((FAILS + 1))
		printf 'FAIL %d - poweroff: BusyBox ash 未调用 mock 关机程序\n' "$TESTS"
	fi
fi

# ==========================================================================
# 第 11 部分: install.sh
# ==========================================================================
echo "=== install.sh ==="
FAKEROOT="$TDIR/fakeroot"
sh "$REPO_DIR/install.sh" "$FAKEROOT" >/dev/null
assert_true "install.sh 执行成功" "$?"
for f in \
	"$FAKEROOT/etc/config/u60_updater" \
	"$FAKEROOT/etc/init.d/u60-updater" \
	"$FAKEROOT/usr/sbin/u60-updater" \
	"$FAKEROOT/usr/libexec/rpcd/u60-updater" \
	"$FAKEROOT/usr/libexec/u60-updater/common.sh" \
	"$FAKEROOT/usr/share/luci/menu.d/luci-app-u60-updater.json" \
	"$FAKEROOT/usr/share/rpcd/acl.d/luci-app-u60-updater.json" \
	"$FAKEROOT/www/luci-static/resources/view/u60/updater.js" \
	"$FAKEROOT/www/luci-static/resources/view/u60/poweroff.js"; do
	TESTS=$((TESTS + 1))
	if [ -f "$f" ]; then
		printf 'ok %d - 已安装 %s\n' "$TESTS" "${f#"$FAKEROOT"}"
	else
		FAILS=$((FAILS + 1)); printf 'FAIL %d - 缺失 %s\n' "$TESTS" "${f#"$FAKEROOT"}"
	fi
done
assert_eq "rc.d 符号链接指向正确" "../init.d/u60-updater" \
	"$(readlink "$FAKEROOT/etc/rc.d/S95u60-updater")"
for f in \
	"$FAKEROOT/etc/init.d/u60-updater" \
	"$FAKEROOT/usr/sbin/u60-updater" \
	"$FAKEROOT/usr/libexec/rpcd/u60-updater"; do
	TESTS=$((TESTS + 1))
	if [ -x "$f" ]; then
		printf 'ok %d - 可执行权限 %s\n' "$TESTS" "${f#"$FAKEROOT"}"
	else
		FAILS=$((FAILS + 1)); printf 'FAIL %d - 缺少可执行权限 %s\n' "$TESTS" "${f#"$FAKEROOT"}"
	fi
done

printf '\noption github_repo %s\n' "'user/custom-repo'" >> "$FAKEROOT/etc/config/u60_updater"
sh "$REPO_DIR/install.sh" "$FAKEROOT" >/dev/null
assert_file_contains "重复安装保留用户已有配置" \
	"$FAKEROOT/etc/config/u60_updater" "user/custom-repo"

assert_file_contains "菜单包含关机入口" \
	"$FAKEROOT/usr/share/luci/menu.d/luci-app-u60-updater.json" '"admin/system/poweroff"'
assert_file_contains "ACL 授予 poweroff ubus 写权限" \
	"$FAKEROOT/usr/share/rpcd/acl.d/luci-app-u60-updater.json" '"poweroff"'

FAKEROOT_DESTDIR="$TDIR/fakeroot-destdir"
DESTDIR="$FAKEROOT_DESTDIR" sh "$REPO_DIR/install.sh" >/dev/null
assert_true "DESTDIR 方式安装成功" "$?"
TESTS=$((TESTS + 1))
if [ -f "$FAKEROOT_DESTDIR/www/luci-static/resources/view/u60/poweroff.js" ] && \
	[ -f "$FAKEROOT_DESTDIR/usr/libexec/rpcd/u60-updater" ]; then
	printf 'ok %d - DESTDIR 安装包含关机页面与 rpcd 后端\n' "$TESTS"
else
	FAILS=$((FAILS + 1))
	printf 'FAIL %d - DESTDIR 安装缺少关机相关文件\n' "$TESTS"
fi

# ==========================================================================
echo ""
printf '共 %d 项测试，失败 %d 项。\n' "$TESTS" "$FAILS"
if [ "$FAILS" -gt 0 ]; then
	exit 1
fi
echo "全部测试通过！"
exit 0
