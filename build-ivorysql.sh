#!/bin/bash
#
# 一键编译新版本 IvorySQL 浏览器在线体验镜像
#
# 用法:
#   ./build-ivorysql.sh <IvorySQL版本号> [缓存目录] [--shell] [--jobs N] [--repo 用户名/仓库名]
#
# 示例:
#   ./build-ivorysql.sh 5.7
#   ./build-ivorysql.sh 5.7 /data/cache
#   ./build-ivorysql.sh 5.7 --jobs 16     # 指定 make 并行任务数(默认 8)
#   ./build-ivorysql.sh 5.7 --shell       # 调试: 容器内手动操作, 不同步产物
#   ./build-ivorysql.sh 5.7 --repo hs-liuxh/IvorySQL   # 指定源码仓库(默认 IvorySQL/IvorySQL)
#
# 缓存目录(默认为项目根目录)中可预置:
#   - dl-seed.tar.gz          dl/ 源码缓存(加速编译)
#   - IvorySQL_<版本>.tar.gz  IvorySQL 源码包
# 找到则直接使用,找不到则打印日志并执行原有的下载/报错逻辑。
#
# 自动完成的步骤:
#   1. 若 packages/buildroot/dl/ 为空,解开 dl-seed 源码缓存(加速编译)
#   2. 更新 packages/buildroot/build.sh 中的 IVORYSQL_VERSION
#   3. 在 config/board/pg-browser/IvorySQL/ 下新建版本目录(以最新版本为模板)
#   4. 获取 IvorySQL_<版本>.tar.gz 到 dl/postgresql/(优先缓存目录,否则从 GitHub 下载,
#      仓库可用 --repo 指定,默认 IvorySQL/IvorySQL)
#   5. 计算 sha256 并生成 postgresql.hash(含从包内提取的 COPYRIGHT license hash)
#   6. 执行 packages/buildroot/build.sh --auto:构建镜像, 容器内自动执行
#      make olddefconfig && make -jN(日志实时跟随, 失败即停; --shell 可改为交互调试)
#   7. 执行 packages/runtime/update-img.sh:同步 filesystem/ 并更新 index.html
#      中的 bzimageUrl, 最后打印本地预览/快照的后续步骤
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BR="$ROOT/packages/buildroot"
BOARD="$BR/config/board/pg-browser/IvorySQL"
GH_REPO="${GH_REPO:-IvorySQL/IvorySQL}"   # GitHub 源码仓库(用户名/仓库名), 可用 --repo 覆盖
GH_PROXY=""   # GitHub 加速代理,失效时自动回退直连

SHELL_MODE=0
JOBS="${JOBS:-8}"
POSITIONAL=()
while [ $# -gt 0 ]; do
    case "$1" in
        --shell|-i) SHELL_MODE=1; shift ;;
        --jobs|-j)
            [ $# -ge 2 ] || { echo "ERROR: --jobs 缺少参数" >&2; exit 1; }
            JOBS="$2"; shift 2 ;;
        --jobs=*)   JOBS="${1#*=}"; shift ;;
        --repo|-r)
            [ $# -ge 2 ] || { echo "ERROR: --repo 缺少参数" >&2; exit 1; }
            GH_REPO="$2"; shift 2 ;;
        --repo=*)   GH_REPO="${1#*=}"; shift ;;
        -h|--help)  grep '^#' "$0" | grep -v '^#!' | sed -e 's/^#//' -e 's/^ //'; exit 0 ;;
        *)          POSITIONAL+=("$1"); shift ;;
    esac
done
VERSION="${POSITIONAL[0]:-}"
CACHE_DIR="${POSITIONAL[1]:-$ROOT}"

if [ -z "$VERSION" ]; then
    echo "用法: $0 <IvorySQL版本号> [缓存目录] [--shell] [--jobs N] [--repo 用户名/仓库名]" >&2
    echo "示例: $0 5.7" >&2
    exit 1
fi
if ! [[ "$GH_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "ERROR: --repo 格式不正确: $GH_REPO(应形如 IvorySQL/IvorySQL)" >&2
    exit 1
fi
GH_URL_BASE="https://github.com/${GH_REPO}/archive/refs/tags"
if ! [[ "$JOBS" =~ ^[0-9]+$ ]] || [ "$JOBS" -lt 1 ]; then
    echo "ERROR: --jobs 应为正整数: $JOBS" >&2
    exit 1
fi
if [ ! -d "$CACHE_DIR" ]; then
    echo "ERROR: 缓存目录不存在: $CACHE_DIR" >&2
    exit 1
fi
CACHE_DIR="$(cd "$CACHE_DIR" && pwd)"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "ERROR: 版本号格式不正确: $VERSION(应形如 5.7)" >&2
    exit 1
fi

PKG_NAME="IvorySQL_${VERSION}.tar.gz"

echo "==> [1/7] 准备 dl/ 源码缓存"
if [ -d "$BR/dl" ] && [ -n "$(ls -A "$BR/dl" 2>/dev/null)" ]; then
    echo "    dl/ 已有缓存,跳过 dl-seed(如需强制重建请清空 $BR/dl)"
else
    DL_SEED="$CACHE_DIR/dl-seed.tar.gz"
    if [ ! -f "$DL_SEED" ]; then
        echo "ERROR: 缓存目录中找不到 dl-seed.tar.gz: $CACHE_DIR" >&2
        echo "       可先用 (cd packages/buildroot && tar czf ../../dl-seed.tar.gz --exclude='*.lock' dl/) 生成" >&2
        exit 1
    fi
    echo "    使用缓存目录中的 dl-seed: $DL_SEED"
    tar xzf "$DL_SEED" -C "$BR"
fi

echo "==> [2/7] build.sh 设置 IVORYSQL_VERSION=$VERSION"
sed -i "s/^export IVORYSQL_VERSION=.*/export IVORYSQL_VERSION=$VERSION/" "$BR/build.sh"

echo "==> [3/7] 准备版本配置目录 $BOARD/$VERSION"
if [ -d "$BOARD/$VERSION" ]; then
    echo "    目录已存在,复用(将重新生成 postgresql.hash)"
else
    template="$(ls -d "$BOARD"/*/ | sort -V | tail -1)"
    echo "    以 $template 为模板"
    mkdir -p "$BOARD/$VERSION"
    cp "$template/postgresql.mk" "$template/postgresql.hash" "$BOARD/$VERSION/"
fi

echo "==> [4/7] 获取 $PKG_NAME"
mkdir -p "$BR/dl/postgresql"
PKG_FILE="$BR/dl/postgresql/$PKG_NAME"
if [ -f "$PKG_FILE" ] && tar tzf "$PKG_FILE" >/dev/null 2>&1; then
    echo "    dl/postgresql/ 中已存在且完整,跳过"
elif [ -f "$CACHE_DIR/$PKG_NAME" ] && tar tzf "$CACHE_DIR/$PKG_NAME" >/dev/null 2>&1; then
    echo "    使用缓存目录中的 $PKG_NAME: $CACHE_DIR/$PKG_NAME"
    cp "$CACHE_DIR/$PKG_NAME" "$PKG_FILE"
else
    echo "    缓存目录未找到可用的 $PKG_NAME,执行下载逻辑($GH_REPO)"
    rm -f "$PKG_FILE"
    ok=0
    for url in "${GH_PROXY}${GH_URL_BASE}/${PKG_NAME}" "${GH_URL_BASE}/${PKG_NAME}"; do
        echo "    尝试: $url"
        if curl -fL --retry 3 --connect-timeout 15 -o "$PKG_FILE" "$url" \
            && tar tzf "$PKG_FILE" >/dev/null 2>&1; then
            ok=1; break
        fi
        echo "    该源失败,换下一个"
    done
    if [ "$ok" != 1 ]; then
        rm -f "$PKG_FILE"
        echo "ERROR: $PKG_NAME 下载失败(代理与直连均不可用)" >&2
        exit 1
    fi
fi

echo "==> [5/7] 生成 postgresql.hash"
PKG_HASH="$(sha256sum "$PKG_FILE" | cut -d' ' -f1)"
# 前两行(下载来源注释 + 源码包 hash)按新版本生成;
# 第 3 行起(license 文件 hash 等)沿用模板,与历史版本目录的做法一致
HASH_TAIL="$(tail -n +3 "$BOARD/$VERSION/postgresql.hash")"
cat > "$BOARD/$VERSION/postgresql.hash" <<EOF
# From ${GH_URL_BASE}/${PKG_NAME}
sha256  ${PKG_HASH}  ${PKG_NAME}
${HASH_TAIL}
EOF
echo "    sha256($PKG_NAME) = $PKG_HASH"

echo "==> [6/7] 构建镜像并在容器内自动编译(make -j$JOBS)"
cd "$BR"
if [ "$SHELL_MODE" = 1 ]; then
    echo "    --shell 已指定: 进入交互模式, 容器内手动 make, 退出后自行执行 update-img.sh"
    exec ./build.sh
fi
# build.sh --auto: 后台容器 + 实时日志跟随, 失败即停(错误提示由其内部打印)
./build.sh --auto --jobs "$JOBS"

echo "==> [7/7] 同步构建产物到 runtime(./update-img.sh)"
FS_JSON="$BR/build/filesystem/filesystem.json"
if [ ! -f "$FS_JSON" ]; then
    echo "ERROR: 编译成功但未找到产物: $FS_JSON" >&2
    exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
    echo "ERROR: 宿主机缺少 jq(update-img.sh 解析 filesystem.json 需要)" >&2
    exit 1
fi
(cd "$ROOT/packages/runtime" && ./update-img.sh)

echo ""
echo "==> 一键构建完成 ✔ (IvorySQL $VERSION)"
echo "    本地预览:  cd packages/runtime && npx serve  →  http://localhost:3000"
echo "    v86 快照(可选, 秒开启动): 见 packages/runtime/README.md 的 Cold boot 章节"
echo "    发布(无头快照+上传): ./release-ivorysql.sh --host <user@host> --path <远端目录>"
