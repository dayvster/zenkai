# Builds zenkai.exe with its Qt runtime beside it, zipped. Runs in Git Bash.
source "$(dirname "$0")/common.sh"

qt="C:/Qt/6.8.3/llvm-mingw_64"
cd "$SRC"
# v1.4 calls b.getInstallPath and Run.addPathDir, which Zig 0.17 removed. Point
# windeployqt at the default install path and drop the test-only PATH line, so
# the tag builds as released.
if grep -q 'b.getInstallPath(.bin, "zenkai.exe")' build.zig; then
    exe_path="$(cygpath -m "$SRC/zig-out/bin/zenkai.exe")"
    sed -i "s|b.getInstallPath(.bin, \"zenkai.exe\")|\"$exe_path\"|" build.zig
    sed -i "/run_exe_tests.addPathDir/d" build.zig
fi
if grep -q '"deploy-windows"' build.zig; then
    zig build deploy-windows -Dtarget=x86_64-windows-gnu -Dqt-win-root="$qt"
else
    # Tags before v1.4 have no deploy step, so bundle the runtime by hand.
    zig build -Dtarget=x86_64-windows-gnu
    "$qt/bin/windeployqt.exe" --no-translations zig-out/bin/zenkai.exe
    cp "$qt/bin/libc++.dll" "$qt/bin/libunwind.dll" zig-out/bin/
fi
cd "$WS"

name="zenkai-$TAG-windows-x64"
stage="$WS/stage/$name"
mkdir -p "$stage"
cp -r "$SRC/zig-out/bin/." "$stage/"
rm -rf "$stage/external"
copy_external "$stage"
copy_docs "$stage"
(cd "$WS/stage" && 7z a -tzip "$DIST/$name.zip" "$name" > /dev/null)
ls -la "$DIST"
