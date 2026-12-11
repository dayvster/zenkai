const std = @import("std");
const builtin = @import("builtin");
const log = @import("utils").log;

pub const help =
    \\Usage: zenkai [options]
    \\
    \\Options:
    \\  --menu=name|cmd|icon      Add a custom menu entry
    \\  --size=N                  Icon size in pixels
    \\  --width=N                 Window width in pixels
    \\  --height=N                Window height in pixels
    \\  --fullscreen              Start in fullscreen mode
    \\  --monitor=N               Monitor number to open on (0-based, default: cursor's monitor)
    \\  --theme=NAME              Theme (native, dark, light, dracula, ayu-dark, minimal, or path)
    \\  --debug                   Start debug timer
    \\  --theme-reloader          Enable live QSS reloading (requires --debug)
    \\  --verbose, -v             Verbose logging
    \\  --benchmark-startup       Report startup JSON after list paint, then exit
    \\  --benchmark-all           Benchmark all stages (Debug builds)
    \\  --no-icons                Hide icons
    \\  --icons                   Show icons (minimal builds default to hidden)
    \\  --file-previews           Preview selected files and folders
    \\  --no-file-previews        Disable previews, overriding config
    \\  --no-bottom-bar           Hide bottom bar
    \\  --show-actions            Show item actions
    \\  --actions-bottombar       Show actions in bottom bar
    \\  --settings                Open the settings window instead of the launcher
    \\  --service                 Run in the background, hidden until --toggle shows it (Linux)
    \\  --toggle                  Show or hide the background service (starts normally without one)
    \\  --quit-service            Stop the background service
    \\  --clipboard-history       With --toggle: open the background service's clipboard history
    \\  --list-themes             List all available themes with descriptions
    \\  --list-monitors           List all available monitors with indices
    \\  --close-on-focus-out     Close the launcher when it loses focus
    \\  --no-close-on-focus-out  Keep the launcher open when it loses focus
    \\  --show-backdrop           Show a backdrop to detect clicks outside the launcher
    \\  --clipboard=CMD           Clipboard command for ExecCmd plugin results (e.g. xclip -selection c)
    \\  --url-handler=CMD         URL handler for plugin open_url results (e.g. xdg-open, firefox)
    \\  --no-dapps                Skip scanning desktop applications (useful for plugin-only usage)
    \\  --no-plugins              Skip loading plugins
    \\  --window-switcher         Start in window switcher mode (windows preloaded)
    \\  --no-window-switcher      Disable the built-in win: window search
    \\  --plugin=NAME             Only load the specified plugin (may be repeated)
    \\  --search [TERM]           List plugins in the plugin index
    \\  --install NAME            Install plugins from the plugin index (may name several)
    \\  --uninstall NAME          Remove plugins installed with --install
    \\  --update                  Update plugins installed with --install
    \\  --installed               List plugins installed with --install
    \\  --index=URL|PATH          Plugin index to use (HTTPS URL or local file)
    \\  --run                     Windows: open Run mode and execute the typed command
    \\  --dmenu                   Pick from lines on stdin and print the choice (exit 1 if cancelled)
    \\  --prompt=TEXT             Placeholder text for the search field, e.g. with --dmenu
    \\  --language=CODE           Translation language code (e.g. fr, de)
    \\  --no-animations           Disable window animations
    \\  --animation-interval=MS   Animation duration in milliseconds (default: 200)
    \\  --animation-easing=TYPE   Easing curve (linear, out-cubic, out-back, etc.)
    \\  --help, -h                Show this help and exit
;

pub const Config = struct {
    icon_size: ?i32,
    start_timer: bool,
    theme_reloader: bool,
    benchmark_all: bool,
    benchmark_startup: bool,
    no_bottom_bar: bool,
    no_icons: bool,
    file_previews: ?bool = null,
    theme: ?[]const u8,
    show_actions: bool,
    actions_bottombar: bool,
    list_themes: bool,
    list_monitors: bool,
    close_on_focus_out: ?bool,
    show_backdrop: bool,
    window_width: ?i32,
    window_height: ?i32,
    fullscreen: bool,
    monitor: ?i32,
    clipboard: ?[]const u8,
    url_handler: ?[]const u8,
    no_dapps: bool,
    no_plugins: bool,
    window_switcher: bool = false,
    no_window_switcher: bool = false,
    settings: bool = false,
    service: bool = false,
    toggle: bool = false,
    quit_service: bool = false,
    background: bool = false,
    dmenu: bool = false,
    prompt: ?[]const u8 = null,
    run_mode: bool,
    language: ?[]const u8,
    no_animations: bool,
    animation_interval: ?i32,
    animation_easing: ?[]const u8,
};

pub const MenuEntry = struct {
    name: []const u8,
    cmd: []const u8,
    icon: []const u8,
};

pub fn parseMenus(allocator: std.mem.Allocator, args: [][:0]u8) ![]MenuEntry {
    var menus = std.ArrayList(MenuEntry).empty;
    errdefer {
        for (menus.items) |m| {
            allocator.free(m.name);
            allocator.free(m.cmd);
            allocator.free(m.icon);
        }
        menus.deinit(allocator);
    }

    for (args) |arg_slice| {
        const arg: []const u8 = arg_slice;
        if (std.mem.startsWith(u8, arg, "--menu=")) {
            const val = arg["--menu=".len..];
            if (val.len == 0) continue;

            var it = std.mem.splitScalar(u8, val, '|');
            const name = it.first();
            const cmd = it.next() orelse continue;
            const icon = it.next() orelse "";

            try menus.append(allocator, .{
                .name = try allocator.dupe(u8, name),
                .cmd = try allocator.dupe(u8, cmd),
                .icon = try allocator.dupe(u8, icon),
            });
        }
    }

    return try menus.toOwnedSlice(allocator);
}

pub fn show_help() void {
    std.debug.print("{s}", .{help});
}

pub fn deinitMenuEntries(allocator: std.mem.Allocator, entries: []MenuEntry) void {
    for (entries) |e| {
        allocator.free(e.name);
        allocator.free(e.cmd);
        allocator.free(e.icon);
    }
    allocator.free(entries);
}

pub fn parsePluginNames(allocator: std.mem.Allocator, args: [][:0]u8) ![][]const u8 {
    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }

    for (args) |arg_slice| {
        const arg: []const u8 = arg_slice;
        if (std.mem.startsWith(u8, arg, "--plugin=")) {
            const val = arg["--plugin=".len..];
            if (val.len == 0) continue;
            try names.append(allocator, try allocator.dupe(u8, val));
        }
    }

    return try names.toOwnedSlice(allocator);
}

pub fn deinitPluginNames(allocator: std.mem.Allocator, names: [][]const u8) void {
    for (names) |n| allocator.free(n);
    allocator.free(names);
}

fn parseNonNegativeInt(text: []const u8) ?i32 {
    const val = std.fmt.parseInt(i32, text, 10) catch return null;
    if (val < 0) return null;
    return val;
}

pub fn parse(args: [][:0]u8) Config {
    var cfg: Config = .{
        .icon_size = null,
        .start_timer = false,
        .theme_reloader = false,
        .benchmark_all = false,
        .benchmark_startup = false,
        .no_bottom_bar = false,
        .no_icons = false,
        .theme = null,
        .show_actions = false,
        .actions_bottombar = false,
        .list_themes = false,
        .list_monitors = false,
        .close_on_focus_out = null,
        .show_backdrop = false,
        .window_width = null,
        .window_height = null,
        .fullscreen = false,
        .monitor = null,
        .clipboard = null,
        .url_handler = null,
        .no_dapps = false,
        .no_plugins = false,
        .run_mode = false,
        .language = null,
        .no_animations = false,
        .animation_interval = null,
        .animation_easing = null,
    };

    for (args) |arg_slice| {
        const arg: []const u8 = arg_slice;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            show_help();
            std.process.exit(0);
        } else if (std.mem.startsWith(u8, arg, "--size=")) {
            cfg.icon_size = parseNonNegativeInt(arg["--size=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--width=")) {
            cfg.window_width = parseNonNegativeInt(arg["--width=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--height=")) {
            cfg.window_height = parseNonNegativeInt(arg["--height=".len..]);
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            log.verbose = true;
        } else if (std.mem.eql(u8, arg, "--debug")) {
            cfg.start_timer = true;
            log.verbose = true;
        } else if (std.mem.eql(u8, arg, "--theme-reloader")) {
            cfg.theme_reloader = true;
        } else if (std.mem.startsWith(u8, arg, "--theme=")) {
            const val = arg["--theme=".len..];
            cfg.theme = if (val.len > 0) val else null;
        } else if (std.mem.eql(u8, arg, "--benchmark-startup")) {
            cfg.benchmark_startup = true;
        } else if (std.mem.eql(u8, arg, "--benchmark-all")) {
            cfg.benchmark_all = true;
            log.verbose = true;
        } else if (std.mem.eql(u8, arg, "--icons")) {
            cfg.no_icons = false;
        } else if (std.mem.eql(u8, arg, "--no-icons")) {
            cfg.no_icons = true;
        } else if (std.mem.eql(u8, arg, "--file-previews")) {
            cfg.file_previews = true;
        } else if (std.mem.eql(u8, arg, "--no-file-previews")) {
            cfg.file_previews = false;
        } else if (std.mem.eql(u8, arg, "--no-bottom-bar")) {
            cfg.no_bottom_bar = true;
        } else if (std.mem.eql(u8, arg, "--show-actions")) {
            cfg.show_actions = true;
        } else if (std.mem.eql(u8, arg, "--actions-bottombar")) {
            cfg.actions_bottombar = true;
        } else if (std.mem.eql(u8, arg, "--close-on-focus-out")) {
            cfg.close_on_focus_out = true;
        } else if (std.mem.eql(u8, arg, "--no-close-on-focus-out")) {
            cfg.close_on_focus_out = false;
        } else if (std.mem.eql(u8, arg, "--show-backdrop")) {
            cfg.show_backdrop = true;
        } else if (std.mem.eql(u8, arg, "--fullscreen")) {
            cfg.fullscreen = true;
        } else if (std.mem.startsWith(u8, arg, "--monitor=")) {
            cfg.monitor = parseNonNegativeInt(arg["--monitor=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--clipboard=")) {
            const val = arg["--clipboard=".len..];
            cfg.clipboard = if (val.len > 0) val else null;
        } else if (std.mem.startsWith(u8, arg, "--url-handler=")) {
            const val = arg["--url-handler=".len..];
            cfg.url_handler = if (val.len > 0) val else null;
        } else if (std.mem.eql(u8, arg, "--no-dapps")) {
            cfg.no_dapps = true;
        } else if (std.mem.eql(u8, arg, "--no-plugins")) {
            cfg.no_plugins = true;
        } else if (std.mem.eql(u8, arg, "--window-switcher")) {
            cfg.window_switcher = true;
        } else if (std.mem.eql(u8, arg, "--no-window-switcher")) {
            cfg.no_window_switcher = true;
        } else if (std.mem.eql(u8, arg, "--run")) {
            if (comptime builtin.os.tag == .windows) {
                cfg.run_mode = true;
            } else {
                std.debug.print("--run is only available on Windows\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.startsWith(u8, arg, "--language=")) {
            const val = arg["--language=".len..];
            cfg.language = if (val.len > 0) val else null;
        } else if (std.mem.eql(u8, arg, "--no-animations")) {
            cfg.no_animations = true;
        } else if (std.mem.startsWith(u8, arg, "--animation-interval=")) {
            cfg.animation_interval = parseNonNegativeInt(arg["--animation-interval=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--animation-easing=")) {
            const val = arg["--animation-easing=".len..];
            cfg.animation_easing = if (val.len > 0) val else null;
        } else if (std.mem.eql(u8, arg, "--settings")) {
            cfg.settings = true;
        } else if (std.mem.eql(u8, arg, "--service")) {
            cfg.service = true;
        } else if (std.mem.eql(u8, arg, "--toggle")) {
            cfg.toggle = true;
        } else if (std.mem.eql(u8, arg, "--quit-service")) {
            cfg.quit_service = true;
        } else if (std.mem.eql(u8, arg, "--background")) {
            cfg.background = true;
        } else if (std.mem.eql(u8, arg, "--dmenu")) {
            cfg.dmenu = true;
        } else if (std.mem.startsWith(u8, arg, "--prompt=")) {
            const val = arg["--prompt=".len..];
            cfg.prompt = if (val.len > 0) val else null;
        } else if (std.mem.eql(u8, arg, "--list-themes")) {
            cfg.list_themes = true;
        } else if (std.mem.eql(u8, arg, "--list-monitors")) {
            cfg.list_monitors = true;
        }
    }

    return cfg;
}

test "window switching can be disabled independently of plugins" {
    var no_plugins = [_:0]u8{ '-', '-', 'n', 'o', '-', 'p', 'l', 'u', 'g', 'i', 'n', 's' };
    var plugin_args = [_][:0]u8{&no_plugins};
    const plugins_disabled = parse(&plugin_args);
    try std.testing.expect(plugins_disabled.no_plugins);
    try std.testing.expect(!plugins_disabled.no_window_switcher);
    var no_windows = "--no-window-switcher".*;
    var window_args = [_][:0]u8{&no_windows};
    const windows_disabled = parse(&window_args);
    try std.testing.expect(windows_disabled.no_window_switcher);
    try std.testing.expect(!windows_disabled.window_switcher);
    try std.testing.expect(!windows_disabled.no_plugins);

    var switcher = "--window-switcher".*;
    var switcher_args = [_][:0]u8{&switcher};
    const switcher_mode = parse(&switcher_args);
    try std.testing.expect(switcher_mode.window_switcher);
    try std.testing.expect(!switcher_mode.no_window_switcher);
}

test "file preview flags preserve config unless explicitly overridden" {
    var empty = [_][:0]u8{};
    try std.testing.expect(parse(&empty).file_previews == null);
    var enable = "--file-previews".*;
    var disable = "--no-file-previews".*;
    var flags = [_][:0]u8{ &enable, &disable };
    try std.testing.expectEqual(true, parse(flags[0..1]).file_previews.?);
    try std.testing.expectEqual(false, parse(&flags).file_previews.?);
}
