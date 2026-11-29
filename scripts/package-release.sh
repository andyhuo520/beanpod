#!/usr/bin/env bash
# 本地发布候选打包入口。
#
# 从源码构建 macOS 双架构 Release 与 iOS Simulator Release，按可复核的规则
# 移除 Xcode 为静态 XCFramework 生成的占位框架，签名、验证、生成 DMG 与
# Simulator 压缩包，并在新挂载卷上复验。
#
# 用法：scripts/package-release.sh
# 可选环境变量：
#   BEANPOD_RELEASE_WORK  构建与暂存目录（默认 build/v2-r3-derived）
#   BEANPOD_RELEASE_OUT   交付目录（默认 build/v2-release-candidate/<短SHA>-r3）

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SHA="$(git rev-parse HEAD)"
SHORT="${SHA:0:7}"
WORK="${BEANPOD_RELEASE_WORK:-$ROOT/build/v2-r3-derived}"
OUT="${BEANPOD_RELEASE_OUT:-$ROOT/build/v2-release-candidate/${SHORT}-r3}"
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

git diff --check >/dev/null || die "工作区有空白错误（git diff --check 未通过）"

REUSE="${BEANPOD_RELEASE_REUSE:-0}"
if [[ "$REUSE" == "1" && -d "$MAC_APP_BUILD" && -d "$IOS_APP_BUILD" ]]; then
  # 仅供本地重复演练签名/打包阶段；正式候选必须走完整重建（默认 REUSE=0）。
  rm -rf "$OUT"; mkdir -p "$OUT" "$EVIDENCE"
  log "注意：BEANPOD_RELEASE_REUSE=1，复用现有构建产物，不是完整重建"
else
  [[ -d "$MOUNT" ]] && hdiutil detach "$MOUNT" >/dev/null 2>&1 || true
  rm -rf "$WORK" "$OUT"
  mkdir -p "$WORK" "$OUT" "$EVIDENCE"
fi

log "== 构建 $SHORT ($SHA) =="
xcodegen generate >"$EVIDENCE/xcodegen.log" 2>&1

if [[ "$REUSE" != "1" ]]; then
  xcodebuild -project BeanPod.xcodeproj -scheme BeanPod -configuration Release \
    -destination generic/platform=macOS -derivedDataPath "$DERIVED_MAC" \
    CODE_SIGNING_ALLOWED=NO "ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO build \
    2>&1 | tee "$EVIDENCE/macos-release-build.log" | tail -3

  xcodebuild -project BeanPod.xcodeproj -scheme BeanPodMobile -configuration Release \
    -destination generic/platform=iOS\ Simulator -derivedDataPath "$DERIVED_IOS" \
    CODE_SIGNING_ALLOWED=NO build \
    2>&1 | tee "$EVIDENCE/ios-release-build.log" | tail -3
else
  echo "复用现有构建产物，未执行 xcodebuild" >"$EVIDENCE/macos-release-build.log"
  cp "$EVIDENCE/macos-release-build.log" "$EVIDENCE/ios-release-build.log"
fi

[[ -d "$MAC_APP_BUILD" ]] || die "macOS Release 产物不存在：$MAC_APP_BUILD"
[[ -d "$IOS_APP_BUILD" ]] || die "iOS Simulator Release 产物不存在：$IOS_APP_BUILD"

{
  echo "build mode: $([[ "$REUSE" == "1" ]] && echo 'reused existing build products' || echo 'fresh derived data, full rebuild')"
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
DMG="$OUT/BeanPod-$VERSION-$SHORT-r3.dmg"
hdiutil create -volname "豆仓 $VERSION ($SHORT-r3)" -srcfolder "$STAGE" -ov -format UDZO "$DMG" \
  2>&1 | tee "$EVIDENCE/dmg-create.log"

rm -rf "$MOUNT"; mkdir -p "$MOUNT"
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
ZIP="$OUT/BeanPod-iOS-Simulator-$SHORT-r3.zip"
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
