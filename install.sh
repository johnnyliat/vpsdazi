#!/bin/bash
# VPS 搭子 vpsdazi 7.0.7 一行安装入口：用户只敲一行命令，不用克隆仓库。
#   bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
# 做什么：下载固定版本、逐文件校验、装到独立版本目录、原子切换 current、
#       切换后自检（--version + doctor），打开中文菜单。
# 好处：不用懂 git 和目录结构。首次安装敲这一行；日常打开只敲 vpsdazi；
#       更新重跑这一行安装命令，日常使用不用重跑；vpsdazi update --check 只查看发行入口。
#       旧版保留为 previous 并登记其校验清单：新版自检失败自动切回旧版并报告；
#       也可手动 bash install.sh --rollback 回滚（回滚前按登记清单校验旧版）。
# 代价：需要联网下载；默认安装必须以 root 运行，装到 /usr/local。
#       只装搭子本身，不改服务器配置。
#       同版本重跑且校验一致直接报已是当前版本，不重装、不留 .old 副本；
#       同版本内容不一致时装入独立修复目录再原子切换，旧目录保留为
#       previous 可回滚，不原地覆盖正在用的目录。
#
# 信任模型（说清楚，不夸大）：
#   - 下载地址写死为某个固定 commit 的 tarball。git commit 的内容不可变，
#     同一个 commit 号永远对应同一份代码，不会像浮动分支那样悄悄变化。
#   - 下载后按本文件内嵌的 MANIFEST 逐文件核对 sha256，任一文件对不上、
#     缺失或多出未登记文件，就停止安装且不动现有安装。这能发现下载损坏、
#     传输篡改和内容与发布版本不一致。
#   - 这不能防仓库账号本身被盗：如果攻击者能改仓库，也能改 install.sh 里
#     的 commit 号和 MANIFEST。真正的签名验证（如 minisign/GPG）是后续项，
#     2.0.0 尚未提供，不要把校验和当成签名。
#   - install.sh 自身不在 MANIFEST 内（避免自引用：填入清单会改变自身哈希）。
#     它的可信度来自用户获取它的那条通道（HTTPS 到 GitHub 官方域名）。
set -eu

# ---- 固定版本与校验清单（发布时由协调人填入，不要手改） ----
VPSDAZI_RELEASE_VERSION="7.0.7"
# 协调人推送后把占位符换成发布 commit 的完整 40 位 SHA。
VPSDAZI_PIN_COMMIT="7ca318de05a3acdd3a82111605f8022eeeaef7ea"
# MANIFEST 每行格式：相对路径 空格 sha256。由 scripts/gen-manifest.sh 生成，
# 填入下面两个标记之间（保留标记行）。为空或仍是占位时安装器拒绝安装，
# 绝不跳过校验。
MANIFEST_TEXT=$(cat <<'__VPSDAZI_MANIFEST_EOF__'
__MANIFEST_BEGIN__
LICENSE 2fb99e49d877c23706f49c270297f9e3429089c61b93043ef4f4a9cd0cfc7cf7
README.md 2290fd327e40712b28edcb4c7108c2227af8b1c86eedb09bbf56bc8931467beb
bin/vpsdazi 58d27244127abd1f0e7a2f6ed3d8eb02f38001807df1e02d41aac6795ecb347a
catalog/locks.tsv cf40420c67d4e51fc2222f66eb2c96dd72d6f7e1553b65300deccac600bd223d
catalog/tools.tsv cb6d26382d9a8f30c3dc9e4d74347a0ee7a1ee7b7729f69aa5070ba5d3b9ecdd
core/commands.sh 524ab322d25c8c84b6722777b36701a67b306b8866000deb4f43bc3fb00c4f4b
core/detect.sh 67cfe39d30d2902ca60253fa3ecdd5a99301ac1ca13ad950294778069bf806bf
core/diagnostics.sh 935fca1299124d5272c91fa734224235f0f71871be9ad828130c7623008aeb28
core/exec.sh e2d15fb1dd30eedf369838a9e08cbe03247f24fb27c480b64cf025aa48cd01b6
core/rules.sh b8e45b1b0efe576cdc7b0c66bb349214b5a3fc87d0b4d99b74cfb89025b8f911
core/state.sh fe82e54378a07a835fcd17ab5147984fe92d1d1fd1c9ae4b770d042693788833
core/toolbox.sh 080d800731cdf5587394790a4d61f723a80754e20bce4f6c2ebf95e6905809c9
core/ui.sh 928d0a726006ac177f7ce3fbf842668d7bed7b1bb7cdcbf83d8ef51fffb018fe
docs/ONECLICK_DESIGN.md 14bc6fc5fe77f6cedbfea2ca2cf47ee51d892b6c4c06044cf9a55620315dbcbb
docs/TEST_MATRIX.md 7fafdd1900298079ea8529f60950912a9175cd5af398dd1339c063408b383230
docs/V6_HANDOFF.md 9aa57a1718dadf0cfc98746b8fb66e0d27f9504ddbe1032a263387e25fc1bf51
docs/beginner-guide.md 0fd365f1519b2767e43c0c71b54a7b97c19f6609b52518c5df32836a253bfb5a
docs/history/audit-v201.md e245237a8ebeb8de9bf7b578789a37fcc101436834c4e85ef420cd8bafb21a86
docs/history/handoff.md 5907fd3c971ed54b218b67bd0f46b25c38854d682d8a098b416279e0e69d4ef3
docs/history/roadmap.md 487b9570c122c683504dc189c2ad4e8a399b33c07ed9e8d7f8deb8b3ccd9d99f
docs/history/security-model.md 94ce544c338a0e1cd36264e25de0f38c86b1d5824884c6b10a7d0c458427090f
docs/history/tool-selection.md ba389e07fa4e9d371567fbfee31946a22fa8fe45e74e89283d2bf7711de62c97
docs/history/tool-source-audit.md 588612548bf27079a19a6920c7c3895da66ef716edb89ea330fe4ffaf17687fb
docs/recovery-guide.md a26115d0ff9d483f474a50f8b6edfbc32554eeb32cbbff944fa17eb795c8058d
scripts/check-release.sh a3ef8d9061dd6c2376b15a272a6920dbf28faf38386fa4b5d222abf7f3535367
scripts/check-upstreams.sh 5abad27653fd51334a9ff822fefe047deb4ffc6d6b583fd161ec61daef205353
scripts/gen-manifest.sh 40dd56d58e66e3f01f7ce795251880fb7bc24a609c280eadea05cf5dbad129ae
scripts/test-safety-net.sh 91906cf2cdb7a82e84c1bad13e4d3b97d3b3293cd9358b3449951f13f16041d0
__MANIFEST_END__
__VPSDAZI_MANIFEST_EOF__
)

# 5.1.1 已知清单（发布填 5.2.0 MANIFEST 时不要删这一份）：
# 5.1.1 安装时没有登记 manifests/5.1.1.manifest，首次升 5.2.0 后
# previous=5.1.1 无登记清单就无法自动回滚。升级/回滚时若旧目录
# 与这份已知 5.1.1 清单逐文件完全一致，才补登记；对不上绝不按
# 现状哈希冒充登记，明说这次首升不可自动回滚。
LEGACY_5_1_1_MANIFEST_TEXT=$(cat <<'__VPSDAZI_LEGACY_511_EOF__'
__LEGACY_511_MANIFEST_BEGIN__
LICENSE 2fb99e49d877c23706f49c270297f9e3429089c61b93043ef4f4a9cd0cfc7cf7
README.md e601c55379884d4ec2e2452cb7e317cfc1912462e91d1be141112c184408dc01
bin/vpsdazi 9b62b91921c3575735c26e1dfd22b1c23cd90817f96a1d8272e213e84d5662cb
catalog/locks.tsv cf40420c67d4e51fc2222f66eb2c96dd72d6f7e1553b65300deccac600bd223d
catalog/tools.tsv 978ebab7b9f99661367cfc605681f6a5ccdf9fc8610ecc457ce3a974b35306c0
core/commands.sh cf77142434e51d22151de7ae4e9b1f0bd5af3cd61509e1d91453399074efd9d2
core/detect.sh e443513c1d0c5fa0e8b62aa16d0cddcf21ab59eeb9313a999fe43d69ef48c65e
core/diagnostics.sh 9640590102e4558bf5f2009a5aaad0d6ed51565ee6fff53ed6b73f71e726d1da
core/exec.sh c235984e7046a682894514c4440eb19eb6afe04c6aab2ea408bc18ccbab7892a
core/rules.sh ec2c726ffaf21ca94fa23799fd7e9703643e6a55d23beed34783d9966857e65b
core/state.sh bee68271b3cc0139a4d20fa9c044b9205a3f2cda8f4308bef9e4edf5f9064769
core/toolbox.sh c7d01a2c6d8aeeba4e83b540be808ce9792c63d94c4e69514500b5751e2f6342
core/ui.sh 5b3a134020ce3667d02761a1bb8286fc8d483c459a8649a96fa5d7f09610b419
docs/TEST_MATRIX.md d361254082ab997ded62dae172e6635e23e1d5c28d39b233c47c5e6c03331149
docs/beginner-guide.md d9d990ee15f941f94d5a8b2a992283145e98ad90a5cccfeb9f999b84d643ff60
docs/history/audit-v201.md e245237a8ebeb8de9bf7b578789a37fcc101436834c4e85ef420cd8bafb21a86
docs/history/handoff.md 5907fd3c971ed54b218b67bd0f46b25c38854d682d8a098b416279e0e69d4ef3
docs/history/roadmap.md 487b9570c122c683504dc189c2ad4e8a399b33c07ed9e8d7f8deb8b3ccd9d99f
docs/history/security-model.md 94ce544c338a0e1cd36264e25de0f38c86b1d5824884c6b10a7d0c458427090f
docs/history/tool-selection.md ba389e07fa4e9d371567fbfee31946a22fa8fe45e74e89283d2bf7711de62c97
docs/history/tool-source-audit.md 588612548bf27079a19a6920c7c3895da66ef716edb89ea330fe4ffaf17687fb
docs/recovery-guide.md 50a3a6df936516fd3fd55f74766e957178081780aaf59f8dc6bc31d7f2d12656
scripts/check-release.sh a3ef8d9061dd6c2376b15a272a6920dbf28faf38386fa4b5d222abf7f3535367
scripts/check-upstreams.sh 7da3ec95a06c89852dadf5cbbeb80afde4b837ff0a7bc60584f67e5d411d90be
scripts/gen-manifest.sh 40dd56d58e66e3f01f7ce795251880fb7bc24a609c280eadea05cf5dbad129ae
__LEGACY_511_MANIFEST_END__
__VPSDAZI_LEGACY_511_EOF__
)

# 下载地址写死，不接受任何环境变量覆盖。仅测试模式
# （VPSDAZI_TEST_MODE=1）才允许用本地目录或测试 tarball 地址代替，
# 且会打印醒目横幅；正式安装请勿设置测试模式。
DOWNLOAD_URL="https://codeload.github.com/johnnyliat/vpsdazi/tar.gz/$VPSDAZI_PIN_COMMIT"
TEST_MODE=0
if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
  TEST_MODE=1
fi

NO_RUN=0
LOCAL_INSTALL=0
ROLLBACK=0
for arg in "$@"; do
  case "$arg" in
    --no-run) NO_RUN=1 ;;
    --local) LOCAL_INSTALL=1 ;;
    --rollback) ROLLBACK=1 ;;
    --help|-h)
      echo "用法：bash install.sh --local [--no-run]"
      echo "  默认下载固定版本 $VPSDAZI_RELEASE_VERSION、校验、安装后直接打开菜单。"
      echo "  --no-run    只安装不打开菜单。"
      echo "  --local     使用已核验的本地发行包，不联网。"
      echo "  --rollback  回滚到上一版本（previous）：先按登记的校验清单核对旧版完整性，"
      echo "              校验或自检不过拒绝切换；切换后自检失败自动切回。5.1.1 旧版与"
      echo "              已知清单完全一致时会自动补登记可回滚；对不上则这次首升不可"
      echo "              自动回滚，拒绝切换，请重跑一行安装修复。"
      echo "安装位置：/usr/local。默认安装必须以 root 运行，请先执行 sudo -i。"
      echo "首次安装：解包并核验来源后 bash install.sh --local。日常启动：vpsdazi。"
      echo "更新方式：重跑一行安装命令，就是你主动更新到固定版本；vpsdazi update --check 只查看发行入口，不会更新。"
      exit 0 ;;
    *) echo "不认识的参数：$arg（只支持 --local、--no-run、--rollback、--help）" >&2; exit 2 ;;
  esac
done

# 默认安装必须以 root 运行：一条龙和多数脚本都要改系统配置，普通用户
# 装完也用不了。不是 root 就在下载、写入任何文件之前直接提示退出，
# 不装到家目录。VPSDAZI_INSTALL_PREFIX 是测试/开发用的自定义目录入口，
# 显式指定时由指定者负责，不走默认系统安装门禁；测试模式同理。
if [ "$TEST_MODE" -ne 1 ] && [ -z "${VPSDAZI_INSTALL_PREFIX:-}" ] && [ "$EUID" -ne 0 ]; then
  echo "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i" >&2
  # bash <(curl ...) 时把管道里剩余脚本读完，避免 curl 因写入失败
  # 再刷一行 Failure writing output，把真正的错误提示淹没。
  case "${BASH_SOURCE[0]:-}" in
    /dev/fd/*) cat "${BASH_SOURCE[0]}" >/dev/null 2>&1 || true ;;
  esac
  exit 1
fi
# 安装位置：默认 /usr/local；VPSDAZI_INSTALL_PREFIX 只改装到哪里，
# 不改下载来源。
if [ -n "${VPSDAZI_INSTALL_PREFIX:-}" ]; then
  PREFIX="$VPSDAZI_INSTALL_PREFIX"
else
  PREFIX="/usr/local"
fi
LIB_DIR="$PREFIX/lib/vpsdazi"
BIN_DIR="$PREFIX/bin"
BIN_LINK="$BIN_DIR/vpsdazi"
VERSION_DIR="$LIB_DIR/versions/$VPSDAZI_RELEASE_VERSION"

# ---- 清理与失败恢复 ----
# 任何一步失败都保持旧 current 可用：新版本先在临时目录校验通过才进
# 独立版本目录，再原子切换 current；切换后自检失败自动切回旧版。
# 同版本目录内容不一致时不原地覆盖正在用的目录，装入独立修复目录
# （versions/<版本>.repair-<清单摘要>）切换，旧目录保留为 previous。
TMP=""
STAGING=""
cleanup() {
  rc=$?
  if [ -n "$STAGING" ] && [ -d "$STAGING" ]; then
    rm -rf "$STAGING"
  fi
  if [ -n "$TMP" ] && [ -d "$TMP" ]; then
    rm -rf "$TMP"
  fi
  exit "$rc"
}
trap cleanup EXIT

die() {
  echo "$1" >&2
  exit 1
}

# 原子切换软链接：先建临时链接再 mv -T 覆盖，任何时刻链接都指向
# 一个完整目标，不会出现链接缺失的窗口。
atomic_link() {
  # $1 链接目标 $2 链接路径
  tmp_link="$2.tmp.$$"
  rm -f "$tmp_link"
  ln -s "$1" "$tmp_link" || return 1
  mv -T "$tmp_link" "$2" || { rm -f "$tmp_link"; return 1; }
}

# 把 current/previous 的链接目标规范成相对 LIB_DIR 的 versions/<名>
# 形式。只接受版本目录布局内的单层目标，其他一律拒绝，避免误删
# 或误切。versions/x/、versions/./x、versions//x 与绝对路径写法
# 都规范成 versions/x，清理比对才不会把 previous 误判成历史目录。
normalize_version_target() {
  # $1 readlink 原始目标；成功时打印 versions/<名>，失败返回 1
  local rest seg name=""
  case "$1" in
    versions/*) rest="${1#versions/}" ;;
    "$LIB_DIR"/versions/*) rest="${1#"$LIB_DIR"/versions/}" ;;
    *) return 1 ;;
  esac
  while [ -n "$rest" ]; do
    case "$rest" in
      */*) seg="${rest%%/*}"; rest="${rest#*/}" ;;
      *) seg="$rest"; rest="" ;;
    esac
    case "$seg" in
      ''|.) continue ;;
      ..) return 1 ;;
    esac
    # 版本目录只有一层：versions/x/y 不是版本目录布局，拒绝
    [ -z "$name" ] || return 1
    name="$seg"
  done
  [ -n "$name" ] || return 1
  printf 'versions/%s\n' "$name"
}

# 版本目录名 -> 版本号（修复/备份目录带后缀，剥掉后缀才是版本号）。
version_of_rel() {
  local b
  b=$(basename "$1")
  b=${b%%.repair-*}
  b=${b%%.bak-*}
  printf '%s\n' "$b"
}
version_label_of() {
  local v
  v=$(version_of_rel "$1")
  case "$v" in
    [0-9]*.[0-9]*.[0-9]*) printf 'vpsdazi %s\n' "$v" ;;
    *) printf '%s\n' "$(basename "$1")" ;;
  esac
}

# ---- 每版本校验清单登记与安装状态（安装器侧格式，版本化） ----
# 安装成功（或已是当前版本）时把该版本的 MANIFEST 登记到
# $LIB_DIR/manifests/<版本目录名>.manifest，之后 --rollback 靠它
# 核对旧版完整性；没有登记清单的旧版拒绝自动回滚，不假装可信。
# $LIB_DIR/install-state 记录 format=1 的 current/previous 快照，
# 只作记录与诊断，切换决策以 current/previous 软链接为准。
MANIFEST_DIR="$LIB_DIR/manifests"
manifest_path_for_rel() { printf '%s/%s.manifest\n' "$MANIFEST_DIR" "$(basename "$1")"; }

ensure_manifest_dir() {
  if [ -L "$MANIFEST_DIR" ]; then
    die "$MANIFEST_DIR 是软链接，布局不认识，停止安装，没有改动现有安装。"
  fi
  (umask 022; mkdir -p "$MANIFEST_DIR") || die "无法创建清单登记目录 $MANIFEST_DIR，停止安装，现有安装未改动。"
  if [ "$(id -u)" -eq 0 ] && [ "$(stat -c %u "$MANIFEST_DIR")" != 0 ]; then
    die "清单登记目录属主不是 root（$MANIFEST_DIR），停止安装，现有安装未改动。"
  fi
}

store_manifest_for_rel() {
  # $1 版本相对路径 $2 清单文件；原子登记，失败返回 1
  local dest tmp_m
  ensure_manifest_dir
  dest=$(manifest_path_for_rel "$1")
  tmp_m=$(mktemp "$MANIFEST_DIR/.manifest.XXXXXX") || return 1
  if ! cat "$2" > "$tmp_m"; then rm -f "$tmp_m"; return 1; fi
  chmod 644 "$tmp_m" 2>/dev/null || { rm -f "$tmp_m"; return 1; }
  mv -T "$tmp_m" "$dest" || { rm -f "$tmp_m"; return 1; }
}

# 补登记已知旧版清单：仅 5.1.1 且目录与内嵌已知清单完全一致时
# 登记 manifest + state-format(1)；已登记返回 0；不匹配/非 5.1.1
# 返回 1 不登记。调用方据此决定回滚文案是否能承诺可回滚。
register_legacy_manifest_if_exact() { # rel
  local rel="$1" dest tmp_leg
  dest=$(manifest_path_for_rel "$rel")
  [ -f "$dest" ] && return 0
  [ "$(version_of_rel "$rel")" = "5.1.1" ] || return 1
  [ -d "$LIB_DIR/$rel" ] || return 1
  if [ -z "${TMP:-}" ] || [ ! -d "$TMP" ]; then
    TMP=$(mktemp -d) || return 1
    chmod 755 "$TMP"
  fi
  tmp_leg="$TMP/legacy-5.1.1-manifest.txt"
  printf '%s\n' "$LEGACY_5_1_1_MANIFEST_TEXT" > "$tmp_leg" || return 1
  tree_matches_manifest "$LIB_DIR/$rel" "$tmp_leg" || return 1
  store_manifest_for_rel "$rel" "$tmp_leg" || return 1
  # 5.1.1 只认进度格式 v1，登记如实写 1，不借新版的 2
  ensure_manifest_dir
  local fmt_dest fmt_tmp
  fmt_dest="$MANIFEST_DIR/$(basename "$rel").state-format"
  if [ ! -f "$fmt_dest" ]; then
    fmt_tmp=$(mktemp "$MANIFEST_DIR/.state-format.XXXXXX") || return 1
    printf 'state_format_max=1\n' > "$fmt_tmp" || { rm -f "$fmt_tmp"; return 1; }
    chmod 644 "$fmt_tmp" 2>/dev/null || { rm -f "$fmt_tmp"; return 1; }
    mv -T "$fmt_tmp" "$fmt_dest" || { rm -f "$fmt_tmp"; return 1; }
  fi
  echo "已补登记上一版本（$rel）的校验清单：目录与已知 5.1.1 清单逐文件一致，可自动回滚。"
  return 0
}
# 某 rel 是否真可自动回滚（有登记清单且目录在）；文案以此为准。
rollback_registered_for_rel() { # rel
  [ -n "${1:-}" ] && [ -d "$LIB_DIR/$1" ] && [ -f "$(manifest_path_for_rel "$1")" ]
}

write_install_state() {
  # $1 current 相对路径 $2 previous 相对路径（可空）；写失败只警告，
  # 软链接才是切换的真实状态，不因记录文件失败回滚已成功的切换。
  local tmp_s
  tmp_s=$(mktemp "$LIB_DIR/.install-state.XXXXXX" 2>/dev/null) || {
    echo "警告：安装状态记录没写成（$LIB_DIR/install-state），current/previous 链接不受影响。" >&2
    return 0
  }
  {
    printf 'format=1\n'
    printf 'current=%s\n' "$1"
    printf 'previous=%s\n' "$2"
    printf 'version=%s\n' "$(version_of_rel "$1")"
    printf 'updated=%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)"
  } > "$tmp_s" || { rm -f "$tmp_s"; echo "警告：安装状态记录没写成，current/previous 链接不受影响。" >&2; return 0; }
  chmod 644 "$tmp_s" 2>/dev/null
  mv -T "$tmp_s" "$LIB_DIR/install-state" 2>/dev/null || {
    rm -f "$tmp_s"
    echo "警告：安装状态记录没写成，current/previous 链接不受影响。" >&2
  }
  return 0
}

# ---- 状态格式协调（与 core/state.sh 的进度格式版本对齐） ----
# 一条龙进度文件 oneclick-progress.txt 格式版本：v1（无 version 行）
# 与 v2（version=2）本安装器目标版本都认；更高版本是更新的程序写的，
# 切到不认它的版本会让续跑状态被隔离/误读。协调规则：
# - 切换前查进度格式：目标版本不支持就拒绝切换、留在旧版，
#   进度文件原样不动（不丢、不隔离、不改写）；
# - 切换前给进度文件拍快照存 $LIB_DIR/state-snapshots/，自检失败
#   自动切回时若进度被改动过，从快照恢复；
# - 每版本登记它支持的最高格式（manifests/<目录>.state-format），
#   回滚时按上一版本的登记值判断，老登记缺失按只认 v1 保守处理。
STATE_FORMAT_MAX=2
STATE_SNAPSHOT_FILE=""
installer_state_dir() {
  if [ "$TEST_MODE" -eq 1 ] && [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    printf '%s\n' "$VPSDAZI_STATE_DIR"
  elif [ "$(id -u)" -eq 0 ]; then
    printf '%s\n' "/var/lib/vpsdazi"
  elif [ -n "${XDG_STATE_HOME:-}" ]; then
    printf '%s\n' "$XDG_STATE_HOME/vpsdazi"
  else
    printf '%s\n' "${HOME:-/nonexistent-home}/.local/state/vpsdazi"
  fi
}
progress_format_version() {
  # 打印进度格式版本：无文件/无 version 行按 1（v1），读不到打印空
  local f v
  f="$(installer_state_dir)/oneclick-progress.txt"
  if [ ! -f "$f" ] || [ -L "$f" ]; then printf '1\n'; return 0; fi
  v=$(sed -n 's/^version=//p' "$f" | head -n 1)
  case "$v" in
    '') printf '1\n' ;;
    *[!0-9]*) printf '%s\n' "$v" ;;
    *) printf '%s\n' "$v" ;;
  esac
}
check_state_format_compatible() {
  # $1 目标版本支持的最高格式 $2 目标说明；不兼容返回 1 并说明
  local max="$1" label="$2" cur
  cur=$(progress_format_version)
  case "$cur" in
    ''|*[!0-9]*)
      echo "状态格式无法确认（oneclick-progress.txt 的 version=$cur），拒绝切换到$label，留在当前版本，进度文件原样保留未动。" >&2
      return 1 ;;
  esac
  if [ "$cur" -gt "$max" ]; then
    echo "状态格式不兼容：现有续跑进度是格式 v$cur，$label 只支持到 v$max。拒绝切换，留在当前版本，进度文件原样保留未动（不丢续跑状态）。请用支持 v$cur 的版本继续，或先在当前版本跑完/清理续跑进度再切换。" >&2
    return 1
  fi
  return 0
}
snapshot_state_progress() {
  # 切换前快照进度文件；无进度文件则无事可做。失败返回 1（调用方停手）
  local src dir
  STATE_SNAPSHOT_FILE=""
  src="$(installer_state_dir)/oneclick-progress.txt"
  [ -f "$src" ] || return 0
  [ ! -L "$src" ] || { echo "续跑进度文件是软链接，拒绝切换，留在当前版本。" >&2; return 1; }
  dir="$LIB_DIR/state-snapshots/$(date '+%Y%m%d-%H%M%S')-$$"
  (umask 022; mkdir -p "$dir") || return 1
  cp -a "$src" "$dir/oneclick-progress.txt" || return 1
  STATE_SNAPSHOT_FILE="$dir/oneclick-progress.txt"
  return 0
}
restore_state_progress_snapshot() {
  # 自动切回旧版时恢复切换前进度（被改动才恢复）；无快照无事可做
  local dest tmp
  [ -n "$STATE_SNAPSHOT_FILE" ] && [ -f "$STATE_SNAPSHOT_FILE" ] || return 0
  dest="$(installer_state_dir)/oneclick-progress.txt"
  if [ -f "$dest" ] && cmp -s "$STATE_SNAPSHOT_FILE" "$dest"; then
    return 0
  fi
  mkdir -p "$(dirname "$dest")" || return 1
  tmp=$(mktemp "$(dirname "$dest")/.progress-restore.XXXXXX") || return 1
  if ! cat "$STATE_SNAPSHOT_FILE" > "$tmp"; then rm -f "$tmp"; return 1; fi
  chmod 600 "$tmp" 2>/dev/null
  mv -T "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
  echo "续跑进度已从切换前快照恢复（$STATE_SNAPSHOT_FILE）。" >&2
  return 0
}
store_state_format_for_rel() {
  # $1 版本相对路径；登记该版本支持的最高状态格式，失败返回 1
  local dest tmp_m
  ensure_manifest_dir
  dest="$MANIFEST_DIR/$(basename "$1").state-format"
  tmp_m=$(mktemp "$MANIFEST_DIR/.state-format.XXXXXX") || return 1
  printf 'state_format_max=%s\n' "$STATE_FORMAT_MAX" > "$tmp_m" || { rm -f "$tmp_m"; return 1; }
  chmod 644 "$tmp_m" 2>/dev/null
  mv -T "$tmp_m" "$dest" || { rm -f "$tmp_m"; return 1; }
}
state_format_max_for_rel() {
  # $1 版本相对路径；无登记按只认 v1 保守返回 1
  local f v
  f="$MANIFEST_DIR/$(basename "$1").state-format"
  if [ -f "$f" ]; then
    v=$(sed -n 's/^state_format_max=//p' "$f" | head -n 1)
    case "$v" in ''|*[!0-9]*) printf '1\n' ;; *) printf '%s\n' "$v" ;; esac
  else
    printf '1\n'
  fi
}

# ---- 校验一个目录树与一份清单完全一致 ----
# 逐文件 sha256、文件集合不多不少、无软链接、全部脚本 bash -n、
# bin/vpsdazi --version 含期望版本。任一失败返回 1 且不切换。
verify_tree() {
  # $1 目录 $2 清单文件 $3 期望版本号
  local vdir="$1" manifest_file="$2" expect_ver="$3"
  local expected="$TMP/expected.txt" actual_list="$TMP/actual.txt"
  local rel hash extra vfile actual_hash version_out script
  : > "$expected" || return 1
  while IFS=' ' read -r rel hash extra; do
    case "$rel" in
      ''|__MANIFEST_BEGIN__|__MANIFEST_END__|__LEGACY_511_MANIFEST_BEGIN__|__LEGACY_511_MANIFEST_END__) continue ;;
    esac
    vfile="$vdir/$rel"
    if [ -L "$vfile" ] || [ ! -f "$vfile" ]; then
      echo "校验失败：缺少文件 $rel，没有切换现有版本。" >&2
      return 1
    fi
    actual_hash=$(sha256sum -- "$vfile" | cut -d' ' -f1)
    if [ "$actual_hash" != "$hash" ]; then
      echo "校验失败：$rel 的 sha256 对不上（期望 $hash，实际 $actual_hash），没有切换现有版本。" >&2
      return 1
    fi
    printf '%s\n' "$rel" >> "$expected"
  done < "$manifest_file"
  if [ -n "$(find "$vdir" -type l -print -quit)" ]; then
    echo "校验失败：安装内容里有软链接，拒绝切换，没有改动现有安装。" >&2
    return 1
  fi
  (cd "$vdir" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort) > "$actual_list"
  LC_ALL=C sort -o "$expected" "$expected"
  if ! cmp -s "$expected" "$actual_list"; then
    echo "校验失败：文件集合与校验清单不一致（多出或缺少未登记文件），没有切换现有版本。" >&2
    if command -v diff >/dev/null 2>&1; then
      diff "$expected" "$actual_list" >&2 || true
    fi
    return 1
  fi
  while IFS= read -r -d '' script; do
    if ! bash -n "$script"; then
      echo "校验失败：脚本语法检查没过：${script#"$vdir"/}，没有切换现有版本。" >&2
      return 1
    fi
  done < <(find "$vdir" -type f \( -name '*.sh' -o -path '*/bin/vpsdazi' \) -print0)
  if [ ! -f "$vdir/bin/vpsdazi" ]; then
    echo "校验失败：缺少 bin/vpsdazi，没有切换现有版本。" >&2
    return 1
  fi
  # 内容验过后恢复执行权限并直接执行自检：用 bash 绕过 +x 会
  # 让丢了执行权限的入口假装自检通过、用户敲命令才 Permission denied
  chmod +x "$vdir/bin/vpsdazi" || {
    echo "校验失败：无法恢复 bin/vpsdazi 执行权限，没有切换现有版本。" >&2
    return 1
  }
  version_out=$("$vdir/bin/vpsdazi" --version 2>/dev/null) || {
    echo "校验失败：bin/vpsdazi --version 直接运行失败（执行权限/解释器问题），没有切换现有版本。" >&2
    return 1
  }
  case "$version_out" in
    *"$expect_ver"*) ;;
    *)
      echo "校验失败：bin/vpsdazi --version 输出「$version_out」不含 $expect_ver，没有切换现有版本。" >&2
      return 1 ;;
  esac
  return 0
}

# 静默判断一个已存在的版本目录是否与清单完全一致（只判断不报错）。
tree_matches_manifest() {
  # $1 目录 $2 清单文件
  local tdir="$1" manifest_file="$2"
  local texpected="$TMP/existing-expected.txt" tactual="$TMP/existing-actual.txt"
  local rel hash extra
  [ -d "$tdir" ] || return 1
  [ -n "$(find "$tdir" -type l -print -quit)" ] && return 1
  : > "$texpected" || return 1
  while IFS=' ' read -r rel hash extra; do
    case "$rel" in
      ''|__MANIFEST_BEGIN__|__MANIFEST_END__|__LEGACY_511_MANIFEST_BEGIN__|__LEGACY_511_MANIFEST_END__) continue ;;
    esac
    [ -f "$tdir/$rel" ] || return 1
    [ "$(sha256sum -- "$tdir/$rel" | cut -d' ' -f1)" = "$hash" ] || return 1
    printf '%s\n' "$rel" >> "$texpected"
  done < "$manifest_file"
  (cd "$tdir" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort) > "$tactual"
  LC_ALL=C sort -o "$texpected" "$texpected"
  cmp -s "$texpected" "$tactual"
}

# 切换后自检：--version 报对版本且 doctor 跑完无缺失文件。
# doctor 退出码恒为 0（只读报告），必须查输出内容，不能只查退出码。
self_check_dir() {
  # $1 版本目录 $2 期望版本号；失败时把原因打到 stderr 并返回 1
  local dir="$1" expect_ver="$2" version_out doctor_out doctor_rc
  version_out=$("$dir/bin/vpsdazi" --version 2>/dev/null) || {
    echo "自检失败：$dir/bin/vpsdazi --version 直接运行失败（执行权限/解释器问题）。" >&2
    return 1
  }
  case "$version_out" in
    *"$expect_ver"*) ;;
    *) echo "自检失败：--version 输出「$version_out」不含 $expect_ver。" >&2; return 1 ;;
  esac
  doctor_out=$("$dir/bin/vpsdazi" doctor 2>&1)
  doctor_rc=$?
  if [ "$doctor_rc" -ne 0 ]; then
    echo "自检失败：doctor 退出码 $doctor_rc。doctor 输出：" >&2
    printf '%s\n' "$doctor_out" >&2
    return 1
  fi
  case "$doctor_out" in
    *"自检完成"*) ;;
    *) echo "自检失败：doctor 没有跑完（输出无「自检完成」）。doctor 输出：" >&2
       printf '%s\n' "$doctor_out" >&2; return 1 ;;
  esac
  case "$doctor_out" in
    *"缺失"*) echo "自检失败：doctor 报告有文件缺失。doctor 输出：" >&2
              printf '%s\n' "$doctor_out" >&2; return 1 ;;
  esac
  return 0
}

# 原子切换到新版本：current 是提交点，先切 current，再记 previous，
# 最后确保命令链接。任一步失败返回 1，调用方负责 restore_links。
switch_current() {
  # $1 新 current 相对路径 $2 新 previous 相对路径（可空=无上一版本）
  atomic_link "$1" "$LIB_DIR/current" || return 1
  if [ -n "$2" ]; then
    atomic_link "$2" "$LIB_DIR/previous" || return 1
  else
    rm -f "$LIB_DIR/previous" || return 1
  fi
  atomic_link "../lib/vpsdazi/current/bin/vpsdazi" "$BIN_LINK" || return 1
  return 0
}

# 把链接恢复到切换前状态（自检/切换失败时自动切回旧版）。
# $1 旧 current（可空=首次安装，恢复为无 current/无命令链接）
# $2 旧 previous（可空）
restore_links() {
  local rc=0
  if [ -z "$1" ]; then
    rm -f "$LIB_DIR/current" "$BIN_LINK" || rc=1
  else
    atomic_link "$1" "$LIB_DIR/current" || rc=1
    atomic_link "../lib/vpsdazi/current/bin/vpsdazi" "$BIN_LINK" || rc=1
  fi
  if [ -n "$2" ]; then
    atomic_link "$2" "$LIB_DIR/previous" || rc=1
  else
    rm -f "$LIB_DIR/previous" || rc=1
  fi
  return "$rc"
}

# 安装锁全程持有：防两个安装器/回滚并发改 current/previous。
# 打开菜单前释放（菜单不是安装）。
acquire_install_lock() {
  command -v flock >/dev/null || die "缺少 flock，停止安装"
  # 抢锁前先拒绝已存在的软链接目录链（含 --rollback 路径）：
  # mkdir -p / 打开锁文件都会跟随软链接写穿到别处，必须先查
  for _lock_d in "$PREFIX" "$PREFIX/lib" "$LIB_DIR"; do
    if [ -L "$_lock_d" ]; then
      die "安装目录链含软链接：$_lock_d，拒绝抢锁/安装，没有改动现有安装。先人工核对链接目标。"
    fi
    if [ -e "$_lock_d" ] && [ ! -d "$_lock_d" ]; then
      die "安装目录路径不是目录：$_lock_d，停止安装，没有改动现有安装。"
    fi
  done
  (umask 022; mkdir -p "$LIB_DIR") || die "无法创建安装目录"
  [ ! -L "$LIB_DIR" ] || die "安装目录是软链接：$LIB_DIR，停止安装"
  [ ! -L "$LIB_DIR/.install.lock" ] || die "安装锁路径异常（锁文件是软链接）"
  exec 9>"$LIB_DIR/.install.lock"
  flock -n 9 || die "另一安装正在进行，请等它完成再重跑"
}

# ---- --rollback：校验旧版完整性后与 current 互换，不下载 ----
do_rollback() {
  if [ ! -L "$LIB_DIR/previous" ]; then
    die "没有可回滚的上一版本（$LIB_DIR/previous 不存在）。先正常安装一次，之后更新才有上一版本可回。"
  fi
  if [ ! -L "$LIB_DIR/current" ]; then
    die "当前版本链接不存在（$LIB_DIR/current），无法互换回滚。没有改动任何文件。"
  fi
  command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验上一版本，拒绝回滚，没有改动任何文件。"
  TMP=$(mktemp -d) || die "无法创建临时目录，拒绝回滚，没有改动任何文件。"
  chmod 755 "$TMP"
  acquire_install_lock
  # 抢到锁后重读链接（等锁期间状态可能已变，以锁内读到的为准）
  prev_raw=$(readlink "$LIB_DIR/previous")
  cur_raw=$(readlink "$LIB_DIR/current")
  prev_rel=$(normalize_version_target "$prev_raw") || die "previous 指向不认识的位置（$prev_raw），拒绝回滚，没有改动任何文件。"
  cur_rel=$(normalize_version_target "$cur_raw") || die "current 指向不认识的位置（$cur_raw），拒绝回滚，没有改动任何文件。"
  if [ ! -f "$LIB_DIR/$prev_rel/bin/vpsdazi" ]; then
    die "上一版本目录不完整（缺 $prev_rel/bin/vpsdazi），拒绝回滚，没有改动任何文件。"
  fi
  prev_manifest=$(manifest_path_for_rel "$prev_rel")
  if [ ! -f "$prev_manifest" ]; then
    # 5.1.1 首升遗留：与已知清单完全一致才补登记，否则明说不可回滚
    register_legacy_manifest_if_exact "$prev_rel" || true
  fi
  if [ ! -f "$prev_manifest" ]; then
    die "上一版本（$prev_rel）没有登记的校验清单，且与已知旧版清单对不上（可能是首次升级前的旧安装被改过），无法核对完整性，这次升级不可自动回滚，拒绝回滚，没有改动任何文件。请重跑一行安装命令重新安装修复，或用可信的旧发行包安装。"
  fi
  prev_ver=$(version_of_rel "$prev_rel")
  if ! verify_tree "$LIB_DIR/$prev_rel" "$prev_manifest" "$prev_ver"; then
    die "上一版本（$prev_rel）完整性校验没过（可能被外部改动），拒绝回滚，current 保持 $(version_label_of "$LIB_DIR/$cur_rel") 不变。"
  fi
  if ! self_check_dir "$LIB_DIR/$prev_rel" "$prev_ver"; then
    die "上一版本（$prev_rel）自检没过，拒绝回滚，current 保持 $(version_label_of "$LIB_DIR/$cur_rel") 不变。"
  fi
  if ! check_state_format_compatible "$(state_format_max_for_rel "$prev_rel")" "上一版本（$prev_rel）"; then
    die "回滚已取消，current 保持 $(version_label_of "$LIB_DIR/$cur_rel") 不变。"
  fi
  snapshot_state_progress || die "切换前状态快照失败，拒绝回滚，没有改动任何文件。"
  old_label=$(version_label_of "$LIB_DIR/$cur_rel")
  new_label=$(version_label_of "$LIB_DIR/$prev_rel")
  mkdir -p "$BIN_DIR" || die "无法创建命令目录 $BIN_DIR，拒绝回滚，没有改动任何文件。"
  if ! switch_current "$prev_rel" "$cur_rel"; then
    restore_state_progress_snapshot || true
    if restore_links "$cur_rel" "$prev_rel"; then
      die "回滚切换失败，已恢复 $old_label，没有改动现有安装。"
    fi
    die "回滚切换失败且恢复链接也失败，请手动检查 $LIB_DIR/current 与 $BIN_LINK。"
  fi
  if ! self_check_dir "$LIB_DIR/$prev_rel" "$prev_ver"; then
    restore_state_progress_snapshot || true
    if restore_links "$cur_rel" "$prev_rel"; then
      die "回滚后自检失败，已自动切回 $old_label。"
    fi
    die "回滚后自检失败且切回 $old_label 也失败，请手动检查 $LIB_DIR/current 与 $BIN_LINK。"
  fi
  write_install_state "$prev_rel" "$cur_rel"
  echo "已回滚：$old_label → $new_label（完整性校验与自检均通过）"
  echo "命令入口：$BIN_LINK（再跑一次 --rollback 可切回 $old_label）"
}

if [ "$ROLLBACK" -eq 1 ]; then
  do_rollback
  exit 0
fi

# ---- 校验清单与固定 commit 先行检查（在动任何安装文件之前） ----
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验下载内容，停止安装。Debian/Ubuntu 可先 apt-get install -y coreutils"

# 解析 MANIFEST：占位/为空/格式不对都明确报错，绝不跳过校验继续装。
manifest_count=0
while IFS=' ' read -r rel hash extra; do
  case "$rel" in
    ''|__MANIFEST_BEGIN__|__MANIFEST_END__|__LEGACY_511_MANIFEST_BEGIN__|__LEGACY_511_MANIFEST_END__) continue ;;
    __MANIFEST__)
      die "校验清单（MANIFEST）仍是占位符，尚未填入，停止安装，没有改动现有安装。发布前须用 scripts/gen-manifest.sh 生成并填入。" ;;
  esac
  if [ -n "${extra:-}" ] || [ -z "${hash:-}" ]; then
    die "校验清单（MANIFEST）有一行格式不对：$rel，停止安装，没有改动现有安装。"
  fi
  case "$rel" in
    /*|*..*)
      die "校验清单（MANIFEST）含不安全路径：$rel，停止安装，没有改动现有安装。" ;;
  esac
  case "$hash" in
    *[!0-9a-f]*)
      die "校验清单（MANIFEST）中 $rel 的 sha256 不是小写十六进制，停止安装。" ;;
  esac
  if [ "${#hash}" -ne 64 ]; then
    die "校验清单（MANIFEST）中 $rel 的 sha256 长度不对，停止安装。"
  fi
  manifest_count=$((manifest_count + 1))
done <<EOF
$MANIFEST_TEXT
EOF
if [ "$manifest_count" -eq 0 ]; then
  die "校验清单（MANIFEST）为空，尚未填入，停止安装，没有改动现有安装。发布前须用 scripts/gen-manifest.sh 生成并填入。"
fi

pin_is_valid=0
case "$VPSDAZI_PIN_COMMIT" in
  *[!0-9a-f]*) pin_is_valid=0 ;;
  *) [ "${#VPSDAZI_PIN_COMMIT}" -eq 40 ] && pin_is_valid=1 ;;
esac

# 测试模式横幅与来源覆盖规则：非测试模式下环境变量一律不能改下载来源。
USE_SOURCE_DIR=""
USE_TARBALL_URL=""
if [ "$TEST_MODE" -eq 1 ]; then
echo "VPSDAZI_TEST_MODE=1：允许用本地目录/测试地址代替固定版本下载。"
echo "这不是正式安装通道，校验仍照常执行；正式使用请勿设置该变量。"
if [ -n "${VPSDAZI_SOURCE_DIR:-}" ]; then
USE_SOURCE_DIR="$VPSDAZI_SOURCE_DIR"
elif [ -n "${VPSDAZI_TARBALL_URL:-}" ]; then
USE_TARBALL_URL="$VPSDAZI_TARBALL_URL"
fi
else
if [ -n "${VPSDAZI_SOURCE_DIR:-}" ]; then
echo "提示：已忽略 VPSDAZI_SOURCE_DIR（非测试模式不接受环境变量改下载来源）。"
fi
if [ -n "${VPSDAZI_TARBALL_URL:-}" ]; then
echo "提示：已忽略 VPSDAZI_TARBALL_URL（非测试模式不接受环境变量改下载来源）。"
fi
fi
if [ "$LOCAL_INSTALL" -eq 1 ]; then
  USE_SOURCE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || die "无法确定本地发行包目录"
  USE_TARBALL_URL=""
fi
if [ -z "$USE_SOURCE_DIR" ] && [ -z "$USE_TARBALL_URL" ] && [ "$pin_is_valid" -eq 0 ]; then
die "固定提交号尚未填入（VPSDAZI_PIN_COMMIT 仍是占位或格式不对），停止安装，没有改动现有安装。发布前须填入发布 commit 的完整 40 位 SHA。"
fi

# ---- 现有安装状态（只读探测，失败不继续） ----
# Serialise installations; no concurrent current/previous changes.
# root 安装时先查已存在的目录链（软链接/非 root 属主/组或他人可写一律拒绝，
# 不替用户改既有目录权限），再以 umask 022 创建缺失目录：否则 root 的
# umask 为 002/007 时自建目录带组写权限，会被下面的安全检查自己拒绝。
check_root_install_dirs() {
  for d in "$PREFIX" "$PREFIX/lib" "$LIB_DIR" "$LIB_DIR/versions" "$BIN_DIR"; do
    if [ "$1" = "existing" ] && [ ! -e "$d" ] && [ ! -L "$d" ]; then continue; fi
    # 同名程序所有权：已有非搭子的 vpsdazi 命令不覆盖
  if [ -e "$BIN_DIR/vpsdazi" ] && [ ! -L "$BIN_DIR/vpsdazi" ] && ! grep -q 'VPS 搭子' "$BIN_DIR/vpsdazi" 2>/dev/null; then
    echo "拒绝：$BIN_DIR/vpsdazi 已存在且不是搭子程序（所有权不明），不覆盖。" >&2; exit 1
  fi
  # Debian 默认 /usr/local 为 root:staff 2775（组写）是标准布局，放行；
    # other 可写、非 staff 组写、软链接、非 root 属主仍拒绝
    if [ -L "$d" ] || [ ! -d "$d" ] || [ "$(stat -c %u "$d")" != 0 ] || [ -n "$(find "$d" -maxdepth 0 -perm /002 -print)" ] || { [ -n "$(find "$d" -maxdepth 0 -perm /020 -print)" ] && [ "$(stat -c %g "$d")" != 50 ]; }; then die "不安全的安装目录：$d"; fi
  done
}
# 安装锁全程持有：先建最小 LIB_DIR 抢锁，再做目录检查/下载/切换，
# 防两个安装器并发改 current/previous；打开菜单前释放（菜单不是安装）。
if [ "$TEST_MODE" -eq 0 ] && [ "$(id -u)" -eq 0 ]; then
  # existing 检查提前到抢锁前：目录链不安全时不先 mkdir/建锁写穿
  check_root_install_dirs existing
fi
acquire_install_lock
if [ "$TEST_MODE" -eq 0 ] && [ "$(id -u)" -eq 0 ]; then
  (umask 022; mkdir -p "$LIB_DIR/versions" "$BIN_DIR") || die "无法创建安装目录"
  check_root_install_dirs all
else
  mkdir -p "$LIB_DIR/versions" "$BIN_DIR" || die "无法创建安装目录"
fi
OLD_CURRENT_REL=""
OLD_PREVIOUS_REL=""
OLD_LABEL="未安装"
if [ -L "$LIB_DIR/current" ]; then
cur_raw=$(readlink "$LIB_DIR/current")
OLD_CURRENT_REL=$(normalize_version_target "$cur_raw") || die "现有 current 指向不认识的位置（$cur_raw），停止安装，没有改动现有安装。"
if [ -d "$LIB_DIR/$OLD_CURRENT_REL" ]; then
OLD_LABEL=$(version_label_of "$LIB_DIR/$OLD_CURRENT_REL")
else
OLD_LABEL="未知（current 指向的目录不存在）"
fi
elif [ -e "$LIB_DIR/current" ]; then
die "$LIB_DIR/current 存在但不是软链接，布局不认识，停止安装，没有改动现有安装。"
elif [ -f "$LIB_DIR/bin/vpsdazi" ]; then
# 旧版布局（无版本目录）：文件原样保留不动，本次装入版本目录后
# 命令入口切到新版；旧布局没有 previous，--rollback 只对版本目录布局有效。
OLD_LABEL="旧版（无版本目录）"
fi
if [ -L "$LIB_DIR/previous" ]; then
prev_raw=$(readlink "$LIB_DIR/previous")
OLD_PREVIOUS_REL=$(normalize_version_target "$prev_raw") || OLD_PREVIOUS_REL=""
  [ -n "$OLD_PREVIOUS_REL" ] && echo "检测到已有版本 $OLD_PREVIOUS_REL，将升级到 $VPSDAZI_RELEASE_VERSION。"
fi

if [ "$OLD_LABEL" = "未安装" ]; then
echo "VPS 搭子 · 首次安装（日常敲 vpsdazi 打开菜单，不用再敲这一行）"
else
echo "VPS 搭子 · 更新安装（只更新搭子本身，不改服务器配置）"
fi
echo "版本：$OLD_LABEL → vpsdazi $VPSDAZI_RELEASE_VERSION"

# ---- 获取源码：固定 commit tarball，或测试模式的本地来源 ----
TMP=$(mktemp -d); chmod 755 "$TMP"
SRC=""
if [ -n "$USE_SOURCE_DIR" ]; then
[ -d "$USE_SOURCE_DIR" ] || die "测试来源目录不存在：$USE_SOURCE_DIR，停止安装，没有改动现有安装。"
SRC="$USE_SOURCE_DIR"
echo "使用本地来源：$SRC"
else
command -v curl >/dev/null 2>&1 || die "缺少 curl，无法下载。Debian/Ubuntu 可先 apt-get install -y curl"
command -v tar >/dev/null 2>&1 || die "缺少 tar，无法解压。Debian/Ubuntu 可先 apt-get install -y tar"
if [ -n "$USE_TARBALL_URL" ]; then
echo "正在下载测试包：$USE_TARBALL_URL"
curl -fsSL --connect-timeout 15 "$USE_TARBALL_URL" -o "$TMP/vpsdazi.tar.gz" || die "下载失败，停止安装，没有改动现有安装。"
else
echo "下载固定版本：$DOWNLOAD_URL"
curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 \
"$DOWNLOAD_URL" -o "$TMP/vpsdazi.tar.gz" || die "下载失败，停止安装，没有改动现有安装。"
fi
mkdir -p "$TMP/extract"
tar --no-same-owner -xzf "$TMP/vpsdazi.tar.gz" -C "$TMP/extract" || die "下载包解压失败，停止安装，没有改动现有安装。"
if [ -f "$TMP/extract/bin/vpsdazi" ]; then
SRC="$TMP/extract"
else
# GitHub tarball 顶层是 vpsdazi-<commit>/ 一个目录
for d in "$TMP/extract"/*/; do
if [ -f "${d}bin/vpsdazi" ]; then
SRC="${d%/}"
break
fi
done
fi
[ -n "$SRC" ] || die "下载包结构不对（找不到 bin/vpsdazi），停止安装，没有改动现有安装。"
fi

# 复制清单覆盖范围到版本目录下的临时 staging 再验：staging 与
# current 完全隔离，校验失败只删 staging，旧版不受影响；
# 验过才进入版本目录并切换。来源目录里的 tests/ 等未登记
# 内容不会被复制进来。
mkdir -p "$LIB_DIR/versions" "$BIN_DIR"
STAGING=$(mktemp -d "$LIB_DIR/versions/.tmp-$VPSDAZI_RELEASE_VERSION.XXXXXX") || die "无法创建暂存目录"
chmod 755 "$STAGING"  # mktemp 默认 700，非 root 后续友好提示不 Permission denied
# 只复制程序需要的部分（与 MANIFEST 覆盖范围一致），不复制
# tests/、.github/ 和 install.sh 自身。
for d in bin core catalog docs scripts; do
  if [ -d "$SRC/$d" ]; then
    cp -a "$SRC/$d" "$STAGING/" || die "复制安装内容失败（磁盘空间不足或来源不可读），停止安装，现有安装未改动。"
  fi
done
for f in README.md LICENSE; do
  if [ -f "$SRC/$f" ]; then
    cp -a "$SRC/$f" "$STAGING/" || die "复制安装内容失败（磁盘空间不足或来源不可读），停止安装，现有安装未改动。"
  fi
done
if [ -f "$STAGING/bin/vpsdazi" ]; then
  chmod +x "$STAGING/bin/vpsdazi"
fi
for f in "$STAGING"/scripts/*.sh; do
  [ -e "$f" ] || continue
  chmod +x "$f"
done
# 归一化权限：来源压缩包目录可能是 750，非 root 运行会 Permission
# denied 而不是友好的 root 提示。目录 755、文件全局可读（不加写）。
find "$STAGING" -type d -exec chmod 755 {} +
find "$STAGING" -type f -exec chmod a+r {} +


# PATH / sudo 提示：普通用户装到 ~/.local 时，当前 shell 的 PATH 和
# sudo 的 PATH 都可能不含 ~/.local/bin，直接敲 vpsdazi / sudo vpsdazi
# 会找不到命令。只给完整路径和可复制命令，绝不擅自改 shell 配置文件；
# 设置说明带备份与验证步骤，用户确认后自己粘贴。
print_path_hints() {
  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
      echo "提示：$BIN_DIR 不在 PATH 里，现在敲完整路径 $BIN_LINK；可自行将该目录加入 PATH（搭子不修改 shell 配置）。"
      ;;
  esac
  if [ "$BIN_DIR" != "/usr/local/bin" ]; then
    echo "需要管理员权限时：由管理员核验本地发行包并安装到 /usr/local（不要 sudo 家目录脚本）。"
  fi
}

# 日常启动 / 更新命令说清：日常只敲 vpsdazi（PATH 里没有就敲完整路径），
# 更新才敲 update 或重跑一行安装。首次装完和更新完都打印同一句。
print_daily_command() {
  case ":$PATH:" in
    *":$BIN_DIR:"*)
      echo "日常启动：敲 vpsdazi 打开菜单。查看发行入口：vpsdazi update --check。"
      ;;
    *)
      echo "日常启动：敲完整路径 $BIN_LINK 打开菜单（PATH 设置好后只敲 vpsdazi）。查看发行入口：$BIN_LINK update --check。"
      ;;
  esac
}

if [ "$(id -u)" -eq 0 ]; then chown -hR root:root "$STAGING" || die "无法设置程序属主"; fi
chmod -R go-w "$STAGING" || die "无法设置程序权限"
MANIFEST_FILE="$TMP/manifest.txt"
printf '%s\n' "$MANIFEST_TEXT" > "$MANIFEST_FILE" || die "无法写出校验清单临时文件，停止安装，现有安装未改动。"
verify_tree "$STAGING" "$MANIFEST_FILE" "$VPSDAZI_RELEASE_VERSION" || exit 1
echo "校验通过：$manifest_count 个文件 sha256 全部对上，版本 $VPSDAZI_RELEASE_VERSION。"

# ---- 进入独立版本目录并原子切换 ----
# 目标目录判定：
# - versions/<版本> 不存在：staging 落位到它；
# - 已存在且与清单一致：复用它（current 不是它时只切链接）；
# - 已存在但内容不一致（同版本内容更新/被外部改动）：不原地覆盖，
#   staging 落位到独立修复目录 versions/<版本>.repair-<清单摘要>，
#   旧目录原样保留并记为 previous，可 --rollback 回去。
ALREADY_CURRENT=0
REPAIRED=0
TARGET_REL="versions/$VPSDAZI_RELEASE_VERSION"
TARGET_DIR="$VERSION_DIR"
if [ -e "$VERSION_DIR" ] || [ -L "$VERSION_DIR" ]; then
  if [ -L "$VERSION_DIR" ] || [ ! -d "$VERSION_DIR" ]; then
    die "$VERSION_DIR 存在但不是普通目录，停止安装，没有改动现有安装。"
  fi
  if ! tree_matches_manifest "$VERSION_DIR" "$MANIFEST_FILE"; then
    _manifest_sha=$(sha256sum -- "$MANIFEST_FILE" | cut -c1-12)
    TARGET_REL="versions/$VPSDAZI_RELEASE_VERSION.repair-$_manifest_sha"
    TARGET_DIR="$LIB_DIR/$TARGET_REL"
    REPAIRED=1
    if [ -e "$TARGET_DIR" ] || [ -L "$TARGET_DIR" ]; then
      if [ -L "$TARGET_DIR" ] || [ ! -d "$TARGET_DIR" ] || ! tree_matches_manifest "$TARGET_DIR" "$MANIFEST_FILE"; then
        # 同名修复目录已被占用且内容不对：换唯一名，绝不覆盖它
        TARGET_REL="$TARGET_REL-$$"
        TARGET_DIR="$LIB_DIR/$TARGET_REL"
      fi
    fi
  fi
fi
if [ -d "$TARGET_DIR" ] && tree_matches_manifest "$TARGET_DIR" "$MANIFEST_FILE"; then
  # 内容与清单一致后恢复入口执行权限（可能被外部 chmod -x），
  # 之后自检直接执行验证，不用 bash 绕过
  chmod +x "$TARGET_DIR/bin/vpsdazi" || die "无法恢复 $TARGET_DIR/bin/vpsdazi 执行权限，停止安装，现有安装未改动。"
  # 目标目录已就绪且校验一致，staging 不需要了
  rm -rf "$STAGING"
  STAGING=""
else
  mv "$STAGING" "$TARGET_DIR" || die "新版本进入版本目录失败（磁盘空间不足？），停止安装，现有安装未改动。"
  STAGING=""
fi
# 切换前登记本版本清单：之后它成为 previous 时靠这份清单回滚校验。
store_manifest_for_rel "$TARGET_REL" "$MANIFEST_FILE" || die "登记校验清单失败，停止安装，现有安装未改动（新版本目录已落位但未启用：$TARGET_REL）。"
store_state_format_for_rel "$TARGET_REL" || die "登记状态格式支持失败，停止安装，现有安装未改动（新版本目录已落位但未启用：$TARGET_REL）。"
# 旧版回滚登记：5.1.1 与已知清单一致才补登记；结果决定结尾文案，
# 不能无登记还承诺可回滚。修复目录场景旧目录同理。
OLD_ROLLBACK_OK=0
if [ -n "$OLD_CURRENT_REL" ] && [ "$OLD_CURRENT_REL" != "$TARGET_REL" ]; then
  register_legacy_manifest_if_exact "$OLD_CURRENT_REL" || true
  if rollback_registered_for_rel "$OLD_CURRENT_REL"; then
    OLD_ROLLBACK_OK=1
  else
    echo "提醒：旧版（$OLD_LABEL）没有可核对的登记清单且与已知旧版清单对不上，这次首次升级不可自动回滚；新版装好后下一次升级起才有可回滚的上一版本。旧目录仍保留不删。" >&2
  fi
fi
if ! check_state_format_compatible "$STATE_FORMAT_MAX" "新版本 vpsdazi $VPSDAZI_RELEASE_VERSION"; then
  die "安装已取消，留在当前版本（$OLD_LABEL），新版本目录保留未启用：$TARGET_REL。"
fi
snapshot_state_progress || die "切换前状态快照失败，停止安装，现有安装未改动。"

if [ "$OLD_CURRENT_REL" = "$TARGET_REL" ]; then
  ALREADY_CURRENT=1
  if ! atomic_link "../lib/vpsdazi/current/bin/vpsdazi" "$BIN_LINK"; then
    die "已是当前版本，但命令链接 $BIN_LINK 更新失败。请手动执行：ln -sf ../lib/vpsdazi/current/bin/vpsdazi $BIN_LINK"
  fi
  if ! self_check_dir "$TARGET_DIR" "$VPSDAZI_RELEASE_VERSION"; then
    if [ -n "$OLD_PREVIOUS_REL" ]; then register_legacy_manifest_if_exact "$OLD_PREVIOUS_REL" || true; fi
    if rollback_registered_for_rel "$OLD_PREVIOUS_REL"; then
      die "已是当前版本（vpsdazi $VPSDAZI_RELEASE_VERSION，校验一致）但自检失败，没有切换。previous 已登记清单，可回滚：bash install.sh --rollback。"
    fi
    die "已是当前版本（vpsdazi $VPSDAZI_RELEASE_VERSION，校验一致）但自检失败，没有切换。previous 无登记清单，不可自动回滚，请重跑一行安装修复。"
  fi
  write_install_state "$TARGET_REL" "$OLD_PREVIOUS_REL"
else
  if ! switch_current "$TARGET_REL" "$OLD_CURRENT_REL"; then
    restore_state_progress_snapshot || true
    if restore_links "$OLD_CURRENT_REL" "$OLD_PREVIOUS_REL"; then
      die "切换到新版本失败，已恢复旧版本（$OLD_LABEL），现有安装可用。新版本目录保留未启用：$TARGET_REL。"
    fi
    die "切换到新版本失败且恢复旧链接也失败，请手动检查 $LIB_DIR/current 与 $BIN_LINK。"
  fi
  if ! self_check_dir "$TARGET_DIR" "$VPSDAZI_RELEASE_VERSION"; then
    restore_state_progress_snapshot || true
    if [ -n "$OLD_CURRENT_REL" ]; then
      if restore_links "$OLD_CURRENT_REL" "$OLD_PREVIOUS_REL"; then
        write_install_state "$OLD_CURRENT_REL" "$OLD_PREVIOUS_REL"
        die "新版本 vpsdazi $VPSDAZI_RELEASE_VERSION 自检失败，已自动切回旧版（$OLD_LABEL）。新版本目录保留未启用：$TARGET_REL，查清原因前不要手动切换。"
      fi
      die "新版本自检失败且自动切回旧版也失败，请手动检查 $LIB_DIR/current 与 $BIN_LINK。"
    else
      restore_links "" "" || true
      die "首次安装的新版本 vpsdazi $VPSDAZI_RELEASE_VERSION 自检失败，已撤销 current 与命令链接，没有留下半成品入口。新版本目录保留未启用：$TARGET_REL。"
    fi
  fi
  write_install_state "$TARGET_REL" "$OLD_CURRENT_REL"
fi

# 成功后清理既不是 current 也不是 previous 的历史修复/备份目录，
# 保留的回滚点（previous）绝不删。
if [ "$ALREADY_CURRENT" -eq 0 ]; then
  # current/previous 先规范化再比：绝对路径等写法与相对写法指向
  # 同一目录时不能误判成历史目录删掉；规范化失败跳过全部删除
  _cur_raw=$(readlink "$LIB_DIR/current" 2>/dev/null || echo "")
  _prev_raw=$(readlink "$LIB_DIR/previous" 2>/dev/null || echo "")
  _cur_now=""; _prev_now=""; _cleanup_ok=1
  if [ -n "$_cur_raw" ]; then
    _cur_now=$(normalize_version_target "$_cur_raw") || _cleanup_ok=0
  else
    _cleanup_ok=0
  fi
  if [ -n "$_prev_raw" ]; then
    _prev_now=$(normalize_version_target "$_prev_raw") || _cleanup_ok=0
  fi
  if [ "$_cleanup_ok" -eq 1 ]; then
    for _old_dir in "$LIB_DIR"/versions/*.bak-* "$LIB_DIR"/versions/*.repair-*; do
      if [ ! -d "$_old_dir" ] || [ -L "$_old_dir" ]; then continue; fi
      _old_rel="versions/$(basename "$_old_dir")"
      [ "$_old_rel" = "$_cur_now" ] && continue
      [ "$_old_rel" = "$_prev_now" ] && continue
      rm -rf "$_old_dir"
    done
  else
    echo "提醒：current/previous 链接无法规范化核对，跳过历史目录清理（不冒险误删当前/上一版本）。" >&2
  fi
fi

if [ "$REPAIRED" -eq 1 ] && [ "$ALREADY_CURRENT" -eq 0 ]; then
  if [ "${OLD_ROLLBACK_OK:-0}" -eq 1 ]; then
    echo "同版本内容不一致，已装入独立目录并切换修复：vpsdazi $VPSDAZI_RELEASE_VERSION（$TARGET_REL）。旧目录保留为上一版本且已登记清单，可用 bash install.sh --rollback 回滚。日常敲 vpsdazi 打开；查看发行入口：vpsdazi update --check。"
  else
    echo "同版本内容不一致，已装入独立目录并切换修复：vpsdazi $VPSDAZI_RELEASE_VERSION（$TARGET_REL）。旧目录保留为上一版本，但无登记清单、不可自动回滚（下一次升级起才有可回滚点）。日常敲 vpsdazi 打开；查看发行入口：vpsdazi update --check。"
  fi
elif [ "$ALREADY_CURRENT" -eq 1 ]; then
  echo "已是当前版本：vpsdazi $VPSDAZI_RELEASE_VERSION，校验一致且自检通过，未重装、没有生成旧副本。日常敲 vpsdazi 打开；查看发行入口：vpsdazi update --check。"
else
  echo "安装完成：vpsdazi $VPSDAZI_RELEASE_VERSION（命令 $BIN_LINK，自检通过）"
  if [ -n "$OLD_CURRENT_REL" ] && [ "${OLD_ROLLBACK_OK:-0}" -eq 1 ]; then
    echo "旧版（$OLD_LABEL）保留为上一版本且已登记清单；新版有问题可用 bash install.sh --rollback 回滚。"
  elif [ -n "$OLD_CURRENT_REL" ]; then
    echo "旧版（$OLD_LABEL）目录保留，但这次首次升级不可自动回滚（旧版无登记清单且与已知清单对不上）；下一次升级起才有可回滚的上一版本。"
  fi
fi

print_path_hints

if [ "$NO_RUN" -eq 1 ]; then
  echo "只安装模式完成。"
  print_daily_command
  exit 0
fi

# 装完有终端才打开菜单；没有终端就只报告，不硬闯。
print_daily_command
exec 9>&-  # 安装结束释放安装锁，菜单运行期间不占锁
if [ -t 0 ]; then
  "$BIN_LINK"
elif (exec </dev/tty) 2>/dev/null; then
  "$BIN_LINK" </dev/tty
else
  echo "安装完成。当前没有可用终端，未打开菜单；按上面日常启动命令打开。"
fi
