#!/bin/zsh
# Builds "Hydra Currency Converter.app" next to this script. Apple Silicon.
# Needs Xcode command line tools and python3 (set PYTHON to choose one).
# VERSION holds the version number.
set -e
cd "${0:A:h}"
work=$(mktemp -d)
version=${APP_VERSION:-$(<VERSION)}
${PYTHON:-/opt/homebrew/bin/python3} -m venv $work/venv
$work/venv/bin/pip -q install pymupdf pyinstaller fonttools brotli
$work/venv/bin/pyinstaller --noconfirm --log-level ERROR --onedir --name engine \
  --distpath $work/dist --workpath $work/build --specpath $work engine/stamp.py

app="Hydra Currency Converter.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -O -target arm64-apple-macos14.0 -parse-as-library -swift-version 5 app/main.swift -o "$app/Contents/MacOS/HydraCurrencyConverter"
cp -R $work/dist/engine "$app/Contents/Resources/engine"
cp brand/hydra-logo.png "$app/Contents/Resources/"
$work/venv/bin/python -c "from fontTools.ttLib import TTFont; f=TTFont('brand/nimbus-sans.woff2'); f.flavor=None; f.save('$app/Contents/Resources/nimbus-sans.otf')"
swiftc app/icon.swift -o $work/icon
$work/icon $work/AppIcon.iconset
iconutil -c icns $work/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Hydra Currency Converter</string>
  <key>CFBundleIdentifier</key><string>design.hydra.currencyconverter</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>HydraCurrencyConverter</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>PDF</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>com.adobe.pdf</string></array>
  </dict></array>
</dict></plist>
PLIST
codesign --force --deep --sign - "$app"
rm -rf $work
echo "Built $app"
