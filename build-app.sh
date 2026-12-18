#!/bin/zsh
# Assemble Veilleur.app à partir de Sources/main.swift, signée en local (ad hoc).
# --install la copie dans /Applications et la relance.
set -e
cd -- "${0:A:h}"
APP="build/Veilleur.app"
CONTENTS="$APP/Contents"

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS"
swiftc -swift-version 5 -O -o "$CONTENTS/MacOS/Veilleur" Sources/main.swift

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Veilleur</string>
<key>CFBundleDisplayName</key><string>Veilleur</string>
<key>CFBundleIdentifier</key><string>local.veilleur</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>Veilleur</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP"
echo "$APP prête"

if [[ "$1" == "--install" ]]; then
  pkill -x Veilleur && sleep 1 || true
  rm -rf /Applications/Veilleur.app
  cp -R "$APP" /Applications/
  open /Applications/Veilleur.app
  echo "Installée dans /Applications et lancée"
fi
