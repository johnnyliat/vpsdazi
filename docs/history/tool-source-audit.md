> **历史记录：** 本目录为历史资料，工具开放状态、菜单与版本以当前 `catalog/tools.tsv` 与 README 为准。

> **历史资料：** 此文件保留 v2.0.0 及之前的开发背景，旧菜单、可执行状态和安装命令不适用于 2.0.1。当前状态以 README、`audit-v201.md`、`handoff.md` 及实际门禁为准。勿按旧命令直接修改业务机。

# 工具来源覆盖台账（1.3.1）

## 核实口径

- 按 11 来源整理：NodeSeek 724033/297125/528874/584268/287967/183694、bandwh.com/tools/vps、meowvps.com/blog/script、nodescripts.net、spiritLHLS/one-click-installation-script、blog.wakaplus.com/posts/vps-bash。实读状态见下表；nodescripts 仅首页 6 入口、全站未核实，bandwh 为抓取副本，均如实标注，不宣布收齐。
- 目录 42 条 = 内置 21 + 第三方完整审核 6 + 第三方受限 3 + 已审未开放 1 + 未审候选 9 + 高风险 2；可执行 30。
- stars/社区无可靠查询日一律「资料不足」，不编造数字。

## 11 来源实读状态与去向

| 来源 | 实读状态 | 关键条目与去向 |
|---|---|---|
| NodeSeek 724033 曼波初始化v2 | 全文可读 | 初始化流程多为已有内置/候选；tmux 属基础包 |
| NodeSeek 297125 NodeQuality发布 | 全文可读 | NodeQuality 综合首选；NetQuality 单列专项 |
| NodeSeek 528874 MJJ常用脚本合集 | 全文可读 | ecs/kejilion/IP质量/bench/yabs/DDNS 等；全能工具箱只参考不嵌套 |
| NodeSeek 584268 HardwareQuality | 正文可读 | 硬件深检专项，受限快速隐私模式 |
| NodeSeek 287967 NetQuality | 正文可读 | 网络体检专项，受限低数据隐私模式 |
| NodeSeek 183694 常用VPS脚本 | 全文可读 | DD/综合/解锁/测速/回程/调参/面板，与 bandwh/waka 同源 |
| bandwh.com/tools/vps | 抓取副本可读 | 分类对照；i-abc speedtest 已归档不收 |
| meowvps.com/blog/script | 全文可读 | 测试方法与解读；查询网站只作外链参考 |
| nodescripts.net | 仅首页6条 | Realm/KEJILION/inst.sh/Caddy/Frp；全站未核实 |
| spiritLHLS/one-click | README可读 | 修复思路自研只读诊断；删监控/开root不开放 |
| blog.wakaplus.com/posts/vps-bash | 全文可读 | 与183694同模板，交叉印证 |

## 每工具台账（上游/用途/版本/审核/去重/可执行）

| ID | 名称 | 上游 | 用途 | 锁定版本/参数 | 审核状态 | 去重定位 | 可执行 |
|---|---|---|---|---|---|---|---|
| overview | 本机概览 | 内置 | 看系统、CPU、内存、磁盘和服务状态 | — | 内置可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| htop | 资源占用（htop） | 发行版软件包 | 看哪个进程占 CPU 和内存 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| ncdu | 磁盘大目录（ncdu） | 发行版软件包 | 查谁占满了硬盘，只看不删 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| failed-services | 失败服务检查 | 内置 | 看哪些服务启动失败、要不要重启 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| listeners | 端口占用与暴露 | 内置 | 看哪些端口在监听、对外还是仅本机 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| apt-base | 更新与基础包 | 内置 | apt update 后只补装缺失的基础工具，不做系统升级 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| apt-diagnose | 软件源与更新诊断 | 内置 | 只读检查软件源、更新锁和损坏包状态 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| nat-ipv6 | NAT 与 IPv6 诊断 | 内置 | 看本机 NAT 证据、IPv6 地址与默认路由，判断端口映射/纯 IPv6 限制 | — | 内置可执行（审核日 2026-12-12） | 更多选择：专项只读诊断，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| timezone-sync | 时区与时间同步 | 内置 | 设上海时区并检查时间是否真正同步 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| journal-limit | 日志大小限制 | 内置 | 按磁盘大小给系统日志设上限，只写配置片段 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| ipquality | IP 信誉（IPQuality） | https://github.com/xykt/IPQuality | 查出口 IP 在外部数据库里的属性和风险，默认 -p 隐私模式不生成在线报告链接 | 7eb9bd0b -p | 完整审核可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| unlock-media | 流媒体解锁检查 | https://github.com/lmc999/RegionRestrictionCheck | 看常见流媒体服务对这个 IP 的地区判断 | — | 已审未开放（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| tcpquality | 三网回程（TcpQuality） | https://github.com/ibsgss/TcpQuality | 看电信联通移动回程线路，默认仅查线路不测速、不上传报告；测速需单独危险确认 | fb421a60 --no-rank-upload | 完整审核可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| netquality | 网络体检（NetQuality） | xykt/NetQuality | 完整网络体检：BGP/上游/三网延迟/回程（受限低数据隐私模式） | 709e7670 -p -L -n | 受限可执行·动态未审（审核日 2026-12-12） | 更多选择：完整网络体检专项，TcpQuality快速首选在前；资料不足未计分 | 是 |
| nexttrace | 网络路径（NextTrace） | https://github.com/nxtrace/NTrace-core | 看数据包经过哪些节点到目标（锁定v1.7.7二进制） | v1.7.7 资产 | 完整审核可执行（审核日 2026-12-12） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 是 |
| mtr | 延迟丢包（MTR） | 发行版软件包 | 持续看某个目标的延迟和丢包 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| iperf3 | 两端测速（iperf3） | 发行版软件包 | 测你指定的两台机器之间带宽 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| vnstat | 流量统计（vnStat） | 发行版软件包 | 长期统计这台机器用了多少流量，装包后由其服务记账 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| speedtest | 官方测速（Speedtest CLI） | https://www.speedtest.net/apps/cli | 官方测速测公网带宽（锁定1.2.0） | Ookla 1.2.0 资产 | 完整审核可执行（审核日 2026-12-12） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 是 |
| nodequality | 综合测评（NodeQuality） | https://github.com/LloydAsp/NodeQuality | 新机综合检测并生成在线报告，入口脚本锁定，但二次下载动态依赖未完整审核 | a92fca6c 受限 | 受限可执行·动态未审（审核日 2026-12-12） | 本类首选但审核降级：入口脚本锁定、二次下载动态依赖未完整审核；社区与stars资料不足未计分 | 是 |
| hardwarequality | 硬件深检（HardwareQuality） | xykt/HardwareQuality | 硬件深检快速隐私模式：CPU/内存/硬盘/SMART信息 | 229e1934 -F -p -n | 受限可执行·动态未审（审核日 2026-12-12） | 更多选择：硬件深检专项，NodeQuality综合首选在前；资料不足未计分 | 是 |
| yabs | 硬件基准（YABS） | https://github.com/masonr/yet-another-bench-script | 测 CPU、磁盘和网络基准 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| ecs | 综合测评备选（融合怪 ecs） | https://github.com/oneclickvirt/ecs | 综合测试备选，首选仍是 NodeQuality | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| ssh-key | SSH 公钥登录 | 内置 | 配公钥登录，验证成功后再考虑关密码 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| firewall-check | 防火墙与暴露检查 | 内置 | 结合监听、UFW 和 Docker 发布看实际暴露 | — | 内置可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| fail2ban | Fail2ban 防护 | 发行版软件包 | SSH 密码登录时限制反复试密码 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| xui | 3x-ui 管理 | https://github.com/MHSanaei/3x-ui | 未装时安装锁定版本 v3.12.0；已装时只查状态并备份数据库，不重装 | a799a772 v3.12.0 | 完整审核可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| docker | Docker 容器 | https://docs.docker.com/engine/install/ | 可选容器环境，发布端口要单独检查暴露 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| caddy | Caddy 反向代理 | https://caddyserver.com | HTTPS 和反向代理的可选方案 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| nezha | 哪吒监控 | https://github.com/nezhahq/nezha | 多台机器状态集中看 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| swap-zram | Swap / ZRAM | 内置 | 按内存压力和 OOM 证据决定内存兜底 | — | 内置可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| bbr | BBR 检查 | 内置 | 看当前拥塞控制，内核支持且未启用时可启用原生 BBR | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| tcpfit | tcpfit 进阶调优 | https://github.com/Kylin010/tcpfit | 专项 TCP 调优，有明确瓶颈再用 | 38fbf5af | 完整审核可执行（审核日 2026-12-12） | 更多选择：风险高排在内置调优之后；社区与stars资料不足未计分 | 是 |
| warp | WARP 出口 | https://github.com/fscarmen/warp | 独立管理 Cloudflare WARP 出口 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| dns-cert | 域名与证书检查 | 内置 | 看域名是否指向本机、证书是否到期 | — | 内置可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| ddns | 动态域名（DDNS） | 仅供参考 | 公网 IP 变化时自动更新域名解析 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| backup-local | 本机配置备份 | 内置 | 列出搭子保存在本机的配置备份，恢复前先验证 | — | 内置可执行（审核日 2026-12-12） | 本类首选：先适用安全，再按任务匹配/易用人工审核；社区与stars资料不足未计分 | 是 |
| restic | restic 异地备份 | https://github.com/restic/restic | 把重要数据加密备份到其他位置 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| rclone | rclone 远程传输 | https://github.com/rclone/rclone | 和远程存储之间传文件 | — | 未审候选（审核日 未审核） | 计划接入：未审核不开放执行；社区与stars资料不足未计分 | 否 |
| rsync | rsync 同步迁移 | 发行版软件包 | 文件同步和整机迁移常用工具 | — | 内置可执行（审核日 2026-12-12） | 更多选择：同类任务次选，先适用安全再排名；社区与stars资料不足未计分 | 是 |
| dd-reinstall | DD 重装系统 | 仅供参考 | 重装系统类操作，单独隔离 | — | 高风险隔离（审核日 未审核） | 高风险隔离：不排名、不执行；社区与stars资料不足未计分 | 否 |
| kernel-change | 换内核 | 仅供参考 | 第三方内核类操作，单独隔离 | — | 高风险隔离（审核日 未审核） | 高风险隔离：不排名、不执行；社区与stars资料不足未计分 | 否 |

## 未收录与去重原因

- 综合：融合怪 ecs/YABS 备选候选；bench.sh/LemonBench/NodeBench 功能被 NodeQuality 覆盖不收。
- 线路：backtrace/AutoTrace/testrace 被 TcpQuality+NetQuality+NextTrace 覆盖，备选不默认展示。
- 测速：i-abc Speedtest 上游已归档淘汰；官方 Ookla CLI 锁定资产收录。
- 调优：换内核/BBRv3/激进调参不收；Swap/ZRAM/BBR/Fail2ban 内置为主不重复接入一键脚本。
- 全能工具箱 kejilion/SKY-BOX/inst.sh：只参考不嵌套菜单。
- 面板/虚拟化宝塔/1Panel/PVE/游戏/云厂商专属：超出范围不收；Docker/Caddy/哪吒未审候选。
- 删云监控/开 root 改密码/默认密码脚本：安全定位冲突不收。
- 查询网站 itdog/ping.pe/bgp.tools 等：只作外链参考不一键执行。
- 流媒体解锁：已审核，上游结尾浮动广告脚本关不掉，已审未开放。
- DD 重装/换内核：高风险隔离只留说明。
- Realm/Frp/sing-box/Hysteria：第二类宽度未定，未收录待确认。

## 未核实项

- nodescripts.net 全站目录未核实；bandwh 为抓取副本非实时。
- 全部工具 stars/社区查询日资料不足，排序按任务匹配/安全/易用人工审核。
- 第三方工具真实 VPS 运行、arm64 资产下载未实机验证（见 README 支持版本）。
