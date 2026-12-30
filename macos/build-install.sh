#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin && $(sw_vers -productVersion | cut -d. -f1) -ge 14 ]] || { echo '需要 macOS 14 或更新版本'; exit 1; }
xcrun --find swiftc >/dev/null
for tool in /usr/bin/{ssh,ssh-add,rsync,iconutil,codesign}; do test -x "$tool"; done
# Desktop folders synced by File Provider can gain FinderInfo while signing.
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
app="$stage/电影工坊.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Helpers} .build/Studio.iconset ../dist
bash Tests/run.sh
for arch in arm64 x86_64; do
    swiftc -swift-version 5 -O -target "$arch-apple-macos14.0" Sources/*.swift -o "$stage/FilmStudio-$arch"
    swiftc -swift-version 5 -O -target "$arch-apple-macos14.0" Tools/Ask.swift -o "$stage/FilmAsk-$arch"
done
for exe in MacOS/FilmStudio Helpers/FilmAsk; do
    name="${exe##*/}"
    xcrun lipo -create "$stage/$name-arm64" "$stage/$name-x86_64" -output "$app/Contents/$exe"
    xcrun lipo "$app/Contents/$exe" -verify_arch arm64 x86_64
done
python3 ../server/deploy/package.py "$app/Contents/Resources/server.tar.gz"
cp ../server/deploy/bootstrap.sh ../LICENSE ../THIRD_PARTY.md "$app/Contents/Resources/"
swift Tools/Icon.swift .build/Studio.iconset
iconutil -c icns .build/Studio.iconset -o "$app/Contents/Resources/FilmStudio.icns"
cp Resources/Info.plist "$app/Contents/"
cp Resources/film-ssh "$app/Contents/Resources/"
chmod +x "$app/Contents/Resources/film-ssh"
plutil -replace CFBundleShortVersionString -string "$(cat ../VERSION)" "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app/Contents/Helpers/FilmAsk"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ "${1:-}" == '--build-only' ]]; then
  # Keep Spotlight from indexing a second copy of the installed application.
  ditto -c -k --keepParent "$app" "$stage/电影工坊.app.zip"
  mv "$stage/电影工坊.app.zip" ../dist/电影工坊.app.zip
  echo '已构建 dist/电影工坊.app.zip'
  exit 0
fi
dest="$HOME/Applications/电影工坊.app"
shortcut="$HOME/Desktop/电影工坊.app"
mkdir -p "$HOME/Applications"
if [[ -e "$dest" ]]; then
  currentID=$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")
  newID=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
  [[ -n "$currentID" && ( "$currentID" == "$newID" || "$currentID" == "${FILM_PREVIOUS_BUNDLE_ID:-}" ) ]] || { echo '已有同名应用，未覆盖';exit 1; }
  if pgrep -x FilmStudio >/dev/null; then echo '请先退出电影工坊再升级';exit 1;fi
  mkdir -p "$HOME/Library/Application Support/电影工坊/Backups"
  ditto -c -k --keepParent "$dest" "$HOME/Library/Application Support/电影工坊/Backups/$(date +%Y%m%d-%H%M%S).zip"
fi
ditto "$app" "$dest"
codesign --verify --deep --strict "$dest"
if [[ ! -e "$shortcut" && ! -L "$shortcut" ]]; then ln -s "$dest" "$shortcut"; fi
echo "已安装 $dest"
