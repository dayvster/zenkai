# Builds a Zenkai.app for Apple silicon against Homebrew's Qt, zipped.
source "$(dirname "$0")/common.sh"

brew install qt pkgconf
(cd "$SRC" && zig build)

app="$WS/stage/Zenkai.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m755 "$SRC/zig-out/bin/zenkai" "$app/Contents/MacOS/Zenkai"
copy_external "$app/Contents/Resources"
copy_docs "$app/Contents/Resources"
# zenkai looks for external/plugins relative to the working directory, which is
# / when started from Finder, so a small launcher starts it from Resources.
cat > "$app/Contents/MacOS/launch" <<'EOF'
#!/bin/sh
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR/../Resources" || exit 1
exec "$DIR/Zenkai" "$@"
EOF
chmod +x "$app/Contents/MacOS/launch"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Zenkai</string>
    <key>CFBundleDisplayName</key><string>Zenkai</string>
    <key>CFBundleIdentifier</key><string>com.github.dayvster.zenkai</string>
    <key>CFBundleExecutable</key><string>launch</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

"$(brew --prefix qt)/bin/macdeployqt" "$app" -executable="$app/Contents/MacOS/Zenkai"
# Ad-hoc signature: Apple silicon will not run unsigned code. Not notarized, so
# the first launch needs right-click > Open.
codesign --force --deep --sign - "$app"

ditto -c -k --keepParent "$app" "$DIST/zenkai-$TAG-macos-arm64.zip"
ls -la "$DIST"
