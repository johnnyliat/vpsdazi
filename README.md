# VPS 搭子 · vpsdazi

**VPS新开机一条龙优化，精选常用VPS脚本合集，精选VPS常用命令合集。**

简洁好用的中文 VPS 新开机一条龙优化、精选常用脚本合集与常用命令合集。当前版本 4.0.1。Debian/Ubuntu 全版本可用（衍生发行版未实测、放行并标注）。实测：Debian 13 真机一条龙，Debian 12/13 与 Ubuntu 22.04/24.04 容器测试；其余版本未实测，太老版本包名差异会如实报错。

基础已经打好：一条龙、脚本合集、命令合集、安全保护与实机测试都在。欢迎 Fork 本仓库，根据自己的需求改，或让 AI 帮你改成更符合自己使用习惯的版本。

## 一键运行

SSH 登录你的 VPS，先切到 root 管理员，再复制这一行回车。不是 root 时脚本会直接提示退出，不会下载、不会安装：

```bash
sudo -i
```

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
```

安装完成自动打开菜单。以后再用，直接敲：

```bash
vpsdazi
```

## 怎么用

打开后有三个功能，输入数字回车（必须 root 运行，先 `sudo -i`）：

```text
[1] VPS新开机一条龙优化
    刚买的 VPS 先选这个，配好更新、防火墙、时间和安全
[2] 精选常用VPS脚本合集
    查 IP、测线路、跑分、装面板和证书，选编号直接运行
[3] 精选VPS常用命令合集
    查看服务器状态、管理服务、端口、防火墙和系统日志
[0] 退出       [U] 卸载
```

首页顶部显示本机真实信息（系统、内核与 BBR、CPU、内存、磁盘、SSH 端口与密码登录状态、UFW 状态），取不到的如实显示无法确认；公网 IP 不在首页查询，主动选查 IP 工具时才查。按症状排查、恢复备份、程序自检、任务向导走命令行：`vpsdazi diagnose`、`vpsdazi history`、`vpsdazi doctor`、`vpsdazi wizard`（见下方常用命令）。

### 1 · VPS新开机一条龙优化

新买的 VPS 选 1。它先检查本机，给出一屏方案：已经有什么、跳过什么、接下来按顺序做什么。然后逐项来，回车按推荐执行，已合适的自动跳过。

七个模块：

1. **更新软件源与组件**：刷新索引、预览升级，补齐 curl、wget、vim、htop、tmux、bind9-dnsutils 等常用工具，系统更好运行。输出进日志，不刷屏。
2. **配置防火墙保安全**：UFW 默认全关，只放行实际需要的端口，不默认开放 80/443。已开的不关、不动已有规则。
3. **校正上海时间同步**：和中国时间同步、更好看日志；时区和同步分开判断。
4. **限制日志防撑爆盘**：按磁盘大小设上限，防止日志吃满小硬盘。
5. **内存网络性能优化**：回车直接运行 tcpfit（n 跳过），含 Swap、BBR 与网络调优，自带菜单选择；会常驻命令、测试耗流量，确认前会告知。
6. **登录端口安全设置**：SSH 默认不改；选改随机高位端口（也可自选如 2718），双监听加安全网，验证新连接才完成，防失联。
7. **防爆破守护登录口**：Fail2ban 按实际 SSH 端口自动配置，限制反复试密码。

结束给一张结果单，停住等你看。

### 2 · 精选常用VPS脚本合集

列表只显示一句说明，选中编号后先看详细说明和提醒，再启动，保留上游脚本原生界面：

| 编号 | 工具 | 干什么的 |
|---|---|---|
| 1 | 3x-ui | 搭节点管理面板，已装进菜单 |
| 2 | IPQuality | 查 IP 干净度、地区与风控 |
| 3 | TcpQuality | 测电信、联通、移动三网回程 |
| 4 | NodeQuality | 整机综合体检并出报告 |
| 5 | tcpfit | 一键调优 Swap、BBR 与 TCP |
| 6 | Cloudflare WARP | 套 WARP 出口，补 IPv4 |
| 7 | 流媒体解锁检测 (RegionRestrictionCheck) | 测流媒体和 AI 能否使用 |
| 8 | NextTrace | 看数据包经过哪些节点 |
| 9 | Speedtest CLI | Ookla 官方公网带宽测速 |
| 10 | acme.sh | 申请和自动续期 HTTPS 证书 |

下面还有八大分类，输入 11–18 进入：

| 编号 | 分类 | 里面有什么 |
|---|---|---|
| 11 | 系统状态与磁盘 | 本机概览、基础组件安装、htop、ncdu、失败服务、端口检查、APT 检查、时间同步、日志限制 |
| 12 | 网络检测与测速 | NetQuality、MTR、vnStat、iperf3、NAT/IPv6 检查 |
| 13 | 整机与硬件测评 | HardwareQuality、YABS、融合怪 ECS |
| 14 | SSH 与安全防护 | SSH 公钥管理、防火墙检查、Fail2ban |
| 15 | 面板与应用安装 | Docker、Caddy、哪吒监控 |
| 16 | 内存与网络调优 | Swap/ZRAM、BBR |
| 17 | 域名与 TLS 证书 | 域名与证书检查、ddns-go |
| 18 | 备份与数据迁移 | 本机配置备份、restic、rclone、rsync |

常用精选里的工具在分类里也会重复出现，两处都能选。选数字直接运行，依赖自动补齐，跑完停住看结果，按回车返回。任务向导不在交互菜单里，只走命令行 `vpsdazi wizard new|network|xui`；候选库/高风险说明、搜索、收藏、最近使用同样只走命令行（`vpsdazi toolbox 20|21`、`toolbox search <词>`、`toolbox fav`、`toolbox recent`），不进交互菜单。

### 3 · 精选VPS常用命令合集

不用记 Linux 命令，中文菜单调用系统原生命令做日常管理，不下载第三方脚本、不自动安装软件。七大分类：

| 分类 | 里面有什么 |
|---|---|
| 01 服务管理 | 看运行/失败服务，查、启动、停止、重启指定服务 |
| 02 端口与防火墙 | 看监听与端口占用，UFW 状态/规则、开放删除端口、启用关闭 |
| 03 服务器状态 | 基本信息、CPU 负载、内存、Swap、磁盘、高占用进程、实时流量 |
| 04 网络检测 | Ping、DNS 解析、网站访问、TCP 端口、IPv4/IPv6、公网 IP |
| 05 软件管理 | APT 更新列表、看可更新、升级、安装、卸载（先模拟预览） |
| 06 日志排查 | 服务日志/错误/实时日志、失败原因、系统与内核日志、OOM 记录 |
| 07 SSH、安全与时间 | SSH 状态与实际端口、登录会话与记录、时区、同步、重启提示、重启 VPS |

查看操作直接执行；修改操作（服务启停、防火墙、软件、时区、重启）必须 root、交互终端并明确确认，执行后重新读取真实状态验证，高风险操作二次确认。启用 UFW 前会核对 SSH 实际端口与放行规则，无法确认就拒绝启用，防把自己关在门外。缺少 UFW、dig 等工具时对应功能如实提示不可用，不自动安装。公网 IP 只在主动选该项时查询（Cloudflare 主、ipify 备选，标注来源）。

## 常用命令

```bash
vpsdazi                 # 打开菜单
vpsdazi check --plan    # 只看优化方案，不执行
vpsdazi toolbox         # 查看精选常用VPS脚本合集
vpsdazi commands        # 打开精选VPS常用命令合集（需 root）
vpsdazi run ipquality   # 直接运行某个工具
vpsdazi doctor          # 程序自检
vpsdazi history         # 查看/恢复备份
vpsdazi diagnose slow   # 按症状排查（slow|disk|panel|line|ssh|ipv6|reboot|oom）
vpsdazi wizard new      # 任务向导（仅命令行，不进交互菜单；new|network|xui，逐步确认）
vpsdazi uninstall       # 卸载 VPS 搭子（只删搭子本身，已优化安装的其他东西保留）
vpsdazi --version       # 查看版本
```

## 说明

- 需要 root 运行（先 `sudo -i`）；危险操作逐项确认，不是无人值守脚本，不要放进定时任务自动跑。

- 第三方工具是上游项目，搭子负责选好、分类、锁定版本校验后原生运行，不改上游逻辑。
- 危险操作（改 SSH、防火墙、出口、调优，以及 3x-ui/tcpfit/NodeQuality/NetQuality/WARP/YABS）运行前会说明影响并单独确认，回车默认取消；只检测类工具（流媒体解锁检测、HardwareQuality、TcpQuality 默认查线路）直接运行，TcpQuality 测速模式单独确认。
- 测速和综合测评耗流量，流量紧张时慎用。
- 受限工具（NodeQuality/NetQuality/HardwareQuality/WARP/流媒体解锁等）入口脚本锁定校验不等于整链审核：二次下载内容以其上游当时版本为准，运行前单独确认并如实标注。
- 备份和日志在 `/var/lib/vpsdazi`。

## Fork 改成你的

基础已经打好。Fork 本仓库，按自己的需求改，或把仓库交给 AI，让它帮你改成更符合自己使用习惯的版本：换工具、换文案、换默认选择都可以。改完先在测试机跑一遍，确认没问题再上正式机器。

MIT License。尊重各上游项目许可证与使用条款。

仓库：[johnnyliat/vpsdazi](https://github.com/johnnyliat/vpsdazi) · Telegram：[JohnnyMsgBot](https://t.me/JohnnyMsgBot)
