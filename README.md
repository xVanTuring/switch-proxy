# SwitchProxy

一个常驻 macOS 菜单栏的「自动代理切换」小工具。

它在本地跑一个**固定监听端口**的中转代理（默认 `127.0.0.1:1087`），系统代理只需指向它一次；
当你在不同地点之间移动时，中转层会**根据当前网络自动切换上游代理**，全程无需再次输入管理员密码。

```
系统代理 ──固定指向──► 127.0.0.1:1087 (本地中转) ──转发──► 当前上游 (HTTP / SOCKS5 / 直连)
   应用也可直接用 ──► socks5h://127.0.0.1:1087        ▲
        (同一端口同时认 HTTP 和 SOCKS5)    网络变化时自动选择已绑定的上游
```

## 功能

- 纯菜单栏 App（无 Dock 图标，`LSUIElement`）
- **本地监听为 HTTP / SOCKS5 混合端口**（按首字节自动识别）：系统代理走 HTTP,需要 SOCKS 的应用直接指 `socks5h://127.0.0.1:端口`,同一端口即可
- 上游支持 **HTTP** 和 **SOCKS5**（均可带用户名/密码认证）
- 处理 HTTPS（`CONNECT` 隧道）与普通 HTTP；目标域名始终交由上游解析（远端 DNS,避免本地污染）
- **自动按网络切换**：把"当前网络"绑定到某个配置，之后到达该网络即自动启用
- **代理忽略列表**（「管理代理」窗口 →「代理忽略列表…」）：命中的地址不走上游、直接连接。默认包含常见局域网网段（`10/8`、`172.16/12`、`192.168/16`、`169.254/16`、回环、`*.local`）以及 Tailscale 设备地址（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`、`*.ts.net`）。
  同一份列表同时用于：系统代理的「忽略这些主机与域的代理设置」，以及本地中转本身（所以直接用 `socks5h://` 或 `http_proxy` 环境变量连中转的程序也会直连这些地址）。
  支持写法：域名、`*.后缀`、IP、网段（`192.168.0.0/16` 或 `169.254/16`）。只按目标地址的字面值匹配，不做 DNS 解析
- 菜单内快速手动切换 / 直连
- **切换立即生效**：上游一变（手动切换、自动按网络切换、编辑或删除当前在用的配置），中转会断开所有现有连接，浏览器会自动用新线路重连，不用重启浏览器。切换那一刻正在进行的下载或请求会中断一次
- **检测出口连接**（菜单 →「检测出口连接…」）：经本地中转（即系统代理实际走的路径）检测当前出口是否可用：
  - 出口 IP、位置、网络运营商（ipinfo.io，失败时改用 api.ip.sb）
  - 启用了上游代理时，同时查询不走任何代理的本机直连 IP 做对比，两者相同会提示代理可能未生效
  - IPv6 支持：访问只有 IPv6 地址的服务（api6.ipify.org，失败时依次改用 ipv6.icanhazip.com、v6.ident.me），能拿到 IPv6 地址就说明出口支持 IPv6；启用上游代理时同时显示本机直连的 IPv6 做对比
  - Google、YouTube、GitHub、Cloudflare、Baidu 的连通性与延迟（单项超时 10 秒）
  - 「管理代理」窗口里选中某个配置后点「检测出口」，可单独检测这个配置：经一个临时中转（系统自动分配端口）连这个配置，不切换当前正在使用的代理，检测完自动关闭临时中转
- **「管理代理」窗口**：集中添加、编辑、删除配置，并把当前网络绑定到所选配置
- **本地监听端口可配置**（在「管理代理」窗口里修改；改端口会自动重启中转，若系统代理已开启会自动重新指向新端口）
- **开机自启**（菜单内开关，基于 `SMAppService` 登录项）
- **记忆式系统代理**：开关状态会记住——**启动时若为开则自动恢复（覆盖系统设置），退出时若为开则自动清除**，避免断网
- **首次授权后免密**：第一次「设为系统代理」会输一次管理员密码,同时安装一条仅放行 `networksetup` 代理子命令的 sudoers 规则（`/etc/sudoers.d/switchproxy`）；之后开关 / 启动 / 退出全程静默,不再弹密码
  > 旧版本装的规则不含 `-setproxybypassdomains`,升级后第一次设置系统代理会再弹一次管理员密码,自动更新规则
  > 想撤销免密授权:`sudo rm /etc/sudoers.d/switchproxy` 即可

## 网络识别方式

为每个网络计算一个标识：优先使用 Wi-Fi SSID（`wifi:名称`），取不到时回退到默认网关 IP（`gw:x.x.x.x`）。
> 注：较新版本 macOS 读取 SSID 需要"定位服务"权限；未授权时会自动使用网关 IP，同样能区分两个地点。

## 构建与运行

需要 Xcode 与 [XcodeGen](https://github.com/yonsm/XcodeGen)（`brew install xcodegen`）。

```bash
# 生成 Xcode 工程
xcodegen generate

# 命令行构建
xcodebuild -project SwitchProxy.xcodeproj -scheme SwitchProxy -configuration Release build

# 或直接用 Xcode 打开
open SwitchProxy.xcodeproj
```

构建产物 `SwitchProxy.app` 建议拖到 `/Applications` 再使用。

> **开机自启注意**：登录项注册的是当前 App 所在路径。请先把 App 放到 `/Applications`（或其它固定位置）再点「开机自启」，否则注册的会是临时构建目录。首次开启后可能需要在「系统设置 → 通用 → 登录项」里允许。

## 典型用法

1. 启动 App，点菜单栏图标 →「管理代理…」，在窗口里「添加」两个地点的上游代理（HTTP 或 SOCKS5）。
2. 在某地点时，于「管理代理」窗口选中对应配置，点「把当前网络绑定到所选」，把当前网络与该配置关联。
3. 打开「自动按网络切换」。
4. 点「设为系统代理」（输入一次管理员密码）。
之后在两地之间移动时会自动切换上游，系统代理始终指向本地中转、无需再改。

## 代码结构（`Sources/`）

| 文件 | 职责 |
| --- | --- |
| `main.swift` | 入口，设为 `.accessory`（仅菜单栏） |
| `AppDelegate.swift` | 组装各组件、自动切换协调 |
| `Models.swift` | `ProxyConfig` 模型与 `ConfigStore`（持久化 + 线程安全快照） |
| `ProxyRelay.swift` | 本地中转：混合端口监听（HTTP/SOCKS5 自动识别）、解析请求、转发到 HTTP/SOCKS5/直连（命中忽略列表时直连）、双向管道 |
| `ProxyBypass.swift` | 代理忽略列表：默认条目、解析与匹配（域名 / 通配后缀 / IP / 网段） |
| `Socks5.swift` | SOCKS5 客户端握手（连接上游时使用，含用户名/密码认证） |
| `NetworkMonitor.swift` | 监听网络变化、计算网络标识（SSID / 网关） |
| `SystemProxy.swift` | 通过 `networksetup` 配置/取消系统代理（含忽略列表）；首次安装 sudoers 免密规则,之后 `sudo -n` 静默执行 |
| `MenuController.swift` | 菜单构建与所有菜单动作（含开机自启、改端口协调） |
| `ProxyManagerWindowController.swift` | 「管理代理」窗口：端口设置 + 配置列表 + 增删改 + 绑定网络 |
| `ConfigEditor.swift` | 添加/编辑配置的表单 |
| `BypassEditor.swift` | 编辑代理忽略列表的表单 |
| `EgressChecker.swift` | 出口检测：经本地中转请求各站点、查询出口 IP 信息 |
| `EgressCheckWindowController.swift` | 「出口检测」窗口 |
| `MainMenu.swift` | 隐藏的主菜单，让窗口和对话框里的 ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z / ⌘W / ⌘M 等快捷键生效 |
| `L.swift` + `*.lproj/Localizable.strings` | 多语言（中文 / 英文）文案查找 |
| `LaunchAtLogin.swift` | 开机自启（`SMAppService` 登录项）封装 |

## 已知限制

- 普通 HTTP（非 HTTPS）经 SOCKS5/直连时会强制 `Connection: close`（每连接一个请求），HTTPS 不受影响。
- 配置（含明文密码）保存在 `UserDefaults`；如需更高安全性可改用 Keychain。
- 正式发布版用 Developer ID 签名并经过公证；本地 Debug 构建也固定用同一张 Developer ID 证书签名（不用 ad-hoc），签名在多次构建之间保持不变。
- 免密依赖一条 sudoers 规则；若未安装（首次或被手动删除），「设为系统代理」会回退到管理员弹窗（启动/退出同理会弹一次）。
