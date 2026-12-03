#!/bin/bash
#
# 发布脚本: 在 ./build-ivorysql.sh 编译完成、且已通过 npx serve 人工验证之后执行。
#
# 自动完成两件事:
#   1. 无头生成新版本 v86 快照 packages/runtime/state/v86state.bin.zst
#      (node 冷启动, 无需打开浏览器; 流程等同 README 的 Cold boot 章节)
#   2. 将在线体验全部产物(index.html/styles/lib/bios/filesystem/state)
#      上传到生产服务器 <path>/v<版本>/runtime/ 目录, 多版本并存
#
# 用法:
#   ./release-ivorysql.sh --host <user@host> --path </srv/www/ivorysql-demo> [选项]
#
# 配置文件(可选, 避免每次敲 --host/--path):
#   默认读取脚本同目录的 release.conf(不存在则跳过), 也可用 --config <文件> 指定。
#   仓库内有模板 release.conf.example:
#     cp release.conf.example release.conf   # 填入实际值(release.conf 已被 gitignore)
#   配置文件中使用与环境变量同名的变量:
#     RELEASE_HOST="user@prod-server"        # 生产服务器 SSH 目标
#     RELEASE_PATH="/srv/www/ivorysql-demo"  # 远端发布根目录
#     RELEASE_PORT="22"
#     RELEASE_ZSTD_LEVEL="22"
#
# 也可用环境变量配置。优先级: 命令行参数 > 环境变量 > 配置文件
#
# 选项:
#   --host USER@HOST   SSH 目标(上传时必填)
#   --path DIR         远端根目录(上传时必填), 实际发布到 DIR/v<版本>/runtime/
#   --port N           SSH 端口(默认 22)
#   --version X.Y      覆盖版本号(默认读 packages/runtime/index.html)
#   --zstd-level N     快照压缩级别(默认 22, 即 --ultra -22)
#   --config FILE     指定配置文件(默认 脚本同目录/release.conf)
#   --skip-snapshot    跳过快照生成, 仅上传(现有 .zst 原样上传)
#   --skip-upload      仅生成快照, 不上传
#   --dry-run          演练上传(rsync -n, 不实际传输)
#   --quiet            生成快照时不回显串口日志
#   -h | --help        显示本帮助
#
# 上传内容白名单: index.html styles.css lib/ bios/ filesystem/ state/
# (scripts/ README.md package-lock.json 等开发文件不上传)
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME="$ROOT/packages/runtime"
STATE_DIR="$RUNTIME/state"

usage() { grep '^#' "$0" | grep -v '^#!' | sed -e 's/^#//' -e 's/^ //'; exit 0; }
die() { echo "ERROR: $*" >&2; exit 1; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 缺少参数"; }

# ---------------------------- 加载配置文件 ----------------------------
# 预扫描 --config(需在 source 前知道路径); 主参数解析循环里会再消费一次该参数
CONFIG_FILE="$ROOT/release.conf"
EXPLICIT_CONFIG=0
_prev=""
for _a in "$@"; do
    if [ "$_prev" = "--config" ]; then CONFIG_FILE="$_a"; EXPLICIT_CONFIG=1; break; fi
    _prev="$_a"
done
if [ "$EXPLICIT_CONFIG" = 1 ] && [ ! -f "$CONFIG_FILE" ]; then
    die "--config 指定的配置文件不存在: $CONFIG_FILE"
fi
if [ -f "$CONFIG_FILE" ]; then
    # 配置文件内使用与环境变量同名的 RELEASE_* 变量, 在此预置
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    echo "(已加载配置文件: $CONFIG_FILE)"
fi

HOST="${RELEASE_HOST:-}"
REMOTE_PATH="${RELEASE_PATH:-}"
PORT="${RELEASE_PORT:-22}"
VERSION=""
ZSTD_LEVEL="${RELEASE_ZSTD_LEVEL:-22}"
SKIP_SNAPSHOT=0
SKIP_UPLOAD=0
DRY_RUN=0
QUIET=0

while [ $# -gt 0 ]; do
    case "$1" in
        --host)         need_arg "$@"; HOST="$2"; shift 2 ;;
        --path)         need_arg "$@"; REMOTE_PATH="$2"; shift 2 ;;
        --port)         need_arg "$@"; PORT="$2"; shift 2 ;;
        --version)      need_arg "$@"; VERSION="$2"; shift 2 ;;
        --zstd-level)   need_arg "$@"; ZSTD_LEVEL="$2"; shift 2 ;;
        --config)       need_arg "$@"; shift 2 ;; # 已在预扫描阶段处理, 此处仅消费参数
        --skip-snapshot) SKIP_SNAPSHOT=1; shift ;;
        --skip-upload)   SKIP_UPLOAD=1; shift ;;
        --dry-run)       DRY_RUN=1; shift ;;
        --quiet)         QUIET=1; shift ;;
        -h|--help)       usage ;;
        *)               die "未知参数: $1 (见 --help)" ;;
    esac
done
if ! [[ "$ZSTD_LEVEL" =~ ^[0-9]+$ ]] || [ "$ZSTD_LEVEL" -lt 1 ] || [ "$ZSTD_LEVEL" -gt 22 ]; then
    die "--zstd-level 应为 1~22: $ZSTD_LEVEL"
fi
if [ "$SKIP_SNAPSHOT" = 1 ] && [ "$SKIP_UPLOAD" = 1 ]; then
    die "--skip-snapshot 与 --skip-upload 不能同时指定(那就无事可做了)"
fi

# ---------------------------- 版本与产物检查 ----------------------------
if [ -z "$VERSION" ]; then
    VERSION="$(sed -n 's/^.*const version = "\([^"]*\)".*$/\1/p' "$RUNTIME/index.html" | head -1)"
fi
[ -n "$VERSION" ] || die "无法从 packages/runtime/index.html 解析版本号, 请用 --version 指定"

[ -f "$RUNTIME/filesystem/filesystem.json" ] \
    || die "缺少 packages/runtime/filesystem/filesystem.json, 请先执行 ./build-ivorysql.sh"

# index.html 的 bzimageUrl 应与 filesystem.json 一致(即 update-img.sh 已执行过)
bz_in_json="$(grep -oP '"bzImage"[,\d]*"\K[\w.-]+\.bin' "$RUNTIME/filesystem/filesystem.json" || true)"
bz_in_html="$(sed -n 's/^.*bzimageUrl = "\.\/filesystem\/\([^"]*\)".*$/\1/p' "$RUNTIME/index.html" | head -1)"
if [ -n "$bz_in_json" ] && [ -n "$bz_in_html" ] && [ "$bz_in_json" != "$bz_in_html" ]; then
    die "index.html 的 bzimageUrl($bz_in_html) 与 filesystem.json($bz_in_json) 不一致, 请先执行 packages/runtime/update-img.sh"
fi

echo "==> 发布 IvorySQL v$VERSION (快照: $([ $SKIP_SNAPSHOT = 1 ] && echo 跳过 || echo 生成), 上传: $([ $SKIP_UPLOAD = 1 ] && echo 跳过 || echo "${HOST:+$HOST:}${REMOTE_PATH:-}"))"

# ---------------------------- [1/2] 无头生成快照 ----------------------------
if [ "$SKIP_SNAPSHOT" != 1 ]; then
    command -v node >/dev/null 2>&1 || die "宿主机缺少 node(无头生成快照需要)"
    command -v zstd >/dev/null 2>&1 || die "宿主机缺少 zstd"

    echo "==> [1/2] 无头生成 v86 快照(node 冷启动, 可能需要几分钟)"
    QUIET_FLAG=""
    [ "$QUIET" = 1 ] && QUIET_FLAG="--quiet"
    (cd "$RUNTIME" && node scripts/gen-v86state.js $QUIET_FLAG)

    [ -f "$STATE_DIR/v86state.bin" ] || die "快照未生成: state/v86state.bin"
    # 合理性检查: 未压缩快照包含客机内存(128MB)+设备状态, 约 150~280 MiB,
    # 历史版本(浏览器手工制作)压简前也是同量级, 压简后约 15~20 MB
    BIN_SIZE=$(stat -c%s "$STATE_DIR/v86state.bin")
    if [ "$BIN_SIZE" -lt $((64 * 1024 * 1024)) ] || [ "$BIN_SIZE" -gt $((320 * 1024 * 1024)) ]; then
        die "快照大小异常($BIN_SIZE 字节), 请检查上方串口日志"
    fi

    zstd --ultra "-$ZSTD_LEVEL" -f "$STATE_DIR/v86state.bin" -o "$STATE_DIR/v86state.bin.zst"
    rm -f "$STATE_DIR/v86state.bin"
    echo "    state/v86state.bin.zst 已更新: $(du -h "$STATE_DIR/v86state.bin.zst" | cut -f1)"
fi

# ---------------------------- [2/2] 上传生产服务器 ----------------------------
if [ "$SKIP_UPLOAD" != 1 ]; then
    [ -n "$HOST" ]        || die "未指定 --host (或环境变量 RELEASE_HOST)"
    [ -n "$REMOTE_PATH" ] || die "未指定 --path (或环境变量 RELEASE_PATH)"
    command -v rsync >/dev/null 2>&1 || die "宿主机缺少 rsync"
    command -v ssh   >/dev/null 2>&1 || die "宿主机缺少 ssh"

    DEST_DIR="$REMOTE_PATH/v$VERSION/runtime"
    DRY=""
    [ "$DRY_RUN" = 1 ] && { DRY="-n"; echo "(dry-run: 仅演练, 不实际传输)"; }

    echo "==> [2/2] 上传到 $HOST:$DEST_DIR"
    ssh -p "$PORT" "$HOST" "mkdir -p '$DEST_DIR'"
    (
        cd "$RUNTIME"
        # shellcheck disable=SC2086
        rsync $DRY -az --delete -e "ssh -p $PORT" \
            index.html styles.css lib bios filesystem state \
            "$HOST:$DEST_DIR/"
    )
    if [ "$DRY_RUN" != 1 ]; then
        echo "    远端校验:"
        ssh -p "$PORT" "$HOST" "du -sh '$DEST_DIR' && ls -1 '$DEST_DIR'"
    fi
fi

echo ""
echo "==> 发布流程完成 ✔ (IvorySQL v$VERSION)"
[ "$SKIP_UPLOAD" = 1 ] && echo "    (仅生成快照, 未上传)"
exit 0
