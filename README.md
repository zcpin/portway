# Portway

本地端口转发管理工具，支持两类转发，共用同一套引擎与界面：

- **SSH 隧道**：把一个远端端口映射到本地，常用于安全地访问内网数据库、缓存等不对外暴露的服务
- **FRP 客户端**：管理 frpc 配置，把本地服务通过 frps 暴露出去，适合内网穿透与多地点组网

与上一版不同，本项目**不使用 WebView / Wails**：核心逻辑在 Go 里，界面是独立的 Flutter 桌面客户端（Windows / macOS / Linux 原生窗口）。隧道引擎有两种形态，客户端默认使用**进程内引擎**：

| | 进程内引擎（默认） | 独立 daemon |
|---|---|---|
| 形态 | Go 编译成动态库，加载进客户端进程 | 独立的无界面进程 |
| 调用方式 | dart:ffi 直接调用 | 本机 HTTP + WebSocket |
| 端口 / 令牌 / 发现文件 | 都不需要 | 每次启动重新生成 |
| 客户端退出后隧道 | 随之停止 | 继续运行 |
| 启动期握手 | 无 | 读发现文件 → 探活 → 鉴权 |

选进程内引擎作为默认，是因为独立 daemon 的启动要经过「发现文件 → 端口探活 → token 鉴权」这条链，任一环节陈旧或撞上竞态都会让界面卡在「正在连接」；进程内没有这条链，冷启动不需要等待任何握手。需要「客户端退出后隧道继续跑」时，可显式切回 daemon 模式（见 [引擎形态](#引擎形态)）。

## 架构

```
Flutter 客户端（原生窗口）
  ├── 进程内引擎（默认） ── dart:ffi ────▶  Go 动态库（同一进程）
  └── 独立 daemon        ── HTTP / WS ──▶  Go daemon（仅监听 127.0.0.1）
                                                    ├── SSH ──▶  远端主机
                                                    └── frpc ─▶  frps
```

两种形态复用同一套业务逻辑（`daemon/internal/app`），参数校验、返回结构与事件格式完全一致，因此可以随时互换：

- **无 WebView 依赖**：不需要 WebView2 Runtime，也没有 alpha 版框架的风险
- **界面可独立演进**：换 UI 技术栈不影响隧道逻辑
- **多进程可选**：需要隧道脱离界面常驻时，改用独立 daemon

FRP 部分把 [fatedier/frp](https://github.com/fatedier/frp) 作为库加载进同一个进程，不额外分发 frpc 可执行文件，也不为每份配置派生新进程。

## 目录结构

```
portway/
├── daemon/                    # Go 侧：业务逻辑 + 两种对外形态
│   ├── cmd/portway-daemon/     # 独立 daemon 入口
│   ├── cmd/portway-engine/    # 进程内引擎入口（buildmode=c-shared）
│   ├── internal/
│   │   ├── app/               # 业务门面：隧道、配置、密钥、日志缓冲
│   │   ├── embedded/          # 进程内引擎：包装 app，导出 FFI 符号
│   │   ├── server/            # HTTP API 与 WebSocket Hub
│   │   ├── config/            # 配置解析与读写
│   │   ├── frp/               # FRP 客户端：配置读写与 frpc 运行时
│   │   ├── manager/           # 多隧道管理
│   │   ├── tunnel/            # 单隧道：SSH 连接与端口转发
│   │   └── logger/            # 日志
│   ├── pkg/sshutil/
│   └── tools/wscheck/         # 调试工具：验证事件推送
└── client/                    # Flutter 桌面客户端
    └── lib/
        ├── models.dart
        ├── models/frp.dart    # FRP 客户端与代理模型
        ├── providers.dart     # 状态管理：挑选引擎形态并建立连接
        ├── services/
        │   ├── tunnel_engine.dart    # 引擎接口：两种实现的共同契约
        │   ├── embedded_engine.dart  # 进程内引擎（dart:ffi）
        │   ├── daemon_client.dart    # 独立 daemon（HTTP + WebSocket）
        │   └── daemon_discovery.dart # 服务发现（仅 daemon 模式）
        ├── pages/             # 隧道 / SSH 连接 / FRP / 密钥 / 日志
        └── widgets.dart
```

## 快速开始

### 1. 启动 daemon

```bash
cd daemon
go build -o bin/portway-daemon.exe ./cmd/portway-daemon
./bin/portway-daemon.exe -config portway.toml
```

首次运行会在配置路径不存在时自动创建一份最小配置。

### 1b. 开机自启（可选）

两种方式，按需要选一种即可：

```bash
# 用户级自启：随当前用户登录启动，无需管理员权限（桌面场景推荐）
portway-daemon autostart enable -config ~/.portway/config.toml
portway-daemon autostart status
portway-daemon autostart disable

# 系统服务：无需登录即可运行、崩溃自动重启，但需要管理员/root 权限
portway-daemon service install -config ~/.portway/config.toml
portway-daemon service start
portway-daemon service status
portway-daemon service stop
portway-daemon service uninstall
```

| | 用户级自启 | 系统服务 |
|---|---|---|
| 权限要求 | 无需管理员 | 需要管理员 / root |
| 运行身份 | 当前用户 | LocalSystem / root |
| 未登录时运行 | 否 | 是 |
| 崩溃自动重启 | 否 | 是 |
| 服务发现文件 | `~/.portway/daemon.json` | 系统公共目录（Windows 为 `%ProgramData%\portway`） |

> 两种方式的运行身份不同，服务发现文件也会写到不同位置。客户端会**依次检查全部候选位置并校验 token**，取第一个通过认证的实例；地址无效、进程已退出或 token 已过期的条目都会被跳过。

daemon 启动后会把连接信息写到发现文件：

```json
{
  "host": "127.0.0.1",
  "port": 54483,
  "token": "c480cb03...",
  "pid": 43224,
  "version": "dev",
  "config_path": "/home/me/.portway/config.toml"
}
```

端口默认由系统分配（`-addr 127.0.0.1:0`），避免多实例冲突；token 每次启动重新生成。客户端读取该文件完成自动连接，无需手工配置，也支持 IPv6 回环地址（如 `-addr [::1]:0`）。

**服务发现的候选位置**（按优先级）：

| 顺序 | 位置 | 何时写入 |
|---|---|---|
| 1 | `$PORTWAY_DATA_DIR/daemon.json` | 显式指定时（见下） |
| 2 | `<用户主目录>/.portway/daemon.json` | 前台运行 / 用户级自启 |
| 3 | Windows：`%ProgramData%\portway\daemon.json`<br>Linux / macOS：`/var/lib/portway/daemon.json` | 系统服务模式 |

设置 `PORTWAY_DATA_DIR` 可显式指定目录，daemon 与客户端都会以它为准（无需是管理员权限，便于自定义部署）：

```bash
PORTWAY_DATA_DIR=/opt/portway-data portway-daemon
PORTWAY_DATA_DIR=/opt/portway-data ./portway
```

> 系统公共服务目录下的发现文件以 `0755` / `0644` 权限写入，因为服务进程以 LocalSystem / root 运行，而客户端以普通用户身份读取。该文件包含访问令牌，因此同机其他用户也能读到它——在单用户机器上无碍，多用户机器上若不希望其他用户控制隧道，请改用用户级自启。

### 2. 构建进程内引擎

默认引擎是加载进客户端进程的动态库，需要先构建一次：

```bash
cd daemon
go build -buildmode=c-shared -o bin/portway.dll ./cmd/portway-engine
```

Windows 上 c-shared 需要 C 工具链，脚本会自动查找仓库内的
`.tools/mingw64/bin/gcc.exe`，再回退到 PATH 里的 `gcc`：

```powershell
pwsh scripts/build_engine.ps1 -Version 1.2.3
```

macOS / Linux 分别产出 `libportway.dylib` / `libportway.so`，用同一个脚本即可。
没有 C 工具链时：Windows 装 mingw-w64（winlibs / MSYS2），macOS 执行
`xcode-select --install`，Linux 装 `build-essential`。

> 没有构建动态库也可以直接用——客户端找不到库时会**自动回退到 daemon 模式**，
> 只是拿不到单进程的启动优势。

### 3. 启动客户端

```bash
cd client
flutter run -d windows        # 或 macos / linux
```

客户端启动时先找动态库：`PORTWAY_EMBEDDED_LIB` 指定的路径 → 客户端可执行文件同目录
→ 从客户端位置向上查找仓库里的 `daemon/bin/`。找到就加载进程内引擎；找不到则回退到
发现并连接独立 daemon。

daemon 模式下：若 daemon 未运行，且客户端旁带有 `portway-daemon.exe`（发布版已随程序分发），
客户端会**自动拉起它**并等待就绪；仅用 `flutter run` 调试时，会自动向上查找源码仓库里的
`daemon/bin/portway-daemon.exe`。拉起后 daemon 独立常驻：关闭或退出客户端都不影响隧道。
WebSocket 连接恢复后，客户端会自动同步完整隧道列表与运行状态，包括离线期间的增删改。

### 3b. 引擎形态与切换

顶部横幅会显示当前用的是哪种引擎：进程内引擎显示「已就绪 · 进程内引擎」，
daemon 显示「已连接 http://127.0.0.1:<端口> · 用户进程 / 系统服务」。

两种形态的取舍：

| 关心的事 | 用哪个 |
|---|---|
| 冷启动立刻可用、不要握手竞态 | 进程内引擎（默认） |
| 关掉客户端窗口后隧道继续跑 | 独立 daemon |
| 多个客户端共用一套隧道 | 独立 daemon |
| 切换到独立部署的远端/系统服务实例 | 独立 daemon |

切换方式：

```bash
# 强制使用独立 daemon（例如动态库加载失败时绕过）
PORTWAY_ENGINE=daemon ./portway

# 强制使用进程内引擎
PORTWAY_ENGINE=embedded ./portway

# 开发时直接指向构建产物
PORTWAY_EMBEDDED_LIB=/path/to/portway.dll ./portway
```

不设置 `PORTWAY_ENGINE` 时：动态库存在就用进程内引擎，否则用 daemon。

> 进程内引擎与界面同进程，**客户端退出即隧道停止**，也没有「系统服务」这一形态；
> 托盘收进托盘不会停掉隧道，只有真正退出程序才会。工作区在进程内模式下映射为一份配置文件，
> 每个工作区是一个独立实例。

顶部实例菜单可以选择自动发现的 daemon，或创建独立工作区。工作区配置与发现文件放在 `~/.portway/workspaces/<工作区标识>/`，名称和当前选择保存在 `~/.portway/workspaces.json`。新工作区从空配置启动，可再从「设置」导入配置。选定实例离线时保持该选择；需要切换时可手动选择其他实例或「自动选择实例」。切换会关闭旧客户端连接并重新加载列表、密钥、日志和设置，不停止原 daemon 的隧道。

### 3. 配置隧道

复制 `daemon/portway.example.toml` 为 `portway.toml`，或在客户端界面中添加 SSH 连接与隧道。

隧道可引用已有 SSH 连接，也可手动填写 SSH 主机、用户和私钥路径。编辑已有配置时会保留 `host_key_check`、`known_hosts_file` 和私钥路径；重连策略可选择「跟随全局设置」，重连间隔留空也会保留全局继承。

隧道卡片显示连接中、已连接、重连中、失败或停止，以及最近错误、重试次数和连接时间。SSH 连接编辑器的「测试连接」会测试当前填写的配置并显示结果，不需要先保存，也不会启动端口转发。

隧道卡片菜单的「诊断连接」检查已保存配置的监听端口、SSH 认证与跳板链，以及目标 TCP 服务，并显示各项耗时、失败原因和可复制的报告。本地转发通过 SSH 检查远端目标，反向转发检查本机目标；SOCKS5 没有固定目标，会明确标记为未检查。已停止的反向隧道不会申请远端监听端口，该项需启动后验证。诊断最多运行 10 秒，不保存配置、不启停隧道，也不验证数据库账号或业务协议；关闭诊断窗口或切换实例会取消请求。

隧道支持分组、搜索和勾选后批量启停，结果会逐条展示。卡片菜单的「复制配置」会生成新名称，并选择一个尚未被配置占用的本地端口，确认后保存。`group` 为可选分组；`auto_start = false` 可关闭随 daemon 启动时自动连接，仍能手动启动，修改该开关不会中断当前连接。旧配置缺省时自动启动。

## 典型场景：本地连远端 MySQL

私钥**不上传、不复制**，配置里只记录本地文件路径（支持绝对路径、`~` 开头、相对路径）：

```toml
[[ssh_connections]]
name = "prod-server"
host = "example.com:22"
user = "root"
key_file = "~/.ssh/id_ed25519"

[[tunnels]]
name = "mysql-prod"
ssh_connection = "prod-server"
local_port = 13306
remote_host = "127.0.0.1"
remote_port = 3306
```

> 重连字段（`reconnect_strategy` / `reconnect_interval` / `max_reconnect_attempts`）可以省略：
> 此时使用**全局默认值**，见 `portway.example.toml` 顶部注释，或在客户端「设置」页里修改。

启动后即可连接本地端口：

```bash
mysql -h 127.0.0.1 -P 13306 -u your_user -p
```

**主机密钥校验**：默认按 `~/.ssh/known_hosts` 校验远端主机密钥（与 `ssh` 命令一致）。若目标主机还不在该文件里，先执行：

```bash
ssh-keyscan example.com >> ~/.ssh/known_hosts
```

也可以在 SSH 连接上设置 `known_hosts_file` 指定其它文件，或在可信网络中设置 `host_key_check = "insecure"` 关闭校验。

SSH 连接和直连隧道编辑器均可选择私钥文件或 **SSH agent** 认证（`auth_method = "agent"`，可选 `agent_socket`）。Windows 默认连接 OpenSSH 的 `\\.\pipe\openssh-ssh-agent`，Linux/macOS 使用 `SSH_AUTH_SOCK`。daemon 必须能访问其运行身份下的 agent。

带口令的私钥可在编辑器或「密钥」页解锁。口令只用于本次解锁，解析后的密钥保存在 daemon 内存；daemon 重启后需要再次解锁。锁定影响后续认证，已建立的连接继续运行，原私钥文件不会被改写。

编辑器的「查看主机指纹」只探测目标主机公钥；经过跳板时先按配置认证跳板。确认信任后会再次核对指纹再写入指定 known_hosts，并启用校验。主机密钥变化时需要明确选择「替换并信任」，其他主机的信任记录会保留。

### 转发类型与跳板

`mode` 缺省为 `local`，保持原来的本地端口转发。`remote` 把远端监听端口转发到本机目标；`dynamic` 提供 SOCKS5 CONNECT 代理，支持 IPv4、IPv6 和由 SSH 服务端解析的域名，不支持 UDP。`local_host` 缺省为 `127.0.0.1`，本地和动态代理监听仅允许回环地址。

```toml
[[tunnels]]
name = "reverse-web"
mode = "remote"
ssh_connection = "prod-server"
local_host = "127.0.0.1"
local_port = 8080
remote_host = "127.0.0.1"
remote_port = 18080

[[tunnels]]
name = "socks-proxy"
mode = "dynamic"
ssh_connection = "prod-server"
local_port = 1080

[[ssh_connections]]
name = "internal-host"
host = "10.0.0.2:22"
user = "alice"
key_file = "~/.ssh/id_ed25519"
proxy_jump = ["prod-server"]
```

`proxy_jump` 可设置在 SSH 连接或直连隧道上，按顺序引用 SSH 连接名称；编辑器中每行填写一个名称。引用连接自身的跳板链会展开，重复、循环、缺失引用以及超过 8 跳的链会被拒绝。每个跳板使用自身的认证和主机校验配置；连接超时覆盖完整链，停止隧道时会关闭所有跳板。反向监听是否允许由远端 SSH 服务的转发策略决定。

## FRP 代理

「FRP」页管理 frpc 客户端：每个客户端对应一份**frp 原生 TOML** 配置，放在 `<配置目录>/frp/clients/<名称>.toml`（默认 `<用户主目录>/.portway/frp/clients/`，随工作区变化）。文件内容就是 frpc 自己的配置格式，因此可以直接交给官方 frpc 使用；反过来，手工写的 frpc 配置放进这个目录也会出现在列表里。

```toml
serverAddr = "frps.example.com"
serverPort = 7000

[auth]
method = "token"
token = "your-token"

[transport.tls]
enable = true

# 界面用的元数据写在 frp 原生字段里，不新增私有段
[metadatas]
mgrGroup = "生产"

[[proxies]]
name = "mysql"
type = "tcp"
localIP = "127.0.0.1"
localPort = 3306
remotePort = 13306
```

界面上没有暴露的字段（OIDC、transport 细节、插件与健康检查参数等）在编辑其它字段时**原样保留**，不会被抹掉。

### 启停与热更新

- 客户端可以单独启停；`metadatas.mgrAutoStart`（默认为真）决定引擎启动时是否自动拉起它
- 代理的增删改与启用开关走 frp 的**热更新**通道：与 frps 的连接保持不变，改动随即生效
- 服务器地址、认证方式、TLS 这类影响连接本身的改动会重启该客户端，改其它字段不会
- 服务器暂时不可达时客户端保持运行并重试，不会自行退出：卡片显示「运行中」，代理显示「连接中」
- 直接用编辑器改配置文件也会被列出来，但**运行中的客户端不会自动重读**：改完点一次「重启」即可

### 代理类型

| 类型 | 用途 | 界面字段 |
|---|---|---|
| `tcp` / `udp` | 把本地服务暴露到 frps 的远端端口 | 本地地址、本地端口、远端端口（留空或填 0 表示由服务端分配） |
| `http` / `https` / `tcpmux` | 按域名路由到本地服务 | 本地地址、本地端口、自定义域名、子域名 |

访问端（`stcp` / `xtcp` / `sudp` 的 visitor）会被列出并可以启停、删除，但暂不支持在界面上编辑。

### 日志

frp 自身的日志并入「日志」页，每条带客户端名前缀（形如 `[<客户端名>] ...`），可直接按名字过滤。日志级别由「设置」页的全局级别统一控制。

## 客户端托盘

关闭窗口时会弹出确认（可在「设置」页改成默认直接收进托盘或直接退出），可选：

- **收进托盘** —— 程序继续在后台运行，隧道不受影响；点击托盘图标或菜单「显示窗口」恢复
- **退出程序** —— 完全关闭客户端（daemon 与隧道仍在运行）

托盘菜单显示当前实例、运行中的隧道数量，以及按分组排列的隧道。可直接启停单条隧道或整个分组，复制本地连接地址（反向转发复制远端监听地址）。批量操作中有失败项时会显示主窗口并提示具体隧道；切换工作区或重新连接后，旧菜单操作会失效。

### 休眠与换网恢复

daemon 在 Windows 上监听系统唤醒、地址和路由变化，并在各平台每 2 秒检查网卡地址与时钟间断。检测到变化后，先快速探测已有 SSH 连接，健康连接继续使用；失效连接、正在拨号或退避等待的隧道会重新连接。这项能力在客户端退出后仍然有效。

重试耗尽会保留此前的启动意图，下一次唤醒或换网时再尝试。手动停止会取消该意图；未启动的隧道不会自动启动。处于等待恢复状态时，可以在隧道卡片或托盘菜单选择「停止自动恢复」。这些运行意图只在当前 daemon 会话内有效，daemon 重启仍按配置中的 `auto_start` 启动。

客户端运行时，连续失败 3 次或重试耗尽会显示一次桌面通知，之后成功连接再通知一次；同一次故障的重复推送不重复通知。通知需操作系统允许，Windows 首次通知时会注册应用的开始菜单快捷方式，点击通知可以显示主窗口。

### 常用连接

点击隧道卡片的星标可收藏，收藏会排在列表前面；「仅看收藏」可筛选常用隧道。卡片菜单中的「上移 / 下移」调整当前可见列表中的顺序，收藏和普通隧道分别排序。托盘增加收藏入口，并使用相同的固定顺序。

收藏、顺序和打开方式保存在 `~/.portway/connection_preferences.json`，按 daemon 配置文件路径隔离。重启 daemon、更换端口或令牌不会丢失偏好；在编辑器中改名会同步迁移对应偏好。偏好文件读取失败时保留原文件，可修复后点击刷新重新读取。

以下快捷键在隧道页面生效（macOS 用 `⌘` 代替 `Ctrl`）：

| 快捷键 | 操作 |
|---|---|
| `Ctrl+F` | 聚焦搜索框 |
| `Ctrl+N` | 新建隧道 |
| `Ctrl+Enter` | 启停选中的隧道；未勾选时可启停唯一的搜索结果 |
| `Ctrl+Alt+1` ～ `Ctrl+Alt+9` | 按固定顺序启停前九条收藏 |

本地转发隧道的卡片菜单可「配置打开方式」：选择 http/https 网页模板，或本机程序及其参数。网址和参数支持 `{host}`、`{port}`，会替换为本地监听地址和端口；程序参数每行一个，不需要为带空格的参数额外加引号。Windows 选择完整的 `.exe` 路径，macOS 也可填写 `.app` 路径。

配置后，卡片和托盘可以「打开服务」或「启动并打开服务」。未连接时先启动并等待 SSH 与本地监听就绪，重复点击会合并；切换实例、手动停止或等待超时会取消打开，超时本身不会停止隧道。目标服务的 TCP 可达性仍可通过「诊断连接」检查。反向转发与 SOCKS5 支持收藏和快捷启停，外部打开仅用于本地端口转发。

## 端口占用查询

「端口」页列出本机所有被占用的端口及其占用进程，用于排查「端口已被占用」这类启动失败。

列表每行显示协议、监听地址与端口、进程名、PID、用户和启动时间，并支持：

- **搜索** —— 端口号、PID、进程名、可执行文件路径、地址都能匹配；精确匹配优先，其次是前缀和子串
- **筛选** —— 按协议（TCP / UDP）、监听范围（全部 / 仅回环 / 指定地址）、是否仅显示非系统进程
- **结束进程** —— 确认后终止占用进程，并重新扫描列表
- **定位到进程目录** —— 在文件管理器中打开可执行文件所在目录并选中它

隧道占用的本地端口会标出对应的隧道名。隧道编辑器的本地端口旁有「检测占用」按钮，可在保存前确认端口是否空闲；**检测失败不会阻断保存**，因为端口检测是辅助信息而不是校验规则。

### 协议与状态

TCP 只列出处于监听（LISTEN）状态的端口。UDP 没有连接状态机，所有绑定都列出并标注为「UDP 绑定」——UDP 的 `0.0.0.0` 表示接受任意来源的数据报，**不等于在监听连接**，不要按 TCP 的直觉理解。

### 权限

进程名、路径、用户等信息受操作系统权限限制：

- Windows 上非管理员可以看到大部分进程名和路径，个别受保护进程除外
- Linux 上非 root 只能读到**自己启动的**进程占用的端口，其他端口会显示「无法确定占用进程」
- macOS 依赖 `lsof`，系统自带；若缺失需通过 Homebrew 安装

读不到信息时列表**不会隐藏条目**，而是如实显示端口被占用但归属未知，并在顶部提示可能需要管理员权限。读不到和「没有」是两回事，隐藏会让用户误判端口空闲。

结束进程会拒绝 PID 0/4、Portway 自身进程和系统关键进程。**Windows 上没有优雅终止**：一律等价于强制终止，进程没有机会保存数据，界面对此有明确提示。保护规则是尽力而为的，真正的边界由操作系统决定。

### 性能

扫描本身很快（Windows 上约 10ms）。进程命令行需要额外查询，开销较大，因此**默认不查**，只在展开行或搜索时按需补全。自动刷新**默认关闭**，开启后每 5 秒一次，并在你操作菜单或确认框时暂停。

## 客户端设置与关于

左侧导航除隧道管理外，还有「设置」与「关于」两个页面：

- **设置**：
  - 关闭窗口行为的默认动作（客户端本地偏好，存于 `~/.portway/client_settings.json`）
  - 隧道重连的**全局默认值**（重连策略 / 间隔 / 最大次数 / 日志级别），写入 daemon 配置，
    未单独配置这些字段的隧道回退使用；保存后受影响的运行中隧道会重启以应用新配置
  - 日志级别在保存或重新加载配置成功后立即生效；无效写入请求会在保存前被拒绝，写盘失败会保留原配置和运行状态
- **关于**：程序简介、快速上手步骤、GitHub 仓库地址

「设置 → 配置导入与备份」支持导出 TOML、读取文件或粘贴配置。导入上限为 256 KiB，可合并并覆盖同名项，或替换完整配置；必须先预览再确认。如果预览后配置被修改，需要重新预览。每次成功应用前都会在配置文件旁的 `<配置文件名>.backups` 目录保存原文件；恢复备份同样经过预览，并会再次备份当前配置。备份列表显示最近 100 项，文件不会自动清理。

## WebDAV 数据同步

「设置 → WebDAV 数据同步」通过标准 WebDAV（PROPFIND / MKCOL / GET / PUT / DELETE）在多台设备间同步数据，全程手动触发，不会自动覆盖。

- **连接配置**：服务器地址、远端目录、用户名与密码/应用密码、自定义 `User-Agent`（部分 WebDAV 服务会限制默认 UA），支持「测试连接」与「初始化远端目录」。凭据仅保存在本机 `~/.portway/webdav_sync.json`（Unix 下权限收紧为 `0600`），不进入 daemon 配置、导出文件或日志。
- **可选数据项**（逐项勾选）：
  | 数据项 | 本地范围 | 同步方式 |
  |---|---|---|
  | 隧道与 SSH 连接 | 当前实例的 `config.toml` | 下载时走引擎校验、备份与合并，保留本地独有项 |
  | FRP 客户端配置 | 当前配置目录的 `frp/clients/*.toml` | 逐文件同步，下载后尝试重启对应客户端 |
  | 收藏、排序与打开方式 | `connection_preferences.json` | 原子写入并刷新界面 |
  | 客户端偏好与更新设置 | `client_settings.json`、`update_settings.json` | 不含 WebDAV 凭据本身 |
  | 工作区配置 | `workspaces.json` 与各工作区配置 | 逐文件同步 |
- **冲突处理**：远端以 `manifest.json` 记录各数据项的文件哈希，本机以 `webdav_sync_state.json` 记录上次同步时两侧的哈希基线。两侧都未变则跳过；仅一侧变化则按所选方向同步；两侧均有修改或首次同步时两侧都有数据，会弹出逐项确认（保留本地上传 / 使用远端下载 / 跳过），绝不静默覆盖。
- **安全边界**：私钥文件内容**永不上传**，配置里只保留本机私钥路径；上传的目标主机与路径均做校验，SHA256 哈希用于识别变化与冲突，不加密远端文件，因此请使用可信的 WebDAV 服务或 HTTPS。

## 命令行

```
portway-daemon                      前台运行
portway-daemon autostart <动作>     用户级开机自启
portway-daemon service <动作>       系统服务托管
```

`autostart` 动作：`enable` / `disable` / `status`
`service` 动作：`install` / `uninstall` / `start` / `stop` / `restart` / `status`

| 参数 | 说明 |
|---|---|
| `-config` | 配置文件路径 |
| `-addr` | 监听地址，默认 `127.0.0.1:0`（端口由系统分配） |
| `-no-auth` | 关闭 token 认证（仅限可信本机环境） |
| `-log-level` | 启动时覆盖日志级别：`debug/info/warn/error` |
| `-hide-console` | 隐藏控制台窗口（开机自启自动带上） |
| `-version` | 显示版本 |

## API

所有接口前缀 `/api`，除 `/api/health` 外都需要在请求头携带 `X-Auth-Token: <token>`（或 `Authorization: Bearer <token>`）。

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/api/health` | 健康检查（免认证） |
| GET | `/api/tunnels` | 隧道列表（含运行状态） |
| POST | `/api/tunnels` | 新增隧道 |
| POST | `/api/tunnels/batch` | `action=start/stop`、`names`；返回每条隧道的成功/错误，重复操作幂等 |
| PUT | `/api/tunnels/{name}` | 更新隧道 |
| DELETE | `/api/tunnels/{name}` | 删除隧道 |
| POST | `/api/tunnels/{name}/start` | 启动 |
| POST | `/api/tunnels/{name}/stop` | 停止 |
| POST | `/api/tunnels/{name}/restart` | 重启 |
| POST | `/api/tunnels/{name}/diagnose` | 检查监听、SSH 和目标 TCP，返回各项 `ok/failed/skipped` 状态、耗时和原因；不启停隧道 |
| GET/POST/PUT/DELETE | `/api/ssh-connections[/{name}]` | SSH 连接增删改查 |
| POST | `/api/ssh-connections/test` | 测试待保存 SSH 配置，返回 `ok`、`elapsed_ms` 和错误 |
| POST | `/api/ssh-connections/host-key` | 查看目标主机指纹，跳板按配置认证，目标不发送认证凭据 |
| POST | `/api/ssh-connections/trust` | 确认 `connection`、`fingerprint`，变更密钥需 `replace=true` |
| GET | `/api/keys` | 配置中引用的私钥列表（含是否存在） |
| GET | `/api/keys/stat?path=<路径>` | 校验私钥路径对 daemon 是否可读 |
| POST | `/api/keys/unlock` | 使用 `path`、`passphrase` 解锁私钥，口令不保存 |
| POST | `/api/keys/lock` | 锁定 `path` 对应的内存私钥 |
| GET | `/api/frp/clients` | FRP 客户端列表（含各自的代理与运行状态） |
| POST | `/api/frp/clients` | 新建 FRP 客户端 |
| PUT/DELETE | `/api/frp/clients/{name}` | 更新 / 删除 FRP 客户端 |
| POST | `/api/frp/clients/{name}/start`\|`stop`\|`restart` | 启停单个客户端 |
| POST | `/api/frp/clients/{name}/proxies` | 新增代理 |
| PUT/DELETE | `/api/frp/clients/{name}/proxies/{proxy}` | 更新 / 删除代理（改名也走 PUT） |
| POST | `/api/frp/clients/{name}/proxies/{proxy}/toggle` | `enabled` 为真/假；走热更新，不重连 |
| GET | `/api/logs` | 日志缓冲 |
| GET | `/api/ports` | 本机端口占用列表，支持 `q`/`protocol`/`scope`/`system`/`with_command_line` 筛选 |
| GET | `/api/ports/check?port=<端口>` | 检测单个端口是否被占用，可选 `protocol` |
| POST | `/api/ports/kill` | 结束占用端口的进程，`pid` 必填、`force` 可选 |
| POST | `/api/ports/reveal` | 返回进程可执行文件路径（`pid` 必填）；实际打开由客户端执行 |
| GET | `/api/status` | 所有隧道的运行状态（`{名称: 是否运行}`） |
| POST | `/api/update/shutdown` | 升级助手携带当前 `pid` 请求退出；仅允许有 token 的用户进程，系统服务拒绝此操作 |
| POST | `/api/reload` | 重新加载配置 |
| GET | `/api/config` | 全局配置（日志级别、重连默认值） |
| PUT | `/api/config` | 更新全局配置（未单独配置的隧道会套用新默认值并重启） |
| GET | `/api/config/export` | 导出 TOML 和当前修订号 |
| POST | `/api/config/preview` | 校验 `content`、`mode=merge/replace` 并预览变更 |
| POST | `/api/config/import` | 使用预览返回的 `revision` 导入并先备份，版本冲突返回 409 |
| GET | `/api/config/backups[/{name}]` | 列出备份或读取指定备份，读取后可按替换模式预览/导入 |
| GET | `/ws` | WebSocket 事件流 |

写接口的请求体上限为 1 MiB，字段名写错会直接返回 400。

WebSocket 事件格式：

```json
{"type": "status", "status": {"mysql-prod": true}}
{"type": "log", "log": {"timestamp": "...", "level": "info", "message": "...", "tunnel": "mysql-prod"}}
{"type": "frp_snapshot", "frp_snapshot": [{"name": "prod-frpc", "running": true, "proxies": []}]}
```

每次连接或重连 `/ws` 时，daemon 会主动发送 `snapshot` 事件，其 `snapshot` 字段与 `/api/tunnels` 的完整列表格式相同（没有隧道时为 `[]`），随后发送兼容旧客户端的 `status` 事件；FRP 列表以 `frp_snapshot` 单独推送，结构与 `/api/frp/clients` 相同。配置增删改及重新加载也会推送快照；周期状态广播仍只在状态变化时发送（FRP 的代理连接状态由 frp 自行推进，因此也靠这条轮询兜底）。

`runtime` 事件以隧道名为键，包含 `is_running`、`desired_running`、`state`、`last_error`、`retry_count`、`connected_at`；这些字段也包含在列表快照中。`is_running` 表示运行任务仍存活，`desired_running` 表示用户仍希望保持连接（包括重试耗尽后等待网络变化恢复），`state=connected` 表示 SSH 连接和转发监听均已建立。详细状态变化最多在下一次 2 秒轮询时推送。

调试事件推送可用：

```bash
cd daemon
go build -o bin/wscheck.exe ./tools/wscheck
./bin/wscheck.exe ws://127.0.0.1:<port>/ws <token>
```

## 安全模型

daemon **只监听回环地址**，并且：

- 每次启动生成随机 token，客户端从发现文件读取
- 刻意**不设置 CORS 响应头**——浏览器中的恶意页面无法跨域访问本服务，而原生客户端不受同源策略限制
- 私钥只记录路径、不复制文件，daemon 按运行身份读取，因此私钥权限需对 daemon 的运行身份开放
- SSH 主机密钥默认按 `~/.ssh/known_hosts` 校验；可在 `ssh_connections`（或直连配置的 `tunnels`）上设置 `host_key_check = "insecure"` 关闭校验，或用 `known_hosts_file` 指定其它文件
- TCP 拨号与 SSH 握手共用 30 秒超时；隧道建立后每 30 秒发送一次 SSH keepalive，单次响应最多等待 30 秒，超时后关闭连接并按 `reconnect_strategy` 自动重连

## 开发

扩展计划及逐项实施进度见 [扩展实施记录](docs/extension-roadmap.md)。

```bash
# daemon：构建、静态检查、测试（CI 中带 -race 运行）
cd daemon
go build ./...
go vet ./...
go test ./...

# 进程内引擎动态库（c-shared；需要 C 工具链）
pwsh ../scripts/build_engine.ps1          # Windows
# go build -buildmode=c-shared -o bin/libportway.so ./cmd/portway-engine  # Linux / macOS

# client：依赖、静态检查、测试
cd client
flutter pub get
dart analyze
flutter test
```

### 应用图标

图标资源（Windows 多尺寸 ICO、托盘图标、macOS 图标集）统一由 `scripts/generate_app_icon.py`
从原始设计稿 `client/assets/icon_source.png` 生成。换设计只需替换这张源图再重跑脚本
（需要 Pillow；仅本机生成时需要，不参与构建）：

```bash
python scripts/generate_app_icon.py            # 覆盖全部图标资源
python scripts/generate_app_icon.py --preview  # 只出 docs/icon-preview-*.png 对照图
```

轮廓在 ≤32px 的档位改用参数化矢量模型渲染（原稿缩这么小会糊成一团），配色从源图采样
二维颜色场；>32px 直接重采样源图，与设计稿逐像素一致。Windows 的 .ico 中 ≤64px 存
32bpp DIB、128/256 存 PNG，桌面快捷方式与安装程序取到的都是对应尺寸的原生位图。

`client/test/embedded_engine_ffi_test.dart` 会真的加载 `daemon/bin/` 里的动态库，
验证 Dart 声明与 Go 导出符号、句柄宽度、字符串释放方式和 `{"ok":..}` 信封格式对得上；
动态库不存在时该文件整体跳过，因此只跑 Dart 逻辑的 CI 不会因此变红。

每次 push / PR 会由 `.github/workflows/ci.yml` 执行以上检查（Go 侧含 `gofmt` 校验与 `-race` 测试），以及发布版本解析和 Release 发布逻辑的测试。脚本测试也可在仓库根目录运行：

```powershell
pwsh -NoProfile -File scripts/test_release_version.ps1
```

```bash
bash scripts/test_release_publish.sh
```

Windows 发布任务还会编译安装器并测试自启动路径匹配与旧版本卸载逻辑。安装 Inno Setup 6 后，可运行：

```powershell
pwsh -NoProfile -File scripts/test_autostart_cleanup.ps1
pwsh -NoProfile -File scripts/test_legacy_install.ps1
```

两个测试都使用临时夹具，不执行产品安装或卸载，也不修改自启动注册表。

## 打包安装包（Windows）

一键脚本会同时产出**安装包**与**便携 zip** 两种形式：

```bash
scripts/build_windows.bat [版本号]
```

产物在 `dist/`：

- `portway-setup-<版本>.exe` —— Inno Setup 安装程序
- `portway-portable-<版本>.zip` —— 便携版，解压即用

步骤：`flutter build windows --release` → 构建进程内引擎动态库并拷入客户端发布目录
（同目录是客户端加载引擎的前提）→ `go build` daemon 并拷入同一目录（回退引擎，同时供
`mark-portable` 使用）→ 复制示例配置 → Inno Setup 打包 → 压缩便携 zip。

省略版本号时，脚本从 `client/pubspec.yaml` 读取版本。传入 `1.2.3` 或 `v1.2.3` 均生成带 `v1.2.3` 的文件名、引擎版本、daemon 版本与便携版清单。客户端和安装包的数字版本为 `1.2.3`，本地构建默认使用构建号 `1`；
CI 通过额外的 `[build-name] [build-number]` 参数传入数字版本及运行序号。缺少 Inno Setup 时
只跳过安装包，仍然生成便携 ZIP。

引擎动态库构建失败会直接中断发布（避免悄悄发出一个退化为 daemon 模式的包）；
确实需要跳过时设 `SKIP_ENGINE=1`。

前置条件：

- Flutter / Go / VS Build Tools 在 PATH
- 构建进程内引擎需要 C 工具链：mingw-w64 的 gcc（winlibs / MSYS2），
  或把 gcc 放到 `.tools\mingw64\bin\gcc.exe`
- 打包安装程序需要 Inno Setup 6（未安装时脚本会跳过安装包、仍产出便携 zip）：
  `winget install JRSoftware.InnoSetup`

### GitHub Actions 发布

推 `v*` 标签（或手动触发 `Actions → Release → Run workflow`）会在各平台 runner 上构建并上传产物，推送标签时还会统一发布到对应的 GitHub Release：

```bash
git tag v1.2.3
git push origin v1.2.3
```

发布构建先复用 CI，通过 Go、Flutter 和发布脚本检查后再打包。CI 与发布使用固定的 Flutter `3.44.9`。

发布附件必须由对应标签的源码重新构建。更新器按完整标签查找文件，并核对便携版清单和程序版本。手动发布 Windows 包时，在仓库根目录执行以下命令校验安装包和 ZIP，校验通过后会生成 `dist/SHA256SUMS-windows`。

```powershell
pwsh -NoProfile -File ./scripts/verify_windows_release.ps1 -Version v1.2.3 -BuildName 1.2.3 -BuildNumber 1
```

标签必须是 `v` 开头的语义版本（例如 `v1.2.3` 或 `v1.2.3-rc.1`）。手动从分支构建时，产物版本为 `ci-<运行序号>`，客户端数字版本取自 `client/pubspec.yaml`；标签构建则取标签中的数字版本。客户端与安装包的构建号统一使用 GitHub Actions 运行序号。

带预发布段的标签（如 `-rc.1`、`-beta`）会标记为 GitHub Pre-release，并且不会设为 Latest；重跑已有版本时也会同步该标记。仅构建元数据包含连字符（如 `v1.2.3+build-rc.1`）的版本仍按正式版处理。

已有草稿 Release 会在全部附件上传成功后正式发布，并检查其已退出草稿状态；附件上传失败时保留草稿，便于修复后重跑。

各平台产物：

| 平台 | 产物 |
|---|---|
| Windows | `portway-setup-<版本>.exe`（安装包）+ `portway-portable-<版本>.zip`（便携版） |
| Linux | `portway-portable-<版本>-linux-x64.tar.gz` |
| macOS | `portway-portable-<版本>-macos-<arch>.zip`（跟随 runner 架构，arm64 / amd64） |

> macOS 为 ad-hoc 签名、未公证，分发给其它 Mac 首次需右键「打开」绕过 Gatekeeper；
> 正式分发建议补上 Developer ID 签名与 notarization。

Linux 便携版需要系统提供 GTK 3、Ayatana AppIndicator（或 AppIndicator）及 libnotify 运行库；发布工作流会显式安装对应的开发依赖。

### 检查更新与便携升级

「设置 → 版本与升级」可以配置 GitHub 仓库、可选 API 镜像源、检查渠道与启动自动检查；版本按语义版本比较，构建元数据不影响排序；开发和 CI 构建会说明无法比较。检查使用本地随包工具，不依赖当前选中的 daemon。发布来源由 GitHub Actions 的 `GITHUB_REPOSITORY` 注入，支持 fork；本地构建默认使用 `zcpin/portway`。

启动时若开启了自动检查，发现新版本会在顶部显示升级提示，可一键下载校验并升级；也可以在设置页手动检查或指定要下载的产物。版本信息保存在 `~/.portway/update_settings.json`，不包含任何令牌。

自定义仓库与镜像源通过 `-repository owner/repo` 和 `-api-base https://mirror.example` 传给更新工具。镜像源必须是 HTTPS源（本机回环代理可用 `http://127.0.0.1:端口`），不含路径、账号与查询参数；产物 URL 仍限制在 GitHub 与所配置的镜像主机内，并逐项校验 `SHA256SUMS-*`。高级用户也可在设置中指定更新工具路径（开发时未打包 daemon 时用于指向自编译的 `portway-daemon`）。

下载会匹配 Windows x64、Linux x64 或 macOS amd64/arm64 产物，并验证该 Release 的 `SHA256SUMS-*`。未通过大小或 SHA256 校验的文件不会用于安装。下载保存在系统用户缓存目录的 `portway/updates/` 下，界面可以打开对应目录。GitHub 仓库不可用、请求限流或缺少匹配产物时会显示错误。

正式便携包带有 `portway-portable.json`（macOS 位于 `.app/Contents/MacOS/`），安装器不包含此文件。确认「升级便携版」后，工具再次校验包、版本、仓库与平台，并在安装目录旁展开新版本；助手从独立缓存目录运行，等待客户端退出，停止此安装的用户 daemon，然后备份并替换整个程序目录。所有用户配置及工作区保留在原位置，原有 daemon 按原配置重新启动。安装目录内存在用户配置时会拒绝自动替换，需先迁移到用户目录。

新程序会在首帧后向助手确认启动。替换或启动失败会恢复原程序；原程序备份位于安装目录旁的 `.portway-backup-*`。结果和助手日志保留在缓存的 `apply-*/` 目录，设置页也会显示上次结果。该检查覆盖启动阶段；运行后发现业务问题仍可退出程序后手动恢复备份。备份和失败的暂存目录不自动清理。

安装版的一键升级会先下载并校验安装包，再从缓存目录启动独立助手等待客户端退出，随后停止同一安装目录中当前会话的用户级 daemon，最后以 `/VERYSILENT /NORESTART /SP-` 静默安装（`update launch-installer` / `apply-installer`），避免安装目录被运行中的程序占用。系统服务不属于当前会话，需先由服务管理器停止，再手动更新并重启。

自动升级需要安装目录及其父目录可写，且同一安装的其他客户端已退出。每个便携 daemon 在运行期间持有共享锁；仍有系统服务或未登记的实例使用该目录时会拒绝替换。安装版支持一键升级；系统服务需要先由服务管理器停止，再手动更新并重启。macOS GitHub 分发版本关闭 App Sandbox，以支持独立工作区、外部更新助手和普通用户目录访问；仍使用前述 ad-hoc 签名。

命令行也可检查和下载（输出 JSON）：

```powershell
.\portway-daemon.exe update info
.\portway-daemon.exe update check -channel stable
.\portway-daemon.exe update download -tag v1.2.3 -kind portable
.\portway-daemon.exe update check -repository owner/repo -api-base https://mirror.example
```

`update prepare`、`launch`、`apply`、`launch-installer`、`apply-installer` 为客户端与外部助手的内部协议；`mark-portable` 仅由构建脚本在完整 bundle 内调用。CI 在 Linux 运行竞态检查，并在 Windows/macOS 运行临时夹具升级测试。

安装程序为**按用户安装**（无需管理员权限），默认安装到
`%LOCALAPPDATA%\Programs\Portway`，创建开始菜单与桌面快捷方式。
安装向导始终显示「选择目标位置」页，可改到任意目录——包括覆盖安装时。
卸载时会移除指向本安装目录的用户级自启动项；指向其他安装目录的条目会保留。用户目录 `~/.portway/` 中的配置与服务发现文件会保留。

项目曾用名「SSH 隧道管理器 / SSH Tunnel Manager」，旧版安装目录是
`%LOCALAPPDATA%\Programs\SSH Tunnel Manager`。新旧版本共用同一个 `AppId`，
Inno Setup 因此把它们视为同一产品：直接覆盖安装会沿用注册表里的旧路径，继续装进
旧目录。安装程序因此在开始前**先静默卸载已安装的旧版本**（见
`scripts/legacy_install.iss`），再走全新安装流程，装到名字正确的目录。

卸载只针对本项目：读的是同一 `AppId` 的卸载信息，且限定当前用户（`HKCU`）下登记的，
不碰其他软件，也不碰用户配置目录 `~/.portway`。若当初选择「为所有用户安装」（`HKLM`），
静默卸载需要管理员权限而本安装程序是 `PrivilegesRequired=lowest`，这种情况留给
Inno Setup 自己的升级逻辑处理。

需要管理员级（Program Files）安装时，把 `installer.iss` 里的
`PrivilegesRequired=lowest` 改为 `admin`、`DefaultDirName` 改为 `{autopf}\Portway` 即可。

## 已知限制

- 同一发现位置只允许一个 daemon 实例（`daemon.json` 为单文件，后启动的会覆盖）；需要并行多实例时用 `PORTWAY_DATA_DIR` 各自指定目录
- 进程内引擎在**同一进程内只能有一个实例**：日志级别与日志钩子是包级全局状态，多实例会互相覆盖。切换工作区时客户端会先关闭旧引擎再创建新的，因此切换瞬间隧道会短暂中断
- 进程内引擎的**诊断**无法中途取消：关闭诊断窗口后，引擎里的检查仍会跑到超时为止（daemon 模式下会随请求一起取消）
- 系统服务模式下发现文件需对所有本地用户可读，令牌因此对本机其他用户可见（详见「服务发现的候选位置」）
- 私钥以明文路径记录，不做复制；daemon 以运行身份读取该文件，因此权限需对运行身份开放（系统服务模式下是 LocalSystem / root）
- Windows 构建需要带 `PROGRAMFILES` 系列环境变量的终端环境（VS Build Tools）
- **FRP 只管理 frpc**：frps（服务端）的配置与运行不在范围内
- **FRP 不做流量统计**：frpc 侧的 frp 库不提供流量数据，界面只展示代理的连接状态、远端地址与错误
- **FRP 访问端暂不可编辑**：`stcp` / `xtcp` / `sudp` 的 visitor 在界面上只能启停与删除
- 嵌入 frp 库会让进程内引擎动态库增大约 13 MB（纯 Go 依赖，不需要额外的 C 工具链）
- **端口占用查询的平台差异**：Windows 走 iphlpapi（`netstat -ano` 作为回退），Linux 读 `/proc/net/*`，macOS 依赖 `lsof`。非 Windows 平台上的行为差异见「端口占用查询 → 权限」
- **端口查询只覆盖本机**：不查询远端主机上端口是否被占用，远端冲突要靠隧道启动报错或「诊断连接」发现
- **端口查询不做历史记录**：只反映当前时刻的占用情况，不保留「谁曾经占过这个端口」
