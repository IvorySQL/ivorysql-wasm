#!/bin/bash
#
# 构建 buildroot 镜像并启动构建容器, 支持两种模式:
#
#   ./build.sh                          交互模式(原行为):
#       打开容器 bash, 手动执行 make 等命令, 用于调试
#
#   ./build.sh --auto [--jobs N]        自动模式:
#       容器内自动执行 make olddefconfig && make -jN,
#       日志实时跟随(Ctrl-C 只断开日志, 不影响构建, 会静默等完),
#       成功后自动清理容器; 失败保留容器(ivorysql-build)供排查
#
set -euo pipefail

AUTO=0
JOBS="${JOBS:-8}"
while [ $# -gt 0 ]; do
    case "$1" in
        --auto)   AUTO=1; shift ;;
        --jobs|-j)
            [ $# -ge 2 ] || { echo "ERROR: --jobs 缺少参数" >&2; exit 1; }
            JOBS="$2"; shift 2 ;;
        --jobs=*) JOBS="${1#*=}"; shift ;;
        *)        echo "ERROR: 未知参数: $1" >&2; exit 1 ;;
    esac
done
if ! [[ "$JOBS" =~ ^[0-9]+$ ]] || [ "$JOBS" -lt 1 ]; then
    echo "ERROR: --jobs 应为正整数: $JOBS" >&2
    exit 1
fi

export IVORYSQL_VERSION=6.0
sed -i "s/const version = \".*\"/const version = \"$IVORYSQL_VERSION\"/g" ../runtime/index.html
# 方案 6：预下载 IvorySQL 源码到持久化 dl/ 缓存，绕开 github 直连不稳定问题
# （buildroot 会直接复用 dl/postgresql/ 下的同名文件，跳过下载）
mkdir -p dl/postgresql output ccache
if [ ! -f "dl/postgresql/IvorySQL_${IVORYSQL_VERSION}.tar.gz" ]; then
    curl -fL --retry 3 --connect-timeout 15 \
        -o "dl/postgresql/IvorySQL_${IVORYSQL_VERSION}.tar.gz" \
        "https://github.com/IvorySQL/IvorySQL/archive/refs/tags/IvorySQL_${IVORYSQL_VERSION}.tar.gz" \
        || echo "WARNING: IvorySQL 预下载失败，buildroot 构建时会自行重试"
fi

#add for ivorysql version
docker build --build-arg IVORYSQL_VERSION=$IVORYSQL_VERSION -t buildroot . || exit "$?"

# 方案 1~3：把 dl/（下载缓存）、output/（增量编译产物）、ccache/ 挂载出来，
# 容器退出后缓存保留，第二次构建不再全量重下/重编
RUN_ARGS=(
    -v "$PWD/tools:/tools"
    -v "$PWD/build:/build"
    -v "$PWD/config:/config"
    -v "$PWD/dl:/root/buildroot-2022.08/dl"
    -v "$PWD/output:/root/buildroot-2022.08/output"
    -v "$PWD/ccache:/root/.buildroot-ccache"
    -e "IVORYSQL_VERSION=$IVORYSQL_VERSION"
    --platform linux/amd64
)

if [ "$AUTO" != 1 ]; then
    # 交互模式: 行为与原版完全一致
    exec docker run --rm -ti "${RUN_ARGS[@]}" buildroot
fi

# ------------------------- 自动模式 -------------------------
CONTAINER=ivorysql-build
# 防误杀: 上一次自动构建仍在进行时拒绝重启(Ctrl-C 断日志不会停容器,
# 若旧容器还在编译, 强删会留下半成品构建树, 恢复编译必报错)
if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" = "true" ]; then
    echo "ERROR: $CONTAINER 仍在编译中, 拒绝强杀" >&2
    echo "       查看进度: docker logs -f $CONTAINER" >&2
    echo "       确认放弃后重试: docker rm -f $CONTAINER" >&2
    exit 1
fi
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true

echo "==> 后台容器 $CONTAINER 内自动编译: make olddefconfig && make -j$JOBS"
docker run -d --name "$CONTAINER" "${RUN_ARGS[@]}" \
    buildroot -c "make olddefconfig && make -j$JOBS" >/dev/null

# 实时跟随日志; Ctrl-C 只断开跟随, 容器内构建不受影响
if ! docker logs -f "$CONTAINER"; then
    echo "(日志跟随已断开, 继续静默等待构建结束...)"
fi
docker wait "$CONTAINER" >/dev/null

RC="$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER")"
if [ "$RC" != 0 ]; then
    echo "ERROR: 容器内编译失败(退出码 $RC)" >&2
    echo "       查日志: docker logs $CONTAINER" >&2
    echo "       进容器: ./build.sh 交互模式(dl/output/ccache 已挂载, 可增量重试)" >&2
    exit "$RC"
fi

docker rm "$CONTAINER" >/dev/null
echo "==> 容器内编译成功"
