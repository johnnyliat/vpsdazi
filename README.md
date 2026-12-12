# VPS 搭子 · vpsdazi 1.3.0（公共预览）

陪你配好、用好、管好 Debian/Ubuntu VPS 的中文菜单工具：新机一条龙、精选工具箱、3x-ui 管理、故障排查。

- **先体检再动手**：进菜单不改系统，先看本机方案，确认后才执行；已合适的项不折腾。
- **危险操作有保护**：改 SSH/防火墙逐个确认、限时自动恢复；已有业务进保护模式不自动接管。
- **结果说人话**：每步说清改了什么、备份在哪、怎么退；拿不准的写「无法确认」，不猜。

当前为 **1.3.0 公共预览**，不是生产稳定版：SSH 改端口/关密码、UFW 真实启用、APT 全量升级、Ubuntu 写入等尚未完成真实 VPS 验收。先在有快照/控制台的机器上用。

## 一行安装

新机优先用 root 登录敲这一行（装到 `/usr/local`，避开普通用户的 PATH 问题）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
```

下载固定版本、逐文件校验校验和，装完直接打开中文菜单。日常启动只敲 `vpsdazi`；更新敲 `vpsdazi update`（显示目标版本与 commit，确认后才替换）。

<details><summary>普通用户安装 / 找不到命令 / 需要管理员权限</summary>

普通用户装到 `~/.local`。敲 `vpsdazi` 找不到命令是 `~/.local/bin` 不在 PATH：先敲完整路径 `~/.local/bin/vpsdazi`；想只敲 `vpsdazi`，备份 `~/.bashrc` 后把 `export PATH="$HOME/.local/bin:$PATH"` 加到末尾，新开终端验证（搭子不替你改 shell 配置）。
需要管理员权限不要 `sudo ~/.local/bin/vpsdazi`（root 运行用户可写代码不安全，搭子会拒绝）；用 root 重跑一行安装装到 `/usr/local`，之后 `sudo vpsdazi`。
只安装不打开菜单：一行命令后加 `--no-run`。

</details>

## 四大功能

```text
  [1] 新机初始化（一条龙）
      体检、看本机方案，确认后配基础与安全，最后验收交接
  [2] 常用VPS工具箱
      查 IP、测三网、跑分、管 3x-ui、做备份，先看说明卡再用
  [3] VPS故障排查
      机器慢、硬盘满、面板打不开、SSH 登不上，按症状只读排查
  [4] 操作记录与恢复
      看改过什么、备份在哪，选备份恢复、导出脱敏报告
  [h] 详细说明  [r] 重新检查  [0] 退出
```

**1 新机初始化**：体检后按本机方案执行——内存兜底（Swap/ZRAM）先于软件升级、补基础包、已有包升级（新机整体确认全升、已有业务单独确认）、时区与时间同步、日志限额、BBR、SSH 公钥/关密码/改端口（可选、双监听、限时恢复）、UFW（先放行 SSH、启用前挂 10 分钟自动关闭 timer）、Fail2ban；最后验收交接单含操作前/后对比。普通项整体确认一次，危险项逐个确认、默认不做。

**2 常用VPS工具箱**：常用 `1-5`、九分类 `11-19`、按任务检查 `25-27`、候选/高风险/搜索/收藏/最近 `20-24`，全数字选择。场景直达：刚买查IP选 2、晚上卡选 3、机器异常回首页选 3。每个工具一张说明卡（干什么/何时用/影响），审核证据在详情里。

工具状态五分，数字与目录一致（共 42 条）：

- 内置能力 21 个，可执行；
- 第三方完整审核 6 个（3x-ui、IPQuality、TcpQuality、tcpfit、NextTrace、Speedtest），锁定版本并校验，可执行；
- 第三方受限 3 个（NodeQuality、NetQuality、HardwareQuality），入口锁定但二次下载动态代码未完整审核，单独危险确认，可执行；
- 未开放 10 个（已审未开放 1 + 未审候选 9），只能看说明；
- 高风险 2 个（DD 重装、换内核），隔离展示不执行。

合计可执行 30 个（内置 21 + 第三方 9）。只读查询普通确认；改系统、耗流量、未完整审核才危险确认。

**3 VPS故障排查**：按症状只读排查（慢/硬盘满/面板/线路/SSH/IPv6/重启/OOM），给线索、可能原因、要不要管、下一步，结尾推荐工具可确认直达。

**4 操作记录与恢复**：看变更记录与基线（操作前/后两份带校验和）、选备份恢复、导出脱敏报告。

## 安全边界

- SSH/UFW 防失联：改端口新旧双监听（ssh.socket 激活时明确不支持）；关密码/改端口/UFW 启用都有 10 分钟限时自动恢复，新终端验证输入 `1` 后取消，直接回车则到时还原。Match 块改认证时拒绝关密码，不假报已关闭。
- 已有业务（Docker/3x-ui/未知监听等）保护模式：防火墙等危险项只预览不自动接管。
- 第三方工具锁定版本+校验和（`catalog/locks.tsv`），对不上中止；受限工具二次下载无法校验，不要在重要业务机上运行。
- 更新显示目标 commit 再确认；校验和不是签名，仓库账号被攻陷时无法防护（签名为设计记录，未实现）。
- 不自动重启、不跨大版本升级、不删邮件式清理；备份在本机，本地备份不等于异地灾备。

## 支持版本

| 系统 | 检查/方案/工具箱 | 一条龙写入 | 说明 |
|---|---|---|---|
| Debian 12 / 13 | 支持 | 可执行 | 优先支持，公共预览 |
| Ubuntu 22.04 / 24.04 | 支持 | 待实机测试，暂不开放 | 先只读检查 |
| 其他系统 | 只读参考 | 不开放 | 不猜兼容性 |

## 更新、回滚与卸载

- 更新：`vpsdazi update` 或重跑一行安装；同版本内容一致不重装、不生成副本。
- 回滚上一版本：一行安装加 `--rollback`。
- 卸载：删安装目录与命令链接即可（`/usr/local/lib/vpsdazi`、`/usr/local/bin/vpsdazi`，普通用户对应 `~/.local` 下同名）；状态记录在 `/var/lib/vpsdazi` 或 `~/.local/state/vpsdazi`，需要留档先备份再删。

<details><summary>命令行（CLI）</summary>

```bash
vpsdazi status          # 本机状态
vpsdazi check --plan    # 只看体检与方案，不执行
vpsdazi check           # 一条龙（交互确认后执行）
vpsdazi toolbox         # 工具箱总览；toolbox 13 进分类，toolbox tcpquality 看卡
vpsdazi run tcpquality  # 运行工具（执行前确认）
vpsdazi diagnose slow   # 按症状排查：slow disk panel line ssh ipv6 reboot oom
vpsdazi history         # 操作记录与恢复
vpsdazi update          # 更新搭子本身
```

</details>

## 文档

- [新手指南](docs/beginner-guide.md)
- [安全模型](docs/security-model.md)
- [恢复指南](docs/recovery-guide.md)
- [工具选型](docs/tool-selection.md) · [来源台账](docs/tool-source-audit.md)
- [路线图](docs/roadmap.md) · [更新记录](CHANGELOG.md)

## 反馈

问题与建议请到仓库 Issues 反馈，附上脱敏诊断报告（菜单 4 导出，不含密码与订阅信息）更容易定位。

## 许可

MIT License，见 [LICENSE](LICENSE)。
