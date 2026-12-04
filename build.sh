#!/bin/bash
set -euo pipefail

src="$(cd "$(dirname "$0")" && pwd)"
out="${1:-"$src/build"}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
budget="$(mktemp -d "${TMPDIR:-/tmp}/incy-menu-build.XXXXXX")"
trap 'rm -rf "$budget"' EXIT
app="$budget/IncyMenu.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>IncyMenu</string>
  <key>CFBundleDisplayName</key><string>IncyMenu</string>
  <key>CFBundleIdentifier</key><string>local.incy-menu.status</string>
  <key>CFBundleExecutable</key><string>IncyMenu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.5</string>
  <key>CFBundleVersion</key><string>6</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

build_slice() (
  cd "$src"
  local architecture="$1"
  xcrun swiftc -O -target "$architecture-apple-macosx14.0" \
    -module-cache-path "$budget/swift-cache-$architecture" \
    IncyMenu.swift -o "$budget/IncyMenu-$architecture"
)

if [[ "${2:-}" == --universal ]]; then
  build_slice arm64 &
  arm_pid=$!
  build_slice x86_64 &
  intel_pid=$!
  status=0
  wait "$arm_pid" || status=$?
  wait "$intel_pid" || status=$?
  [[ "$status" == 0 ]] || exit "$status"
  xcrun lipo -create "$budget/IncyMenu-arm64" "$budget/IncyMenu-x86_64" -output "$app/Contents/MacOS/IncyMenu"
else
  architecture="$(uname -m)"
  build_slice "$architecture"
  mv "$budget/IncyMenu-$architecture" "$app/Contents/MacOS/IncyMenu"
fi
plutil -lint "$app/Contents/Info.plist"
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/IncyMenu" --self-test
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
output_app="$out/IncyMenu $version.app"
if [[ -e "$output_app" ]]; then
    echo "Файл $output_app уже существует. Выбери другую папку для сборки." >&2
    exit 1
fi
mv "$app" "$output_app"
printf 'Собрано: %s\n' "$output_app"
