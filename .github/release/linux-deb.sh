# Builds on Debian: a .deb that uses the system Qt, and an AppImage that bundles Qt.
source "$(dirname "$0")/common.sh"

(cd "$SRC" && zig build)
bin="$SRC/zig-out/bin/zenkai"

# --- .deb ---
root="$WS/deb"
install -Dm755 "$bin" "$root/usr/bin/zenkai"
install -Dm644 "$SRC/zenkai.desktop" "$root/usr/share/applications/zenkai.desktop"
install -Dm644 "$(icon_path)" "$root/usr/share/icons/hicolor/256x256/apps/zenkai.png"
install -Dm644 "$SRC/README.md" "$root/usr/share/doc/zenkai/README.md"
install -Dm644 "$SRC/LICENCE.md" "$root/usr/share/doc/zenkai/copyright"
copy_external "$WS/deb-external"
mkdir -p "$root/usr/share/zenkai"
cp -r "$WS/deb-external/external/." "$root/usr/share/zenkai/"

# dpkg-shlibdeps wants a debian/control in the current directory.
mkdir -p "$WS/shlibs/debian"
touch "$WS/shlibs/debian/control"
depends=$(cd "$WS/shlibs" && dpkg-shlibdeps -O -e "$root/usr/bin/zenkai" | sed -n 's/^shlibs:Depends=//p')

mkdir -p "$root/DEBIAN"
cat > "$root/DEBIAN/control" <<EOF
Package: zenkai
Version: $VERSION
Architecture: amd64
Maintainer: dayvster <dayvi.schuster@protonmail.com>
Installed-Size: $(du -sk "$root/usr" | cut -f1)
Depends: $depends, qt6-svg-plugins
Recommends: qt6-wayland, xdg-utils
Suggests: wmctrl, x11-xserver-utils, wl-clipboard
Section: utils
Priority: optional
Homepage: https://github.com/dayvster/zenkai
Description: Fast application launcher with plugins, themes and window switching
 Zenkai is an app launcher written in Zig with Qt6. It lists your installed
 applications and filters them with fuzzy matching as you type.
EOF
dpkg-deb --build --root-owner-group "$root" "$DIST/zenkai-$TAG-linux-x64.deb"

# --- AppImage ---
tools="$WS/appimage-tools"
mkdir -p "$tools"
for t in linuxdeploy linuxdeploy-plugin-qt; do
    curl -fsSL -o "$tools/$t-x86_64.AppImage" \
        "https://github.com/linuxdeploy/$t/releases/download/continuous/$t-x86_64.AppImage"
    chmod +x "$tools/$t-x86_64.AppImage"
done

appdir="$WS/AppDir"
install -Dm755 "$bin" "$appdir/usr/bin/zenkai"
# zenkai looks for external/plugins relative to the working directory, so the
# AppRun starts it from usr/bin, where the plugins sit.
copy_external "$appdir/usr/bin"
cp "$(icon_path)" "$WS/zenkai.png"
cat > "$WS/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
cd "$HERE/usr/bin" || exit 1
exec "$HERE/usr/bin/zenkai" "$@"
EOF
chmod +x "$WS/AppRun"

export APPIMAGE_EXTRACT_AND_RUN=1
export QMAKE="$(command -v qmake6 || echo /usr/lib/qt6/bin/qmake)"
export EXTRA_PLATFORM_PLUGINS="libqwayland-generic.so;libqwayland-egl.so"
export EXTRA_QT_MODULES="svg"
export OUTPUT="$DIST/zenkai-$TAG-linux-x64.AppImage"
(cd "$WS" && "$tools/linuxdeploy-x86_64.AppImage" --appdir "$appdir" \
    -e "$appdir/usr/bin/zenkai" -d "$SRC/zenkai.desktop" -i "$WS/zenkai.png" \
    --custom-apprun "$WS/AppRun" --plugin qt --output appimage)
ls -la "$DIST"
