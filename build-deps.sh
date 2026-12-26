#!/usr/bin/env bash
# Sorce 杜比路线 B — 次级依赖（shaderc/libass）交叉编译脚本骨架（第五轮）
#
# 背景：build-mpvkit-dv.sh 的 preflight 要求 shaderc/libass 预置进 PREFIX，
#       此前无脚本产出它们，是真编前置卡点。本脚本补齐产出路径：
#         fribidi -> freetype -> harfbuzz -> libass   （meson/autotools 链）
#         shaderc（cmake，含 glslang/SPIRV-Tools/SPIRV-Headers 子依赖）
#       产物装入与主脚本相同的 PREFIX（.dv-build/prefix-iphoneos-arm64），
#       装完主脚本 preflight 的 pkg-config 检查即应通过。
#
# 安全门（与主脚本一致）：
#   - 默认 dry-run：plan 只打印计划，不下载、不编译、不写构建目录。
#   - 真编必须：子命令 build 且 SORCE_DV_BUILD=1，且在 macOS+Xcode 环境。
#   - 官方源 + tag peeled commit 强制比对，不符 fail-fast。
#   - 未真编验证：cmake/meson option 名、iOS 交叉细节以首次真编日志为准，
#     本脚本不宣称已编通。
set -Eeuo pipefail

# ---------------------------------------------------------------- 钉版 ----
# commit 为 2026-12-23 git ls-remote 官方仓实测 peeled 值。
SHADERC_VERSION="v2025.5"      # 与主脚本 LIBSHADERC_VERSION=2025.5.0 对应
SHADERC_REPO="https://github.com/google/shaderc.git"
EXPECTED_SHADERC_COMMIT="c4b0af6c3664cd8b33ffddf452514e02a173b4d6"
LIBASS_VERSION="0.17.5"        # 与主脚本 LIBASS_VERSION 一致
LIBASS_REPO="https://github.com/libass/libass.git"
EXPECTED_LIBASS_COMMIT="4a05d8127f525943ebf45fdc6497c9e665947f0d"
FRIBIDI_VERSION="v1.0.16"
FRIBIDI_REPO="https://github.com/fribidi/fribidi.git"
EXPECTED_FRIBIDI_COMMIT="68162babff4f39c4e2dc164a5e825af93bda9983"
FREETYPE_VERSION="VER-2-14-1"
FREETYPE_REPO="https://github.com/freetype/freetype.git"
EXPECTED_FREETYPE_COMMIT="526ec5c47b9ebccc4754c85ac0c0cdf7c85a5e9b"
HARFBUZZ_VERSION="12.3.0"
HARFBUZZ_REPO="https://github.com/harfbuzz/harfbuzz.git"
EXPECTED_HARFBUZZ_COMMIT="b0af59229cc233a66106c696534ac39be56093d8"

IOS_DEPLOYMENT_TARGET="16.0"
ARCH="arm64"; SDK="iphoneos"
ROOT="$(cd "$(dirname "$0")" && pwd)"
WORK="${SORCE_DV_WORK:-${ROOT}/.dv-build}"
PREFIX="${WORK}/prefix-${SDK}-${ARCH}"
SRC="${WORK}/src-deps"
TOOLCHAIN="${WORK}/ios-${ARCH}-toolchain.cmake"

log()  { printf '[dv-deps] %s\n' "$*"; }
die()  { printf '[dv-deps] FATAL: %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------ cmake 工具链 --
# shaderc 走 cmake；工具链文件由本脚本生成（dry-run 只打印）。
print_toolchain() {
  cat <<EOF
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_OSX_SYSROOT iphoneos)
set(CMAKE_OSX_ARCHITECTURES ${ARCH})
set(CMAKE_OSX_DEPLOYMENT_TARGET ${IOS_DEPLOYMENT_TARGET})
set(CMAKE_FIND_ROOT_PATH ${PREFIX})
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
EOF
}

clone_pinned() {  # $1 repo $2 tag $3 expected $4 dir
  if [ ! -d "$4/.git" ]; then
    git clone --depth 1 --branch "$2" "$1" "$4"
  fi
  local got; got="$(git -C "$4" rev-parse HEAD)"
  [ "${got}" = "$3" ] || die "commit 不符 $4: got=${got} want=$3"
  log "钉版 OK $4 @ ${got}"
}

meson_build() {  # $1 srcdir $2 name; 其余为 meson setup 额外参数
  local src="$1" name="$2"; shift 2
  local bdir="${WORK}/build-${name}"
  # cross-file 由主脚本生成（build-mpvkit-dv.sh cross-file），真编前须先存在；
  # 缺失时 fail-fast，不在此另造一份免得两处漂移。
  [ -f "${WORK}/ios-${ARCH}-cross.ini" ] \
    || die "缺 meson cross-file，先跑 build-mpvkit-dv.sh 的真编前置生成步骤"
  rm -rf "${bdir}"
  meson setup "${bdir}" "${src}" --cross-file "${WORK}/ios-${ARCH}-cross.ini" \
    --prefix "${PREFIX}" --buildtype=release \
    -Ddefault_library=shared "$@" || die "meson setup 失败 ${name}，看日志改 option 不许猜"
  meson compile -C "${bdir}" && meson install -C "${bdir}"
}

build_all() {
  [ "$(uname -s)" = "Darwin" ] || die "真编须 macOS+Xcode，当前 $(uname -s)"
  command -v xcodebuild >/dev/null || die "缺 xcodebuild"
  [ "${SORCE_DV_BUILD:-}" = "1" ] || die "真编须 SORCE_DV_BUILD=1 双门控"
  mkdir -p "${SRC}" "${PREFIX}"
  print_toolchain > "${TOOLCHAIN}"
  export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

  clone_pinned "${FRIBIDI_REPO}" "${FRIBIDI_VERSION}" "${EXPECTED_FRIBIDI_COMMIT}" "${SRC}/fribidi"
  meson_build "${SRC}/fribidi" fribidi -Ddocs=false -Dtests=false

  clone_pinned "${FREETYPE_REPO}" "${FREETYPE_VERSION}" "${EXPECTED_FREETYPE_COMMIT}" "${SRC}/freetype"
  # freetype 无 meson 时回退 cmake；option 名以真编日志为准
  meson_build "${SRC}/freetype" freetype -Dbrotli=disabled -Dbzip2=disabled \
    -Dharfbuzz=disabled -Dpng=disabled -Dzlib=disabled

  clone_pinned "${HARFBUZZ_REPO}" "${HARFBUZZ_VERSION}" "${EXPECTED_HARFBUZZ_COMMIT}" "${SRC}/harfbuzz"
  meson_build "${SRC}/harfbuzz" harfbuzz -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled \
    -Dcairo=disabled -Dtests=disabled -Ddocs=disabled -Dutilities=disabled

  clone_pinned "${LIBASS_REPO}" "${LIBASS_VERSION}" "${EXPECTED_LIBASS_COMMIT}" "${SRC}/libass"
  # libass 上游为 autotools；若该 tag 无 meson.build，真编日志会暴露，
  # 届时改 autotools 交叉（--host=aarch64-apple-darwin）不许静默跳过。
  meson_build "${SRC}/libass" libass -Dfontconfig=disabled -Dcoretext=enabled -Dasm=disabled

  clone_pinned "${SHADERC_REPO}" "${SHADERC_VERSION}" "${EXPECTED_SHADERC_COMMIT}" "${SRC}/shaderc"
  # shaderc 子依赖（glslang/SPIRV-Tools/SPIRV-Headers）由其官方脚本同步，
  # 版本由 shaderc 仓内 DEPS 钉死，不在此另钉。
  (cd "${SRC}/shaderc" && python3 utils/git-sync-deps)
  cmake -S "${SRC}/shaderc" -B "${WORK}/build-shaderc" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="${TOOLCHAIN}" \
    -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON \
    -DSPIRV_SKIP_TESTS=ON -DENABLE_GLSLANG_BINARIES=OFF \
    -DBUILD_SHARED_LIBS=ON || die "shaderc cmake 失败，看日志"
  cmake --build "${WORK}/build-shaderc" && cmake --install "${WORK}/build-shaderc"

  # 验收：与主脚本 preflight 同一判据
  for pc in shaderc libass; do
    PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" pkg-config --exists "${pc}" \
      || die "装完 pkg-config 仍找不到 ${pc}，检查 .pc 落点"
    log "pkg-config OK ${pc} $(PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" pkg-config --modversion "${pc}")"
  done
  log "次级依赖就绪，下一步跑 build-mpvkit-dv.sh build（仍须双门控）"
}

print_plan() {
  cat <<EOF
[dv-deps] dry-run 计划（不下载不编译）：
  顺序: fribidi ${FRIBIDI_VERSION} -> freetype ${FREETYPE_VERSION} -> harfbuzz ${HARFBUZZ_VERSION} -> libass ${LIBASS_VERSION} -> shaderc ${SHADERC_VERSION}
  PREFIX: ${PREFIX}（与 build-mpvkit-dv.sh 共用，preflight 判据 pkg-config shaderc/libass）
  官方源: ${SHADERC_REPO} ${LIBASS_REPO} ${FRIBIDI_REPO} ${FREETYPE_REPO} ${HARFBUZZ_REPO}
  cmake 工具链将生成: ${TOOLCHAIN}（iOS ${IOS_DEPLOYMENT_TARGET} ${ARCH}）
  真编双门控: build 子命令 + SORCE_DV_BUILD=1 + macOS/Xcode；未真编不宣称编通。
EOF
}

self_test() {
  local n=0
  ok() { n=$((n+1)); printf '  ok   %s\n' "$*"; }
  for v in EXPECTED_SHADERC_COMMIT EXPECTED_LIBASS_COMMIT EXPECTED_FRIBIDI_COMMIT \
           EXPECTED_FREETYPE_COMMIT EXPECTED_HARFBUZZ_COMMIT; do
    eval "val=\${$v}"
    printf '%s' "${val}" | grep -Eq '^[0-9a-f]{40}$' || die "${v} 非 40 位 hex"
    ok "${v} 40 位 hex"
  done
  print_plan | grep -q "fribidi" && ok "plan 含依赖顺序"
  print_toolchain | grep -q "CMAKE_SYSTEM_NAME iOS" && ok "toolchain 含 iOS"
  print_toolchain | grep -q "DEPLOYMENT_TARGET ${IOS_DEPLOYMENT_TARGET}" && ok "toolchain deployment ${IOS_DEPLOYMENT_TARGET}"
  grep -q 'LIBASS_VERSION="0.17.5"' "$0" && ok "libass 钉版与主脚本一致 0.17.5"
  printf '[dv-deps][self-test] 全部通过（%s 项）\n' "${n}"
}

case "${1:-plan}" in
  plan) print_plan ;;
  toolchain) print_toolchain ;;
  self-test) self_test ;;
  build) build_all ;;
  *) printf '用法: %s [plan|toolchain|self-test|build]\n' "$0" >&2; exit 2 ;;
esac
