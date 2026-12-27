<h1 align="center">VPS搭子 · VPSDAZI</h1>

<p align="center">
  <a href="https://github.com/johnnyliat/vpsdazi/actions/workflows/ci.yml"><img src="https://github.com/johnnyliat/vpsdazi/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI"></a>
  <a href="https://github.com/johnnyliat/vpsdazi/actions/workflows/integration.yml"><img src="https://github.com/johnnyliat/vpsdazi/actions/workflows/integration.yml/badge.svg?branch=main" alt="Integration"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="MIT License"></a>
</p>

<p align="center">
  <strong>新机开箱、网络测评、日常运维，常用的 VPS 工具都在这里。</strong><br>
  面向 Debian / Ubuntu 的开源中文工具箱，按需配置，随用随开。
</p>

<p align="center"><img src="assets/terminal-preview.svg" alt="VPS搭子主菜单" width="460"><br>
  <a href="docs/beginner-guide.md"><img src="https://img.shields.io/badge/%E6%96%B0%E6%89%8B%E6%8C%87%E5%8D%97-1f2430?style=flat&logo=bookstack&logoColor=38bdf8" alt="新手指南" width="106" /></a>&nbsp;
  <a href="docs/recovery-guide.md"><img src="https://img.shields.io/badge/%E5%A4%87%E4%BB%BD%E4%B8%8E%E6%81%A2%E5%A4%8D-1f2430?style=flat&logo=icloud&logoColor=818cf8" alt="备份与恢复" width="120" /></a>&nbsp;
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/%E6%9B%B4%E6%96%B0%E8%AE%B0%E5%BD%95-1f2430?style=flat&logo=git&logoColor=fb923c" alt="更新记录" width="106" /></a>&nbsp;
  <a href="https://github.com/johnnyliat/vpsdazi/issues"><img src="https://img.shields.io/badge/%E9%97%AE%E9%A2%98%E5%8F%8D%E9%A6%88-1f2430?style=flat&logo=github&logoColor=facc15" alt="问题反馈" width="106" /></a>
</p>

---

## 快速开始

通过 SSH 登录 VPS，以 `root` 身份执行以下命令。普通用户先切换至 root：

```bash
sudo -i
```

然后执行安装命令：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
```

<details>
<summary><strong>固定版本安装（推荐 7.0.7）</strong></summary>

如需固定使用 7.0.7，避免跟随 `main` 分支后续更新，可执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/d2b360964d88c1eb07f2ea0baf9f7b37130b7f70/install.sh)
```

</details>

### 安全设计与项目优势

- **先检测、按需优化**：先检查系统现状，再提供推荐方案；已符合要求的配置默认保持不变，已有业务优先保留现有服务和有效配置。
- **SSH 防失联保护**：修改 SSH 密钥、端口和防火墙时，新旧入口双重保留，新连接验证通过后才关闭旧入口；设有 10 分钟安全保护，超时未确认自动恢复，并支持跨重启保护。
- **配置备份与恢复**：关键操作前备份配置并记录状态，执行后验证实际效果；恢复时核验原始状态，不以命令执行成功代替实际生效。
- **安装校验与升级回滚**：固定版锁定指定提交，28 个文件逐一进行 SHA256 校验，任一文件异常即停止安装；采用独立版本目录、原子切换和安装后自检，失败自动回退旧版本。
- **实机验证与持续打磨**：Debian 13 / Ubuntu 24.04 实机完成九步初始化及工具箱测试；项目根据作者自身需求开发并长期自用，历经 50 余轮迭代，并经 GPT、Gemini、Claude 多轮审阅与修订。后续以必要修复和稳定性维护为主，详见 [更新记录](CHANGELOG.md)。

### 首次使用

- **启动方式**：安装完成后自动进入主菜单，之后输入 `vpsdazi` 即可打开。
- **使用建议**：一条龙主要面向新购 VPS，建议新机从 `[1]` 开始；已有业务的机器可根据实际需求按需选择，无需全部执行。
- **运行环境**：需要 Bash、`curl`、网络连接及 `root` 权限。若尚未安装 `curl`，先执行：

  ```bash
  apt-get update && apt-get install -y curl
  ```

## 为什么做这个工具？

平时新开 VPS，总要重新装常用组件、调网络、配置 SSH 和防火墙。想测个 IP 或回程线路，又得去找不同脚本的命令。时间久了，干脆把自己常用的东西整理到一起，做成了 VPS搭子。

- **一条龙初始化**：先检测机器，再给推荐方案，按步骤完成，不用照着教程挨个配置。
- **常用工具精选**：网络、性能、安全、面板、证书等工具集中管理，按需运行，保留上游原生菜单。
- **日常运维菜单**：查服务、端口、磁盘、日志等常见操作，不必临时翻命令。
- **配置有记录**：关键改动提供备份、验证和恢复保护，已符合的配置默认不重复修改。

这套配置主要来自我的日常使用习惯。新手可以直接按推荐方案上手，老用户也可以只用自己需要的功能。

## 三大功能

### 1. VPS 新机一条龙优化

先看当前状态和推荐目标，再逐项选择。新机侧重基础配置和调优，已有业务的机器优先保留现有服务及合法配置。

| 步骤 | 优化项目 | 默认推荐 |
| :---: | --- | --- |
| 01 | 系统时间与时区 | 上海时区、时间同步 |
| 02 | 内存与网络优化 | [tcpfit](https://github.com/Kylin010/tcpfit) 推荐调优、Swap、BBR |
| 03 | 软件更新与组件 | 新机补齐极简组件并升级；已有业务优先补缺 |
| 04 | 日志与磁盘保护 | 限制 systemd journal 日志容量 |
| 05 | 自动安全更新 | 安装安全补丁，不自动重启服务器 |
| 06 | SSH 密钥登录 | 设置密钥，关闭密码后只验一次新连接 |
| 07 | SSH 登录端口 | 22 推荐改为随机高位端口，验证后自动关旧端口；已有合适端口则保持 |
| 08 | 防火墙安全配置 | 四选一放行：SSH 实际端口+80/443、只 SSH、SSH+自定义、跳过；已有规则保留，已有外来默认拒绝策略时停手并保持现有防火墙不变，内核确证不支持 IPv6 时不要求 IPv6 放行 |
| 09 | SSH 防爆破保护 | [Fail2ban](https://github.com/fail2ban/fail2ban)：10 分钟内失败 10 次，封禁该 IP 访问本机全部端口 1 小时 |

支持按需自定义、查看详情和跳过。结束后查看优化结果与服务器交接单；中断后可重新检查并继续未完成的项目。

只想先看看推荐方案，不修改系统：

```bash
vpsdazi check --plan
```

### 2. VPS 常用脚本大合集

把常用开源工具集中在一个菜单里，选编号即可使用，无需事先全部安装。

| 编号 | 常用精选 | 用途 |
| :---: | --- | --- |
| 01 | [3x-ui](https://github.com/MHSanaei/3x-ui) | 节点面板安装与管理 |
| 02 | [IPQuality](https://github.com/xykt/IPQuality) | IP 地区、类型及信誉检测 |
| 03 | [TcpQuality](https://github.com/ibsgss/TcpQuality) | 电信、联通、移动三网回程检测 |
| 04 | [NodeQuality](https://github.com/LloydAsp/NodeQuality) | VPS 综合性能与网络测评 |
| 05 | [tcpfit](https://github.com/Kylin010/tcpfit) | 内存与 TCP 网络调优 |
| 06 | [Cloudflare WARP](https://gitlab.com/fscarmen/warp) | WARP 网络出口配置 |
| 07 | [流媒体解锁检测](https://github.com/lmc999/RegionRestrictionCheck) | 流媒体及 AI 服务访问情况检测 |
| 08 | [NextTrace](https://github.com/nxtrace/NTrace-core) | 路由追踪 |
| 09 | [Speedtest CLI](https://www.speedtest.net/apps/cli) | 公网带宽测速 |
| 10 | [acme.sh](https://github.com/acmesh-official/acme.sh) | HTTPS 证书申请与续期 |

<details>
<summary>更多工具 · 八大分类</summary>

| 分类 | 部分工具与功能 |
| --- | --- |
| 11 系统状态与磁盘 | 本机概览、[htop](https://github.com/htop-dev/htop)、[ncdu](https://dev.yorhel.nl/ncdu)、监听端口、软件源检查 |
| 12 网络检测与测速 | [NetQuality](https://github.com/xykt/NetQuality)、[MTR](https://github.com/traviscross/mtr)、[vnStat](https://github.com/vergoh/vnstat)、[iperf3](https://github.com/esnet/iperf)、NAT / IPv6 检查 |
| 13 整机与硬件测评 | [HardwareQuality](https://github.com/xykt/HardwareQuality)、[YABS](https://github.com/masonr/yet-another-bench-script)、[融合怪 ECS](https://github.com/oneclickvirt/ecs) |
| 14 SSH 与安全防护 | SSH 公钥管理、防火墙检查、[Fail2ban](https://github.com/fail2ban/fail2ban) |
| 15 面板与应用安装 | [s-ui](https://github.com/alireza0/s-ui)、[Docker](https://docs.docker.com/engine/install/)、[Caddy](https://caddyserver.com)、[哪吒监控 Agent](https://github.com/nezhahq/nezha) |
| 16 内存与网络调优 | Swap、BBR |
| 17 域名与 TLS 证书 | DNS 解析、证书检查、[ddns-go](https://github.com/jeessy2/ddns-go) |
| 18 备份与数据迁移 | [rsync](https://github.com/RsyncProject/rsync)、[restic](https://github.com/restic/restic)、[rclone](https://github.com/rclone/rclone)、本机配置备份 |

</details>

第三方工具按项目登记的官方入口运行最新版，保留原生菜单与交互，搭子不锁版本、不额外加参数（个别工具带官方交互入口选择符）；报告及资源消耗以上游实际行为为准。涉及系统修改、网络出口变化或较大流量消耗时，请留意运行前的说明。

### 3. VPS 日常运维命令集

将日常运维中常用的 Linux 原生命令整理成中文菜单，查看类操作直接运行，修改类操作按风险确认。

| 分类 | 常用操作 |
| --- | --- |
| 服务管理 | 查看状态、启动、停止、重启服务 |
| 端口与防火墙 | 查监听端口、占用进程及 UFW 规则 |
| 服务器状态 | CPU、内存、Swap、磁盘、进程、网速 |
| 网络检测 | Ping、DNS、HTTP、TCP、IPv4 / IPv6 |
| 软件管理 | 查看更新、安装、升级、卸载软件 |
| 日志排查 | 服务日志、系统错误、内核与 OOM 记录 |
| SSH、安全与时间 | 登录记录、SSH 状态、时区、同步及重启检查 |

此菜单不额外下载第三方脚本，缺少相关系统工具时会提示。

## 常用命令

```bash
vpsdazi                  # 打开主菜单
vpsdazi status           # 查看服务器状态
vpsdazi check --plan     # 查看推荐方案
vpsdazi check            # 进入一条龙优化
vpsdazi toolbox          # 打开脚本合集
vpsdazi commands         # 打开常用命令合集
vpsdazi history          # 查看操作记录与配置恢复
```

<details>
<summary>更多快捷入口</summary>

```bash
vpsdazi run ipquality          # 直接运行 IP 检测
vpsdazi toolbox search 网络     # 搜索工具
vpsdazi toolbox detail tcpfit  # 查看工具说明
vpsdazi toolbox fav            # 收藏
vpsdazi toolbox recent         # 最近使用
vpsdazi diagnose ssh           # SSH 问题排查
vpsdazi diagnose disk          # 磁盘问题排查
vpsdazi wizard new             # 新机验收向导
vpsdazi wizard network         # 网络排查向导
vpsdazi doctor                 # 程序自检
vpsdazi update --check         # 查看更新入口
vpsdazi --version              # 查看版本
vpsdazi --help                 # 完整命令帮助
```

</details>

## 使用前了解这几件事

- 主要面向 Debian / Ubuntu VPS。不同内核、容器权限和网络环境可能影响部分功能。
- 改 SSH 密钥、端口或防火墙时，保留原登录窗口，按提示在自己的设备上测试新连接。本机防火墙与云安全组是两回事，外部规则需要在对应平台管理。
- 配置备份不是整机快照，不能撤销所有软件升级和第三方工具改动。测速、测评可能产生较大流量，第三方工具也可能联网提交报告。

详细操作见 [新手指南](docs/beginner-guide.md) 和 [备份与恢复指南](docs/recovery-guide.md)。

## 更新与卸载

更新：重新执行上方安装命令。打开菜单时每天最多联网查一次新版，只提示、不会自动更新；设 `VPSDAZI_NO_UPDATE_CHECK=1` 可关闭查询。

卸载：主菜单选择 `U`，或执行 `vpsdazi uninstall`。卸载会移除搭子及其本地状态、日志和配置备份，不会自动还原已做的系统优化。需要保留的记录请提前备份。

## 按自己的习惯定制

VPS搭子是我按日常需求整理的工具箱，不是所有 VPS 都必须采用同一套配置。如果你有自己的工具清单、默认参数或使用习惯，欢迎 Fork 仓库，在此基础上改成更适合自己的版本。

<details>
<summary>仓库结构与定制入口</summary>

| 位置 | 内容 |
| --- | --- |
| `bin/vpsdazi` | 主菜单与命令入口 |
| `core/` | 检测、推荐、执行、交互与恢复逻辑 |
| `catalog/` | 工具目录及上游入口 |
| `docs/` | 使用文档 |
| `install.sh` | 安装与更新入口 |
| `scripts/`、`tests/` | 维护脚本与测试 |

Fork 后请同步调整安装器的仓库地址、固定提交和文件校验清单，避免定制版仍然安装原仓库的代码。

</details>

## 反馈与开源许可

[更新记录](CHANGELOG.md) · [提交 Issue](https://github.com/johnnyliat/vpsdazi/issues) · [安全问题反馈](SECURITY.md) · [Telegram](https://t.me/JohnnyMsgBot) · [LINUX DO](https://linux.do) · [NodeSeek](https://www.nodeseek.com/) · [NodeLoc](https://www.nodeloc.com/) · [SB](https://sb.sb/)

本项目链接认可 [LINUX DO](https://linux.do)、[NodeSeek](https://www.nodeseek.com/)、[NodeLoc](https://www.nodeloc.com/)、[SB](https://sb.sb/) 社区，并在社区分享与交流。

本项目采用 [MIT License](LICENSE)。收录的第三方工具由各自项目维护，遵循各自许可证。感谢这些上游项目让日常运维变得更简单。

如果这个工具刚好适合你，欢迎 Star、Fork 或分享给同样需要的朋友。

相关项目：[v2rayN 增强规则](https://github.com/johnnyliat/v2ray-rules-dat-enhanced) · [Shadowrocket 懒人配置 · DNS 分流](https://github.com/johnnyliat/shadowrocket-lazy-dns-split) · [v2rayN-DNS-Fix](https://github.com/johnnyliat/v2rayN-DNS-Fix) · [IP-Checkup](https://github.com/johnnyliat/IP-Checkup)
