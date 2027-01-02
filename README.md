# luci-app-u60-updater

ZTE U60 Pro (MU5250) 定制 OpenWrt 25.12.6 专用 **LuCI 在线固件升级插件**，并提供 **「系统 → 关机」** 安全关机入口。

配套固件仓库: [baoeig/openwrt-Mu5250](https://github.com/baoeig/openwrt-Mu5250)（Release 标签形如 `u60-<shortsha>`，资产包含 `u60-install.sh` 与 `u60pro-openwrt-25.12.6-universal.tar.gz`）。

安装后在 LuCI 后台 **「系统 → U60 固件升级」** 与 **「系统 → 关机」** 中使用（界面全中文）。

## 功能特性

### 1. 状态与 A/B 槽位总览
- 当前固件版本号 / 上游提交 / 构建时间（读取 `/etc/u60-updater-version`，文件缺失时优雅回退显示 `unknown`）；
- `u60-bootctl status` 实时摘要：当前槽位、回退槽位、启动模式、启动失败计数、上次启动结果；
- 最近一次检查更新时间与结果、最近一次升级结果。

### 2. 检查更新与一键升级 / 回退
- 可配置 GitHub 仓库（默认 `baoeig/openwrt-Mu5250`）与可选 GitHub 加速镜像前缀（如 `https://gh-proxy.com/`，自动规范化、自动补 `https://`）；
- **检查更新**: 获取最新 GitHub Release 的标签、发布时间与发布说明，并与当前 `RELEASE_TAG` 比较；API 直连失败时自动尝试镜像；
- **立即升级**: 确认后后台执行（下载 Release 中的 `u60-install.sh`，以 `sh u60-install.sh --base-url <有效下载目录> --no-reboot -y` 运行），固件写入 A/B 备用槽位，网页实时滚动显示升级日志，成功后自动重启；新版本首次启动受固件自带 90 秒健康看门狗保护，异常自动回退；
- **回退上一版**: 确认后执行 `u60-bootctl rollback` 并自动重启（仅当回退槽位完好 `(ready)` 时可用）。

### 3. 定时自动升级
- 开关 + 每天定时（时/分，默认 `04:00`）或自定义 5 字段 Cron 表达式；
- 配置保存在 `/etc/config/u60_updater`，保存并应用与每次开机时自动同步到 `/etc/crontabs/root`（带 `# u60-updater-auto` 标记，幂等且不影响其他条目）；
- 定时任务只在最新 Release 标签与当前版本**不同**时才执行升级，绝不重刷同版本。

升级日志与检查状态保存在 `/data/openwrt-custom/state/u60-updater/`（位于 A/B rootfs 槽位之外，升级后依然保留）。

### 4. 系统关机
- 菜单 **「系统 → 关机」**（`admin/system/poweroff`，位于「重启」之后）；
- 页面说明安全关机行为：保存电池电量并刷新电量计；若已连接 USB 充电则进入静默关机充电；再次开机需长按机身电源键；
- 「立即关机」需二次确认后调用 ubus `u60-updater poweroff`；后端检查 `/sbin/poweroff` 可执行、升级锁未占用，再延迟分离执行硬件安全关机包装脚本，以便 HTTP/ubus 先返回。

## 目录结构

```
install.sh                                                  # 独立安装脚本（运行中的路由器，或 DESTDIR= 离线 rootfs）
rootfs-overlay/
├── etc/
│   ├── config/u60_updater                                  # UCI 默认配置
│   ├── init.d/u60-updater                                  # 开机/配置变更时同步 cron（极简，绝不阻塞启动）
│   └── rc.d/S95u60-updater -> ../init.d/u60-updater        # 开箱即用的启动软链接
├── usr/
│   ├── sbin/u60-updater                                    # CLI: check / upgrade / auto / sync-cron
│   ├── libexec/
│   │   ├── rpcd/u60-updater                                # ubus 后端 (对象 "u60-updater"，含 poweroff)
│   │   └── u60-updater/common.sh                           # 共享函数库
│   └── share/
│       ├── luci/menu.d/luci-app-u60-updater.json           # LuCI 菜单 (升级 + 关机)
│       └── rpcd/acl.d/luci-app-u60-updater.json            # LuCI ACL
└── www/luci-static/resources/view/u60/
    ├── updater.js                                          # 固件升级 LuCI 25.12 JS 视图
    └── poweroff.js                                         # 关机 LuCI 25.12 JS 视图
tests/run-tests.sh                                          # 自动化测试（mock 临时根目录）
```

所有脚本均为严格 POSIX `/bin/sh`（BusyBox ash 兼容，无 bashism，并发保护使用 `mkdir` 锁目录）。

## 安装方式一：在运行中的 U60 Pro 上独立安装，或安装到离线 rootfs

```sh
# 电脑上执行：
scp -r luci-app-u60-updater root@192.168.0.1:/tmp/

# 路由器 SSH 中执行：
cd /tmp/luci-app-u60-updater
sh install.sh
```

安装脚本会把 `rootfs-overlay/` 复制到目标根目录（已有的 `/etc/config/u60_updater` 用户配置自动保留）并设置可执行权限。安装到正在运行的路由器（目标为 `/`）时，还会启用 `u60-updater` 服务、重启 `rpcd` 与 `uhttpd`，并清除 `/tmp/luci-indexcache` 与 `/tmp/luci-modulecache`。完成后刷新 LuCI 即可看到菜单。

构建或打包离线 rootfs 时可使用：

```sh
DESTDIR=/path/to/rootfs sh install.sh
# 或
sh install.sh /path/to/rootfs
```

## 安装方式二：GitHub Actions 构建时集成（overlay 叠加）

在 `openwrt-Mu5250` 的构建工作流中，于打包 rootfs 之前把本仓库的 overlay 叠加上去（不修改任何上游文件，只新增文件）：

```yaml
- name: 叠加 luci-app-u60-updater
  run: |
    git clone --depth=1 https://github.com/baoeig/luci-app-u60-updater.git /tmp/u60-updater
    cp -a /tmp/u60-updater/rootfs-overlay/. rootfs-overlay/

- name: 生成版本信息文件
  run: |
    SHORT_SHA="$(printf '%s' "$GITHUB_SHA" | cut -c1-7)"
    cat > rootfs-overlay/etc/u60-updater-version <<EOF
    UPSTREAM_SHA=$GITHUB_SHA
    UPSTREAM_SHORT=$SHORT_SHA
    RELEASE_TAG=u60-$SHORT_SHA
    BUILD_TIME=$(date -u '+%Y-%m-%d %H:%M:%S UTC')
    EOF
```

`RELEASE_TAG` 必须与该次构建发布的 GitHub Release 标签一致（`u60-<shortsha>`），插件据此判断是否有新版本。未生成该文件时插件仍可正常使用，版本显示为 `unknown`（任何最新 Release 都会被视为可升级）。

## 配置说明（`/etc/config/u60_updater`）

| 选项 | 默认值 | 说明 |
| --- | --- | --- |
| `github_repo` | `baoeig/openwrt-Mu5250` | 固件发布仓库，格式 `owner/repo` |
| `mirror` | 空 | GitHub 加速镜像前缀，如 `https://gh-proxy.com/`；留空直连 |
| `auto_update` | `0` | 是否启用定时自动升级 |
| `schedule_type` | `daily` | `daily`（每天定时）或 `cron`（自定义表达式） |
| `hour` / `minute` | `4` / `0` | 每天定时的时 / 分 |
| `cron_expr` | 空 | 自定义 5 字段 Cron 表达式（非法时自动回退为每日计划） |

命令行亦可直接使用：

```sh
u60-updater check        # 检查最新 Release
u60-updater upgrade      # 升级到最新版本（成功后自动重启）
u60-updater auto         # 定时任务入口（仅版本不同才升级）
u60-updater sync-cron    # 手动同步定时计划到 /etc/crontabs/root
```

## 注意事项

- 定时自动升级成功后设备会**自动重启**进入新版本，请选择合适的时间段（默认凌晨 04:00）；
- 升级全程由固件官方 `u60-install.sh` 完成：零分区刷写、写入 A/B 备用槽位、保留上一版 rootfs 供 `u60-bootctl rollback` 随时回退；
- 镜像前缀拼接方式为 `<镜像>/https://github.com/...`（ghfast.top、gh-proxy.com 等通用格式）。

## 开发与测试

```sh
# 行为测试 + 静态校验（shellcheck / JS 语法 / JSON 语法）一键执行：
sh tests/run-tests.sh

# 亦可单独执行静态校验：
shellcheck install.sh tests/run-tests.sh rootfs-overlay/etc/init.d/u60-updater \
  rootfs-overlay/usr/sbin/u60-updater rootfs-overlay/usr/libexec/rpcd/u60-updater \
  rootfs-overlay/usr/libexec/u60-updater/common.sh
node -e 'new Function(require("fs").readFileSync("rootfs-overlay/www/luci-static/resources/view/u60/updater.js","utf8"))'
node -e 'new Function(require("fs").readFileSync("rootfs-overlay/www/luci-static/resources/view/u60/poweroff.js","utf8"))'
python3 -m json.tool rootfs-overlay/usr/share/luci/menu.d/luci-app-u60-updater.json
python3 -m json.tool rootfs-overlay/usr/share/rpcd/acl.d/luci-app-u60-updater.json
```

测试在临时根目录中以 mock 的 `uci` / `curl` / `u60-bootctl` / `U60_POWEROFF_BIN` 运行，覆盖：镜像地址规范化、版本文件解析与版本比较、Release 检查（含镜像兜底与失败路径）、升级流程（同版本跳过、并发锁、失败状态）、cron 同步（幂等、非法输入回退）、rpcd JSON 接口与中文/特殊字符转义、关机接口（mock 电源程序、升级锁拒绝、BusyBox ash）、`install.sh` 安装与配置保留（含 `DESTDIR`）。
