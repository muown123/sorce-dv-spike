#!/usr/bin/env bash
# Sorce 杜比路线 B — 最小 spike 构建脚本骨架（第三轮 B 路）
#
# 目标：只验最小链能不能在 iOS arm64 上编通并对上符号/版本：
#   libdovi -> libplacebo -> FFmpeg(dovi_split) -> mpv(libmpv)
#   -> 符号/版本校验 -> 原生宿主最小播放验证（步骤骨架，见 host-skeleton）
# 不做：xcframework 打包、Flutter 集成、次级依赖全量构建、主线打包。
#       这些都在 spike 结论出来之后另行决定。
#
# 安全门（防误跑烧 macOS CI 分钟 / 防半成品冒充成品）：
#   - 默认 dry-run：无参数 / plan 只打印计划，不下载、不编译、不写构建目录。
#   - 真编必须同时满足：子命令 build 且环境变量 SORCE_DV_BUILD=1。
#   - 校验值不符、次级依赖（shaderc/libass，仍须预置）未就绪、
#     非 macOS/Xcode 环境 —— 任一不满足，fail-fast 退出并说明卡点，绝不假成功。
#   - MoltenVK 例外：由脚本 fetch_moltenvk 从官方 release 获取并校验，
#     不再要求预置；其链接形态（framework 直链）待真编核，见该函数。
#
# 钉版：mpv v0.42.0 + libplacebo v7.387.0 + FFmpeg 9.1
#       + libdovi 3.4.0 + MoltenVK v1.4.2，iOS 16 arm64，LGPL 红线见 assert_lgpl。
# 借鉴：MPVKit 的组织方式（每依赖独立 prefix、LGPL/GPL 双线只取 LGPL 线），
#       不抄其脚本代码。
set -Eeuo pipefail

# ---------------------------------------------------------------- 钉版 ----
# 改版只改这里；cache key 自动跟随（见 cache_key）。
MPV_VERSION="v0.42.0"          # P7 EL 在 gpu-next；要求 libplacebo>=7.387.0
LIBPLACEBO_VERSION="v7.387.0"  # PL_API_VER 387，P7 FEL merging
FFMPEG_VERSION="9.1"           # dovi_split BSF 自 9.0 起；勿退回 8.x
LIBDOVI_VERSION="3.4.0"        # tag libdovi-3.4.0，MIT
MOLTENVK_VERSION="v1.4.2"      # 官方 release 预编译包，脚本自取（fetch_moltenvk）
# 次级依赖（spike 前置，不在本脚本构建范围内；借 MPVKit 1.0.0 钉版，真编时逐个核）
LIBASS_VERSION="0.17.5"        # mpv 字幕硬依赖，须预置进 PREFIX 才能编 mpv
LIBSHADERC_VERSION="2025.5.0"  # libplacebo vulkan shader 编译（或 glslang 二选一）
VULKAN_HEADERS_MIN="1.4.309"   # mpv 0.42 要求（第三方构建仓记录，真编时核对）
# MoltenVK v1.4.2 官方包内含 vulkan headers，实测 VK_HEADER_VERSION 357，
# 即 1.4.357 >= 上面的下限 1.4.309；fetch_moltenvk 安装后断言该值。
VULKAN_HEADERS_VERSION="1.4.357"
VK_HEADER_VERSION_EXPECTED="357"

IOS_DEPLOYMENT_TARGET="16.0"   # 与 Sorce 本体 iOS 16+ 一致，不抬
ARCH="arm64"
SDK="iphoneos"
RUST_TARGET="aarch64-apple-ios"

ROOT="$(cd "$(dirname "$0")" && pwd)"
WORK="${SORCE_DV_WORK:-${ROOT}/.dv-build}"
PREFIX="${WORK}/prefix-${SDK}-${ARCH}"
SRC="${WORK}/src"
LOGDIR="${WORK}/logs"
CROSS_FILE="${WORK}/ios-${ARCH}-cross.ini"
STAGE="init"

# ------------------------------------------------------- 官方源码获取表 ----
# 只用官方 git tag / 官方 tarball / 官方 release 资产。校验值均为实测钉版：
#   - git：克隆后强制比对 EXPECTED_*_COMMIT（annotated tag 的 peeled commit）。
#   - tarball / release 资产：下载后强制比对 sha256（及实测字节数）。
# 任一校验值被清空或改坏，self-test 格式断言 + 真编 fail-fast 双重拦截。
MPV_REPO="https://github.com/mpv-player/mpv.git"
MPV_TAG="${MPV_VERSION}"
EXPECTED_MPV_COMMIT="b0841e8c4d156b8403dc1876c4cbd9011eb583f3"          # v0.42.0 peeled，实测
LIBPLACEBO_REPO="https://code.videolan.org/videolan/libplacebo.git"
LIBPLACEBO_TAG="${LIBPLACEBO_VERSION}"
EXPECTED_LIBPLACEBO_COMMIT="275f7dea27924cdd34ab2e6c20e448b6bc4fab65"   # v7.387.0 peeled，实测
LIBDOVI_REPO="https://github.com/quietvoid/dovi_tool.git"
LIBDOVI_TAG="libdovi-${LIBDOVI_VERSION}"
EXPECTED_LIBDOVI_COMMIT="d1abe0e27ff2c7ab3339614d06db9f8a058af6b2"      # tag libdovi-3.4.0，实测
FFMPEG_TARBALL_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"
FFMPEG_TARBALL_SHA256="1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"  # ffmpeg.org 下载实测
FFMPEG_TARBALL_SIZE="12557532"         # ffmpeg-9.1.tar.xz 实测字节数
MOLTENVK_REPO="https://github.com/KhronosGroup/MoltenVK.git"
MOLTENVK_TAG="${MOLTENVK_VERSION}"
EXPECTED_MOLTENVK_COMMIT="db66022459ffb663aa2b50f6b018bc2e124f5edf"    # v1.4.2，实测（记录用，预编译包不克隆）
# MoltenVK 定版走官方 release 预编译包（不源码自编）：资产名/sha256/字节数实测，
# 包内含 dynamic/static MoltenVK.xcframework（ios-arm64 切片）+ vulkan headers。
MOLTENVK_ASSET="MoltenVK-ios.tar"
MOLTENVK_ASSET_SHA256="b5d947b1660e6e9fed40b9cd2387e160aaab9e80b775c0cef7e14059405178c1"
MOLTENVK_ASSET_SIZE="34535424"
MOLTENVK_ASSET_URL="https://github.com/KhronosGroup/MoltenVK/releases/download/${MOLTENVK_VERSION}/${MOLTENVK_ASSET}"

# ---------------------------------------------------------------- 日志 ----
log()  { printf '[dv-spike][%s] %s\n' "${STAGE}" "$*"; }
warn() { printf '[dv-spike][%s] WARN: %s\n' "${STAGE}" "$*" >&2; }
die()  { printf '[dv-spike][%s] FATAL: %s\n' "${STAGE}" "$*" >&2; exit 1; }
on_err() {
  local rc=$?
  printf '[dv-spike][%s] FAIL rc=%s line=%s cmd=%s\n' \
    "${STAGE}" "${rc}" "${BASH_LINENO[0]:-?}" "${BASH_COMMAND:-?}" >&2
  printf '[dv-spike] fail-fast：不继续后续阶段；日志目录 %s\n' "${LOGDIR}" >&2
  exit "${rc}"
}
trap on_err ERR

sha256_of() {  # macOS 有 shasum，Linux 有 sha256sum，两边都能跑
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  else sha256sum "$1" | cut -d' ' -f1; fi
}
sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else sha256sum | cut -d' ' -f1; fi
}

# ------------------------------------------------------------ LGPL 红线 ----
# 以下 flag 永远不许出现（FFmpeg / mpv 两侧）：
#   --enable-gpl / --enable-nonfree / --enable-version3
#   --enable-libx264 / --enable-libx265 / --enable-libsmbclient / --enable-libfdk*
#   -Dgpl=true（mpv 必须 -Dgpl=false）
# TLS 走 SecureTransport 避开 version3；无 x264/x265/smb/fdk。
assert_lgpl() {
  local all="$*"
  if printf '%s' "${all}" | grep -Eq \
      -- '--enable-(gpl|nonfree|version3|libx264|libx265|libsmbclient|libfdk)|-Dgpl[[:space:]]*=[[:space:]]*true'; then
    printf '[dv-spike][lgpl] FATAL: LGPL 红线 flag 出现，拒绝构建: %s\n' "${all}" >&2
    return 1
  fi
  return 0
}
assert_lgpl_or_die() { assert_lgpl "$@" || exit 1; }

# ---------------------------------------------------------------- flags ----
FFMPEG_FLAGS=(
  --target-os=darwin
  --arch=aarch64
  --enable-cross-compile
  --enable-shared --disable-static
  --disable-programs --disable-doc
  --disable-autodetect
  --enable-pic
  --enable-videotoolbox
  --enable-securetransport
  --enable-network
  # --disable-autodetect 后所需组件必须显式逐个打开，以下为保守集
  # （只开 FEL 链 + 常见容器/音轨必需项；组件名按 FFmpeg 惯例，
  #   configure 对未知组件名直接报错，照日志改，不许猜着加）：
  # 解码：hevc/h264（BL+EL 与兼容轨）、aac/eac3/ac3/truehd/flac/opus/mp3；
  #       DTS 的解码器名是 dca（不是 dts），写错 configure 会拒。
  --enable-decoder=hevc,h264,aac,eac3,ac3,truehd,dca,flac,opus,mp3
  # TODO(spike/真编核): av1 解码未开 —— 原生 av1 解码器与外部 libdav1d
  #       二选一未定（libdav1d 不在当前依赖集），核 FFmpeg 9.1 组件表后补，
  #       不凭记忆写 --enable-decoder=av1 / --enable-libdav1d。
  # 解封装：matroska/mov（含 mp4）/mpegts/hls。
  --enable-demuxer=matroska,mov,mpegts,hls
  # 解析器：hevc/aac 为必需，h264 一并开（兼容轨）。
  --enable-parser=hevc,h264,aac
  # 杜比 BSF：dovi_split（EL/RPU 分离）+ dovi_rpu。
  --enable-bsf=dovi_split,dovi_rpu
  # 协议：file/http/https/tls + tcp（http 底层依赖，通常自动 select，
  #       显式写明防 autodetect 关闭后缺失）。
  # TODO(spike/真编核): https/tls 靠 --enable-securetransport 提供 TLS 后端
  #       （避开 gnutls/openssl 的 version3/GPL 问题）；securetransport 在
  #       FFmpeg 9.1 + iOS SDK 上是否仍可选、tls 协议是否随之启用，
  #       以真编 configure 日志为准。HLS 加密分片可能还需 crypto 协议，
  #       未验前不加。
  --enable-protocol=file,http,https,tls,tcp
  # 硬解：VideoToolbox 的 hevc/h264 hwaccel（与 --enable-videotoolbox 配套）。
  # TODO(spike/真编核): av1_videotoolbox 是否存在/可用未核，不写。
  --enable-hwaccel=hevc_videotoolbox,h264_videotoolbox
  # TODO(spike/真编核): zlib/iconv 等外部库在 --disable-autodetect 下默认关；
  #       matroska/mov 字幕与元数据若需 zlib，configure 日志会暴露，
  #       到时再决定预置还是显式 --enable-zlib，不预先编造。
)
LIBPLACEBO_FLAGS=(
  --buildtype=release
  --default-library=shared
  -Dlibdovi=enabled
  -Dvulkan=enabled
  -Dshaderc=enabled
  -Dlcms=disabled
  -Dglslang=disabled
  -Ddemos=false -Dopengl=disabled
  -Dtests=false
  # spike 最小化：lcms 先关（色彩管理非 FEL 链必需），集成阶段再开。
)
MPV_FLAGS=(
  --buildtype=release
  --default-library=shared
  -Dlibmpv=true
  -Dcplayer=false
  -Dgpl=false
  -Dmanpage-build=disabled
  -Dlua=disabled
  -Djavascript=disabled
  -Dvulkan=enabled
  -Dvideotoolbox-pl=enabled
  # option 名已对 mpv v0.42.0（commit b0841e8c4d156b8403dc1876c4cbd9011eb583f3）
  # 的 meson.options 实测核对：gpl/cplayer/libmpv 为 boolean，
  # javascript/vulkan/videotoolbox-pl/manpage-build 为 feature，
  # lua 为 combo（含 disabled），audiounit 为 iOS 音频后端（默认取用，不显式写）；
  # 无 moltenvk build option —— moltenvk 是运行时 gpu-context 名，不是编译开关，
  # 故不写 -Dmoltenvk=*（写了 meson 直接报错）。vulkan/videotoolbox-pl 显式
  # enabled 防 feature auto 在依赖缺失时静默降级、编出无 Vulkan 的 libmpv。
  # TODO(spike): 核对 0.42 上 moltenvk context / wid=CAMetalLayer 是否仍可用
  #              （MPVKit 谱系补丁，非上游契约，见 host-skeleton 风险段）。
)

# ------------------------------------------------------------- cache key ----
# 钉版 / flags / deployment target / Xcode 任一变化 => key 变化 => 全量重编。
# CI 用法见 dv-spike.yml：key 由本脚本 cache-key 子命令输出，勿在 yml 里手写。
cache_key() {
  local xcode_ver flags_sha
  xcode_ver="$(xcodebuild -version 2>/dev/null | head -n1 | tr ' ' '-' || true)"
  [ -n "${xcode_ver}" ] || xcode_ver="no-xcode"
  flags_sha="$(printf '%s\n' \
      "${FFMPEG_FLAGS[@]}" "${LIBPLACEBO_FLAGS[@]}" "${MPV_FLAGS[@]}" \
      "ios=${IOS_DEPLOYMENT_TARGET}" "arch=${ARCH}" \
      "mpv-commit=${EXPECTED_MPV_COMMIT}" \
      "libplacebo-commit=${EXPECTED_LIBPLACEBO_COMMIT}" \
      "libdovi-commit=${EXPECTED_LIBDOVI_COMMIT}" \
      "ffmpeg-sha256=${FFMPEG_TARBALL_SHA256}" \
      "moltenvk-asset=${MOLTENVK_ASSET}@${MOLTENVK_ASSET_SHA256}" \
    | sha256_stdin | cut -c1-12)"
  printf 'sorce-dv-mpv%s-pl%s-ff%s-dovi%s-mvk%s-%s-%s\n' \
    "${MPV_VERSION}" "${LIBPLACEBO_VERSION}" "${FFMPEG_VERSION}" \
    "${LIBDOVI_VERSION}" "${MOLTENVK_VERSION}" "${xcode_ver}" "${flags_sha}"
}

# -------------------------------------------------------- meson cross-file ----
# 生成 iphoneos arm64 cross-file。dry-run 时 SDK 路径用占位符打印；
# 真编时用 xcrun 实测路径写入 ${CROSS_FILE}。
# 注意：c_args 里的 -miphoneos-version-min 必须与 deployment target 一致，
#       否则产物 minos 漂移、iOS 16 设备装不上。
print_cross_file() {
  local sdk_path="${1:-<xcrun --sdk ${SDK} --show-sdk-path>}"
  local clang="${2:-<xcrun --sdk ${SDK} --find clang>}"
  cat <<EOF
# Sorce DV spike meson cross-file（脚本生成，勿手改；改钉版改脚本）
[binaries]
c = ['${clang}', '-arch', '${ARCH}', '-isysroot', '${sdk_path}']
cpp = ['${clang}++', '-arch', '${ARCH}', '-isysroot', '${sdk_path}']
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[built-in options]
c_args = ['-arch', '${ARCH}', '-isysroot', '${sdk_path}', '-miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}']
cpp_args = ['-arch', '${ARCH}', '-isysroot', '${sdk_path}', '-miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}']
c_link_args = ['-arch', '${ARCH}', '-isysroot', '${sdk_path}', '-miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}']
cpp_link_args = ['-arch', '${ARCH}', '-isysroot', '${sdk_path}', '-miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}']
pkg_config_path = ['${PREFIX}/lib/pkgconfig']

[properties]
needs_exe_wrapper = true
sys_root = '/'

[host_machine]
system = 'ios'
subsystem = 'ios'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF
}
write_cross_file() {
  local sdk_path clang
  sdk_path="$(xcrun --sdk "${SDK}" --show-sdk-path)" \
    || die "xcrun 找不到 ${SDK} SDK（需完整 Xcode，非 CommandLineTools-only）"
  clang="$(xcrun --sdk "${SDK}" --find clang)" || die "xcrun 找不到 clang"
  print_cross_file "${sdk_path}" "${clang}" > "${CROSS_FILE}"
  log "cross-file 已生成: ${CROSS_FILE} (sdk=${sdk_path})"
}

# ------------------------------------------------------------- 源码获取 ----
# git：官方仓 + tag 浅克隆；记录实际 commit 到日志，EXPECTED_* 非空时强制比对。
fetch_git() {  # $1=目录名 $2=repo $3=tag $4=expected_commit(可空)
  local dir="${SRC}/$1" repo="$2" tag="$3" expected="${4:-}" head
  if [ -d "${dir}/.git" ]; then
    log "源码已存在，跳过克隆: ${dir}（cache 命中时走这里；要干净重拉先删该目录）"
  else
    log "git clone --depth 1 --branch ${tag} ${repo}"
    git clone --depth 1 --branch "${tag}" "${repo}" "${dir}"
  fi
  head="$(git -C "${dir}" rev-parse HEAD)"
  log "$1 tag=${tag} commit=${head}"
  if [ -n "${expected}" ] && [ "${head}" != "${expected}" ]; then
    die "$1 commit 不符: 期望 ${expected}，实际 ${head}（tag 被移动或钉版过期，先核对再改）"
  fi
  if [ -z "${expected}" ]; then
    warn "$1 EXPECTED commit 为空：本次 commit=${head}，验证后请钉回脚本"
  fi
}
# tarball：官方 URL + sha256 校验（可选字节数）；校验值为空直接 fail-fast，
# 不许无校验真编。
fetch_tarball() {  # $1=目录名 $2=url $3=sha256 $4=字节数(可空)
  local dir="${SRC}/$1" url="$2" sha="$3" size="${4:-}" file actual
  file="${SRC}/$(basename "${url}")"
  if [ -z "${sha}" ]; then
    die "校验和为空: ${url} 的官方 sha256 须先填入脚本（FFMPEG_TARBALL_SHA256），拒绝无校验下载"
  fi
  if [ ! -f "${file}" ]; then
    log "curl -fL ${url}"
    curl -fL --retry 3 -o "${file}.part" "${url}"
    mv "${file}.part" "${file}"
  fi
  if [ -n "${size}" ]; then
    local actual_size
    actual_size="$(wc -c < "${file}" | tr -d ' ')"
    [ "${actual_size}" = "${size}" ] \
      || die "字节数不符: ${file} 期望 ${size} 实际 ${actual_size}"
  fi
  actual="$(sha256_of "${file}")"
  [ "${actual}" = "${sha}" ] || die "sha256 不符: ${file} 期望 ${sha} 实际 ${actual}"
  log "sha256 校验通过: $(basename "${file}")"
  if [ ! -d "${dir}" ]; then
    mkdir -p "${dir}"
    tar -xf "${file}" -C "${dir}" --strip-components=1
  fi
}

# MoltenVK：官方 release 预编译包，脚本自取，不再要求预置。
# 布局（装进 PREFIX，供 libplacebo/mpv 的 meson dependency('vulkan') 消费）：
#   include/vulkan/*.h            <- 包内 vulkan headers（实测 1.4.357）
#   lib/MoltenVK.framework        <- dynamic xcframework 的 ios-arm64 切片（优先）
#   lib/libMoltenVK.a             <- 只有 static 切片可用时的回退
#   lib/pkgconfig/vulkan.pc       <- 指向上面的 framework / 静态库
# 链接形态待真编核（fail-fast 说明）：MoltenVK 不是 Vulkan loader，
# 这里是把 MoltenVK 本体当 libvulkan 直链（vk* 符号由 MoltenVK 提供）。
# meson/pkg-config 对 -F/-framework 的传递、libplacebo/mpv 是否还期望
# libvulkan.dylib 形态、static 回退时需补的系统 framework 清单，
# 都要以真编 setup/链接日志为准；布局找不到预期切片时直接 die 并打印
# 实际目录，绝不猜路径硬凑。包内确切目录层级未实测，故全程 find 定位，
# 不写死 dynamic/static 的内部路径。
fetch_moltenvk() {
  STAGE="moltenvk"
  [ -n "${MOLTENVK_ASSET}" ] && [ -n "${MOLTENVK_ASSET_SHA256}" ] \
    || die "MoltenVK 资产名/sha256 为空（MOLTENVK_ASSET/MOLTENVK_ASSET_SHA256），拒绝无校验下载"
  mkdir -p "${SRC}" "${PREFIX}/include" "${PREFIX}/lib/pkgconfig"
  local file="${SRC}/${MOLTENVK_ASSET}" actual actual_size
  if [ ! -f "${file}" ]; then
    log "curl -fL ${MOLTENVK_ASSET_URL}"
    curl -fL --retry 3 -o "${file}.part" "${MOLTENVK_ASSET_URL}"
    mv "${file}.part" "${file}"
  fi
  actual_size="$(wc -c < "${file}" | tr -d ' ')"
  [ "${actual_size}" = "${MOLTENVK_ASSET_SIZE}" ] \
    || die "MoltenVK 资产字节数不符: 期望 ${MOLTENVK_ASSET_SIZE} 实际 ${actual_size}（${file}）"
  actual="$(sha256_of "${file}")"
  [ "${actual}" = "${MOLTENVK_ASSET_SHA256}" ] \
    || die "MoltenVK 资产 sha256 不符: 期望 ${MOLTENVK_ASSET_SHA256} 实际 ${actual}"
  log "MoltenVK ${MOLTENVK_VERSION} 资产校验通过: ${MOLTENVK_ASSET} (${actual_size} bytes)"

  local extract="${WORK}/moltenvk-extract"
  case "${extract}" in "${WORK}/"*) ;; *) die "拒绝清理非 WORK 内路径: ${extract}";; esac
  rm -rf "${extract}"
  mkdir -p "${extract}"
  tar -xf "${file}" -C "${extract}"

  # vulkan headers：以 vulkan/vulkan.h 定位 include 根，不猜包内层级。
  local vulkan_h include_root
  vulkan_h="$(find "${extract}" -type f -path '*/vulkan/vulkan.h' | head -n1)"
  [ -n "${vulkan_h}" ] \
    || die "MoltenVK 包内未找到 vulkan/vulkan.h，链接形态待真编核；实际布局: $(find "${extract}" -maxdepth 3 | head -n 50)"
  include_root="$(dirname "$(dirname "${vulkan_h}")")"
  rm -rf "${PREFIX}/include/vulkan"
  cp -R "${include_root}/vulkan" "${PREFIX}/include/vulkan"
  if [ -d "${include_root}/vk_video" ]; then
    rm -rf "${PREFIX}/include/vk_video"
    cp -R "${include_root}/vk_video" "${PREFIX}/include/vk_video"
  fi
  grep -Rqs "^#define VK_HEADER_VERSION ${VK_HEADER_VERSION_EXPECTED}\$" \
      "${PREFIX}/include/vulkan" \
    || die "VK_HEADER_VERSION != ${VK_HEADER_VERSION_EXPECTED}（期望 headers ${VULKAN_HEADERS_VERSION}，下限 ${VULKAN_HEADERS_MIN}），停"
  log "vulkan headers 已装: ${PREFIX}/include/vulkan (VK_HEADER_VERSION ${VK_HEADER_VERSION_EXPECTED})"

  # xcframework 切片：dynamic 优先，static 回退；只取 ios-arm64 真机切片，
  # 排除 simulator 切片（ios-arm64_x86_64-simulator 之类）。
  local xcf slice framework static_lib link_libs link_form
  xcf="$(find "${extract}" -type d -name 'MoltenVK.xcframework' | grep -i dynamic | head -n1)"
  [ -n "${xcf}" ] || xcf="$(find "${extract}" -type d -name 'MoltenVK.xcframework' | head -n1)"
  [ -n "${xcf}" ] \
    || die "MoltenVK 包内未找到 MoltenVK.xcframework，链接形态待真编核；实际布局: $(find "${extract}" -maxdepth 3 | head -n 50)"
  slice="$(find "${xcf}" -maxdepth 1 -type d -name 'ios-arm64' | head -n1)"
  [ -n "${slice}" ] || slice="$(find "${xcf}" -maxdepth 1 -type d -name 'ios-arm64*' \
      ! -name '*simulator*' | head -n1)"
  [ -n "${slice}" ] \
    || die "MoltenVK.xcframework 无 ios-arm64 真机切片，链接形态待真编核；切片清单: $(find "${xcf}" -maxdepth 1 -type d)"
  framework="$(find "${slice}" -maxdepth 2 -type d -name 'MoltenVK.framework' | head -n1)"
  static_lib="$(find "${slice}" -type f -name 'libMoltenVK.a' | head -n1)"
  if [ -n "${framework}" ]; then
    rm -rf "${PREFIX}/lib/MoltenVK.framework" "${PREFIX}/lib/libMoltenVK.a"
    cp -R "${framework}" "${PREFIX}/lib/MoltenVK.framework"
    link_form="dynamic framework 直链"
    link_libs="-F${PREFIX}/lib -framework MoltenVK"
    check_arch "${PREFIX}/lib/MoltenVK.framework/MoltenVK"
  elif [ -n "${static_lib}" ]; then
    rm -rf "${PREFIX}/lib/MoltenVK.framework"
    cp "${static_lib}" "${PREFIX}/lib/libMoltenVK.a"
    link_form="static lib 直链（回退）"
    # TODO(spike/真编核): static MoltenVK 需补的系统 framework 清单以链接日志为准，
    #       下面是常见组合，未实测，不许当已验证结论。
    link_libs="-L${PREFIX}/lib -lMoltenVK -framework Metal -framework IOSurface -framework QuartzCore -framework Foundation -framework CoreGraphics"
    check_arch "${PREFIX}/lib/libMoltenVK.a"
  else
    die "ios-arm64 切片内既无 MoltenVK.framework 也无 libMoltenVK.a，链接形态待真编核；切片布局: $(find "${slice}" -maxdepth 3 | head -n 50)"
  fi

  # vulkan.pc：Version 用 headers 版本；Libs 指向上面的直链形态。
  # TODO(spike/真编核): pkg-config/meson 是否原样传递 -F/-framework，
  #       以及 dependency('vulkan') 是否另找 libvulkan，均以真编日志为准。
  cat > "${PREFIX}/lib/pkgconfig/vulkan.pc" <<EOF
prefix=${PREFIX}
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: Vulkan
Description: MoltenVK ${MOLTENVK_VERSION} direct link (Sorce DV spike, link form pending real-build check)
Version: ${VULKAN_HEADERS_VERSION}
Libs: ${link_libs}
Cflags: -I\${includedir}
EOF
  PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" pkg-config --exists vulkan \
    || die "vulkan.pc 已写但 pkg-config 找不到 vulkan（${PREFIX}/lib/pkgconfig/vulkan.pc）"
  # libplacebo vulkan 代码生成需要 registry/vk.xml（MoltenVK 包未必带）   mkdir -p "${PREFIX}/share/vulkan/registry"   vk_xml="$(find "${extract}" -name vk.xml -print -quit)"   if [ -n "${vk_xml}" ]; then     cp "${vk_xml}" "${PREFIX}/share/vulkan/registry/vk.xml"   else     curl -fsSL -o "${PREFIX}/share/vulkan/registry/vk.xml" "https://raw.githubusercontent.com/KhronosGroup/Vulkan-Headers/v${VULKAN_HEADERS_VERSION}/registry/vk.xml"   fi   log "vk.xml 已装: ${PREFIX}/share/vulkan/registry/vk.xml"   log "vulkan.pc 就绪: version=$(PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" pkg-config --modversion vulkan) 形态=${link_form}（待真编核）"
}

# ------------------------------------------------------------- 前置检查 ----
require_build_env() {
  STAGE="preflight"
  [ "$(uname -s)" = "Darwin" ] || die "真编只能在 macOS+Xcode 上跑（当前 $(uname -s)）；本机请用 dry-run/self-test"
  local tool
  for tool in xcodebuild xcrun git curl meson ninja pkg-config cargo; do
    command -v "${tool}" >/dev/null 2>&1 || die "缺工具: ${tool}（CI 安装步骤见 dv-spike.yml，版本须钉）"
  done
  cargo --list 2>/dev/null | grep -q 'cinstall' \
    || die "缺 cargo-c（cargo cinstall）：libdovi 的 C API 靠它装；先装并钉版本"
  rustup target list --installed 2>/dev/null | grep -qx "${RUST_TARGET}" \
    || die "缺 Rust target ${RUST_TARGET}：rustup target add ${RUST_TARGET}"
  # 次级依赖 shaderc/libass 不在 spike 构建范围，仍须预置进 PREFIX，
  # 缺了 libplacebo/mpv 必然编不过 —— 提前说清。
  # MoltenVK/Vulkan headers 不在此列：由 fetch_moltenvk 在构建开始时
  # 从官方 release 获取并装进 PREFIX（vulkan.pc），不要求预置。
  local pc
  for pc in shaderc libass; do
    PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" pkg-config --exists "${pc}" 2>/dev/null \
      || die "次级依赖未预置进 PREFIX: pkg-config 找不到 ${pc}（shaderc ${LIBSHADERC_VERSION} / libass ${LIBASS_VERSION} 须先交叉编好放进 ${PREFIX}；MoltenVK ${MOLTENVK_VERSION} 由脚本自取不在此列；这是 spike 前置卡点，见 route-b-骨架.md）"
  done
  log "前置检查通过: $(xcodebuild -version | head -n1), meson $(meson --version)"
}

run_logged() {  # $1=阶段名，其余=命令；日志落盘 + 终端同步，失败由 pipefail 冒泡
  local name="$1"; shift
  log "+ $*"
  "$@" 2>&1 | tee "${LOGDIR}/${name}.log"
}

# ------------------------------------------------------- 最小链四阶段 ----
# 顺序不可换：libplacebo 依赖 libdovi；mpv 依赖前三者 + 次级依赖。
build_libdovi() {
  STAGE="libdovi"
  fetch_git "dovi_tool" "${LIBDOVI_REPO}" "${LIBDOVI_TAG}" "${EXPECTED_LIBDOVI_COMMIT}"
  # TODO(spike): cargo-c 的 manifest 路径核对 dovi_tool 仓结构
  #              （dolby_vision crate 的 Cargo.toml 位置），错了照日志改 --manifest-path。
  run_logged libdovi cargo cinstall --release \
    --target "${RUST_TARGET}" \
    --manifest-path "${SRC}/dovi_tool/dolby_vision/Cargo.toml" \
    --prefix "${PREFIX}" --libdir lib
  verify_libdovi
}
build_libplacebo() {
  STAGE="libplacebo"
  assert_lgpl_or_die "${LIBPLACEBO_FLAGS[*]}"
  fetch_git "libplacebo" "${LIBPLACEBO_REPO}" "${LIBPLACEBO_TAG}" "${EXPECTED_LIBPLACEBO_COMMIT}"
  # libplacebo 有 meson subproject 依赖时需 --wrap-mode 定策略；
  # 默认 wrap 可能联网拉取，CI 上要么预置要么显式允许 —— 真编时看 setup 日志定。
  rm -rf "${WORK}/build-libplacebo"
  run_logged libplacebo-setup meson setup "${WORK}/build-libplacebo" "${SRC}/libplacebo" \
    --cross-file "${CROSS_FILE}" --prefix "${PREFIX}" "${LIBPLACEBO_FLAGS[@]}"
  run_logged libplacebo-compile meson compile -C "${WORK}/build-libplacebo"
  run_logged libplacebo-install meson install -C "${WORK}/build-libplacebo"
  verify_libplacebo
}
build_ffmpeg() {
  STAGE="ffmpeg"
  assert_lgpl_or_die "${FFMPEG_FLAGS[*]}"
  fetch_tarball "ffmpeg" "${FFMPEG_TARBALL_URL}" "${FFMPEG_TARBALL_SHA256}" "${FFMPEG_TARBALL_SIZE}"
  local sdk_path
  sdk_path="$(xcrun --sdk "${SDK}" --show-sdk-path)"
  ( cd "${SRC}/ffmpeg" && run_logged ffmpeg-configure ./configure \
      --prefix="${PREFIX}" \
      --sysroot="${sdk_path}" \
      --cc="xcrun -sdk ${SDK} clang -arch ${ARCH}" \
      --extra-cflags="-arch ${ARCH} -miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}" \
      --extra-ldflags="-arch ${ARCH} -miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}" \
      --pkg-config-flags="--static" \
      "${FFMPEG_FLAGS[@]}" )
  run_logged ffmpeg-make make -C "${SRC}/ffmpeg" -j"$(sysctl -n hw.ncpu)"
  run_logged ffmpeg-install make -C "${SRC}/ffmpeg" install
  verify_ffmpeg
}
build_mpv() {
  STAGE="mpv"
  assert_lgpl_or_die "${MPV_FLAGS[*]}"
  fetch_git "mpv" "${MPV_REPO}" "${MPV_TAG}" "${EXPECTED_MPV_COMMIT}"
  PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" \
    rm -rf "${WORK}/build-mpv"
    run_logged mpv-setup meson setup "${WORK}/build-mpv" "${SRC}/mpv" \
      --cross-file "${CROSS_FILE}" --prefix "${PREFIX}" "${MPV_FLAGS[@]}"
  run_logged mpv-compile meson compile -C "${WORK}/build-mpv"
  run_logged mpv-install meson install -C "${WORK}/build-mpv"
  verify_mpv
}

# ----------------------------------------------------- 符号 / 版本校验 ----
# 交叉产物不能在 CI mac 上直接运行：校验 = 文件存在 + 架构 + 导出符号 +
# 头文件版本宏 + 配置日志。运行时断言（avutil_license / dovi_split 存在 /
# mpv 版本字符串）留给原生宿主在真机/模拟器上做，见 host-skeleton。
check_arch() {  # $1=文件
  [ -f "$1" ] || die "产物缺失: $1"
  lipo -info "$1" 2>/dev/null | grep -q "${ARCH}" \
    || die "架构不符（期望 ${ARCH}）: $1 -> $(lipo -info "$1" 2>&1)"
  log "arch ok: $1"
}
check_symbol() {  # $1=文件 $2=符号正则 $3=说明
  nm -gU "$1" 2>/dev/null | grep -Eq "$2" \
    || die "导出符号缺失: $1 未见 /$2/（$3）"
  log "symbol ok: $1 /$2/"
}
verify_libdovi() {
  STAGE="verify-libdovi"
  check_arch "${PREFIX}/lib/libdovi.dylib"
  check_symbol "${PREFIX}/lib/libdovi.dylib" 'dovi_' "libdovi C API"
  [ -f "${PREFIX}/include/libdovi/rpu_parser.h" ] \
    || warn "头文件路径与预期不同: ${PREFIX}/include/libdovi/rpu_parser.h 不存在，按实际安装布局改校验"
}
verify_libplacebo() {
  STAGE="verify-libplacebo"
  local ver
  ver="$(PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" pkg-config --modversion libplacebo)" \
    || die "pkg-config 找不到 libplacebo"
  [ "${ver}" = "${LIBPLACEBO_VERSION#v}" ] \
    || die "libplacebo 版本不符: 期望 ${LIBPLACEBO_VERSION#v} 实际 ${ver}"
  log "libplacebo version ok: ${ver}"
  grep -Rqs 'PL_API_VER[[:space:]]*387' "${PREFIX}/include/libplacebo" \
    || die "PL_API_VER != 387：FEL merging 门槛未达，停"
  check_arch "${PREFIX}/lib/libplacebo.dylib"
  check_symbol "${PREFIX}/lib/libplacebo.dylib" 'pl_' "libplacebo API"
}
verify_ffmpeg() {
  STAGE="verify-ffmpeg"
  check_arch "${PREFIX}/lib/libavcodec.dylib"
  # dovi_split 是 BSF 名不是导出符号：查配置头 + 符号表里的 bsf 注册痕迹，
  # 最终以宿主运行时 av_bsf_get_by_name("dovi_split") 为准。
  grep -Rqs 'CONFIG_DOVI_SPLIT_BSF[[:space:]]*1' "${SRC}/ffmpeg/config.h" \
    || die "FFmpeg 未启用 dovi_split BSF（查 configure 日志 ${LOGDIR}/ffmpeg-configure.log）"
  log "dovi_split BSF 已启用（config.h）"
  if grep -Rqs 'CONFIG_GPL[[:space:]]*1' "${SRC}/ffmpeg/config.h"; then
    die "FFmpeg CONFIG_GPL=1，LGPL 红线被破，停"
  fi
  log "FFmpeg CONFIG_GPL 未启用（LGPL 线）"
  check_symbol "${PREFIX}/lib/libavutil.dylib" 'avutil_license' "许可证运行时断言入口"
}
verify_mpv() {
  STAGE="verify-mpv"
  check_arch "${PREFIX}/lib/libmpv.dylib"
  check_symbol "${PREFIX}/lib/libmpv.dylib" 'mpv_create' "libmpv client API"
  check_symbol "${PREFIX}/lib/libmpv.dylib" 'mpv_set_option_string' "libmpv client API"
  [ -f "${PREFIX}/include/mpv/client.h" ] || die "缺 mpv/client.h"
  # feature 摘要在 meson setup 日志里；名字以 0.42 实际输出为准，查不到先人工核日志再改正则。
  local feat
  for feat in gpu-next vulkan videotoolbox; do
    grep -qi "${feat}" "${LOGDIR}/mpv-setup.log" \
      || warn "mpv setup 日志未见 ${feat}：人工核 ${LOGDIR}/mpv-setup.log 的 feature 摘要"
  done
  log "libmpv 校验完成（运行时版本/EL 合并断言见宿主 spike）"
}

# ------------------------------------------------------------- 计划打印 ----
print_plan() {
  STAGE="plan"
  cat <<EOF
== Sorce DV 路线 B 最小 spike 计划（dry-run，未下载、未编译）==
钉版: mpv=${MPV_VERSION} libplacebo=${LIBPLACEBO_VERSION} ffmpeg=${FFMPEG_VERSION} libdovi=${LIBDOVI_VERSION} moltenvk=${MOLTENVK_VERSION}
目标: ${SDK} ${ARCH} iOS>=${IOS_DEPLOYMENT_TARGET}（不抬 deployment target）
prefix: ${PREFIX}
cache_key: $(cache_key)

最小链（顺序不可换）:
  0. 前置（不在本脚本构建范围，缺了 fail-fast）:
     shaderc ${LIBSHADERC_VERSION}（或 glslang）+ libass ${LIBASS_VERSION} 预置进 PREFIX
     （MoltenVK 不再预置，见下一步脚本自取）
  0.5 MoltenVK ${MOLTENVK_VERSION}  fetch_moltenvk: 官方 release 资产 ${MOLTENVK_ASSET}
     ${MOLTENVK_ASSET_URL}
     sha256=${MOLTENVK_ASSET_SHA256}（${MOLTENVK_ASSET_SIZE} bytes，实测）
     装布局: include/vulkan（headers ${VULKAN_HEADERS_VERSION}）+ lib/MoltenVK.framework
     （或 static 回退 lib/libMoltenVK.a）+ lib/pkgconfig/vulkan.pc；链接形态待真编核
  1. libdovi ${LIBDOVI_VERSION}   git ${LIBDOVI_REPO} @ ${LIBDOVI_TAG}（cargo-c, ${RUST_TARGET}）
                                   期望 commit ${EXPECTED_LIBDOVI_COMMIT}
  2. libplacebo ${LIBPLACEBO_VERSION} git ${LIBPLACEBO_REPO} @ ${LIBPLACEBO_TAG}（meson cross-file, -Dlibdovi=enabled）
                                   期望 commit ${EXPECTED_LIBPLACEBO_COMMIT}
  3. ffmpeg ${FFMPEG_VERSION}     tarball ${FFMPEG_TARBALL_URL}
                                   sha256=${FFMPEG_TARBALL_SHA256}（${FFMPEG_TARBALL_SIZE} bytes，实测）
                                   flags 含 --enable-bsf=dovi_split,dovi_rpu 及显式组件保守集
                                   （decoder/demuxer/parser/protocol/hwaccel，见 FFMPEG_FLAGS）
  4. mpv ${MPV_VERSION}           git ${MPV_REPO} @ ${MPV_TAG}（-Dlibmpv=true -Dcplayer=false -Dgpl=false
                                   -Dvulkan=enabled -Dvideotoolbox-pl=enabled）
                                   期望 commit ${EXPECTED_MPV_COMMIT}
  5. 符号/版本校验: lipo arch + nm 导出符号 + PL_API_VER=387
                    + FFmpeg CONFIG_DOVI_SPLIT_BSF=1 且 CONFIG_GPL 未启用
  6. 原生宿主最小播放验证: 见 \`$0 host-skeleton\`（wid=CAMetalLayer 风险明说）

LGPL 红线: 禁 --enable-gpl/--enable-nonfree/--enable-version3/libx264/libx265/
           libsmbclient/libfdk 与 -Dgpl=true；assert_lgpl 在每阶段前断言。
真编（macOS+Xcode，手动）: SORCE_DV_BUILD=1 $0 build
子命令: plan(默认) | cache-key | cross-file | host-skeleton | self-test | build
EOF
}

# ------------------------------------------- 原生宿主最小播放验证骨架 ----
print_host_skeleton() {
  STAGE="host-skeleton"
  cat <<'EOF'
== 原生宿主最小播放验证（步骤骨架，未写宿主工程）==
目的：只回答一个问题 —— mpv 0.42 + libplacebo 7.387 在 iOS 上经
      MoltenVK 能否真把 P7 EL 合并播出来。不接 Flutter、不进主线。

风险先明说：
  * wid=CAMetalLayer 不是 mpv 上游契约。上游只文档化 X11/Win32/macOS
    嵌入；把 CAMetalLayer* 当 wid 传是 MPVKit 谱系补丁行为。mpv 0.42 上
    moltenvk context 是否仍接受、是否需要移植补丁，spike 第一步就验它；
    不接受 = 路线 B 降级「只编通、等上游/自维护补丁」，不硬上。
  * MoltenVK 是 Vulkan->Metal 翻译层：surface 创建、drawableSize 同步、
    EDR（wantsExtendedDynamicRangeContent）与 HDR 元数据透传都可能与
    桌面 Vulkan 行为不同；EL 合并成功 != 屏幕输出真杜比视界，
    可能只是 tone-map 到 SDR/HDR10，结论要分开写。
  * wid 传的是指针的 int64 表示：生命周期必须覆盖 mpv 播放全程，
    layer 释放/尺寸变化时先停 mpv 再动 layer，防野指针崩溃。
  * 双路 VideoToolbox 硬解（BL+EL）+ MoltenVK 合成的发热/掉帧，
    骨架阶段只记录，不下结论。

步骤：
  1. 宿主：最小 iOS app（Swift/UIKit 即可），一个 UIView，
     layerClass = CAMetalLayer，wantsExtendedDynamicRangeContent = true，
     contentsScale 与 drawableSize 按 bounds*scale 设置并在布局变化时同步。
  2. 链接：PREFIX 里的 libmpv/libavcodec/libavformat/libavutil/
     libplacebo/libdovi + MoltenVK framework，rpath 指向 app Frameworks；
     先跑运行时断言再播片：
       - avutil_license() 含 "LGPL"（不含 GPL 字样冒充）
       - av_bsf_get_by_name("dovi_split") != NULL
       - mpv_client_api_version() 与 client.h 的 MPV_CLIENT_API_VERSION 一致
  3. mpv 选项（loadfile 前设置，逐项记录设置返回值，失败即停）：
       vo=gpu-next
       gpu-api=vulkan
       gpu-context=moltenvk        # 名字以 0.42 实际 context 列表为准，先 --gpu-context=help 核
       wid=<CAMetalLayer 指针 int64>  # 风险见上；设置失败/黑屏先查这里
       hwdec=videotoolbox
       log-file=<app 沙盒路径>，msg-level=all=v（spike 期开 verbose，量大注意截断）
  4. 样片：用户自备 P7 FEL 样片（不随仓分发）；另备 P5/P8 与普通 HDR10
     各一支做对照，确认非 FEL 路径不回归。
  5. 判定 EL 真合并（缺一不可，不许凭画面「感觉更亮」下结论）：
       - 日志出现 dovi/RPU/NLQ/EL 相关行且无 el 合并失败告警；
       - 同一帧 FEL 开/关（或与 BL-only 播放）截图对比，差异与预期一致；
       - 播放 5 分钟无崩溃、无持续掉帧，记录帧率与机身温度感受。
  6. 失败分级记录：编不过 / wid 不接受 / 黑屏有声 / 有画无 EL /
     EL 合并但输出非 DV —— 五档分开写进 route-b-骨架.md，再决定去留。
EOF
}

# --------------------------------------------------------------- 自测 ----
# 本地可跑（Linux/macOS 均可）：不下载、不编译，只验脚本自身逻辑。
# 计数说明：通过项数由 t_ok 动态累计并在结尾打印，不写死总数；
# 新增断言只需加 t_ok/t_fail 分支，计数自动跟随。
self_test() {
  STAGE="self-test"
  local fail=0 pass=0
  t_ok()   { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
  t_fail() { printf '  FAIL %s\n' "$1" >&2; fail=1; }

  # 1) LGPL 断言：干净 flags 放行，红线 flag 逐个拒绝
  if assert_lgpl "${FFMPEG_FLAGS[*]} ${LIBPLACEBO_FLAGS[*]} ${MPV_FLAGS[*]}" 2>/dev/null; then
    t_ok "LGPL 断言放行现行 flags"
  else t_fail "LGPL 断言误杀现行 flags"; fi
  local bad
  for bad in "--enable-gpl" "--enable-nonfree" "--enable-version3" \
             "--enable-libx264" "--enable-libx265" "--enable-libsmbclient" \
             "--enable-libfdk-aac" "-Dgpl=true" "-Dgpl = true"; do
    if assert_lgpl "x ${bad} y" 2>/dev/null; then
      t_fail "LGPL 断言未拒绝 ${bad}"
    else t_ok "LGPL 断言拒绝 ${bad}"; fi
  done
  # mpv 必须显式 -Dgpl=false，ffmpeg 必须带 dovi_split
  case " ${MPV_FLAGS[*]} " in *" -Dgpl=false "*) t_ok "mpv -Dgpl=false 在位";; *) t_fail "mpv 缺 -Dgpl=false";; esac
  case " ${FFMPEG_FLAGS[*]} " in *dovi_split*) t_ok "ffmpeg dovi_split 在位";; *) t_fail "ffmpeg 缺 dovi_split";; esac
  # mpv option 已对 v0.42.0 meson.options 核对：vulkan/videotoolbox-pl 显式 enabled，
  # 且不许出现不存在的 -Dmoltenvk=* build option
  case " ${MPV_FLAGS[*]} " in *" -Dvulkan=enabled "*) t_ok "mpv -Dvulkan=enabled 在位";; *) t_fail "mpv 缺 -Dvulkan=enabled";; esac
  case " ${MPV_FLAGS[*]} " in *" -Dvideotoolbox-pl=enabled "*) t_ok "mpv -Dvideotoolbox-pl=enabled 在位";; *) t_fail "mpv 缺 -Dvideotoolbox-pl=enabled";; esac
  case " ${MPV_FLAGS[*]} " in *"-Dmoltenvk"*) t_fail "mpv 出现不存在的 -Dmoltenvk option";; *) t_ok "mpv 无 -Dmoltenvk 伪 option";; esac
  # FFmpeg 显式组件保守集逐项在位（dts 解码器名是 dca；av1/tls 后端为 TODO 不断言）
  local comp
  for comp in "--enable-decoder=hevc,h264,aac,eac3,ac3,truehd,dca,flac,opus,mp3" \
              "--enable-demuxer=matroska,mov,mpegts,hls" \
              "--enable-parser=hevc,h264,aac" \
              "--enable-bsf=dovi_split,dovi_rpu" \
              "--enable-protocol=file,http,https,tls,tcp" \
              "--enable-hwaccel=hevc_videotoolbox,h264_videotoolbox" \
              "--enable-securetransport" "--enable-videotoolbox" "--enable-network"; do
    case " ${FFMPEG_FLAGS[*]} " in *" ${comp} "*) t_ok "ffmpeg 组件 ${comp}";; *) t_fail "ffmpeg 缺组件 ${comp}";; esac
  done

  # 2) cache key：确定性 + 含钉版
  local k1 k2
  k1="$(cache_key)"; k2="$(cache_key)"
  [ "${k1}" = "${k2}" ] && t_ok "cache_key 确定性: ${k1}" || t_fail "cache_key 不确定"
  case "${k1}" in *"${MPV_VERSION}"*"${LIBPLACEBO_VERSION}"*"${FFMPEG_VERSION}"*)
    t_ok "cache_key 含 mpv/libplacebo/ffmpeg 钉版";; *) t_fail "cache_key 缺钉版";; esac

  # 3) cross-file 生成：关键字段齐全
  local cf; cf="$(print_cross_file /fake/sdk /fake/clang)"
  local needle
  for needle in "system = 'ios'" "cpu_family = 'aarch64'" \
                "-miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}" \
                "needs_exe_wrapper = true" "${PREFIX}/lib/pkgconfig"; do
    case "${cf}" in *"${needle}"*) t_ok "cross-file 含 ${needle}";; *) t_fail "cross-file 缺 ${needle}";; esac
  done

  # 4) 校验和门：sha 为空时 fetch_tarball / fetch_moltenvk 必须 fail-fast
  #    （子 shell 里验；fetch_moltenvk 在建目录/下载前先查，dry-run 不落盘）
  if ( fetch_tarball ffmpeg "https://example.invalid/x.tar.xz" "" ) >/dev/null 2>&1; then
    t_fail "校验和为空时未拒绝"
  else t_ok "校验和为空时 fail-fast"; fi
  if ( MOLTENVK_ASSET_SHA256=""; fetch_moltenvk ) >/dev/null 2>&1; then
    t_fail "MoltenVK sha256 为空时未拒绝"
  else t_ok "MoltenVK sha256 为空时 fail-fast"; fi
  if declare -F fetch_moltenvk >/dev/null 2>&1; then
    t_ok "fetch_moltenvk 函数在位（MoltenVK 脚本自取）"
  else t_fail "缺 fetch_moltenvk 函数"; fi

  # 5) dry-run 计划：链顺序与风险提示在位
  local plan; plan="$(print_plan)"
  case "${plan}" in *"libdovi"*"libplacebo"*"ffmpeg"*"mpv"*"host-skeleton"*)
    t_ok "dry-run 计划含最小链顺序与宿主步骤入口";; *) t_fail "dry-run 计划不完整";; esac
  case "${plan}" in *"shaderc"*"libass"*"MoltenVK 不再预置"*"fetch_moltenvk"*"${MOLTENVK_ASSET}"*)
    t_ok "dry-run 计划明说 MoltenVK 脚本自取、shaderc/libass 仍预置";; *) t_fail "dry-run 计划缺 MoltenVK 自取/预置说明";; esac
  local host; host="$(print_host_skeleton)"
  case "${host}" in *"wid=CAMetalLayer 不是 mpv 上游契约"*"MoltenVK"*"dovi_split"*)
    t_ok "宿主骨架明说 wid/MoltenVK 风险";; *) t_fail "宿主骨架缺风险说明";; esac

  # 6) 官方源码表：只许官方域名
  local url
  for url in "${MPV_REPO}" "${LIBPLACEBO_REPO}" "${LIBDOVI_REPO}" \
             "${FFMPEG_TARBALL_URL}" "${MOLTENVK_REPO}" "${MOLTENVK_ASSET_URL}"; do
    case "${url}" in
      https://github.com/*|https://code.videolan.org/*|https://ffmpeg.org/*)
        t_ok "官方源: ${url}" ;;
      *) t_fail "非官方源: ${url}" ;;
    esac
  done
  case "${MOLTENVK_ASSET_URL}" in
    "https://github.com/KhronosGroup/MoltenVK/releases/download/${MOLTENVK_VERSION}/${MOLTENVK_ASSET}")
      t_ok "MoltenVK 资产 URL 为官方 release 路径" ;;
    *) t_fail "MoltenVK 资产 URL 不符: ${MOLTENVK_ASSET_URL}" ;;
  esac

  # 7) 校验值非空 + 格式：commit 40 位小写 hex，sha256 64 位小写 hex，
  #    字节数为正整数，资产名非空。防钉版被清空/截断后冒充可复现构建。
  local pair name value
  for pair in "EXPECTED_MPV_COMMIT=${EXPECTED_MPV_COMMIT}" \
              "EXPECTED_LIBPLACEBO_COMMIT=${EXPECTED_LIBPLACEBO_COMMIT}" \
              "EXPECTED_LIBDOVI_COMMIT=${EXPECTED_LIBDOVI_COMMIT}" \
              "EXPECTED_MOLTENVK_COMMIT=${EXPECTED_MOLTENVK_COMMIT}"; do
    name="${pair%%=*}"; value="${pair#*=}"
    if printf '%s' "${value}" | grep -Eq '^[0-9a-f]{40}$'; then
      t_ok "${name} 非空且为 40 位 hex commit"
    else t_fail "${name} 为空或格式不符: '${value}'"; fi
  done
  for pair in "FFMPEG_TARBALL_SHA256=${FFMPEG_TARBALL_SHA256}" \
              "MOLTENVK_ASSET_SHA256=${MOLTENVK_ASSET_SHA256}"; do
    name="${pair%%=*}"; value="${pair#*=}"
    if printf '%s' "${value}" | grep -Eq '^[0-9a-f]{64}$'; then
      t_ok "${name} 非空且为 64 位 hex sha256"
    else t_fail "${name} 为空或格式不符: '${value}'"; fi
  done
  for pair in "FFMPEG_TARBALL_SIZE=${FFMPEG_TARBALL_SIZE}" \
              "MOLTENVK_ASSET_SIZE=${MOLTENVK_ASSET_SIZE}"; do
    name="${pair%%=*}"; value="${pair#*=}"
    if printf '%s' "${value}" | grep -Eq '^[1-9][0-9]*$'; then
      t_ok "${name} 为正整数 (${value})"
    else t_fail "${name} 为空或非正整数: '${value}'"; fi
  done
  [ -n "${MOLTENVK_ASSET}" ] && t_ok "MOLTENVK_ASSET 非空: ${MOLTENVK_ASSET}" \
    || t_fail "MOLTENVK_ASSET 为空"

  if [ "${fail}" -ne 0 ]; then die "self-test 有失败项（已通过 ${pass} 项），见上"; fi
  log "self-test 全部通过（${pass} 项）"
}

# ----------------------------------------------------------------- 入口 ----
main() {
  local cmd="${1:-plan}"
  case "${cmd}" in
    plan|dry-run) print_plan ;;
    cache-key) cache_key ;;
    cross-file) print_cross_file "${2:-}" "${3:-}" ;;  # 必须透传 SDK/CLANG，否则生成占位符 cross-file
    host-skeleton) print_host_skeleton ;;
    self-test) self_test ;;
    build)
      if [ "${SORCE_DV_BUILD:-0}" != "1" ]; then
        warn "build 子命令需要 SORCE_DV_BUILD=1 才真编；当前只打印计划（dry-run）"
        print_plan
        exit 0
      fi
      STAGE="build"
      assert_lgpl_or_die "${FFMPEG_FLAGS[*]} ${LIBPLACEBO_FLAGS[*]} ${MPV_FLAGS[*]}"
      require_build_env
      mkdir -p "${WORK}" "${PREFIX}" "${SRC}" "${LOGDIR}"
      write_cross_file
      log "cache_key=$(cache_key)"
      fetch_moltenvk
      build_libdovi
      build_libplacebo
      build_ffmpeg
      build_mpv
      STAGE="done"
      log "最小链编译+符号/版本校验完成。下一步：$0 host-skeleton（真机宿主验证，未做不许宣称 FEL 可播）"
      ;;
    *)
      printf '用法: %s [plan|cache-key|cross-file|host-skeleton|self-test|build]\n' "$0" >&2
      printf '真编: SORCE_DV_BUILD=1 %s build（仅 macOS+Xcode）\n' "$0" >&2
      exit 2
      ;;
  esac
}

main "$@"
