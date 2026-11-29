#!/usr/bin/env bash
# 本地发布候选打包入口。
#
# 从源码构建 macOS 双架构 Release 与 iOS Simulator Release，按可复核的规则
# 移除 Xcode 为静态 XCFramework 生成的占位框架，签名、验证、生成 DMG 与
# Simulator 压缩包，并在新挂载卷上复验。
#
# 用法：scripts/package-release.sh
# 可选环境变量：
#   BEANPOD_RELEASE_WORK  构建与暂存目录（默认 build/<短SHA>-<候选号>-derived）
#   BEANPOD_RELEASE_OUT   交付目录（默认 build/v2-release-candidate/<短SHA>-<候选号>）
#   BEANPOD_RELEASE_TAG   候选号（默认 r5）

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SHA="$(git rev-parse HEAD)"
SHORT="${SHA:0:7}"
TAG="${BEANPOD_RELEASE_TAG:-r5}"
CANDIDATE="$SHORT-$TAG"
WORK="${BEANPOD_RELEASE_WORK:-$ROOT/build/$CANDIDATE-derived}"
OUT="${BEANPOD_RELEASE_OUT:-$ROOT/build/v2-release-candidate/$CANDIDATE}"
DERIVED_MAC="$WORK/derived-mac"
DERIVED_IOS="$WORK/derived-ios"
STAGE="$WORK/staging"
APP="$STAGE/BeanPod.app"
EVIDENCE="$OUT/evidence"
MOUNT="$WORK/dmg-mount"
MOUNTED=0

cleanup() {
  if [[ "$MOUNTED" == "1" ]]; then
    hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

MAC_APP_BUILD="$DERIVED_MAC/Build/Products/Release/BeanPod.app"
IOS_APP_BUILD="$DERIVED_IOS/Build/Products/Release-iphonesimulator/BeanPod.app"

# 只允许移除这两个已知的静态链接占位框架；出现其它框架即中止。
KNOWN_PLACEHOLDER_FRAMEWORKS=(SherpaOnnxC onnxruntime)

log() { printf '%s\n' "$*"; }
die() { printf 'ABORT: %s\n' "$*" >&2; exit 1; }

[[ "$TAG" =~ ^r[0-9]+$ ]] || die "候选号格式应为 r 加数字"
ensure_clean_source() {
  git diff --quiet HEAD -- || die "已跟踪文件与提交不一致，请先提交源码"
  [[ -z "$(git ls-files --others --exclude-standard -- App Mobile Shared Sources Tests tools scripts project.yml Package.swift)" ]] \
    || die "构建输入目录含未提交文件"
}
ensure_clean_source
[[ ! -L "$ROOT/build" && ! -L "$ROOT/build/v2-release-candidate" ]] || die "候选根目录不能是符号链接"
mkdir -p "$ROOT/build/v2-release-candidate"
for target in "$WORK" "$OUT"; do
  [[ "$target" == "$ROOT/build/"* && "$target/" != *"/../"* && ! -e "$target" && ! -L "$target" ]] \
    || die "仅支持在 build 下创建新的候选目录：$target"
  parent="$(dirname "$target")"
  physical_parent="$(cd "$parent" && pwd -P)" || die "候选父目录不存在：$parent"
  [[ "$physical_parent" == "$ROOT/build" || "$physical_parent" == "$ROOT/build/"* ]] \
    || die "候选目录父路径越界：$parent"
done
mkdir "$WORK" "$OUT"
mkdir "$EVIDENCE"

log "== 构建 $CANDIDATE ($SHA) =="
xcodegen generate >"$EVIDENCE/xcodegen.log" 2>&1

xcodebuild -project BeanPod.xcodeproj -scheme BeanPod -configuration Release \
  -destination generic/platform=macOS -derivedDataPath "$DERIVED_MAC" \
  CODE_SIGNING_ALLOWED=NO "BEANPOD_SOURCE_REVISION=$SHA" "ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO build \
  2>&1 | tee "$EVIDENCE/macos-release-build.log" | tail -3

xcodebuild -project BeanPod.xcodeproj -scheme BeanPodMobile -configuration Release \
  -destination generic/platform=iOS\ Simulator -derivedDataPath "$DERIVED_IOS" \
  CODE_SIGNING_ALLOWED=NO "BEANPOD_SOURCE_REVISION=$SHA" build \
  2>&1 | tee "$EVIDENCE/ios-release-build.log" | tail -3

ensure_clean_source
[[ "$(git rev-parse HEAD)" == "$SHA" ]] || die "构建期间提交发生变化"
[[ -d "$MAC_APP_BUILD" ]] || die "macOS Release 产物不存在：$MAC_APP_BUILD"
[[ -d "$IOS_APP_BUILD" ]] || die "iOS Simulator Release 产物不存在：$IOS_APP_BUILD"

MAC_PLIST="$MAC_APP_BUILD/Contents/Info.plist"
IOS_PLIST="$IOS_APP_BUILD/Info.plist"
for plist in "$MAC_PLIST" "$IOS_PLIST"; do
  [[ "$(plutil -extract BeanPodSourceRevision raw "$plist")" == "$SHA" ]] \
    || die "候选包未记录当前源码 SHA：$plist"
done
BUILD="$(plutil -extract CFBundleVersion raw "$MAC_PLIST")"
[[ "$(plutil -extract CFBundleVersion raw "$IOS_PLIST")" == "$BUILD" ]] || die "两端构建号不同"
{
  echo "build mode: fresh derived data, full rebuild"
  echo "candidate: $CANDIDATE"
  echo "bundle build: $BUILD"
  echo "SHA: $SHA"
  echo "branch: $(git rev-parse --abbrev-ref HEAD)"
  echo "xcodebuild: $(xcodebuild -version | tr '\n' ' ')"
  echo "swift: $(swift --version 2>&1 | head -2 | tr '\n' ' ')"
  echo "xcodegen: $(xcodegen --version | tr '\n' ' ')"
  echo "macOS build: xcodebuild -project BeanPod.xcodeproj -scheme BeanPod -configuration Release -destination generic/platform=macOS CODE_SIGNING_ALLOWED=NO ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO build"
  echo "iOS build: xcodebuild -project BeanPod.xcodeproj -scheme BeanPodMobile -configuration Release -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build"
  echo "--- SwiftPM pins ---"
  sed -n '1,200p' BeanPod.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
} >"$EVIDENCE/build-provenance.txt"

ditto "$MAC_APP_BUILD" "$APP"

MAIN="$APP/Contents/MacOS/BeanPod"
CLI="$APP/Contents/Helpers/beanpod"
[[ -x "$MAIN" ]] || die "主程序不存在"
[[ -x "$CLI" ]] || die "CLI 不存在"

# ---- 1. 清理前：两种架构的动态依赖与静态符号 ----
{
  echo "# 清理前动态依赖与静态符号"
  for arch in arm64 x86_64; do
    for pair in "app:$MAIN" "cli:$CLI"; do
      name="${pair%%:*}"; bin="${pair#*:}"
      echo "## $name $arch"
      if otool -arch "$arch" -L "$bin" | grep -i "onnxruntime\|SherpaOnnx" >/dev/null; then
        die "$name $arch 仍动态依赖 ONNX/Sherpa"
      fi
      echo "dynamic deps: none"
    done
  done
  echo "## app 静态符号"
  echo "onnxruntime/Ort symbols: $(nm -a "$MAIN" | grep -c 'onnxruntime\|OrtGetApi\|OrtSession' || true)"
  echo "SherpaOnnx symbols: $(nm -a "$MAIN" | grep -c 'SherpaOnnx' || true)"
  echo "## 分人入口"
  diar_syms="$(nm -a "$MAIN" | grep -c "SherpaOnnxOfflineSpeakerDiarizationWrapper" || true)"
  echo "SherpaOnnxOfflineSpeakerDiarizationWrapper symbols: $diar_syms"
  [[ "$diar_syms" -gt 0 ]] || die "主程序中找不到分人入口定义"
  echo "## CLI 静态符号"
  echo "onnxruntime/Ort symbols: $(nm -a "$CLI" | grep -c 'onnxruntime\|OrtGetApi\|OrtSession' || true)"
  echo "SherpaOnnx symbols: $(nm -a "$CLI" | grep -c 'SherpaOnnx' || true)"
} >"$EVIDENCE/linkage-before-clean.txt" 2>&1

if [[ "$(nm -a "$MAIN" | grep -c 'onnxruntime\|OrtGetApi\|OrtSession' || true)" -eq 0 ]]; then
  die "主程序没有 ONNX 静态符号，静态链接结论不成立"
fi

# ---- 2. 校验并移除占位框架 ----
FRAMEWORKS="$APP/Contents/Frameworks"
{
  echo "# 框架检查"
  found="$(ls -1 "$FRAMEWORKS" 2>/dev/null || true)"
  echo "frameworks: ${found:-none}"
  if [[ -n "$found" ]]; then
    for fw in $found; do
      case "${fw%.framework}" in
        SherpaOnnxC|onnxruntime) ;;
        *) die "出现未知框架 ${fw}，中止打包" ;;
      esac
      bin="$FRAMEWORKS/$fw/Versions/A/${fw%.framework}"
      echo "## $fw"
      echo "binary: $(file -b "$bin")"
      echo "id: $(otool -D "$bin" | tail -1)"
      echo "real symbols: $(nm -a "$bin" 2>/dev/null | grep -c 'OrtGetApi\|SherpaOnnx' || true)"
      real_syms="$(nm -a "$bin" 2>/dev/null | grep -c 'OrtGetApi\|SherpaOnnx' || true)"
      if [[ "$real_syms" -gt 0 ]]; then
        die "$fw 含真实实现符号，不能按占位框架移除"
      fi
      echo "broken symlinks: $(find "$FRAMEWORKS/$fw" -type l ! -exec test -e {} \; -print 2>/dev/null | wc -l | tr -d ' ')"
    done
  fi
} >"$EVIDENCE/frameworks-before-remove.txt" 2>&1

for fw in "${KNOWN_PLACEHOLDER_FRAMEWORKS[@]}"; do
  [[ -d "$FRAMEWORKS/$fw.framework" ]] && rm -rf "$FRAMEWORKS/$fw.framework"
done
find "$APP" -type d -name Frameworks -empty -delete
[[ -z "$(ls -A "$FRAMEWORKS" 2>/dev/null)" ]] || die "清理后 Frameworks 目录仍有内容"

# ---- 3. 包结构检查函数（暂存与挂载卷共用） ----
verify_app() {
  local app="$1" tag="$2"
  local main="$app/Contents/MacOS/BeanPod"
  local cli="$app/Contents/Helpers/beanpod"

  local arch_main arch_cli
  arch_main="$(lipo -info "$main")"
  arch_cli="$(lipo -info "$cli")"
  [[ "$arch_main" == *"x86_64 arm64"* ]] || die "$tag 主程序不是双架构"
  [[ "$arch_cli" == *"x86_64 arm64"* ]] || die "$tag CLI 不是双架构"
  local minos
  minos="$(otool -l "$main" | grep -A3 LC_BUILD_VERSION | grep -m1 minos || true)"
  [[ "$minos" == *"minos 26.0"* ]] || die "$tag minos 不是 26.0"
  [[ "$(defaults read "$app/Contents/Info.plist" LSMinimumSystemVersion)" == "26.0" ]] \
    || die "$tag LSMinimumSystemVersion 不是 26.0"
  [[ "$(defaults read "$app/Contents/Info.plist" CFBundleIdentifier)" == "com.andyhu.beanpod" ]] \
    || die "$tag bundle id 异常"

  local links bad=0
  while IFS= read -r -d '' link; do
    links=$((links + 1))
    [[ -e "$link" ]] || { echo "BROKEN $link -> $(readlink "$link")"; bad=$((bad + 1)); }
    target="$(readlink "$link")"
    case "$target" in
      /*) echo "ABSOLUTE $link -> $target"; bad=$((bad + 1)) ;;
    esac
  done < <(find "$app" -type l -print0)
  [[ "$bad" -eq 0 ]] || die "$tag 有断链或越界符号链接"

  # 符号链接环检测：解析真实路径，若某个链接的真实父链回到自身目录即为环。
  while IFS= read -r -d '' link; do
    resolved="$(cd "$(dirname "$link")" && pwd -P)"
    [[ "$resolved" == "$(cd "$app" && pwd -P)"* || "$resolved" == "$(cd "$(dirname "$app")" && pwd -P)"* ]] \
      || die "$tag 符号链接解析到包外：$link"
  done < <(find "$app" -type l -print0)

  local avatars
  avatars="$(ls "$app/Contents/Resources"/avatar_*.png 2>/dev/null | wc -l | tr -d ' ')"
  [[ "$avatars" == "12" ]] || die "${tag} 头像数量为 ${avatars}，应为 12"
  [[ -x "$cli" ]] || die "$tag CLI 不可执行"

  printf 'arch: %s\ncli arch: %s\navatars: %s\nsymlinks: %s (broken/absolute: %s)\n' \
    "$(lipo -info "$main" | sed 's/.*are: //')" "$(lipo -info "$cli" | sed 's/.*are: //')" \
    "$avatars" "${links:-0}" "$bad" >"$EVIDENCE/structure-$tag.txt"
}

verify_app "$APP" staging

# ---- 4. 签名：先嵌套 helper，再整包 ----
codesign --force --sign - "$CLI" 2>&1 | tee "$EVIDENCE/codesign-helper.log"
codesign --force --sign - "$APP" 2>&1 | tee "$EVIDENCE/codesign-app.log"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tee "$EVIDENCE/codesign-verify-staging.txt"

spctl --assess --type execute --verbose=2 "$APP" 2>&1 | tee "$EVIDENCE/gatekeeper-staging.txt" || true

# ---- 5. DMG ----
VERSION="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"
DMG="$OUT/BeanPod-$VERSION-$CANDIDATE.dmg"
hdiutil create -volname "豆仓 $VERSION ($CANDIDATE)" -srcfolder "$STAGE" -ov -format UDZO "$DMG" \
  2>&1 | tee "$EVIDENCE/dmg-create.log"

mkdir "$MOUNT"
hdiutil attach -readonly -noverify -mountpoint "$MOUNT" "$DMG" >"$EVIDENCE/dmg-attach.log" 2>&1
MOUNTED=1
MOUNTED_APP="$MOUNT/BeanPod.app"
[[ -d "$MOUNTED_APP" ]] || die "挂载卷中找不到 BeanPod.app"
verify_app "$MOUNTED_APP" dmg
codesign --verify --deep --strict --verbose=2 "$MOUNTED_APP" 2>&1 | tee "$EVIDENCE/codesign-verify-dmg.txt"
spctl --assess --type execute --verbose=2 "$MOUNTED_APP" >"$EVIDENCE/gatekeeper-dmg.txt" 2>&1 && \
  echo "spctl exit: 0" >>"$EVIDENCE/gatekeeper-dmg.txt" || echo "spctl exit: $?" >>"$EVIDENCE/gatekeeper-dmg.txt"

{
  echo "mount: $MOUNT"
  echo "app: $MOUNTED_APP"
  echo "codesign: $(codesign --verify --deep --strict "$MOUNTED_APP" >/dev/null 2>&1 && echo 0 || echo 1)"
  echo "sha256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
} >"$EVIDENCE/dmg-mounted.txt"

# ---- 交付目录内只放交付件与证据，挂载卷先卸载 ----
hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
MOUNTED=0

# ---- 6. iOS Simulator 压缩包 ----
ZIP="$OUT/BeanPod-iOS-Simulator-$CANDIDATE.zip"
ditto -c -k --sequesterRsrc --keepParent "$IOS_APP_BUILD" "$ZIP"
unzip -tq "$ZIP" >"$EVIDENCE/ios-zip-test.txt" 2>&1

{
  echo "sha256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
  echo "ios sha256: $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
} >"$EVIDENCE/dmg-and-zip.txt"

(
  cd "$OUT"
  shasum -a 256 "$(basename "$DMG")" "$(basename "$ZIP")" >SHA256SUMS.txt
  shasum -a 256 -c --strict SHA256SUMS.txt >"$EVIDENCE/sha256sums-check.txt"
)

log "OK: $DMG"
log "OK: $ZIP"
log "暂存包保留在 ${APP}（未挂载时供本地启动验收）"
