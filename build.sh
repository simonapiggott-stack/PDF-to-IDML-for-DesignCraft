#!/bin/bash
# Builds "PDFtoIDML.app" (needs Xcode or the Command Line Tools: xcode-select --install)
set -e
cd "$(dirname "$0")"
swift build -c release
APP="PDFtoIDML.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/release/PDFtoIDML "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleName</key><string>PDF to IDML</string>
<key>CFBundleDisplayName</key><string>PDF to IDML</string>
<key>CFBundleIdentifier</key><string>local.afpub-to-idml</string>
<key>CFBundleExecutable</key><string>PDFtoIDML</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
# App icon: use an .icns file if present (PDFtoIDML.icns, AppIcon.icns or any *.icns), otherwise build one from icon.png
mkdir -p "$APP/Contents/Resources"
ICNS=""
for f in PDFtoIDML.icns AppIcon.icns *.icns; do
  if [ -f "$f" ]; then ICNS="$f"; break; fi
done
if [ -n "$ICNS" ]; then
  cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
elif [ -f icon.png ]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi
touch "$APP"
codesign --force --sign - "$APP" 2>/dev/null || true
echo "Built $APP — right-click ▸ Open the first time."
