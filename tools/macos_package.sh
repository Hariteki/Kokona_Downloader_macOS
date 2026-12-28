#!/bin/zsh
# macOS 打包：xcodegen → archive → 嵌套二进制签名 → 校验 → dist zip。
# 用法：
#   tools/macos_package.sh [--ad-hoc] [--check]   # --ad-hoc 强制 ad-hoc 签名；--check 仅做发布前置校验
#   VERSION=1.0.5 NOTARY_PROFILE=xxx tools/macos_package.sh   # 可选公证（需 notarytool 凭据）
#   DEVELOPMENT_TEAM=... CODE_SIGN_IDENTITY=<sha1或名称> tools/macos_package.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

AD_HOC=0
CHECK_ONLY=0
for a in "$@"; do
  case "$a" in
    --ad-hoc) AD_HOC=1 ;;
    --check) CHECK_ONLY=1 ;;
    *) echo "[package] 未知参数: $a" >&2; exit 2 ;;
  esac
done

VERSION="${VERSION:-1.0.5}"
DIST="$ROOT/dist/macos"
ARCHIVE="$DIST/KokonaDownloader.xcarchive"
LOG="$DIST/archive.log"
APP="$ARCHIVE/Products/Applications/KokonaDownloader.app"
STAGING="$DIST/KokonaDownloader.app"
ZIP="$DIST/KokonaDownloader-${VERSION}-macos.zip"

# 本机签名身份列表，每行 "<sha1>|<名称>"
list_identities() {
  security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]+)[[:space:]]+"(.*)"[[:space:]]*$/\1|\2/p'
}

identity_name_for() {
  list_identities | awk -F'|' -v h="$1" 'toupper($1)==toupper(h){print $2; exit}'
}

# Team ID：先取身份名里的 "(TEAMID)"，再取证书 subject 的 UID/OU
team_from_identity_name() {
  local name="$1"
  local team=""
  if [[ -z "$name" ]]; then
    printf ''
    return 0
  fi
  team="$(printf '%s' "$name" | sed -nE 's/.*\(([A-Z0-9]{10})\).*/\1/p' | head -1)"
  if [[ -z "$team" ]]; then
    local subj
    subj="$(security find-certificate -c "$name" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || true)"
    team="$(printf '%s' "$subj" | sed -nE 's/.*UID=([A-Z0-9]+).*/\1/p' | head -1)"
    if [[ -z "$team" ]]; then
      team="$(printf '%s' "$subj" | sed -nE 's/.*OU=([A-Z0-9]+).*/\1/p' | head -1)"
    fi
  fi
  printf '%s' "$team"
}

# 随包 aria2 的嵌套二进制，按签名顺序输出：动态库 → ossl 模块 → 可执行文件
nested_targets_for_aria2_dir() {
  local base="$1"
  setopt local_options null_glob
  local f
  for f in "$base/lib/"*.dylib; do print -r -- "$f"; done
  for f in "$base/lib/ossl-modules/"*.dylib; do print -r -- "$f"; done
  print -r -- "$base/aria2c"
}

IDENTITY="${CODE_SIGN_IDENTITY:-}"
IDENTITY_NAME=""
TEAM="${DEVELOPMENT_TEAM:-}"

if [[ "$AD_HOC" == "1" || "$IDENTITY" == "-" ]]; then
  AD_HOC=1
  IDENTITY="-"
  IDENTITY_NAME="ad-hoc"
  TEAM=""
elif [[ -n "$IDENTITY" ]]; then
  RESOLVED_NAME="$(identity_name_for "$IDENTITY")"
  if [[ -n "$RESOLVED_NAME" ]]; then
    IDENTITY_NAME="$RESOLVED_NAME"
  else
    IDENTITY_NAME="$IDENTITY"
  fi
else
  PATTERN='Developer ID Application|Apple Development'
  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    PATTERN='Developer ID Application'
  fi
  LINE="$(list_identities | grep -E "$PATTERN" | head -1 || true)"
  if [[ -n "$LINE" ]]; then
    IDENTITY="$(printf '%s' "$LINE" | awk -F'|' '{print $1}')"
    IDENTITY_NAME="$(printf '%s' "$LINE" | awk -F'|' '{print $2}')"
  else
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
      echo "[package] 未找到 Developer ID Application 证书（公证要求）"
    else
      echo "[package] 未找到可用的代码签名证书，退回 ad-hoc 签名"
    fi
    AD_HOC=1
    IDENTITY="-"
    IDENTITY_NAME="ad-hoc"
    TEAM=""
  fi
fi

if [[ "$IDENTITY" != "-" && -z "$TEAM" ]]; then
  TEAM="$(team_from_identity_name "$IDENTITY_NAME")"
fi
if [[ "$IDENTITY" != "-" && -z "$TEAM" ]]; then
  echo "[package] 使用签名身份 $IDENTITY_NAME 但未解析到 DEVELOPMENT_TEAM，请显式设置 DEVELOPMENT_TEAM" >&2
  exit 1
fi

if [[ "$IDENTITY" == "-" ]]; then
  TIMESTAMP_FLAG="--timestamp=none"
  SIGN_FLAGS_DESC="无需 --options runtime / --timestamp（ad-hoc）"
else
  TIMESTAMP_FLAG="--timestamp"
  SIGN_FLAGS_DESC="--options runtime --timestamp"
fi

require_notary_identity() {
  [[ -n "${NOTARY_PROFILE:-}" ]] || return 0
  if [[ "$IDENTITY" == "-" ]]; then
    echo "[package] 公证需要 Developer ID Application 签名身份，当前为 ad-hoc（IDENTITY=-）" >&2
    return 1
  fi
  if [[ "$IDENTITY_NAME" != *"Developer ID Application"* ]]; then
    echo "[package] 公证需要 Developer ID Application 签名身份，当前为: $IDENTITY_NAME" >&2
    return 1
  fi
  return 0
}
require_notary_identity || exit 1

APP_MIN_MACOS="13.0"
check_aria2_macho() {
  local bin="$1"
  if [[ ! -f "$bin" ]]; then
    echo "[package] 缺少随包二进制: $bin" >&2
    return 1
  fi
  local archs
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  if [[ "$archs" != *arm64* ]]; then
    echo "[package] $bin 不是 arm64 架构: ${archs:-<无法读取>}" >&2
    return 1
  fi
  local minos
  minos="$(otool -l "$bin" | awk '/LC_BUILD_VERSION/{found=1} found && /minos/{print $2; exit}')"
  if [[ -z "$minos" ]]; then
    echo "[package] 无法读取 $bin 的 LC_BUILD_VERSION minos" >&2
    return 1
  fi
  if ! awk -v m="$minos" -v max="$APP_MIN_MACOS" 'BEGIN{exit !(m <= max)}'; then
    echo "[package] $bin 最低系统版本为 macOS $minos，高于声明的 macOS $APP_MIN_MACOS" >&2
    return 1
  fi
}

# 实际运行随包 aria2c 校验版本：清空 DYLD_* 确保加载随包 dylib，指定 OPENSSL_MODULES，LANG=C 输出英文版本行
check_aria2_runtime() {
  local bin="$1"
  local dir modules out_file exit_code first
  dir="$(cd "$(dirname "$bin")" && pwd)"
  modules="$dir/lib/ossl-modules"
  if [[ ! -x "$bin" ]]; then
    echo "[package] 随包 aria2c 不可执行: $bin" >&2
    return 1
  fi
  if [[ ! -d "$modules" ]]; then
    echo "[package] 随包 aria2c 缺少 ossl-modules 目录: $modules" >&2
    return 1
  fi
  out_file="$(mktemp "${TMPDIR:-/tmp}/kokona-aria2-version.XXXXXX")"
  exit_code=0
  env -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
    OPENSSL_MODULES="$modules" LANG=C LC_ALL=C "$bin" --version > "$out_file" 2>&1 || exit_code=$?
  if [[ "$exit_code" != "0" ]]; then
    echo "[package] 随包 aria2c 实际运行失败（exit=$exit_code）: $bin" >&2
    head -20 "$out_file" >&2
    rm -f "$out_file"
    return 1
  fi
  first="$(head -1 "$out_file")"
  rm -f "$out_file"
  if [[ "$first" != *"aria2 version 1.37.0"* ]]; then
    echo "[package] 随包 aria2c 版本不符: $first（期望 aria2 version 1.37.0）" >&2
    return 1
  fi
  echo "[package] 随包 aria2c 运行校验通过: $first（$bin）"
}

# 打包前置检查：运行扩展测试
check_extension_tests() {
  local out_file exit_code
  out_file="$(mktemp "${TMPDIR:-/tmp}/kokona-ext-test.XXXXXX")"
  exit_code=0
  (cd "$ROOT/extension-v2" && node --test) > "$out_file" 2>&1 || exit_code=$?
  if [[ "$exit_code" != "0" ]]; then
    echo "[package] extension-v2 node --test 失败（exit=$exit_code），日志末尾：" >&2
    tail -30 "$out_file" >&2
    rm -f "$out_file"
    return 1
  fi
  rm -f "$out_file"
  echo "[package] extension-v2 node --test 通过"
}

if [[ "$CHECK_ONLY" == "1" ]]; then
  echo "[package] --check 发布前置校验（不打包、不联网）"
  echo "[check] identity:      $IDENTITY"
  echo "[check] 身份名:        $IDENTITY_NAME"
  echo "[check] team:          ${TEAM:-<无>}"
  echo "[check] timestamp 标志: $TIMESTAMP_FLAG"
  echo "[check] 公证 profile:   ${NOTARY_PROFILE:-<未设置，跳过公证>}"
  FAILED=0

  if grep -qE '^[[:space:]]*ENABLE_HARDENED_RUNTIME:[[:space:]]*YES' "$ROOT/App/project.yml" 2>/dev/null; then
    echo "[check] hardened runtime: YES（App/project.yml）"
  else
    echo "[check] hardened runtime: 未开启，App/project.yml 需要 ENABLE_HARDENED_RUNTIME: YES" >&2
    FAILED=1
  fi

  if [[ -x "$ROOT/vendor/aria2/aria2c" ]]; then
    echo "[check] 随包二进制: vendor/aria2/aria2c 存在"
    ARIA_OK=1
    check_aria2_macho "$ROOT/vendor/aria2/aria2c" || ARIA_OK=0
    for f in "$ROOT/vendor/aria2/lib/"*.dylib "$ROOT/vendor/aria2/lib/ossl-modules/"*.dylib; do
      check_aria2_macho "$f" || ARIA_OK=0
    done
    check_aria2_runtime "$ROOT/vendor/aria2/aria2c" || ARIA_OK=0
    if [[ "$ARIA_OK" == "1" ]]; then
      echo "[check] 随包 aria2 架构/minos/运行校验通过"
    else
      FAILED=1
    fi
  else
    echo "[check] 缺少随包二进制: vendor/aria2/aria2c" >&2
    FAILED=1
  fi

  if command -v node >/dev/null 2>&1; then
    echo "[check] node:          $(command -v node) ($(node --version 2>/dev/null || echo '版本未知'))"
    check_extension_tests || FAILED=1
  else
    echo "[check] 缺少必需依赖: node（扩展打包需要，请先安装 Node.js）" >&2
    FAILED=1
  fi

  if command -v xcodegen >/dev/null 2>&1; then
    echo "[check] xcodegen:      $(command -v xcodegen)"
  else
    echo "[check] 缺少必需依赖: xcodegen（生成 Xcode 工程需要）" >&2
    FAILED=1
  fi

  echo "[check] 嵌套二进制签名（按序 codesign --force --sign $IDENTITY；$SIGN_FLAGS_DESC）："
  INDEX=0
  while IFS= read -r f; do
    INDEX=$((INDEX + 1))
    echo "[check]   $INDEX) ${f#$ROOT/}"
  done < <(nested_targets_for_aria2_dir "$ROOT/vendor/aria2")
  echo "[check] 随后对 app 本身 codesign --force --sign $IDENTITY（$SIGN_FLAGS_DESC），再 codesign --verify --deep --strict"

  if [[ "$FAILED" != "0" ]]; then
    echo "[check] 校验未通过" >&2
    exit 1
  fi
  echo "[check] 全部通过"
  exit 0
fi

mkdir -p "$DIST"
rm -rf "$ARCHIVE" "$STAGING" "$APP" "$ZIP" "$ZIP.sha256"

if [[ ! -x "$ROOT/vendor/aria2/aria2c" ]]; then
  echo "[package] 缺少 vendor/aria2/aria2c" >&2
  exit 1
fi
check_aria2_macho "$ROOT/vendor/aria2/aria2c"
for f in "$ROOT/vendor/aria2/lib/"*.dylib "$ROOT/vendor/aria2/lib/ossl-modules/"*.dylib; do
  check_aria2_macho "$f"
done
if ! check_aria2_runtime "$ROOT/vendor/aria2/aria2c"; then
  echo "[package] vendor/aria2/aria2c 运行校验未通过" >&2
  exit 1
fi

if ! command -v node >/dev/null 2>&1; then
  echo "[package] 未找到 node（扩展打包必需依赖），请先安装 Node.js" >&2
  exit 1
fi
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "[package] 未找到 xcodegen，请先安装: brew install xcodegen" >&2
  exit 1
fi
check_extension_tests || exit 1
(cd "$ROOT/App" && xcodegen generate >/dev/null)

echo "[package] xcodebuild archive（identity=${IDENTITY_NAME} team=${TEAM:-adhoc} version=${VERSION} timestamp=${TIMESTAMP_FLAG}）..."
if ! /usr/bin/xcodebuild \
  -project "$ROOT/App/KokonaDownloader.xcodeproj" \
  -scheme KokonaDownloader \
  -configuration Release \
  -archivePath "$ARCHIVE" \
  archive \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  OTHER_CODE_SIGN_FLAGS="$TIMESTAMP_FLAG" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$VERSION" \
  > "$LOG" 2>&1; then
  echo "[package] archive 失败，日志末尾：" >&2
  tail -80 "$LOG" >&2
  exit 1
fi

if [[ ! -d "$APP" ]]; then
  echo "[package] archive 未产出 app: $APP" >&2
  tail -60 "$LOG" >&2
  exit 1
fi

codesign_nested_and_app() {
  local app="$1"
  local -a args
  if [[ "$IDENTITY" == "-" ]]; then
    args=(--force --sign -)
  else
    args=(--force --sign "$IDENTITY" --options runtime --timestamp)
  fi
  local -a targets
  targets=("${(@f)$(nested_targets_for_aria2_dir "$app/Contents/Resources/aria2")}")
  local t
  for t in "${targets[@]}"; do
    echo "[package] codesign ${t#$app/}"
    codesign "${args[@]}" "$t"
  done
  echo "[package] codesign $(basename "$app")"
  codesign "${args[@]}" "$app"
}
echo "[package] 签名嵌套二进制与 app（identity=${IDENTITY_NAME} $SIGN_FLAGS_DESC）..."
codesign_nested_and_app "$APP"

codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -3
if [[ ! -x "$APP/Contents/Resources/aria2/aria2c" ]]; then
  echo "[package] app 内缺少 aria2c" >&2
  exit 1
fi
check_aria2_macho "$APP/Contents/Resources/aria2/aria2c"
for f in "$APP/Contents/Resources/aria2/lib/"*.dylib "$APP/Contents/Resources/aria2/lib/ossl-modules/"*.dylib; do
  check_aria2_macho "$f"
done
if ! check_aria2_runtime "$APP/Contents/Resources/aria2/aria2c"; then
  echo "[package] app 内随包 aria2c 运行校验未通过" >&2
  exit 1
fi
for f in COPYING README.md LICENSE.OpenSSL; do
  [[ -f "$APP/Contents/Resources/aria2/$f" ]] || { echo "[package] app 内缺少 aria2/$f" >&2; exit 1; }
done
if [[ ! -f "$APP/Contents/Resources/AppIcon.icns" ]]; then
  echo "[package] app 内缺少 AppIcon.icns" >&2
  exit 1
fi
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier|Authority|Signature|Format|flags|Runtime" | head -10

ditto "$APP" "$STAGING"
ditto -c -k --sequesterRsrc --keepParent "$STAGING" "$ZIP"
# 校验文件用相对文件名，避免写入构建机绝对路径
(cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "[package] 提交 Apple 公证（profile=$NOTARY_PROFILE）..."
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$STAGING"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$STAGING" "$ZIP"
  (cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
else
  echo "[package] 未设置 NOTARY_PROFILE，跳过公证/装订（若仅本地开发签名属预期；正式分发需 Developer ID Application + 公证）"
fi

EXT_MANIFEST="$ROOT/extension-v2/manifest.json"
if [[ ! -f "$EXT_MANIFEST" ]]; then
  echo "[package] 缺少扩展 manifest: $EXT_MANIFEST" >&2
  exit 1
fi
EXT_VERSION="$(node -e 'const m=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")); if(!m.version) process.exit(1); process.stdout.write(String(m.version));' "$EXT_MANIFEST" 2>/dev/null || true)"
if [[ -z "$EXT_VERSION" ]]; then
  echo "[package] 无法解析扩展版本: $EXT_MANIFEST" >&2
  exit 1
fi
clean_old_extension_artifacts() {
  setopt local_options null_glob
  local f
  for f in "$ROOT/dist"/kokona-extension-v2-*.zip \
           "$ROOT/dist"/kokona-extension-v2-*.sha256; do
    echo "[package] 清理旧扩展产物: $f"
    rm -f "$f"
  done
}
clean_old_extension_artifacts
if ! node "$ROOT/tools/pack_extension.mjs"; then
  echo "[package] 扩展打包失败: tools/pack_extension.mjs" >&2
  exit 1
fi
EXT_ZIP="$ROOT/dist/kokona-extension-v2-${EXT_VERSION}.zip"
if [[ ! -f "$EXT_ZIP" ]]; then
  echo "[package] 扩展打包未生成预期产物: $EXT_ZIP" >&2
  exit 1
fi
if ! ZIP_VERSION="$(unzip -p "$EXT_ZIP" manifest.json 2>/dev/null | node -e 'let s="";process.stdin.setEncoding("utf8");process.stdin.on("data",d=>s+=d);process.stdin.on("end",()=>{try{const m=JSON.parse(s);if(!m.version)process.exit(1);process.stdout.write(String(m.version));}catch(e){process.exit(1);}});' 2>/dev/null)"; then
  echo "[package] 无法读取扩展包内 manifest.json 的 version: $EXT_ZIP" >&2
  exit 1
fi
if [[ "$ZIP_VERSION" != "$EXT_VERSION" ]]; then
  echo "[package] 扩展包 manifest 版本不一致: zip=$ZIP_VERSION, extension-v2/manifest.json=$EXT_VERSION" >&2
  exit 1
fi
EXT_SHA256="$(shasum -a 256 "$EXT_ZIP" | awk '{print $1}')"
echo "[package] 扩展包: $EXT_ZIP"
echo "[package] 扩展包版本: $EXT_VERSION（与 extension-v2/manifest.json 一致）"
echo "[package] 扩展包 sha256: $EXT_SHA256"

echo ""
echo "[package] 完成："
echo "  app:    $STAGING"
echo "  zip:    $ZIP"
echo "  归档:   $ARCHIVE"
echo "  sha256: $(cat "$ZIP.sha256")"
