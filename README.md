# VPS 搭子 · vpsdazi 2.0.0

新机一条龙，常用脚本随手用。

陪你配好、用好、管好 Debian / Ubuntu VPS。两个功能，选数字就行。

## 一行安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
```

日常打开敲 `vpsdazi`，不用重跑安装。

## 1 新机一条龙优化

先一屏方案：已有什么、跳过什么、接下来做什么。然后逐项来，回车按推荐。

1. 更新升级与基础包（Debian / Ubuntu）
2. UFW 防火墙：已开不关只提示，没开默认全关仅放行实际需要的端口
3. 上海时间
4. 日志上限按磁盘余量分档，防硬盘撑爆
5. Swap 默认 1G，可选大小
6. BBR 直接开启
7. tcpfit 原代码运行，自带选择
8. SSH 端口询问是否改，默认 2718，双监听防失联
9. Fail2ban 按实际端口自动配置

## 2 常用 VPS 工具箱

选数字直接运行上游脚本，保留原生交互。

常用：1 3x-ui、2 IPQuality、3 TcpQuality、4 NodeQuality、5 tcpfit、6 WARP、7 流媒体解锁、8 NextTrace、9 Speedtest（10 空位预留）

分类：11 系统状态磁盘、12 网络检测测速、13 整机硬件、14 SSH安全、15 面板应用、16 内存网络调优、17 域名SSL、18 备份迁移

## 说明

公共预览。支持版本：Debian 12/13 一条龙执行；Ubuntu 22.04/24.04 体检、方案与工具箱，写入待真机实测。第三方脚本锁定版本并校验，二次下载未完整审核的会明说。改 SSH / 防火墙有定时自动恢复安全网。MIT 许可证。

命令行：`vpsdazi status` / `vpsdazi check` / `vpsdazi toolbox` / `vpsdazi run <ID>` / `vpsdazi history` / `vpsdazi diagnose <症状>` / `vpsdazi update` / `vpsdazi rollback`（安装器 `--rollback` 回滚上一版）
