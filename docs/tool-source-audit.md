# 工具来源覆盖台账

审核日期：2026-12-12。本台账逐项核对指定来源的条目去向：进正式目录、进候选库，还是不收录只留选型记录。

## 核实口径（先读）

- 本任务**未读取各来源原文**（NodeSeek 四帖、meowvps、sky22333 issue18、nodescripts.net、bandwh、spiritLHLS、BeacherZ 两仓库、kejilion/sh 均未在本任务打开核实），下表条目全部依据本地资料整理：`toolbox-research-draft.md`（草稿）、`review-pack.md`（审查包）、`SPEC-1.0.md`，每行「核实状态」已注明依据。**不凭记忆宣布任何来源已收齐**；原文未逐项核对的来源，整帖/整站只记一行并标未核实。
- 唯一在本任务实测核对的是仓库现状：`catalog/tools.tsv` 共 39 条 = 25 可执行（20 内置 `enabled` + 5 已审核外部 `reviewed`）+ 12 候选（`reference`，计划接入未开放执行）+ 2 高风险隔离（`disabled`，只留说明不提供执行）。下文三清单与此对齐。
- 选型决定三值：`正式目录` = 已在 catalog 且可执行；`候选库` = 已在 catalog 的 `reference` 条目，只看说明卡、未审核；`不收录` = 不进 catalog 执行/候选，只在本台账与 tool-selection 留选型记录（含 DD/换内核：catalog 有 `disabled` 说明条目，但不提供执行，按不收录计）。
- 星数、论坛口碑只记选型，不当安全评级；收录不等于已审核，未审核一律写未审核。

## 来源逐项核对表

| 来源 | 条目或上游 | 用途 | 与现有重复 | 选型决定 | 不收录原因（正式/候选写状态说明） | 审核日期 | 核实状态 |
|---|---|---|---|---|---|---|---|
| NodeSeek 528874 | MJJ常用脚本合集（整帖） | 脚本发现合集 | 未知，条目未逐项读取 | 不收录 | 本任务无法读取原文，条目未逐项核对，不凭记忆宣布收齐；仅作发现来源记录 | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 183694 | 常用VPS脚本合集（整帖） | 脚本发现合集 | 未知，条目未逐项读取 | 不收录 | 同上：原文未核实，不逐项收录合集一键命令 | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 788832 | OU-SSH（整帖） | SSH 相关（据审查包仅记帖名） | 未知 | 不收录 | 原文未核实，具体条目与用途无法确认，不编造 | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | apt 更新 + 基础包（A极简/B全能） | 新机更新与装基础工具 | 与 apt-base 重复 | 正式目录 | —（改内置实现：只补缺失包、不跨版、不自动重启） | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | UFW 放行 ssh/80/443 | 防火墙 | 与 firewall-check 及一条龙 UFW 步骤重复 | 正式目录 | —（内置实现先读真实 SSH 端口，不默认开 80/443） | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | 上海时区 | 时区设置 | 与 timezone-sync 重复 | 正式目录 | —（时区与时间同步分开检查） | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | journal 限额 500M/单文件50M | 日志限额 | 与 journal-limit 重复 | 正式目录 | —（改按磁盘分档、写配置片段，不 sed 改主文件） | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | 主机名追加 hosts | 主机名配置 | catalog 无独立条目 | 不收录 | 不作独立工具收录；审查包仅记幂等要求，catalog 无此条目，不宣布已实现 | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | ZRAM（spiritLHLS）/ SWAP（yuju520） | 内存兜底 | 与 swap-zram 重复 | 正式目录 | —（内置证据判断、只选一种，不代执行第三方脚本） | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | BBR 追加 sysctl.conf | 启用 BBR | 与 bbr 重复 | 正式目录 | —（改写 sysctl.d 片段并实测；Debian 13 sysctl.conf 失效风险见草稿） | 2026-12-12 | 未核实原文，依据草稿与审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | SSH sed 改端口 55555 | 改 SSH 端口 | 与 ssh-key 及一条龙 SSH 步骤相关，catalog 无独立改端口条目 | 不收录 | 不作独立工具；固定端口与 sed 改法有防失联风险，审查包要求识别有效配置、双终端验证 | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | Fail2ban（backend systemd、bantime 86400、maxretry 3） | SSH 登录防护 | 与 fail2ban 重复 | 正式目录 | —（内置最小覆盖、端口同步，3次封一天过严不照搬） | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | WARP（fscarmen） | 换出口 | 与 warp 重复 | 候选库 | 未审核，计划接入；改变出口不默认、不当加速开关 | 2026-12-12 | 未核实原文，依据草稿与审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | Docker（get.docker.com） | 容器环境 | 与 docker 重复 | 候选库 | 未审核，计划接入；发布端口可能绕过 UFW 需单独检查 | 2026-12-12 | 未核实原文，依据审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | NodeQuality 测试 | 综合测评 | 与 nodequality 重复 | 正式目录 | —（入口锁定，二次下载动态依赖未完整审核，降级标签见 tool-selection） | 2026-12-12 | 未核实原文，依据草稿与审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | check.unlock.media | 流媒体解锁检查 | 与 unlock-media 同用途，但 catalog 上游为 lmc999/RegionRestrictionCheck | 候选库 | 未审核；草稿首选 check.unlock.media 与 catalog 现有上游不一致，待对齐后再定首选，不宣布已统一 | 2026-12-12 | 未核实原文，依据草稿与审查包 |
| NodeSeek 724033 曼波保姆级初始化v2 | NextTrace | 网络路径 | 与 nexttrace 重复 | 候选库 | 未审核，计划接入 | 2026-12-12 | 未核实原文，依据草稿与审查包 |
| meowvps.com/blog/script | NodeQuality（结果解读、GB5 与 Sysbench 区别、晚高峰复测） | 综合测评方法论 | 与 nodequality 重复 | 正式目录 | —（学结果解读写进说明卡） | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | 融合怪 ecs | 综合测评 | 与 ecs 重复，与 nodequality 重叠 | 候选库 | 未审核；备选，不与首选重复跑 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | NextTrace | 查指定目标路径 | 与 nexttrace 重复 | 候选库 | 未审核，计划接入 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | TcpQuality | 三网回程 | 与 tcpquality 重复 | 正式目录 | — | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | BGPTools / ITDOG / Ping.pe | 外部网页查询 | catalog 无条目 | 不收录 | 外部网页入口只作说明参考，不收录为可执行工具（审查包：外部只入口说明） | 2026-12-12 | 未核实原文，依据草稿与审查包 |
| meowvps.com/blog/script | 流媒体解锁检查 | 解锁判断 | 与 unlock-media 重复 | 候选库 | 未审核，计划接入 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | YABS | 硬件基准 | 与 yabs 重复 | 候选库 | 未审核，计划接入 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | SpeedTest | 带宽测速 | 与 speedtest 重复 | 候选库 | 未审核；官方 CLI 为候选，耗流量 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | iperf3 | 两端测速 | 与 iperf3 重复 | 正式目录 | —（发行版包） | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | IPLARK / IPQS | IP 信誉网页查询 | 与 ipquality 重复 | 不收录 | 重复选优：首选 IPQuality，网页查询只作参考不重复收录 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | tcp.sh 选 BBR+FQ | 启用 BBR | 与 bbr 重复 | 不收录 | 重复选优且换内核/调参类高风险；内置原生 BBR 为首选 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | TCP 调参（警告：没经验别调） | 网络调参 | 与 tcpfit/bbr 相关 | 不收录 | 无证据调参不收；进阶只保留 tcpfit 且危险确认 | 2026-12-12 | 未核实原文，依据草稿 |
| meowvps.com/blog/script | DDNS | 动态域名 | 与 ddns 重复 | 候选库 | 未审核；catalog 上游仅写「仅供参考」，无锁定上游，固定 IP 通常不需要 | 2026-12-12 | 未核实原文，依据草稿 |
| github sky22333 issue18 | 整帖（仓库名本地资料未记） | 脚本发现（据审查包列为学习资料） | 未知 | 不收录 | 原文未核实、本地资料未记仓库与条目，不编造、不宣布收齐 | 2026-12-12 | 未核实原文，依据审查包 |
| nodescripts.net | Realm 中转 | 端口转发/中转 | catalog 无条目 | 不收录 | 未审核；第二类网络搭建宽度未定（草稿待确认），不先行收录 | 2026-12-12 | 未核实原文，依据草稿 |
| nodescripts.net | KEJILION.SH 全功能管理 | 全功能管理脚本 | 与 vpsdazi 定位重叠 | 不收录 | 只作参考不代执行：改动面大、与定位重叠 | 2026-12-12 | 未核实原文，依据草稿 |
| nodescripts.net | inst.sh 终身安装/面板/商店 | 面板与应用商店 | 与 xui/docker 等重叠 | 不收录 | 全功能大杂烩只作参考不代执行 | 2026-12-12 | 未核实原文，依据草稿 |
| nodescripts.net | Caddy | 反向代理+自动证书 | 与 caddy 重复 | 候选库 | 未审核，计划接入 | 2026-12-12 | 未核实原文，依据草稿 |
| nodescripts.net | 删除服务器监控（spiritLHLS dlm） | 删云厂商监控 | catalog 无条目 | 不收录 | 厂商专属且与安全定位冲突 | 2026-12-12 | 未核实原文，依据草稿 |
| nodescripts.net | Frp 服务端 | 内网穿透/中转 | catalog 无条目 | 不收录 | 未审核；第二类宽度未定，不先行收录 | 2026-12-12 | 未核实原文，依据草稿 |
| nodescripts.net | 站点全量清单（快速入口之外） | 脚本大全 | 未知 | 不收录 | 草稿明记抓取只见快速入口、全量无法确认，不编 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | DD：InstallNET（leitbogioro） | DD 重装 | 与 dd-reinstall 同类 | 不收录 | 高风险隔离：清盘、可能失联，catalog 仅保留 disabled 说明条目，不提供执行 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | DD：MoeClub | DD 重装 | 与 dd-reinstall 同类 | 不收录 | 默认密码淘汰，且高风险隔离 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | DD：NewReinstall | DD 重装 | 与 dd-reinstall 同类 | 不收录 | 高风险隔离；仅草稿备选记录，不提供执行 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | bench.sh / LemonBench / NodeBench | 综合测试 | 与 nodequality/ecs 重复 | 不收录 | 重复选优：功能被 NodeQuality 覆盖 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | 融合怪 ecs | 综合测试 | 与 ecs 重复 | 候选库 | 未审核，备选 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | YABS | 性能基准 | 与 yabs 重复 | 候选库 | 未审核，计划接入 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | 流媒体：lmc999/RegionRestrictionCheck | 流媒体解锁 | 与 unlock-media 为同一上游 | 候选库 | 未审核，计划接入；与草稿首选 check.unlock.media 的关系待对齐 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | 流媒体：Media.Check.Place / 1-stream | 流媒体解锁 | 与 unlock-media 重复 | 不收录 | 重复选优，同类只留一个候选并留记录 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | IP 质量检查（未记具体上游） | IP 信誉 | 与 ipquality 重复 | 不收录 | 重复选优：首选 IPQuality；具体上游草稿未记，不编 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | TcpQuality | 三网回程 | 与 tcpquality 重复 | 正式目录 | — | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | Speedtest（i-abc） | 测速 | 与 speedtest 重复 | 不收录 | 上游已归档淘汰 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | Taier / nws.sh 测速 | 测速 | 与 speedtest/iperf3 重复 | 不收录 | 重复选优淘汰 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | backtrace / AutoTrace / testrace | 回程线路 | 与 tcpquality/nexttrace 重复 | 不收录 | 重复选优：TcpQuality+NextTrace 已覆盖 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | 原生 BBR 写 sysctl.d | 启用 BBR | 与 bbr 重复 | 正式目录 | —（内置实现） | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | BBRv3（vps-tcp-tune）/ tcpx 换内核 | 换内核调优 | 与 kernel-change 同类 | 不收录 | 高风险隔离：换内核可能开不了机，catalog 仅保留 disabled 说明 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | tcp.sh / nekoneko 调参 | TCP 调参 | 与 bbr/tcpfit 重复 | 不收录 | 换内核或无证据调参，高风险/无证据淘汰 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | swap.sh | Swap 配置 | 与 swap-zram 重复 | 不收录 | 重复选优：内置证据判断，不代执行单脚本 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | Fail2ban 脚本（FunctionClub，据草稿） | 登录防护 | 与 fail2ban 重复 | 不收录 | 重复选优：内置按风险决定，不代执行 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | WARP | 换出口 | 与 warp 重复 | 候选库 | 未审核，不默认 | 2026-12-12 | 未核实原文，依据草稿 |
| bandwh.com/tools/vps | 25 端口测试 | 邮件端口可用性 | catalog 无条目 | 不收录 | 未审核、用途窄，暂不收录；如需先补选型记录再议 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | apt 源修复 | 软件源修复 | 与 apt-diagnose 相关 | 正式目录 | —（改造成内置只读诊断，不代执行原脚本；作者警告勿在生产用） | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 系统时间修复 | 时间同步 | 与 timezone-sync 重复 | 正式目录 | —（内置实现） | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | sudo 警告修复 | sudo 提示 | catalog 无条目 | 不收录 | 用途窄、未审核，不收录为独立工具 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | journal 大小调整 | 日志限额 | 与 journal-limit 重复 | 正式目录 | —（内置分档实现） | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 网络修复 | 网络故障修复 | catalog 无条目 | 不收录 | 作者警告可能重装，高风险，只作诊断思路不代执行 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 纯 IPv6 NAT64 | IPv6 互通 | catalog 无条目 | 不收录 | 未审核；草稿仅记说明候选，未进 catalog，不宣布已收 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 进程数限制 | 资源限制 | catalog 无条目 | 不收录 | 未审核、可能影响业务，不收录 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | jupyter / R / go / rust / C++ 开发环境 | 开发环境安装 | catalog 无条目 | 不收录 | 优先级低、与开机调优定位不符，草稿待确认未定 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | vnstat 安装 | 流量统计 | 与 vnstat 重复 | 正式目录 | —（发行版包，不用原脚本） | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 升级 Debian11 / Ubuntu22 | 跨版升级 | catalog 无条目 | 不收录 | 跨版升级高风险，不自动执行、不收录 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | zipline / filebrowser | 文件分享/管理 | catalog 无条目 | 不收录 | 未审核、非核心用途，不收录 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 删除云监控 | 删厂商监控 | catalog 无条目 | 不收录 | 厂商专属，与安全定位冲突 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 开 root / 改密码（手动命令） | 账号改动 | 与 ssh-key 方向相反 | 不收录 | 与安全定位冲突 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 屏蔽邮件端口 | 端口封堵 | catalog 无条目 | 不收录 | 可能误伤业务，未审核不收录 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 语言包 / apt 锁 / 缺公钥处理 | 系统修复 | 与 apt-diagnose 相关 | 不收录 | 只作诊断思路；不代执行，未单独进 catalog | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | gitea / code-server | 自托管应用 | catalog 无条目 | 不收录 | 未审核、非核心用途 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 卸载 aapanel（宝塔） | 卸载面板 | catalog 无条目 | 不收录 | 厂商/面板专属，卸载改动大，未审核 | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | 查大文件 | 磁盘排查 | 与 ncdu 重复 | 正式目录 | —（ncdu 只看不删） | 2026-12-12 | 未核实原文，依据草稿 |
| spiritLHLS/one-click-installation-script | docker 安装 | 容器环境 | 与 docker 重复 | 候选库 | 未审核，计划接入；不用原脚本代执行 | 2026-12-12 | 未核实原文，依据草稿 |
| BeacherZ/vps99.sh | 保守默认 N、状态绿黄红、硬件一行、PVE 降级、sysctl 幂等、dpkg 锁等待、下载超时、区分即时生效/需重启、无终端停止、小磁盘分档 | 初始化交互与安全细节 | 与 vpsdazi 本体定位重叠 | 不收录 | 学思路已写入设计（审查包），不收录脚本本身、不代执行 | 2026-12-12 | 未核实原文，依据审查包 |
| BeacherZ/vps99.sh | 即时清理默认 Y、每周自动删、Docker 卸载删数据、curl 浮动 main、支持旧系统 | 清理/更新方式 | 与 vpsdazi 本体定位重叠 | 不收录 | 与安全底线冲突：默认不删、不浮动拉代码 | 2026-12-12 | 未核实原文，依据审查包 |
| BeacherZ/vps99.sh | 双入口（两个程序） | 入口形态 | 与 vpsdazi 本体定位重叠 | 不收录 | 一个程序识别即可，不做两个入口 | 2026-12-12 | 未核实原文，依据审查包 |
| BeacherZ/key.sh | SSH 仪表盘、密钥管理、改端口联动防火墙/Fail2ban、配置片段、有效配置、socket 识别、命令行组合白名单 | SSH 管理 | 与 ssh-key 重复 | 不收录 | 学思路（审查包），由内置 ssh-key/一条龙实现，不收录脚本本身 | 2026-12-12 | 未核实原文，依据审查包 |
| BeacherZ/key.sh | 支持 13 发行版、红色警告当防锁死、新手粘贴私钥、VPS 生成私钥、拉公钥不显示指纹、覆盖不备份、关密码无第二终端门槛 | SSH 操作方式 | 与 ssh-key 重复 | 不收录 | 与安全定位冲突：只收公钥、显示指纹、备份、第二终端验证为硬门槛 | 2026-12-12 | 未核实原文，依据审查包 |
| kejilion/sh | 一个入口、固定快捷、系统概况、按能力开放、备份迁移、日常入口、更新检测、tests、签名稳定通道、验签回退、离线过期不能新装 | 工具箱形态与发布 | 与 vpsdazi 本体定位重叠 | 不收录 | 学思路（审查包），不套另一个工具箱、不代执行 | 2026-12-12 | 未核实原文，依据审查包 |
| kejilion/sh | 甲骨文专属、幻兽帕鲁/Minecraft 等游戏、Pandora、OpenClaw AI、LDNMP 建站、WAF/CC、应用商城、KPanel v1、七语言、单文件巨无霸、curl 浮动 | 云厂商专属/游戏/建站商城 | 与 vpsdazi 本体定位重叠 | 不收录 | 游戏与云厂商专属不要；建站商城与定位不符；浮动拉代码与锁定校验冲突 | 2026-12-12 | 未核实原文，依据审查包 |

上表共 84 行条目记录。其中整帖/整站未逐项核实的行（NodeSeek 528874、183694、788832、sky22333 issue18、nodescripts.net 全量清单）代表「来源已登记、条目未核对」，不代表已覆盖。

## 正式目录清单（25 条）

与 `catalog/tools.tsv` 现状对齐：`enabled` 内置可执行 20 条 + `reviewed` 已审核固定版本可执行 5 条（ipquality、tcpquality、nodequality、xui、tcpfit；nodequality 入口锁定但二次下载动态依赖未完整审核，降级标签见 tool-selection）。

| id | 名称 | 上游 | type | execution_status | 风险 | 审核 |
|---|---|---|---|---|---|---|
| overview | 本机概览 | 内置 | internal | enabled | 低 | 2026-12-12 |
| htop | 资源占用（htop） | 发行版软件包 | internal | enabled | 低 | 2026-12-12 |
| ncdu | 磁盘大目录（ncdu） | 发行版软件包 | internal | enabled | 低 | 2026-12-12 |
| failed-services | 失败服务检查 | 内置 | internal | enabled | 低 | 2026-12-12 |
| listeners | 端口占用与暴露 | 内置 | internal | enabled | 低 | 2026-12-12 |
| apt-base | 更新与基础包 | 内置 | internal | enabled | 中 | 2026-12-12 |
| apt-diagnose | 软件源与更新诊断 | 内置 | internal | enabled | 低 | 2026-12-12 |
| timezone-sync | 时区与时间同步 | 内置 | internal | enabled | 低 | 2026-12-12 |
| journal-limit | 日志大小限制 | 内置 | internal | enabled | 低 | 2026-12-12 |
| ipquality | IP 信誉（IPQuality） | https://github.com/xykt/IPQuality | external | reviewed | 低 | 2026-12-12 |
| tcpquality | 三网回程（TcpQuality） | https://github.com/ibsgss/TcpQuality | external | reviewed | 中 | 2026-12-12 |
| mtr | 延迟丢包（MTR） | 发行版软件包 | internal | enabled | 低 | 2026-12-12 |
| iperf3 | 两端测速（iperf3） | 发行版软件包 | internal | enabled | 低 | 2026-12-12 |
| vnstat | 流量统计（vnStat） | 发行版软件包 | internal | enabled | 低 | 2026-12-12 |
| nodequality | 综合测评（NodeQuality） | https://github.com/LloydAsp/NodeQuality | external | reviewed | 中 | 2026-12-12 |
| ssh-key | SSH 公钥登录 | 内置 | internal | enabled | 中 | 2026-12-12 |
| firewall-check | 防火墙与暴露检查 | 内置 | internal | enabled | 低 | 2026-12-12 |
| fail2ban | Fail2ban 防护 | 发行版软件包 | internal | enabled | 中 | 2026-12-12 |
| xui | 3x-ui 管理 | https://github.com/MHSanaei/3x-ui | external | reviewed | 中 | 2026-12-12 |
| swap-zram | Swap / ZRAM | 内置 | internal | enabled | 中 | 2026-12-12 |
| bbr | BBR 检查 | 内置 | internal | enabled | 中 | 2026-12-12 |
| tcpfit | tcpfit 进阶调优 | https://github.com/Kylin010/tcpfit | external | reviewed | 高 | 2026-12-12 |
| dns-cert | 域名与证书检查 | 内置 | internal | enabled | 低 | 2026-12-12 |
| backup-local | 本机配置备份 | 内置 | internal | enabled | 低 | 2026-12-12 |
| rsync | rsync 同步迁移 | 发行版软件包 | internal | enabled | 低 | 2026-12-12 |

## 候选库清单（12 条）

`reference` 计划接入、尚未开放执行，全部未审核；开放执行前须锁定版本、校验和、实机测试并更新审核日期。另有高风险隔离 2 条不计入候选库，见下。

| id | 名称 | 上游 | type | execution_status | 风险 | 审核 |
|---|---|---|---|---|---|---|
| unlock-media | 流媒体解锁检查 | https://github.com/lmc999/RegionRestrictionCheck | external | reference | 低 | 未审核 |
| nexttrace | 网络路径（NextTrace） | https://github.com/nxtrace/NTrace-core | external | reference | 低 | 未审核 |
| speedtest | 官方测速（Speedtest CLI） | https://www.speedtest.net/apps/cli | external | reference | 低 | 未审核 |
| yabs | 硬件基准（YABS） | https://github.com/masonr/yet-another-bench-script | external | reference | 低 | 未审核 |
| ecs | 综合测评备选（融合怪 ecs） | https://github.com/oneclickvirt/ecs | external | reference | 低 | 未审核 |
| docker | Docker 容器 | https://docs.docker.com/engine/install/ | external | reference | 中 | 未审核 |
| caddy | Caddy 反向代理 | https://caddyserver.com | external | reference | 低 | 未审核 |
| nezha | 哪吒监控 | https://github.com/nezhahq/nezha | external | reference | 中 | 未审核 |
| warp | WARP 出口 | https://github.com/fscarmen/warp | external | reference | 中 | 未审核 |
| ddns | 动态域名（DDNS） | 仅供参考 | external | reference | 中 | 未审核 |
| restic | restic 异地备份 | https://github.com/restic/restic | external | reference | 中 | 未审核 |
| rclone | rclone 远程传输 | https://github.com/rclone/rclone | external | reference | 中 | 未审核 |

## 高风险隔离清单（不提供执行）（2 条）

`disabled`：只留说明卡警告，不提供执行入口。按选型决定计为不收录。

| id | 名称 | 上游 | type | execution_status | 风险 | 审核 |
|---|---|---|---|---|---|---|
| dd-reinstall | DD 重装系统 | 仅供参考 | external | disabled | 高 | 未审核 |
| kernel-change | 换内核 | 仅供参考 | external | disabled | 高 | 未审核 |

## 选型记录清单（不收录，50 项去重）

以下为上表中选型决定=不收录的条目去重汇总，理由以逐项表为准。分类归纳：DD/换内核高风险隔离；游戏/云厂商专属；重复选优（一个问题一个首选）；未审核或第二类宽度未定；默认密码（MoeClub）；上游已归档（Speedtest i-abc）；与安全定位冲突（删云监控、开 root 改密码、粘贴私钥等）；全功能大杂烩只作参考不代执行；整帖/整站原文未核实、条目未逐项核对。

- MJJ常用脚本合集（整帖）
- 常用VPS脚本合集（整帖）
- OU-SSH（整帖）
- 主机名追加 hosts
- SSH sed 改端口 55555
- BGPTools / ITDOG / Ping.pe
- IPLARK / IPQS
- tcp.sh 选 BBR+FQ
- TCP 调参（警告：没经验别调）
- 整帖（仓库名本地资料未记）
- Realm 中转
- KEJILION.SH 全功能管理
- inst.sh 终身安装/面板/商店
- 删除服务器监控（spiritLHLS dlm）
- Frp 服务端
- 站点全量清单（快速入口之外）
- DD：InstallNET（leitbogioro）
- DD：MoeClub
- DD：NewReinstall
- bench.sh / LemonBench / NodeBench
- 流媒体：Media.Check.Place / 1-stream
- IP 质量检查（未记具体上游）
- Speedtest（i-abc）
- Taier / nws.sh 测速
- backtrace / AutoTrace / testrace
- BBRv3（vps-tcp-tune）/ tcpx 换内核
- tcp.sh / nekoneko 调参
- swap.sh
- Fail2ban 脚本（FunctionClub，据草稿）
- 25 端口测试
- sudo 警告修复
- 网络修复
- 纯 IPv6 NAT64
- 进程数限制
- jupyter / R / go / rust / C++ 开发环境
- 升级 Debian11 / Ubuntu22
- zipline / filebrowser
- 删除云监控
- 开 root / 改密码（手动命令）
- 屏蔽邮件端口
- 语言包 / apt 锁 / 缺公钥处理
- gitea / code-server
- 卸载 aapanel（宝塔）
- 保守默认 N、状态绿黄红、硬件一行、PVE 降级、sysctl 幂等、dpkg 锁等待、下载超时、区分即时生效/需重启、无终端停止、小磁盘分档
- 即时清理默认 Y、每周自动删、Docker 卸载删数据、curl 浮动 main、支持旧系统
- 双入口（两个程序）
- SSH 仪表盘、密钥管理、改端口联动防火墙/Fail2ban、配置片段、有效配置、socket 识别、命令行组合白名单
- 支持 13 发行版、红色警告当防锁死、新手粘贴私钥、VPS 生成私钥、拉公钥不显示指纹、覆盖不备份、关密码无第二终端门槛
- 一个入口、固定快捷、系统概况、按能力开放、备份迁移、日常入口、更新检测、tests、签名稳定通道、验签回退、离线过期不能新装
- 甲骨文专属、幻兽帕鲁/Minecraft 等游戏、Pandora、OpenClaw AI、LDNMP 建站、WAF/CC、应用商城、KPanel v1、七语言、单文件巨无霸、curl 浮动

## 未核实与待对齐项

1. 全部来源原文未在本任务核实（见核实口径）；NodeSeek 528874/183694/788832 与 sky22333 issue18 连条目清单都未取得，nodescripts.net 只见快速入口——这五处在逐项读原文前，不得宣称覆盖完整。
2. 流媒体解锁首选不一致：草稿写首选 check.unlock.media，catalog `unlock-media` 上游为 lmc999/RegionRestrictionCheck，tool-selection 只写「现有解锁检查」。接入执行前须定一个并同步三处。
3. `ddns`、`dd-reinstall`、`kernel-change` 的 catalog 上游只写「仅供参考」，无锁定上游；ddns 接入前须补上游与审核。
4. Realm、Frp、sing-box、Hysteria 等第二类网络搭建候选，草稿记为待确认宽度，未进 catalog；确认后再补台账行。
5. spiritLHLS 的 NAT64 说明、开发环境等草稿候选未进 catalog，本台账按不收录记录；若日后收录须先补审核。

## v1.2 增量核实（2026-12-12 实读 11 来源）

本轮逐个试读 li 新增 11 来源，全部能读到正文（NodeSeek 未遇 403/登录墙）；bandwh 为 2026-12-01 抓取副本非实时；nodescripts.net 仅首页快速入口 6 条可见，全站目录未核实，不编造。其余来源条目清单已实读核对，去重结论如下（覆盖上文「未核实原文」旧口径中对应来源）：

| 来源 | 实读状态 | 关键条目与去向 |
|---|---|---|
| NodeSeek 724033 曼波初始化v2 | 全文可读 | 初始化流程：基础包/UFW/时区/journal/ZRAM/SWAP/BBR/SSH/Fail2ban/WARP/Docker/NodeQuality/解锁/NextTrace，多为已有内置或候选；tmux 防断线属基础包 |
| NodeSeek 297125 NodeQuality发布 | 全文可读 | NodeQuality 整合 YABS+IP+网络+融合怪部分功能，chroot 无痕；NetQuality 为其组件，v1.2 单列专项 |
| NodeSeek 528874 MJJ常用脚本合集 | 全文可读 | ecs/NodeQuality/kejilion/IP质量/NetQuality/解锁/bench.sh/yabs/BBR/TCP调参/DDNS；kejilion 全能工具箱只参考不嵌套 |
| NodeSeek 584268 HardwareQuality | 正文可读 | xykt 硬件深检：CPU/GPU/内存/硬盘/SMART/Geekbench；v1.2 单列专项，与 NodeQuality 硬件段/YABS 重叠定位区分 |
| NodeSeek 287967 NetQuality | 正文可读 | xykt 网络体检：BGP/上游/31省三网延迟/回程/国际互连，约6-8分钟；v1.2 单列专项 |
| NodeSeek 183694 常用VPS脚本 | 全文可读 | DD三件/综合测试/解锁变体/测速/回程/调参/面板/kejilion/SKY-BOX 等，与 bandwh/waka 高度同源 |
| bandwh.com/tools/vps | 抓取副本可读 | 同 183694 套；注 Debian13 不读 sysctl.conf、BBR 写 sysctl.d（搭子已如此）；i-abc speedtest 已归档不收 |
| meowvps.com/blog/script | 全文可读 | 测试方法与指标解读为主；查询网站组只作外链参考 |
| nodescripts.net | 仅首页6条 | Realm/KEJILION/inst.sh/Caddy/dlm/Frp；全站未核实 |
| spiritLHLS/one-click | README可读 | 修复类思路可借（apt源/journal/NAT64）自研只读诊断；网络修复/删监控/开root不开放；升级目标版本已过时 |
| blog.wakaplus.com/posts/vps-bash | 全文可读(2025-01) | 与183694同模板，独有1Panel；仅交叉印证不作收录依据 |

### 去重结论（v1.2 定版）

- 综合类：NodeQuality 首选；融合怪 ecs、bench.sh、LemonBench、NodeBench 备选/不收，不并列推。HardwareQuality 为硬件深检专项，YABS 标准基准备选。
- 线路类：TcpQuality 快速三网首选；NetQuality 完整网络体检专项；NextTrace 具体路径；MTR 延迟丢包；backtrace/AutoTrace/testrace 备选不默认展示。
- IP/解锁：IPQuality 首选（只测本机 IP 默认）；流媒体解锁一个入口，Media.Check.Place/1-stream 变体备选记录。
- 调优类：内置 Swap/ZRAM/BBR/Fail2ban 为主，不重复接入一键脚本；tcpfit 进阶独立且与搭子做配置所有权协调；换内核/BBRv3/激进调参不收。
- 全能工具箱（kejilion/SKY-BOX/inst.sh）：只参考分类与功能，不在搭子里嵌套另一个菜单。
- DD 重装/换内核：高风险隔离，只留说明不提供执行。
- 查询网站（itdog/ping.pe/bgp.tools/IPLARK/IPQS/ipdata）：只作说明卡外链参考，不做一键执行。
- 面板/虚拟化（宝塔/1Panel/极光/PVE）：超出一条龙范围不收；Docker/Caddy/哪吒候选。
