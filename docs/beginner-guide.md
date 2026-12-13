# 新手指南

VPS 搭子（vpsdazi）做三件事：VPS新开机一条龙优化、精选常用VPS脚本合集、精选VPS常用命令合集。全部必须 root 运行。

## 安装（必须 root）

先切到管理员，再运行一行安装：

```bash
sudo -i
bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
```

非 root 运行会直接提示「[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i」并停止，不会先安装再报错。装好后敲 `vpsdazi` 打开菜单，更新重跑一行安装命令；`vpsdazi update --check` 只查看发行入口，不会更新。

## 选 1：VPS新开机一条龙优化

刚买的 VPS 先选这个。先检查并给出本机方案，确认后依次完成 7 个模块：更新软件源与组件、配置防火墙保安全、校正上海时间同步、限制日志防撑爆盘、内存网络性能优化、登录端口安全设置、防爆破守护登录口。已经合适的配置会跳过，不反复折腾；改 SSH 端口、启用防火墙等危险操作单独确认，默认不改 SSH 端口。

只想看方案不执行：`vpsdazi check --plan`。

## 选 2：精选常用VPS脚本合集

常用 01–10 固定：3x-ui、IPQuality、TcpQuality、NodeQuality、tcpfit、Cloudflare WARP、RegionRestrictionCheck、NextTrace、Speedtest CLI、acme.sh。更多工具按 11–18 八大分类。每个工具都有详细简介：做什么、适合什么时候用。选编号直接运行，缺依赖自动补装；改系统、耗流量或二次下载未完整审核的工具运行前会单独确认并说明。任务向导不在交互菜单里，只走命令行：`vpsdazi wizard new|network|xui`（逐步确认，可跳过）。

## 术语白话

SSH 是远程登录；UFW 是防火墙；Swap 是内存不够时的兜底；BBR 是让拥塞时更稳的网络算法；Fail2ban 是盯着 SSH 登录失败次数、自动封 IP 的防护。

## 选 3：精选VPS常用命令合集

不用记命令，选数字就能看状态、管服务、查端口防火墙、看日志。七大分类：01 服务管理、02 端口与防火墙、03 服务器状态、04 网络检测、05 软件管理、06 日志排查、07 SSH、安全与时间。全部调用系统原生命令，不下载脚本、不自动装软件。

查看直接执行；修改（启停服务、改防火墙规则、装卸软件、改时区、重启）会先确认，执行后重新检查真实状态再告诉你结果。启用防火墙前会先核对 SSH 端口有没有放行，核对不了就不启用，防止把自己关在门外。机器上没有 UFW 等工具时，对应功能会明说不可用。
