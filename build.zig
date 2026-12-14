const std = @import("std");
const builtin = @import("builtin");
const configureQtExeRootModule = @import("libqt6zig").configureQtExeRootModule;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const minimal = b.option(bool, "minimal", "Build only the lightweight application launcher") orelse false;
    const qt_win_root = b.option([]const u8, "qt-win-root", "Windows Qt installation root") orelse "C:/Qt/6.8.3/llvm-mingw_64";
    const kde = b.option(bool, "kde", "KDE Plasma 6 window switching via kwinctl (default: on for Linux targets)") orelse
        (target.result.os.tag == .linux);

    const module = b.createModule(.{
        .root_source_file = b.path(if (minimal) "src/minimal.zig" else "src/main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .strip = true,
    });

    const exe = b.addExecutable(.{
        .name = "zenkai",
        .root_module = module,
    });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;

    const qt6zig = b.dependency("libqt6zig", .{
        .target = target,
        .optimize = .ReleaseFast,
    });

    exe.root_module.addImport("libqt6zig", qt6zig.module("libqt6zig"));

    // KDE Plasma 6 window switching (pure Zig D-Bus + KWin scripts). kwinctl is lazy:
    // it is only fetched and built when -Dkde is on, which is the default for Linux.
    const build_options = b.addOptions();
    build_options.addOption(bool, "kde", kde);
    const kwinctl_module: ?*std.Build.Module = if (kde)
        if (b.lazyDependency("kwinctl", .{ .target = target, .optimize = .ReleaseFast })) |dep| dep.module("kwinctl") else null
    else
        null;
    exe.root_module.addOptions("build_options", build_options);
    if (kwinctl_module) |m| exe.root_module.addImport("kwinctl", m);

    const libs = [_][]const u8{
        "qobject",
        "qcoreapplication",
        "qguiapplication",
        "qclipboard",
        "qapplication",
        "qwidget",
        "qlabel",
        "qlineedit",
        "qlayout",
        "qboxlayout",
        "qlistwidget",
        "qshortcut",
        "qkeysequence",
        "qscreen",
        "qpalette",
        "qcolor",
        "qmimedata",
        "qurl",
        "qnetworkaccessmanager",
        "qnetworkrequest",
        "qnetworkreply",
        "qiodevice",
        "qstylehints",
        "qnamespace",
        "qabstractitemview",
        "qabstractscrollarea",
        "qscrollbar",
        "qabstractslider",
        "qimage",
        "qimagereader",
        "qplaintextedit",
        "qsyntaxhighlighter",
        "qtextdocument",
        "qtextobject",
        "qpixmap",
        "qicon",
        "qsvgrenderer",
        "qfileinfo",
        "qfile",
        "qinputdialog",
        "qfileiconprovider",
        "qrect",
        "qsize",
        "qpoint",
        "qwindow",
        "qpainter",
        "qfont",
        "qvariant",
        "qabstractitemmodel",
        "qaction",
        "qmessagebox",
        "qtoolbutton",
        "qabstractbutton",
        "qmenu",
        "qwidgetaction",
        "qlistview",
        "qstyleditemdelegate",
        "qtimer",
        "qcursor",
        "qcoreevent",
        "qevent",
        "qabstractanimation",
        "qvariantanimation",
        "qpropertyanimation",
        "qeasingcurve",
        // Settings window
        "qcheckbox",
        "qspinbox",
        "qabstractspinbox",
        "qcombobox",
        "qpushbutton",
        "qstackedwidget",
        "qformlayout",
        "qscrollarea",
        "qbrush",
        // Plugin views
        "qtextbrowser",
        "qtextedit",
        "qstyle",
        "qstyleoption",
        "qframe",
        // Background service
        "qlocalserver",
        "qlocalsocket",
        "qfilesystemwatcher",
    };

    for (libs) |lib| {
        if (minimal and !minimalQtLibrary(lib)) continue;
        const artifact = qt6zig.artifact(lib);
        exe.root_module.linkLibrary(artifact);
    }

    const lua_dep = if (minimal) null else b.dependency("zlua", .{
        .target = target,
        .optimize = .ReleaseFast,
    });
    if (lua_dep) |lua| exe.root_module.addImport("zlua", lua.module("zlua"));

    try configureQtExeRootModule(b, exe, .{
        .linux_libraries = &.{"libgcc_eh.a"},
        .win_root = qt_win_root,
    });
    if (!minimal and target.result.os.tag == .macos) {
        exe.root_module.linkFramework("QtNetwork", .{});
        exe.root_module.linkFramework("QtSvg", .{});
    } else if (!minimal) {
        exe.root_module.linkSystemLibrary("Qt6Network", .{});
        exe.root_module.linkSystemLibrary("Qt6Svg", .{});
    }

    if (target.result.os.tag == .windows) {
        exe.root_module.linkSystemLibrary("user32", .{});
        exe.root_module.linkSystemLibrary("dwmapi", .{});
        exe.root_module.linkSystemLibrary("shell32", .{});
        exe.root_module.linkSystemLibrary("advapi32", .{});
        exe.root_module.linkSystemLibrary("ole32", .{});
        exe.root_module.linkSystemLibrary("oleaut32", .{});
        exe.root_module.linkSystemLibrary("powrprof", .{});
    } else {
        exe.root_module.linkSystemLibrary("m", .{});
    }
    if (target.result.os.tag == .macos) {
        exe.root_module.linkFramework("AppKit", .{});
        exe.root_module.linkFramework("ApplicationServices", .{});
        exe.root_module.linkFramework("CoreFoundation", .{});
        exe.root_module.linkSystemLibrary("objc", .{});
    }

    const lua_capi_module = b.addModule("lua_capi", .{
        .root_source_file = b.path("src/plugins/lua_capi.zig"),
    });

    const utils_module = b.addModule("utils", .{
        .root_source_file = b.path("src/utils/utils.zig"),
    });

    const args_module = b.addModule("args", .{
        .root_source_file = b.path("src/args/args.zig"),
        .imports = &.{
            .{ .name = "utils", .module = utils_module },
        },
    });

    const desktopapp_module = b.addModule("desktopapp", .{
        .root_source_file = b.path("src/core/desktopapp.zig"),
    });

    const dapp_parser_module = b.addModule("dapp_parser", .{
        .root_source_file = b.path("src/core/dapp_parser.zig"),
        .imports = &.{
            .{ .name = "desktopapp", .module = desktopapp_module },
            .{ .name = "utils", .module = utils_module },
        },
    });

    const config_module = b.addModule("config", .{
        .root_source_file = b.path("src/config/config.zig"),
        .imports = &.{.{ .name = "utils", .module = utils_module }},
    });

    const lang_module = b.addModule("lang", .{
        .root_source_file = b.path("src/lang/lang.zig"),
        .imports = &.{
            .{ .name = "utils", .module = utils_module },
            .{ .name = "config", .module = config_module },
        },
    });

    const frequency_module = b.addModule("core_freq", .{
        .root_source_file = b.path("src/core/frequency.zig"),
        .imports = &.{
            .{ .name = "utils", .module = utils_module },
        },
    });

    const plugins_module = b.addModule("plugins", .{
        .root_source_file = b.path("src/plugins/plugins.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "lua_capi", .module = lua_capi_module },
            .{ .name = "utils", .module = utils_module },
            .{ .name = "config", .module = config_module },
        },
    });

    plugins_module.addImport("desktopapp", desktopapp_module);
    if (target.result.os.tag == .windows) {
        plugins_module.linkSystemLibrary("shlwapi", .{});
    } else if (target.result.os.tag == .macos) {
        plugins_module.linkFramework("AppKit", .{});
        plugins_module.linkFramework("CoreFoundation", .{});
        plugins_module.linkSystemLibrary("objc", .{});
    }

    const osx_module = if (target.result.os.tag == .macos) b.addModule("osx", .{
        .root_source_file = b.path("src/core/osx/osx.zig"),
        .imports = &.{
            .{ .name = "desktopapp", .module = desktopapp_module },
            .{ .name = "utils", .module = utils_module },
            .{ .name = "libqt6zig", .module = qt6zig.module("libqt6zig") },
        },
    }) else null;

    const osx_tools = [_][]const u8{ "zenkai-osx-power", "zenkai-osx-audio", "zenkai-osx-system" };

    if (!minimal and target.result.os.tag == .macos) {
        const osx_toolutil_module = b.addModule("osx_toolutil", .{
            .root_source_file = b.path("tools/osx/toolutil.zig"),
        });
        inline for (osx_tools) |tool_name| {
            const tool_module = b.createModule(.{
                .root_source_file = b.path("tools/osx/" ++ tool_name ++ "/main.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            });
            tool_module.link_libc = true;
            tool_module.addImport("osx_toolutil", osx_toolutil_module);
            const tool_exe = b.addExecutable(.{
                .name = tool_name,
                .root_module = tool_module,
            });
            b.installArtifact(tool_exe);
        }
    }

    exe.root_module.addImport("utils", utils_module);
    exe.root_module.addImport("desktopapp", desktopapp_module);
    exe.root_module.addImport("dapp_parser", dapp_parser_module);
    exe.root_module.addImport("config", config_module);
    if (!minimal) {
        exe.root_module.addImport("lua_capi", lua_capi_module);
        exe.root_module.addImport("plugins", plugins_module);
    }
    exe.root_module.addImport("core_freq", frequency_module);
    exe.root_module.addImport("lang", lang_module);
    if (osx_module) |mod| exe.root_module.addImport("osx", mod);
    b.installArtifact(exe);
    const install_plugins = b.addInstallDirectory(.{
        .source_dir = b.path("external/plugins"),
        .install_dir = .bin,
        .install_subdir = "external/plugins",
    });
    if (!minimal) b.getInstallStep().dependOn(&install_plugins.step);

    if (target.result.os.tag == .windows and builtin.target.os.tag == .windows) {
        const deploy_step = b.step("deploy-windows", "Build Zenkai and bundle its Qt runtime for Windows");
        const deploy_cmd = b.addSystemCommand(&.{
            b.fmt("{s}/bin/windeployqt.exe", .{qt_win_root}),
            "--no-translations",
        });
        deploy_cmd.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = "zenkai.exe" } });
        if (minimal) deploy_cmd.addArgs(&.{ "--skip-plugin-types", "generic,networkinformation,tls", "--no-opengl-sw" });
        const runtime_dlls = [_][]const u8{ "libc++.dll", "libunwind.dll" };
        for (runtime_dlls) |runtime_dll| {
            const install_runtime = b.addInstallFileWithDir(
                .{ .cwd_relative = b.fmt("{s}/bin/{s}", .{ qt_win_root, runtime_dll }) },
                .bin,
                runtime_dll,
            );
            deploy_cmd.step.dependOn(&install_runtime.step);
        }
        deploy_cmd.step.dependOn(b.getInstallStep());
        deploy_step.dependOn(&deploy_cmd.step);
    }

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    // Low memory mode (was zenkai.sh).
    const run_light_step = b.step("run-light", "Run the app in low memory mode");
    const run_light_cmd = b.addRunArtifact(exe);
    run_light_cmd.setEnvironmentVariable("QT_STYLE_OVERRIDE", "fusion");
    run_light_cmd.setEnvironmentVariable("QT_ACCESSIBILITY", "0");
    run_light_cmd.setEnvironmentVariable("__GLX_VENDOR_LIBRARY_NAME", "none");
    run_light_cmd.step.dependOn(b.getInstallStep());
    run_light_cmd.addPassthruArgs();
    run_light_step.dependOn(&run_light_cmd.step);

    const check_step = b.step("check", "Check code compiles");
    check_step.dependOn(&exe.step);

    const benchmark_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/benchmark/startup.zig"),
        .target = target,
        .optimize = .debug,
    }) });
    b.step("test-benchmark", "Run benchmark statistics tests").dependOn(&b.addRunArtifact(benchmark_tests).step);

    // Emoji table generator for the emoji plugin. Runs on the host:
    const plugin_index = b.addExecutable(.{ .name = "plugin-index", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/plugin_index/main.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    }) });
    const run_plugin_index = b.addRunArtifact(plugin_index);
    run_plugin_index.setCwd(b.path("."));
    run_plugin_index.addPassthruArgs();
    b.step("plugin-index", "Write index.json for a plugin registry folder").dependOn(&run_plugin_index.step);

    // zig build gen-emoji -- emoji-test.txt en.xml external/plugins/emoji/main.lua
    const emoji_gen_module = b.createModule(.{
        .root_source_file = b.path("tools/emoji/generate.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const emoji_gen = b.addExecutable(.{ .name = "gen-emoji", .root_module = emoji_gen_module });
    const run_emoji_gen = b.addRunArtifact(emoji_gen);
    run_emoji_gen.setCwd(b.path("."));
    run_emoji_gen.addPassthruArgs();
    b.step("gen-emoji", "Regenerate the emoji plugin's table from Unicode data").dependOn(&run_emoji_gen.step);
    const emoji_gen_tests = b.addTest(.{ .root_module = emoji_gen_module });
    b.step("test-emoji-gen", "Run emoji generator tests").dependOn(&b.addRunArtifact(emoji_gen_tests).step);

    const window_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/window_search.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "utils", .module = utils_module },
        },
        .link_libc = true,
    });
    window_test_module.addOptions("build_options", build_options);
    if (kwinctl_module) |m| window_test_module.addImport("kwinctl", m);
    if (target.result.os.tag == .windows) {
        window_test_module.linkSystemLibrary("user32", .{});
        window_test_module.linkSystemLibrary("dwmapi", .{});
    } else if (target.result.os.tag == .macos) {
        window_test_module.linkFramework("AppKit", .{});
        window_test_module.linkFramework("ApplicationServices", .{});
        window_test_module.linkFramework("CoreFoundation", .{});
        window_test_module.linkSystemLibrary("objc", .{});
    }
    const window_tests = b.addTest(.{ .root_module = window_test_module });
    b.step("test-windows", "Run native window search and backend tests").dependOn(&b.addRunArtifact(window_tests).step);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);
    run_exe_tests.setEnvironmentVariable("QT_QPA_PLATFORM", "offscreen");
    if (target.result.os.tag == .windows and builtin.target.os.tag == .windows) {
        const path = run_exe_tests.getEnvMap().get("PATH") orelse "";
        run_exe_tests.setEnvironmentVariable("PATH", b.fmt("{s}/bin;{s}", .{ qt_win_root, path }));
        run_exe_tests.setEnvironmentVariable("QT_PLUGIN_PATH", b.fmt("{s}/plugins", .{qt_win_root}));
    }
    const ui_test_step = b.step("test-ui", "Run UI tests with the Qt offscreen backend");
    ui_test_step.dependOn(&run_exe_tests.step);

    if (minimal) {
        b.step("test", "Run minimal launcher tests").dependOn(&run_exe_tests.step);
        return;
    }

    const plugin_test_module = b.createModule(.{
        .root_source_file = b.path("src/plugins/plugins.test.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    plugin_test_module.addImport("lua_capi", lua_capi_module);
    plugin_test_module.addImport("plugins", plugins_module);
    plugin_test_module.addImport("zlua", lua_dep.?.module("zlua"));
    plugin_test_module.linkSystemLibrary("m", .{});

    const plugin_tests = b.addTest(.{
        .root_module = plugin_test_module,
    });

    const run_plugin_tests = b.addRunArtifact(plugin_tests);
    // The tests load external/plugins/*/main.lua at runtime, which the build can't
    // see; without this, editing only a plugin script would reuse the cached result.
    run_plugin_tests.has_side_effects = true;
    const plugin_runtime_test_module = b.createModule(.{
        .root_source_file = b.path("src/plugins/plugins.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "lua_capi", .module = lua_capi_module },
            .{ .name = "utils", .module = utils_module },
            .{ .name = "config", .module = config_module },
            .{ .name = "zlua", .module = lua_dep.?.module("zlua") },
            .{ .name = "desktopapp", .module = desktopapp_module },
        },
    });
    plugin_runtime_test_module.linkSystemLibrary("m", .{});
    if (target.result.os.tag == .windows) {
        plugin_runtime_test_module.linkSystemLibrary("shlwapi", .{});
    } else if (target.result.os.tag == .macos) {
        plugin_runtime_test_module.linkFramework("AppKit", .{});
        plugin_runtime_test_module.linkFramework("CoreFoundation", .{});
        plugin_runtime_test_module.linkSystemLibrary("objc", .{});
    }
    const plugin_runtime_tests = b.addTest(.{ .root_module = plugin_runtime_test_module });
    const run_plugin_runtime_tests = b.addRunArtifact(plugin_runtime_tests);
    run_plugin_runtime_tests.has_side_effects = true;
    const plugin_test_step = b.step("test-plugins", "Run plugin runtime and lazy activation tests");
    plugin_test_step.dependOn(&run_plugin_tests.step);
    plugin_test_step.dependOn(&run_plugin_runtime_tests.step);

    const fuzz_test_module = b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    fuzz_test_module.addImport("utils", utils_module);
    fuzz_test_module.addImport("desktopapp", desktopapp_module);
    fuzz_test_module.addImport("dapp_parser", dapp_parser_module);
    fuzz_test_module.addImport("args", args_module);
    fuzz_test_module.addImport("config", config_module);

    const fuzz_tests = b.addTest(.{
        .root_module = fuzz_test_module,
    });

    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_plugin_tests.step);
    test_step.dependOn(&run_plugin_runtime_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);
}

fn minimalQtLibrary(name: []const u8) bool {
    const excluded = [_][]const u8{
        "qsvgrenderer", "qnetworkaccessmanager", "qnetworkrequest", "qnetworkreply",      "qclipboard",
        "qmimedata",    "qimagereader",          "qplaintextedit",  "qsyntaxhighlighter", "qtextdocument",
        "qtextobject",  "qfile",                 "qinputdialog",    "qmenu",              "qwidgetaction",
        "qlistwidget",  "qmessagebox",           "qtoolbutton",     "qabstractbutton",
        "qcheckbox",    "qspinbox",              "qabstractspinbox", "qcombobox",         "qpushbutton",
        "qstackedwidget", "qformlayout",          "qscrollarea",     "qbrush",
        "qtextbrowser", "qtextedit",             "qstyle",          "qstyleoption",      "qframe",
        "qlocalserver", "qlocalsocket",           "qfilesystemwatcher",
    };
    for (excluded) |lib| if (std.mem.eql(u8, name, lib)) return false;
    return true;
}
