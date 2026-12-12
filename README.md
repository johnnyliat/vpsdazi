# VPS 搭子 · vpsdazi 2.0.1

**新机一条龙，常用脚本随手用。**

轻量中文 Bash VPS 优化与精选脚本工具箱。先检查、再按需配置；常用工具数字直选，保留上游原生交互。不需要网页面板或搭子常驻服务。

> **2.0.1 公共预览 / 独立整改候选版（尚未正式发布）。** 本包来自 v2.0.0 源码 `0e6de1c35ed6e1928ebdcbdfc3b21d5a6d97632a`。尚未完成真实远程 VPS 安全验收、第三方完整链路审核和全量回归，不建议用于重要业务机；并非所有目录工具已开放，灰色待验收项目不会执行。离线测试通过不等于真实 VPS / 上游联网验收通过。发布前的远程固定提交尚未生成，网络安装会明确拒绝，不要运行来自浮动 main 的未知安装器。

（首页截图见仓库 docs/assets，发行包内含）

（工具箱截图见发行包）

真实终端使用渐变字符 Logo、青色标题、绿色选项、低亮度注释和黄色输入。40/60/80 列适配（60 列起工具箱分类双列）；无色模式可用。以上为本候选版真实 ANSI 终端捕获的渲染图（使用测试 fixture，并非真实 VPS 性能检测）。

## 安装与启动

本候选版只支持已核验的本地发行包安装。先从可信来源取得完整 ZIP、独立核验 ZIP 的 SHA256 与来源，再解压。普通用户可安装只读版本；需要系统配置时由管理员核验并安装到 root 独占的系统目录。不要 sudo 执行普通用户可修改的程序。

```bash
# 在解压后的仓库目录中执行
bash install.sh --local --no-run
vpsdazi
```

安装器逐文件校验后切换版本目录，不初始化 VPS。未安装也可用 `bash bin/vpsdazi --version` 查看版本。日常查看更新：`vpsdazi update --check`。

## 两个功能

```text
VPS 搭子 · vpsdazi
v2.0.1 · 公共预览 / 候选版
Debian GNU/Linux 13 · x86_64 · 2 核 / 2.0 GB

[1] 新机一条龙优化
    先检查，再按需完成系统配置
[2] 常用 VPS 工具箱
    查 IP、测线路、跑分、安装应用
[0] 退出
```

### 01 · 新机一条龙

先给本机方案，再逐项执行。已有合适配置保留。原始 APT 输出写入本地日志，失败显示错误。结束后停留结果单。

| 模块 | 本候选版行为 |
|---|---|
| 系统更新 | 刷新索引后预览升级、升级及补齐常用组件；已有业务需单独确认 |
| UFW | 保留原规则；新启用待独立远程验收 |
| 时间 | 上海时区与 NTP 分开判断 |
| 日志 | 独立 journald drop-in，按磁盘容量及余量分档 64/128/256/500 MB |
| 性能 | 原生 Swap 默认 1 GiB 可自选、支持时 BBR；或保持；tcpfit 暂未开放 |
| SSH | 保留原端口与认证；变更待远程防失联验收 |
| Fail2ban | 保留已有防护；新安装待远程验收 |

支持版本：Debian 12/13 为写入候选环境；Ubuntu 22.04/24.04 为只读候选。

### 02 · 常用 VPS 工具箱

固定常用位置，不因工具待审核而改变编号。

| 编号 | 工具 | 用途 / 当前边界 |
|---|---|---|
| 1 | 3x-ui | 已装时进入原生菜单，新安装待审 |
| 2 | IPQuality | IP 属性与信誉检测；锁定入口 |
| 3 | TcpQuality | 三网回程；待验收 |
| 4 | NodeQuality | 整机综合测评；待验收 |
| 5 | tcpfit | TCP 性能调优；待验收 |
| 6 | Cloudflare WARP | 出口管理；社区脚本待验收 |
| 7 | RegionRestrictionCheck | 流媒体与 AI 服务可用性检测；待验收 |
| 8 | NextTrace | 路由追踪，需 root；锁定资产 |
| 9 | Speedtest CLI | Ookla 公网测速；锁定资产 |
| 10 | 预留 | 建议 acme.sh，未验收，不执行 |

更多工具按八类组织，分类编号固定如下。分类页里属于常用精选的工具只作灰色提示「常用0X」，不在分类页重复执行，要用回常用精选选对应编号；分类页只列满足本候选版开放条件的工具与待验收项目，缺少依赖时仍需满足系统、权限、确认及网络条件。

| 编号 | 分类 | 里面有什么 |
|---|---|---|
| 11 | 系统状态与磁盘 | 本机概览、端口与监听、htop/ncdu、APT 检查、时间同步、日志限制 |
| 12 | 网络检测与测速 | MTR、vnStat、iperf3、NAT/IPv6 检查；常用 02/03/07/08/09 在此只作提示 |
| 13 | 整机与硬件测评 | HardwareQuality、YABS、融合怪 ECS；常用 04 在此只作提示 |
| 14 | SSH 与安全防护 | 防火墙与暴露检查、SSH 公钥管理、Fail2ban |
| 15 | 面板与应用安装 | Caddy、Docker、哪吒监控；常用 01（3x-ui）在此只作提示 |
| 16 | 内存与网络调优 | Swap / ZRAM、BBR；常用 05/06 在此只作提示 |
| 17 | 域名与 TLS 证书 | 域名与证书检查、ddns-go |
| 18 | 备份与数据迁移 | 本机配置备份列表、rsync、restic、rclone |

第三方项目并非搭子原创。其检测可能向第三方发送 IP 等信息、使用流量；隐私模式不等于完全离线。完整目标目录与未开放原因见 [维护者交接](docs/handoff.md)。

## 命令与安全边界

```bash
vpsdazi check --plan   # 只看同一份优化方案
vpsdazi check          # 交互逐项优化
vpsdazi toolbox        # 工具目录
vpsdazi toolbox 12     # 查看网络分类
vpsdazi run ipquality  # 同一执行门禁
vpsdazi status         # 只读状态
vpsdazi doctor         # 自检
vpsdazi history        # 操作记录
vpsdazi diagnose disk  # 症状排查
vpsdazi update --check
```

必要备份和日志默认位于 `/var/lib/vpsdazi`（普通用户使用自己的状态目录）。不默认清除应用数据、开放 80/443、换内核、重启服务器或启用 WARP。安装软件可能升级必要依赖和触发软件包维护脚本。BBR 不保证提速。当前自动回退（--rollback）和自动卸载暂停，旧版本需使用可信发行包处理。

## 开发与验收

- `python3 tests/test-v201.py`：本候选版定向离线检查（Python 仅测试需要，非运行时依赖）。
- `bash tests/run.sh`：全量回归套件（总入口 + detect/exec/install/toolbox 子测试）。
- [审计与测试边界](docs/audit-v201.md) · [完整交接和验收要求](docs/handoff.md)
- 公开仓库：[johnnyliat/vpsdazi](https://github.com/johnnyliat/vpsdazi)。

MIT License。尊重各上游项目许可证与使用条款。
