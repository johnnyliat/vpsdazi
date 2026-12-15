> 以下保留历史版本的测试记录，不代表 6.0.0 已复验。新版验证状态见 [V6_HANDOFF.md](V6_HANDOFF.md)。

# 测试台账（TEST_MATRIX）

记录每个功能在什么环境、用什么方式测过，结果如何。真机验收后逐项填实；
没测过的如实写 NOT TESTED，不拿模拟冒充真机。

## 状态口径

| 状态 | 含义 |
| --- | --- |
| PASS | 在标注环境真实执行并验证了目标结果 |
| FAIL | 执行了但结果不对（附问题说明，修好后重测改 PASS） |
| BLOCKED | 因条件缺失测不了（写明缺什么、谁能补、怎么补） |
| NOT TESTED | 还没测 |
| N/A | 不适用（写明原因） |

## 环境

| 环境 | 说明 |
| --- | --- |
| 本地模拟 | 假命令 + 临时 sysroot 的自动化测试（`tests/run.sh`），不改真实系统 |
| CI 容器 | GitHub Actions 的 Debian/Ubuntu 容器，只验兼容与安装链 |
| 真机 | 真实 VPS 终端逐项点击执行，改动真实生效、验证后恢复 |

## 台账

### 一条龙优化（9 步）

| 项目 | 本地模拟 | CI 容器 | 真机 | 备注 |
| --- | --- | --- | --- | --- |
| 1 软件源 | PASS | NOT TESTED | PASS | 2026-12-13 AWS Debian 13：刷新真实执行、0 可升级、全能包分支 |
| 2 时区与同步 | PASS | NOT TESTED | PASS | 上海时区已同步保持；同步未对准记待确认（模拟） |
| 3 日志上限 | PASS | NOT TESTED | PASS | 256M 保持/重新核对已符合不放大 |
| 4 性能（tcpfit） | PASS | NOT TESTED | PASS | 2026-12-14 AWS：指引屏后进原生菜单跑基础调优（v0.5.9），退出后独立验 BBR 已开/Swap 1023MB/iperf3 未常驻；指引已按实测修正（基础也短测速、菜单回车是一键调优） |
| 5 自动安全更新 | PASS | NOT TESTED | PASS | 开启成功、双 timer active+自启验证；重复执行保持 |
| 6 密钥与关密码 | PASS | NOT TESTED | PASS | 2026-12-14 AWS 模拟新机（开密码+临时密码真登录）：生成密钥→下载私钥→新密钥独立登录验证→关密码→密码被拒/新密钥可登；测后恢复基线 |
| 7 UFW 防火墙 | PASS | NOT TESTED | PASS | 业务 TCP/UDP 按协议保留、双栈放行、第二连接证据保留、安全网超时自动关闭 verified；2026-12-14 损坏 user.rules 启用失败→部分完成、已关闭并验证、原始报错+下一步，未失联；修好后重新启用成功 |
| 8 SSH 端口 | PASS | NOT TESTED | PASS | 2026-12-14 AWS：service 与 socket 两模式各 22→27182→22 全流程（双监听→独立第二连接真登录→关旧→UFW/Fail2ban 同步），六项验证全过；发现改回 22 被拒已修复并复测；最终恢复 service 模式 22 |
| 9 Fail2ban | PASS | NOT TESTED | PASS | reload 不重建 banaction 链（真机实证）已改 restart，重新核对成功、jail/action 端口真接口验证 |
| 结果单 | PASS | NOT TESTED | PASS | 成功/已符合/保持/待确认/安全阻断均真机出现且统计一致 |

### 脚本合集（工具箱）

| 项目 | 本地模拟 | CI 容器 | 真机 | 备注 |
| --- | --- | --- | --- | --- |
| 常用 01–10 | PASS | NOT TESTED | PASS（2 项 BLOCKED） | 2026-12-14 AWS Debian 13 真实终端逐项：3x-ui/IPQuality/tcpfit/WARP/流媒体/NextTrace/Speedtest/acme 真跑；TcpQuality 按约定由维护者自测（入口已验证启动）、NodeQuality 超 10 分钟 BLOCKED |
| 分类 11–18 | PASS | NOT TESTED | PASS（3 项 BLOCKED） | 41 项逐项真跑：只读项核对真实数据、变更项真执行后恢复；YABS 超 10 分钟、nezha 上线需面板、acme 泛域名需 DNS 验证，均 BLOCKED 并写自测方法 |
| Docker 安装 | PASS | NOT TESTED | PASS（已装路径） | 已装 29.10.2 进菜单验证；全新安装 `--no-remove` 模拟发现卸载即中止（本地模拟） |
| acme.sh 证书 | PASS | NOT TESTED | PASS（普通）/BLOCKED（泛域名） | 测试域名真签 Let's Encrypt ec-384 并部署（目录 700/私钥 600）；泛域名需 DNS 验证条件 |
| 参数引号解析 | PASS | N/A | PASS | restic/rclone/rsync 带空格引号路径真机执行成功 |
| 磁盘满只读工具 | PASS | N/A | NOT TESTED | 已装 ncdu/htop 警告可进（本地模拟）；真机未造 97% 磁盘场景 |

### 命令合集

| 项目 | 本地模拟 | CI 容器 | 真机 | 备注 |
| --- | --- | --- | --- | --- |
| 七大分类 54 项 | PASS | NOT TESTED | PASS | 2026-12-14 AWS 真实终端逐项执行：只读核对真实数据，变更项（服务启停、端口增删、时区、装卸软件）真执行验证后恢复；关 UFW/重启 VPS 只验确认取消（真关/真重启在一条龙验收已覆盖） |
| 软件安装/卸载 | PASS | NOT TESTED | PASS | 真装真卸 tree；卸 ufw 拒绝并给正规路径；包名尾随减号拒绝；安装永不卸载（模拟预览） |
| UFW 启用 | PASS | NOT TESTED | PASS | 已启用状态如实报不用重复启用；启用全流程（安全网+第二连接）在一条龙验收真机覆盖 |

### 安装与首页

| 项目 | 本地模拟 | CI 容器 | 真机 | 备注 |
| --- | --- | --- | --- | --- |
| 一行安装 | PASS | NOT TESTED | PASS（候选等价） | 候选树本地来源安装：25 文件 sha256 校验、篡改拒绝；正式一行安装待推送后复验 |
| 首页排版 80/60/40 列 | PASS | N/A | PASS（80 列） | AWS 真实终端 80 列渲染正常，v5.0.0/BBR 已开/真实状态 |
| 卸载 | PASS | NOT TESTED | NOT TESTED | 只卸搭子本身 |

### 5.1.0 待验收（新增/变更项，历史 PASS 不覆盖本节）

| 项目 | 本地模拟 | CI 容器 | 真机 | 备注 |
| --- | --- | --- | --- | --- |
| 第 8 步防火墙三层说明 + 放行四选一 | NOT TESTED | NOT TESTED | NOT TESTED | SSH实际端口+80/443（推荐）/ 只 SSH / SSH+自定义 / 跳过；已有业务明确选、无回车默认；规则核对全过直接生效、异常才新连接验证，待真机逐项验 |
| 菜单去重 | NOT TESTED | NOT TESTED | NOT TESTED | 常用精选 1–10 不在分类 11–18 重复、分类间不重复，待菜单逐项核对 |
| s-ui（分类 15） | NOT TESTED | NOT TESTED | NOT TESTED | 未装官方 install.sh 装最新版、已装进原生 s-ui 菜单，待真机验 |
| 第三方官方最新版原生运行 | NOT TESTED | NOT TESTED | NOT TESTED | 3x-ui/IPQuality（-I）/TcpQuality/NodeQuality/tcpfit/WARP/流媒体解锁/NextTrace/Speedtest/acme 及分类内 NetQuality（-N）/HardwareQuality（-H）/YABS/ECS 等官方命令原样、原生交互、报告当场选，待逐项真跑 |
| 界面/README 官方最新版文案 | NOT TESTED | NOT TESTED | NOT TESTED | 工具说明卡、首页详细说明九步顺序与三层四选一文案，待终端渲染核对 |
| 5.1.0 一行安装 | NOT TESTED | NOT TESTED | BLOCKED | install.sh 版本号已升 5.1.0，PIN commit 与 MANIFEST 待定版后填入并复验，定版前不冒充可装 |

## 填写规则

- 每次验收更新对应行：状态、环境版本、日期写进备注；FAIL 必须附问题与复现。
- 超过 10 分钟的单项可先标 BLOCKED 并写明自测方法，不静默跳过。
- 发布前本表真机列不得有未说明的 NOT TESTED 冒充已测。
