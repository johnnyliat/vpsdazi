# VPS 搭子 · vpsdazi

**VPS新开机一条龙优化，精选常用VPS脚本合集。**

简洁好用的中文 VPS 新开机一条龙优化与精选常用脚本合集。支持 Debian 12/13、Ubuntu 22.04/24.04。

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

打开后只有两个功能，输入数字回车：

```text
[1] VPS新开机一条龙优化
    刚买的 VPS 先选这个：先检查并给出方案，确认后一步步更新系统、
    设置防火墙与上海时间、限制日志、优化性能和登录防护
[2] 精选常用VPS脚本合集
    查 IP、测线路和速度、整机跑分、装面板和证书等常用脚本都收在这里，
    选编号直接运行，不用到处找命令
[0] 退出
```

### 1 · VPS新开机一条龙优化

新买的 VPS 选 1。它先检查本机，给出一屏方案：已经有什么、跳过什么、接下来按顺序做什么。然后逐项来，回车按推荐执行，已合适的自动跳过。

七个模块：

1. **更新软件源与组件**：刷新索引、预览升级，补齐 curl、wget、vim、htop、tmux、dnsutils 等常用工具，系统更好运行。输出进日志，不刷屏。
2. **配置防火墙保安全**：UFW 默认全关，只放行实际需要的端口，不默认开放 80/443。已开的不关、不动已有规则。
3. **校正上海时间同步**：和中国时间同步、更好看日志；时区和同步分开判断。
4. **限制日志防撑爆盘**：按磁盘大小设上限，防止日志吃满小硬盘。
5. **内存网络性能优化**：直接运行 tcpfit，含 Swap、BBR 与网络调优，自带菜单选择。
6. **登录端口安全设置**：SSH 默认不改；选改默认 2718，双监听加安全网，验证新连接才完成，防失联。
7. **防爆破守护登录口**：Fail2ban 按实际 SSH 端口自动配置，限制反复试密码。

结束给一张结果单，停住等你看。

### 2 · 精选常用VPS脚本合集

常用十个直接选数字运行，保留上游脚本原生界面：

| 编号 | 工具 | 干什么的 |
|---|---|---|
| 1 | 3x-ui | 面板安装与管理，已装进原生菜单 |
| 2 | IPQuality | 查 IP 地区、类型与信誉 |
| 3 | TcpQuality | 检测电信、联通、移动回程线路 |
| 4 | NodeQuality | 整机综合测评与报告 |
| 5 | tcpfit | TCP 网络性能调优 |
| 6 | Cloudflare WARP | 网络补全与出口 IP 管理 |
| 7 | RegionRestrictionCheck | 流媒体与 AI 服务可用性检测 |
| 8 | NextTrace | 查看数据经过哪些网络节点 |
| 9 | Speedtest CLI | Ookla 公网下载与上传测速 |
| 10 | acme.sh | SSL 证书申请与自动续期 |

下面还有八大分类，输入 11–18 进入：

| 编号 | 分类 | 里面有什么 |
|---|---|---|
| 11 | 系统状态与磁盘 | 本机概览、htop、ncdu、失败服务、端口检查、APT 检查、时间同步、日志限制 |
| 12 | 网络检测与测速 | NetQuality、MTR、vnStat、iperf3、NAT/IPv6 检查 |
| 13 | 整机与硬件测评 | HardwareQuality、YABS、融合怪 ECS |
| 14 | SSH 与安全防护 | SSH 公钥管理、防火墙检查、Fail2ban |
| 15 | 面板与应用安装 | Docker、Caddy、哪吒监控 |
| 16 | 内存与网络调优 | Swap/ZRAM、BBR |
| 17 | 域名与 TLS 证书 | 域名与证书检查、ddns-go |
| 18 | 备份与数据迁移 | 本机配置备份、restic、rclone、rsync |

常用精选里已有的工具不在分类里重复，分类只列其余工具。选数字直接运行，依赖自动补齐，跑完停住看结果，按回车返回。

## 常用命令

```bash
vpsdazi                 # 打开菜单
vpsdazi check --plan    # 只看优化方案，不执行
vpsdazi toolbox         # 查看工具箱
vpsdazi run ipquality   # 直接运行某个工具
vpsdazi doctor          # 程序自检
vpsdazi --version       # 查看版本
```

## 说明

- 第三方工具是上游项目，搭子负责选好、分类、锁定版本校验后原生运行，不改上游逻辑。
- 危险操作（改 SSH、防火墙、出口、调优）运行前会说明影响并单独确认，回车默认取消。
- 测速和综合测评耗流量，流量紧张时慎用。
- 备份和日志在 `/var/lib/vpsdazi`。

MIT License。尊重各上游项目许可证与使用条款。

仓库：[johnnyliat/vpsdazi](https://github.com/johnnyliat/vpsdazi)
