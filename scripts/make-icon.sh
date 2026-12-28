#!/bin/sh
# Redraws the app icon from the SVG sources in Resources/:
#   Assets.car     Icon Composer format, for macOS 26: from an .icns alone it puts the 16 and 32 px icon on a grey tile
#   AppIcon.icns   every size from 16 to 1024 px
#   icon-1024.png  the same icon as a picture
# The results are committed, so building the app needs neither Chrome nor Xcode; this script needs both.
# Chrome because the drawing uses SVG filters and clip paths; CHROME=/path/to/binary picks another Chromium.
# Xcode 26 for actool: the selected one, or DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer.
set -eu
cd "$(dirname "$0")/.."
CHROME=${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
xcrun --find actool > /dev/null 2>&1 || { echo "actool not found: set DEVELOPER_DIR to Xcode 26" >&2; exit 1; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
SET="$WORK/AppIcon.iconset"
ICON=Resources/AppIcon.icon
mkdir "$SET" "$WORK/car"

# render <svg> <pixels> <output.png> [alpha: yes|no]
render() {
  cat > "$WORK/page.html" <<HTML
<!DOCTYPE html><style>html,body{margin:0;overflow:hidden}img{display:block}</style><img src="file://$1" width="$2" height="$2">
HTML
  "$CHROME" --headless=new --user-data-dir="$WORK/profile" --allow-file-access-from-files --hide-scrollbars \
    --force-device-scale-factor=1 --force-color-profile=srgb --default-background-color=00000000 \
    --window-size="$2,$2" --screenshot="$3" "file://$WORK/page.html" 2> "$WORK/chrome.log" || { cat "$WORK/chrome.log" >&2; exit 1; }
  GOT=$(sips -g pixelWidth -g pixelHeight -g hasAlpha "$3" | awk 'NR > 1 { printf "%s ", $2 }')
  [ "$GOT" = "$2 $2 ${4:-yes} " ] || { echo "$3: expected $2 px, alpha ${4:-yes}, got: $GOT" >&2; exit 1; }
}

# 16 and 32 px use the simplified drawing.
render_mac() {
  if [ "$1" -le 32 ]; then render "$PWD/Resources/icon-mac-small.svg" "$1" "$2"
  else render "$PWD/Resources/icon-mac.svg" "$1" "$2"; fi
}
for SIZE in 16 32 128 256 512; do
  render_mac "$SIZE" "$SET/icon_${SIZE}x${SIZE}.png"
  render_mac $((SIZE * 2)) "$SET/icon_${SIZE}x${SIZE}@2x.png"
done

# Icon Composer takes the tile and the bird as separate square layers; macOS cuts the shape and adds the shadow.
perl -0pe 's| clip-path="url\(#t\)"|| or die "no tile clip\n"; s|<rect width="1024" height="1024" fill="url\(#bg\)"/>|| or die "no tile\n"' \
  Resources/icon.svg > "$WORK/bird.svg"
perl -0pe 's| clip-path="url\(#t\)"|| or die "no tile clip\n"; s|(<rect width="1024" height="1024" fill="url\(#bg\)"/>).*|$1</g></svg>|s or die "no tile\n"' \
  Resources/icon.svg > "$WORK/background.svg"
mkdir -p "$ICON/Assets"
render "$WORK/bird.svg" 1024 "$ICON/Assets/bird.png"
render "$WORK/background.svg" 1024 "$ICON/Assets/background.png" no
xcrun actool "$ICON" --compile "$WORK/car" --app-icon AppIcon --platform macosx --minimum-deployment-target 15.0 \
  --output-partial-info-plist "$WORK/partial.plist" > "$WORK/actool.log" || { cat "$WORK/actool.log" >&2; exit 1; }
[ -f "$WORK/car/Assets.car" ] || { cat "$WORK/actool.log" >&2; exit 1; }

iconutil -c icns "$SET" -o Resources/AppIcon.icns
cp "$SET/icon_512x512@2x.png" Resources/icon-1024.png
cp "$WORK/car/Assets.car" Resources/Assets.car
echo "Resources/Assets.car Resources/AppIcon.icns Resources/icon-1024.png"
