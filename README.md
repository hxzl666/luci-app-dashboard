# LuCI App Dashboard

面向 OpenWrt 23.05 / 24.10 / 25.x 的轻量级系统与网络状态仪表盘插件（当前版本 `0.3.2`），提供网络状态、实时接口流量、在线设备（DHCP + ARP + WiFi 三源合并与单设备速率）、应用活跃度、热门/实时域名、CPU/内存/温度遥测以及卡片布局持久化能力。

## 安装

推荐使用在线一键安装（自动识别 `opkg` / `apk` 并强制执行 `SHA256SUMS` 完整性校验）：

```sh
sh -c "$(wget -O- https://github.com/hxzl666/luci-app-dashboard/releases/latest/download/install.sh)"
```

安装指定版本（例如 `v0.3.0`）：

```sh
wget -O /tmp/install-dashboard.sh https://github.com/hxzl666/luci-app-dashboard/releases/download/v0.3.0/install.sh
VERSION=v0.3.0 sh /tmp/install-dashboard.sh
```

安装脚本会先拉取对应 Release 随附的 `SHA256SUMS` 清单，在本地逐个校验通过后才会安装（任一文件缺失或 SHA256 不匹配立即删除并中止）：

- OpenWrt 23.05 / 24.10 (`opkg`)：`luci-app-dashboard.ipk`、`luci-i18n-dashboard-zh-cn.ipk`、`dashboard-core-ARCH.ipk`（子架构无同名 ipk 时回退裸二进制 `dashboard-core-ARCH` 并以 `--force-depends` 安装）
- OpenWrt 25.x (`apk`)：`luci-app-dashboard-25.12.apk`、`luci-i18n-dashboard-zh-cn-25.12.apk`、`dashboard-core-ARCH-25.12.apk`（若子架构名与预编译 `.apk` 不完全一致且落入裸二进制 `dashboard-core-ARCH-25.12` 回退分支，脚本会在临时目录通过 `apk mkpkg` 按本机 `apk --print-arch` 本地重打包 `dashboard-core` 并以 `apk add --no-network --allow-untrusted --force-non-repository` 原子联装，满足 `+dashboard-core` 依赖；若重打包或事务校验失败则立即干净中止，绝不写入半装残留文件）

如果自动识别架构不符合你的设备，请手动指定：

```sh
DASHBOARD_CORE_ARCH=aarch64_cortex-a53 sh /tmp/install-dashboard.sh
```

## 依赖与可选增强

- 必需依赖：`+luci-compat`、`+dashboard-core`（`Makefile` 已声明，安装脚本会自动补齐 `luci-lua-runtime` 与 `luci-compat`；未使用 ucode rpcd 插件，因此不强依赖 `rpcd-mod-ucode`）。
- 可选增强（未安装时自动优雅降级，不伪造数据）：
  - `nlbwmon`（优先）或 `nftables` `inet dashboard_acct` 命名计数器（`dashboard_down_<mac12>` / `dashboard_up_<mac12>`）：提供单设备上下行实时速率，缺失时明确显示“速率不可用”。
  - `iwinfo`：提供无线客户端信号强度（RSSI）与在线关联状态合并。
  - `luci-app-oaf` / `kmod-oaf`（OpenAppFilter）：提供 L7 应用 DPI 统计；未安装时自动降级为 DNS/连接跟踪启发式识别并在界面明确标注降级状态。

## 后端与安全约定

`dashboard-core` 安装路径为 `/usr/bin/dashboard-core`，由 `/etc/init.d/dashboard-core`（含 procd `respawn` 与资源 `limits`）托管，仅监听本机回环地址：

```text
127.0.0.1:19090
```

- 前端仅通过经 LuCI 会话认证（`ubus session get`）与 CSRF / 同源校验保护的控制器接口访问数据：
  - `GET /cgi-bin/luci/admin/dashboard/api/databus`：单端点聚合轮询（页面隐藏自动暂停、单飞防重叠、`setTimeout` 链驱动）
  - `GET|POST /cgi-bin/luci/admin/dashboard/api/config`：读写 `/etc/config/dashboard`（卡片显隐、设备别名、恢复默认布局）
- 权限最小化：`root/usr/share/rpcd/acl.d/luci-app-dashboard.json` 仅授予系统/网络只读白名单，UCI 写权限仅限 `dashboard`。
- 宿主保护：安装与升级过程不修改 `luci.main.lang` 全局语言，不覆盖用户已存在的 `/etc/config/dashboard`、`/etc/appfilter/feature.cfg` 及同名应用图标。

`GET /admin/dashboard/api/databus` 核心返回字段：

- `status` / `system_status`（含 `has_temp` 与 `temp` 热传感器探测，无传感器自动隐藏温度行）
- `network_status` / `interface_traffic`
- `devices`（DHCP 租约 + ARP + WiFi `assoclist` 按 MAC 去重合并）与 `device_traffic`（单设备累计字节计数器）
- `online_apps` / `app_recognition` / `oaf_status`
- `domains` / `realtime_urls`
- `config` / `card_ids`

`interface_traffic` 字段示例：

```json
{
  "interface": "pppoe-wan",
  "tx_bytes": 123456,
  "rx_bytes": 654321,
  "tx_rate": 1024,
  "rx_rate": 4096,
  "sampled_at": 1713859200,
  "source": "dashboard-core"
}
```

`domains` 字段示例：

```json
{
  "source": "dnsmasq-logread",
  "realtime_source": "conntrack+dnsmasq",
  "degraded": true,
  "top": [{ "domain": "example.com", "count": 10 }],
  "realtime": [{ "domain": "api.example.com", "count": 1 }]
}
```

## 反向代理

如果你将路由器管理面反代到外部域名，只反代 LuCI 路径即可，切勿暴露 `127.0.0.1:19090`：

```text
/cgi-bin/luci/admin/dashboard
/cgi-bin/luci/admin/dashboard/api/databus
```

## 编译

版本号单一来源为根目录 `Makefile` 中的 `PKG_VERSION`（`dashboard-core/Makefile` 与 `install.sh` 自动同步）。将仓库放到 OpenWrt SDK 的 `package` 目录下：

```sh
git clone https://github.com/hxzl666/luci-app-dashboard.git package/luci-app-dashboard
./scripts/feeds update -a
./scripts/feeds install -a
make package/luci-app-dashboard/compile V=s
```

GitHub Release 流程自动构建 OpenWrt 24.10 (`ipk`) 与 25.12 (`apk`) 产物并附带 `SHA256SUMS`：

- `SHA256SUMS`
- `install.sh`
- `luci-app-dashboard.ipk` / `luci-app-dashboard-25.12.apk`
- `luci-i18n-dashboard-zh-cn.ipk` / `luci-i18n-dashboard-zh-cn-25.12.apk`
- `dashboard-core-ARCH.ipk` / `dashboard-core-ARCH-25.12.apk` / `dashboard-core-ARCH`

## 前端静态资源体积评估与国际化目录说明

- **图标库瘦身（`lucide.min.js`）**：由上游全量包（~397 KB）裁剪为仅含仪表盘实际使用的图标子集与轻量 SVG 渲染器（~7.5 KB）。
- **图表库保留评估与按需懒加载（`echarts.min.js`）**：
  - **保留本地完整构建包的理由**：① 路由器管理后台常在 WAN 断网与纯内网离线排障时访问，不能依赖公网 CDN；② OpenWrt SDK（`feeds/luci/luci.mk`）直接打包仓库静态资产，不运行前端 Rollup/Webpack Tree-Shaking 构建管线；同时仪表盘使用的平滑渐变双面积折线图（`line` + `LinearGradient`）、中心高亮环形图（`pie`）及自定义 HTML 转义 `tooltip` 深度耦合 `zrender` Canvas 渲染器与坐标系核心（约占核心运行时 65%），手工删改压缩产物易引入运行时兼容性风险；在 uhttpd/nginx 开启 gzip 与 `?v=` 缓存后局域网传输体积约 ~330 KB。
  - **动态异步懒加载优化**：`main.htm` 已移除阻塞首屏的同步 `<script src=".../echarts.min.js">`，首屏 HTML、指标数值、设备列表与首次 `/databus` 拉取均无需等待 ECharts 下载解析；由 `dashboard.js` 仅在“实时网络流量”或“应用分布”卡片处于可见状态时单飞异步注入脚本（若用户隐藏两张图表卡片则全程 `0 KB` 加载）。
- **翻译目录保持 `po/zh_Hans` 的说明**：
  - OpenWrt 23.05 / 24.10 / 25.x 的 `feeds/luci/luci.mk` 统一采用 IETF BCP 47 语言脚本标签 `po/zh_Hans/`（`Language: zh_Hans`）作为简体中文源码目录，并在编译期通过 `LUCI_LANG.zh_Hans` 自动映射生成 `luci-i18n-dashboard-zh-cn` 安装包（`.ipk` / `.apk`）及 `/usr/lib/lua/luci/i18n/dashboard.zh-cn.lmo`。若擅自改名为旧式 `po/zh-cn/` 会导致新版 LuCI SDK 无法自动识别并漏打中文语言包，因此仓库源码必须保持 `po/zh_Hans/dashboard.po`。
- **CSS 构建约定**：自定义组件样式统一维护在源码 `htdocs/luci-static/dashboard/input.css`，通过 `npm run build:css` 编译生成 `htdocs/luci-static/dashboard/dashboard.css`，切勿直接手改编译产物 `dashboard.css`。

## OAF 特征库与内置离线图标说明

仓库内保留 `root/usr/share/luci-app-dashboard/oaf-default/`（默认特征包 `feature3.0_cn_20250929-free-compat` `v25.9.29` 及 `app_icons/*.png` 本地应用图标）：

- 保留原因：路由器管理后台高频用于外网断网排障与纯内网环境，不能依赖公网图床或外部 CDN 加载数百个国内外应用图标；内置 PNG 图标可确保离线局域网环境下应用识别卡片正常渲染。
- 安全复制策略：`postinst` 仅在目标路径不存在对应文件时初始化 `/etc/appfilter/feature.cfg` 与缺失的同名图标，绝不覆盖用户自定义的规则或图标。

## 许可证

Apache License 2.0，详见 `LICENSE`。
