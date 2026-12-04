#!/bin/bash
# Builds MacTools.app from source with Apple's Swift compiler (Xcode or the free Command Line Tools).
#
#   ./build.sh               build only if the source changed
#   ./build.sh --force       always rebuild
#   ./build.sh --install     also copy the app to /Applications (or ~/Applications)
#   ./build.sh --dest PATH   copy the finished app to PATH (used by the in-app updater)
#   ./build.sh --no-quit     don't quit a running copy of MacTools (used by the in-app updater)
#   ./build.sh --lite        build MacToolsLite.app instead: diagnostic tools only, universal, portable
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$(pwd)"
APP_NAME="MacTools"
BUNDLE_ID="com.mactools.toolbox"
MIN_MACOS="13.0"
BUILD_DIR="$ROOT/build.noindex"  # .noindex: keeps Spotlight/Launchpad from listing a second MacTools
APP="$BUILD_DIR/$APP_NAME.app"
STAMP="$BUILD_DIR/.build-hash"
CERT_NAME="MacTools Local Code Signing"

FORCE=0
INSTALL=0
NO_QUIT=0
DEST=""
LITE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--force) FORCE=1 ;;
    -i|--install) INSTALL=1 ;;
    --no-quit) NO_QUIT=1 ;;
    --lite) LITE=1 ;;
    --dest)
      shift
      DEST="${1:-}"
      [[ -n "$DEST" ]] || { echo "--dest needs a path"; exit 1; }
      ;;
    -h|--help)
      sed -n '2,10p' build.sh
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
  shift
done

if [[ $LITE -eq 1 ]]; then
  # MacTools Lite runs from a USB stick, so it is never installed.
  [[ $INSTALL -eq 0 ]] || { echo "--lite can't be combined with --install (use Scripts/make-usb.sh)"; exit 1; }
  APP_NAME="MacToolsLite"
  BUNDLE_ID="com.mactools.lite"
  APP="$BUILD_DIR/$APP_NAME.app"
  STAMP="$BUILD_DIR/.build-hash-lite"
fi

quit_running_app() {
  [[ $NO_QUIT -eq 1 ]] && return 0
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
}

# Copies the built app over another app bundle (keeps the code signature intact).
copy_app_to() {
  local target="$1"
  [[ "$target" == "$APP" ]] && return 0
  mkdir -p "$(dirname "$target")"
  rm -rf "$target.new"
  ditto "$APP" "$target.new"
  rm -rf "$target"
  mv "$target.new" "$target"
}

install_app() {
  local dest="/Applications"
  if [[ ! -w "$dest" ]]; then
    dest="$HOME/Applications"
    mkdir -p "$dest"
  fi
  # Already installed and identical: don't quit a running MacTools for nothing.
  if cmp -s "$APP/Contents/MacOS/$APP_NAME" "$dest/$APP_NAME.app/Contents/MacOS/$APP_NAME" &&
     cmp -s "$APP/Contents/Info.plist" "$dest/$APP_NAME.app/Contents/Info.plist"; then
    echo "📦 $dest/$APP_NAME.app is up to date."
    return 0
  fi
  quit_running_app
  copy_app_to "$dest/$APP_NAME.app"
  echo "📦 Installed to $dest/$APP_NAME.app"
}

# Prints the code-signing "designated requirement" (what macOS uses to remember permissions).
requirement_of() {
  [[ -d "$1" ]] || return 0
  codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p' || true
}

# Creates a self-signed code-signing certificate once, so every build has the same identity
# and macOS keeps the permissions you granted across updates.
ensure_signing_identity() {
  [[ "${MACTOOLS_ADHOC:-0}" == "1" ]] && return 1
  if security find-identity -p codesigning 2>/dev/null | grep -q "\"$CERT_NAME\""; then
    return 0
  fi
  echo "🔏 Creating a local code-signing certificate (one time only)…"
  local tmp
  tmp="$(mktemp -d)"
  cat > "$tmp/cert.cnf" <<CONF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $CERT_NAME
[ ext ]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF
  if /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.cnf" \
        -keyout "$tmp/key.pem" -out "$tmp/cert.pem" >/dev/null 2>&1 &&
     /usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$CERT_NAME" \
        -out "$tmp/cert.p12" -passout pass:mactools >/dev/null 2>&1 &&
     security import "$tmp/cert.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P mactools \
        -T /usr/bin/codesign >/dev/null 2>&1; then
    rm -rf "$tmp"
    echo "   If macOS asks whether codesign may use the key, click “Always Allow”."
    return 0
  fi
  rm -rf "$tmp"
  echo "   (Couldn't create the certificate – using a basic signature instead.)"
  return 1
}

# 1. Check for macOS and a Swift compiler -------------------------------------------------
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "❌ MacTools can only be built on macOS."
  exit 1
fi

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "❌ Apple's Swift compiler isn't installed yet."
  echo "   Opening the installer for the free Xcode Command Line Tools…"
  xcode-select --install >/dev/null 2>&1 || true
  echo "   Click “Install”, wait for it to finish, then run MacTools again."
  exit 2
fi
SWIFTC="$(xcrun --find swiftc)"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

# 2. Work out whether anything changed ----------------------------------------------------
SOURCES=()
while IFS= read -r file; do
  SOURCES+=("$file")
done < <(find Sources -name '*.swift' | sort)

if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "❌ No Swift sources found in $ROOT/Sources"
  exit 1
fi

HASH="$( { cat "${SOURCES[@]}" Resources/Info.plist Scripts/make_icon.swift build.sh Lite/Tools/mac-report.sh; cat VERSION 2>/dev/null || true; uname -m; echo "lite=$LITE"; "$SWIFTC" --version 2>&1; } | shasum -a 256 | cut -d' ' -f1)"

if [[ $FORCE -eq 0 && -x "$APP/Contents/MacOS/$APP_NAME" && -f "$STAMP" && "$(cat "$STAMP")" == "$HASH" ]]; then
  echo "✅ $APP_NAME is up to date."
  if [[ -n "$DEST" ]]; then copy_app_to "$DEST"; fi
  if [[ $INSTALL -eq 1 ]]; then install_app; fi
  exit 0
fi

TARGET="${DEST:-$APP}"
OLD_REQ="$(requirement_of "$TARGET")"

# Version information shown in the app and used by the updater.
REPO="$(grep -E '^REPO=' update.conf 2>/dev/null | head -1 | cut -d= -f2- || true)"
BRANCH="$(grep -E '^BRANCH=' update.conf 2>/dev/null | head -1 | cut -d= -f2- || true)"
COMMIT="${MACTOOLS_COMMIT:-}"
# The version number in VERSION: +0.1 for a small update, the next whole number for a full one.
VERSION="$(tr -d '[:space:]' < VERSION 2>/dev/null || true)"
[[ -n "$VERSION" ]] || VERSION="0.0"
SOURCE_KIND="folder"
if [[ -d "$ROOT/.git" ]] && command -v git >/dev/null 2>&1; then
  SOURCE_KIND="git"
  COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo "$COMMIT")"
fi

# 3. Compile ------------------------------------------------------------------------------
ARCH="$(uname -m)"
mkdir -p "$BUILD_DIR"
TMP_BIN="$BUILD_DIR/$APP_NAME.bin"
if [[ $LITE -eq 1 ]]; then
  # Universal (Apple silicon + Intel) so the stick works on any Mac; LITE hides the other tools and services.
  echo "🔨 Building MacTools Lite $VERSION for arm64 + x86_64 (${#SOURCES[@]} files). This takes a few minutes…"
  for arch in arm64 x86_64; do
    "$SWIFTC" -O -swift-version 5 -parse-as-library -D LITE \
      -sdk "$SDK" -target "$arch-apple-macos$MIN_MACOS" \
      -module-name MacTools \
      -o "$TMP_BIN.$arch" "${SOURCES[@]}"
  done
  lipo -create -output "$TMP_BIN" "$TMP_BIN.arm64" "$TMP_BIN.x86_64"
  rm -f "$TMP_BIN.arm64" "$TMP_BIN.x86_64"
else
# Apple Intelligence (School To-Do) needs the macOS 26 SDK. Weak-link it so MacTools still opens on older macOS.
AI_FLAGS=()
if [[ -d "$SDK/System/Library/Frameworks/FoundationModels.framework" ]]; then
  AI_FLAGS=(-Xfrontend -disable-autolink-framework -Xfrontend FoundationModels
            -Xlinker -weak_framework -Xlinker FoundationModels)
fi
echo "🔨 Building MacTools $VERSION for $ARCH (${#SOURCES[@]} files). This takes a minute or two…"
"$SWIFTC" -O -swift-version 5 -parse-as-library \
  -sdk "$SDK" -target "$ARCH-apple-macos$MIN_MACOS" \
  -module-name "$APP_NAME" \
  ${AI_FLAGS[@]+"${AI_FLAGS[@]}"} \
  -o "$TMP_BIN" "${SOURCES[@]}"
fi

# 4. Assemble the .app bundle -------------------------------------------------------------
quit_running_app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
mv "$TMP_BIN" "$APP/Contents/MacOS/$APP_NAME"
cp Resources/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

PLIST="$APP/Contents/Info.plist"
plutil -replace MTSourceDir -string "$ROOT" "$PLIST"
plutil -replace MTSourceKind -string "$SOURCE_KIND" "$PLIST"
plutil -replace MTCommit -string "$COMMIT" "$PLIST"
plutil -replace MTRepo -string "$REPO" "$PLIST"
plutil -replace MTBranch -string "$BRANCH" "$PLIST"
plutil -replace MTBuildDate -string "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$PLIST"
plutil -replace MTVersion -string "$VERSION" "$PLIST"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
if [[ $LITE -eq 1 ]]; then
  for key in CFBundleExecutable CFBundleName; do plutil -replace $key -string "$APP_NAME" "$PLIST"; done
  plutil -replace CFBundleDisplayName -string "MacTools Lite" "$PLIST"
  plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
  plutil -replace MTSourceDir -string "" "$PLIST"  # don't carry this Mac's folder path onto the stick
  cp Lite/Tools/mac-report.sh "$APP/Contents/Resources/"
fi

# App icon (optional – the build still succeeds if this step fails)
make_icon() {
  local work="$BUILD_DIR/icon-work"
  rm -rf "$work"
  mkdir -p "$work/AppIcon.iconset"
  "$SWIFTC" -O -sdk "$SDK" -target "$ARCH-apple-macos$MIN_MACOS" Scripts/make_icon.swift -o "$work/make_icon" >/dev/null 2>&1 || return 1
  "$work/make_icon" "$work/icon_1024.png" || return 1
  local s
  for s in 16 32 128 256 512; do
    sips -z $s $s "$work/icon_1024.png" --out "$work/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null 2>&1 || return 1
    sips -z $((s * 2)) $((s * 2)) "$work/icon_1024.png" --out "$work/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null 2>&1 || return 1
  done
  iconutil -c icns "$work/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns" || return 1
  rm -rf "$work"
}
make_icon || echo "   (App icon skipped)"

# 5. Sign ---------------------------------------------------------------------------------
SIGNED=0
if ensure_signing_identity; then
  if codesign --force --deep --sign "$CERT_NAME" "$APP" >/dev/null 2>&1; then
    SIGNED=1
  else
    echo "   (Signing with the local certificate failed – using a basic signature instead.)"
  fi
fi
if [[ $SIGNED -eq 0 ]]; then
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "⚠️  Code signing failed – the app will still run."
fi

echo "$HASH" > "$STAMP"
touch "$APP"

if [[ -n "$DEST" ]]; then copy_app_to "$DEST"; fi

# If the signing identity changed, macOS ignores permissions granted to the old build.
# Clear the stale entries so you get a fresh, working prompt instead of a switch that does nothing.
NEW_REQ="$(requirement_of "$TARGET")"
if [[ -n "$OLD_REQ" && "$OLD_REQ" != "$NEW_REQ" ]]; then
  for service in Accessibility ListenEvent PostEvent ScreenCapture; do
    tccutil reset "$service" "$BUNDLE_ID" >/dev/null 2>&1 || true
  done
  echo "ℹ️  MacTools' signature changed – macOS will ask for its permissions again."
fi

echo "✅ Built $APP"

if [[ $INSTALL -eq 1 ]]; then install_app; fi
