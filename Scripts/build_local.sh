#!/usr/bin/env bash
# 本地 Mac 编译 + 打包 + 上传 Release（省 Actions 额度 / 不依赖云端构建）
#
# 用法：
#   bash Scripts/build_local.sh                # 编译当前最新 tag 版本，产物在 dist/
#   bash Scripts/build_local.sh --upload       # 编译并上传到 GitHub Release
#   bash Scripts/build_local.sh 1.6.4 --upload # 指定版本号
#
# 前置要求：
#   - 完整 Xcode（App Store 安装，xcodebuild -version 可用；仅 CommandLineTools 不行）
#   - xcodegen（brew install xcodegen）
#   - gh 已登录（上传 Release 时需要）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

UPLOAD=0
VERSION=""
for arg in "$@"; do
  case "$arg" in
    --upload) UPLOAD=1 ;;
    -*) echo "未知参数: $arg" >&2; exit 2 ;;
    *) VERSION="$arg" ;;
  esac
done
if [ -z "$VERSION" ]; then
  VERSION="$(git describe --tags --abbrev=0 | sed 's/^v//')"
fi
TAG="v${VERSION}"
UPSTREAM="${UPSTREAM:-ampm801031-ux/ninebot-tft-miui-firmware}"

echo "==> 版本: ${VERSION} (tag ${TAG})"

echo "==> 检查工具链"
if ! xcodebuild -version >/dev/null 2>&1; then
  echo "需要完整 Xcode（当前只有 CommandLineTools）：请从 App Store 安装 Xcode，并执行 sudo xcode-select -s /Applications/Xcode.app" >&2
  exit 1
fi
xcodebuild -version | head -2
command -v xcodegen >/dev/null 2>&1 || { echo "缺少 xcodegen：brew install xcodegen" >&2; exit 1; }

echo "==> 从上游 Release 拉取内置固件 / 主题资源"
mkdir -p App/Resources
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
if [ -n "${LOCAL_APK:-}" ] && [ -f "$LOCAL_APK" ]; then
  cp "$LOCAL_APK" "$tmpdir/miosflasher_${TAG}.apk"
else
  curl -fsSL -o "$tmpdir/miosflasher_${TAG}.apk" \
    "https://github.com/${UPSTREAM}/releases/download/${TAG}/miosflasher_${TAG}.apk"
fi
unzip -j -o "$tmpdir/miosflasher_${TAG}.apk" 'assets/*' -d App/Resources >/dev/null

echo "==> 校验资源 SHA-256（与 .github/workflows/build-ipa.yml 中的清单一致）"
python3 - <<'PY'
import hashlib, io, re, sys
s = io.open('.github/workflows/build-ipa.yml', encoding='utf-8').read()
m = re.search(r"cat > /tmp/asset\.sha256 <<'SUMS'\n(.*?)\n\s*SUMS", s, flags=re.S)
if not m:
    sys.exit("workflow 中找不到资产哈希清单")
ok = True
for line in m.group(1).splitlines():
    line = line.strip()
    if not line:
        continue
    sha, path = line.split(None, 1)
    path = path.strip()
    try:
        actual = hashlib.sha256(open(path, 'rb').read()).hexdigest()
    except FileNotFoundError:
        print(f"MISSING {path}"); ok = False; continue
    if actual != sha:
        print(f"MISMATCH {path}\n  expect {sha}\n  actual {actual}"); ok = False
    else:
        print(f"OK {path}")
sys.exit(0 if ok else 1)
PY

echo "==> 生成 Xcode 工程"
xcodegen generate

echo "==> 编译 (Release, arm64, unsigned)"
rm -rf build
xcodebuild \
  -project MiOSFlasher.xcodeproj \
  -scheme MiOSFlasher \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  DEVELOPMENT_TEAM="" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  build | tail -5

APP_PATH="$(find build/Build/Products/Release-iphoneos -maxdepth 1 -name '*.app' -type d | head -n1)"
[ -n "$APP_PATH" ] || { echo "找不到编译产物 .app" >&2; exit 1; }
echo "APP_PATH=$APP_PATH"

echo "==> 打包 IPA 到 dist/"
rm -rf dist && mkdir -p dist
work="$tmpdir/pkg"

# 1) unsigned
mkdir -p "$work/unsigned/Payload"
cp -R "$APP_PATH" "$work/unsigned/Payload/"
( cd "$work/unsigned" && zip -X -qry "$ROOT/dist/MiOSFlasher-${VERSION}-unsigned.ipa" Payload )

# 2) ad-hoc
mkdir -p "$work/adhoc/Payload"
cp -R "$APP_PATH" "$work/adhoc/Payload/"
codesign --force --sign - --deep --timestamp=none "$work/adhoc/Payload/MiOSFlasher.app"
( cd "$work/adhoc" && zip -X -qry "$ROOT/dist/MiOSFlasher-${VERSION}-adhoc.ipa" Payload )

# 3) ad-hoc + HotspotConfiguration entitlement
mkdir -p "$work/hotspot/Payload"
cp -R "$APP_PATH" "$work/hotspot/Payload/"
codesign --force --sign - --deep --timestamp=none \
  --entitlements Support/MiOSFlasher.entitlements "$work/hotspot/Payload/MiOSFlasher.app"
( cd "$work/hotspot" && zip -X -qry "$ROOT/dist/MiOSFlasher-${VERSION}-adhoc-hotspot.ipa" Payload )

ls -lh dist/
for f in dist/*.ipa; do
  if unzip -l "$f" | grep -q '__MACOSX'; then echo "ERROR: $f 含 __MACOSX" >&2; exit 1; fi
done
unzip -l "dist/MiOSFlasher-${VERSION}-adhoc.ipa" | grep -q '_CodeSignature/CodeResources' || { echo "ERROR: adhoc 包缺 CodeResources" >&2; exit 1; }

if [ "$UPLOAD" = "1" ]; then
  echo "==> 上传到 GitHub Release ${TAG}"
  if gh release view "$TAG" >/dev/null 2>&1; then
    gh release upload "$TAG" dist/*.ipa --clobber
  else
    gh release create "$TAG" dist/*.ipa --title "$TAG" --notes "本地编译发布（$(date '+%Y-%m-%d %H:%M')）"
  fi
  gh release view "$TAG" --json url,assets --jq '{url, assets:[.assets[]|{name,size}]}'
else
  echo "==> 完成。上传请加 --upload，或手动：gh release upload ${TAG} dist/*.ipa --clobber"
fi
