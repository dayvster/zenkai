# Builds on Arch: the plain tarball the AUR zenkai-bin package repackages, and a
# pacman package made from the same files.
source "$(dirname "$0")/common.sh"

(cd "$SRC" && zig build)

name="zenkai-$TAG-linux-x64"
stage="$WS/stage/$name"
mkdir -p "$stage"
install -m755 "$SRC/zig-out/bin/zenkai" "$stage/zenkai"
cp "$SRC/zenkai.desktop" "$stage/"
cp "$(icon_path)" "$stage/zenkai.png"
copy_docs "$stage"
copy_external "$stage"
tar -C "$WS/stage" -czf "$DIST/$name.tar.gz" "$name"

# makepkg refuses to run as root.
pkg="$WS/pkg"
mkdir -p "$pkg"
cp "$DIST/$name.tar.gz" "$pkg/"
cat > "$pkg/PKGBUILD" <<EOF
pkgname=zenkai
pkgver=${VERSION//-/_}
pkgrel=1
pkgdesc="Fast application launcher with plugins, themes and window switching"
arch=('x86_64')
url="https://github.com/dayvster/zenkai"
license=('GPL-3.0-only')
depends=('qt6-base' 'qt6-svg' 'glibc' 'gcc-libs' 'libunwind' 'hicolor-icon-theme')
optdepends=('qt6-wayland: Wayland support'
            'xdg-utils: open URLs and files'
            'wmctrl: window layout actions on X11'
            'xorg-xrandr: monitor layout actions on X11'
            'wl-clipboard: clipboard history on Wayland')
options=('!debug' '!strip')
source=("$name.tar.gz")
sha256sums=('SKIP')

package() {
    cd "$name"
    install -Dm755 zenkai "\$pkgdir/usr/bin/zenkai"
    install -Dm644 zenkai.desktop "\$pkgdir/usr/share/applications/zenkai.desktop"
    install -Dm644 zenkai.png "\$pkgdir/usr/share/icons/hicolor/256x256/apps/zenkai.png"
    install -Dm644 README.md "\$pkgdir/usr/share/doc/zenkai/README.md"
    install -Dm644 LICENCE.md "\$pkgdir/usr/share/licenses/zenkai/LICENCE.md"
    install -dm755 "\$pkgdir/usr/share/zenkai"
    cp -r external/. "\$pkgdir/usr/share/zenkai/"
}
EOF
id builder > /dev/null 2>&1 || useradd -m builder
chown -R builder "$pkg"
su builder -c "cd '$pkg' && PKGEXT=.pkg.tar.zst makepkg --nodeps --noconfirm"
cp "$pkg"/zenkai-*.pkg.tar.zst "$DIST/zenkai-$TAG-linux-x64.pkg.tar.zst"
ls -la "$DIST"
