//! System commands in the main search: lock, sleep, log out, restart, shut down and empty
//! trash.
//!
//! Windows and macOS each have one way to do each of these, so they call it directly.
//! On Linux the distribution makes no difference. What does:
//!
//! - The init system, for sleep, restart and shut down. Where systemd runs
//!   (/run/systemd/system exists) that's `systemctl`; elsewhere, such as Void, Artix, Alpine
//!   or Gentoo with OpenRC, it's elogind's `loginctl`, which takes the same verbs.
//! - The desktop or compositor, for lock and log out. Each ships its own locker and session
//!   manager. It's read from the sockets that Hyprland, niri, sway and i3 set, then from
//!   XDG_CURRENT_DESKTOP; `loginctl lock-session` is the fallback for lock, since GNOME, KDE
//!   and any idle daemon that listens to logind (hypridle, swayidle) lock on it.
//! - Nothing, for the trash: `gio trash --empty` when GLib is installed, otherwise zenkai
//!   empties the freedesktop trash folders itself.
//!
//! On Linux a command is offered only when one of its tools is installed, so a row that
//! can't work never shows up.

const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");

pub const Command = enum { lock, sleep, log_out, restart, shut_down, empty_trash };

pub const all = std.enums.values(Command);

pub const Info = struct {
    title: []const u8,
    /// Drawn from src/assets/icons/system; an empty file falls back to this theme icon.
    svg: []const u8,
    icon: []const u8,
    keywords: []const []const u8,
    /// Shown after the first Enter on a command that needs a second one, which is every
    /// command you can't take back.
    confirm: ?[]const u8 = null,
};

const recycle_bin = builtin.os.tag == .windows;

fn icon(comptime name: []const u8) []const u8 {
    return @embedFile("../assets/icons/system/" ++ name ++ ".svg");
}

pub fn info(command: Command) Info {
    return switch (command) {
        .lock => .{ .title = "Lock screen", .svg = icon("lock"), .icon = "system-lock-screen", .keywords = &.{ "lock", "screen lock" } },
        .sleep => .{ .title = "Sleep", .svg = icon("sleep"), .icon = "system-suspend", .keywords = &.{"suspend"} },
        .log_out => .{
            .title = "Log out",
            .svg = icon("log-out"),
            .icon = "system-log-out",
            .keywords = &.{ "logout", "log off", "logoff", "sign out", "signout" },
            .confirm = "Press Enter again to log out",
        },
        .restart => .{
            .title = "Restart",
            .svg = icon("restart"),
            .icon = "system-reboot",
            .keywords = &.{"reboot"},
            .confirm = "Press Enter again to restart",
        },
        .shut_down => .{
            .title = "Shut down",
            .svg = icon("shut-down"),
            .icon = "system-shutdown",
            .keywords = &.{ "shutdown", "power off", "poweroff", "turn off" },
            .confirm = "Press Enter again to shut down",
        },
        .empty_trash => .{
            .title = if (recycle_bin) "Empty Recycle Bin" else "Empty trash",
            .svg = icon("empty-trash"),
            .icon = "user-trash-full",
            .keywords = &.{ "trash", "recycle bin", "bin", "empty trash" },
            .confirm = if (recycle_bin) "Press Enter again to empty the Recycle Bin" else "Press Enter again to empty the trash",
        },
    };
}

/// True when the query starts the command's title, a word in it, or one of its keywords.
/// Two letters at least, so a single letter doesn't fill the list with power options.
pub fn matches(command: Command, query: []const u8) bool {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len < 2) return false;
    const details = info(command);
    var words = std.mem.tokenizeScalar(u8, details.title, ' ');
    if (startsWithIgnoreCase(details.title, q)) return true;
    while (words.next()) |word| if (startsWithIgnoreCase(word, q)) return true;
    for (details.keywords) |keyword| if (startsWithIgnoreCase(keyword, q)) return true;
    return false;
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// The list's state: whether system commands are on, which one waits for its second Enter,
/// and on Linux which ones have a tool installed, looked up once on first use.
pub const Search = struct {
    enabled: bool = false,
    armed: ?Command = null,
    available: ?[all.len]bool = null,

    pub fn offers(self: *Search, command: Command, query: []const u8) bool {
        return matches(command, query) and self.isAvailable(command);
    }

    /// Whether the command is turned on and its tools are installed, whatever was typed.
    pub fn isAvailable(self: *Search, command: Command) bool {
        if (!self.enabled) return false;
        if (comptime builtin.os.tag != .linux) return true;
        if (self.available == null) {
            const env = Env.fromProcess();
            var found: [all.len]bool = undefined;
            for (all, 0..) |each, i| found[i] = each == .empty_trash or resolve(each, env, installed) != null;
            self.available = found;
        }
        return self.available.?[@backingInt(command)];
    }

    pub fn label(self: *const Search, command: Command) []const u8 {
        const details = info(command);
        if (self.armed == command) return details.confirm orelse details.title;
        return details.title;
    }

    /// Runs the command, unless it needs a second Enter and hasn't had one: then it's armed
    /// and `.armed` comes back, so the list can show the confirmation.
    pub fn activate(self: *Search, command: Command, allocator: std.mem.Allocator) !enum { ran, armed } {
        if (info(command).confirm != null and self.armed != command) {
            self.armed = command;
            return .armed;
        }
        self.armed = null;
        try run(command, allocator);
        return .ran;
    }
};

pub fn run(command: Command, allocator: std.mem.Allocator) !void {
    switch (builtin.os.tag) {
        .windows => return windows.run(command),
        .macos => return macos.run(command, allocator),
        .linux => {
            const env = Env.fromProcess();
            if (resolve(command, env, installed)) |plan| {
                return utils.spawnTool(plan.argv()[0], plan.argv()[1..], allocator);
            }
            if (command == .empty_trash) return emptyXdgTrash(allocator);
            return error.NoToolForCommand;
        },
        else => return error.UnsupportedPlatform,
    }
}

// ---------------------------------------------------------------------------------------
// Linux

pub const Desktop = enum { gnome, budgie, kde, xfce, cinnamon, mate, lxqt, hyprland, niri, sway, i3, other };

pub const Env = struct {
    /// XDG_CURRENT_DESKTOP, such as "ubuntu:GNOME", "KDE" or "Hyprland".
    current_desktop: []const u8 = "",
    hyprland: bool = false,
    niri: bool = false,
    sway: bool = false,
    i3: bool = false,
    systemd: bool = false,
    session_id: ?[]const u8 = null,

    pub fn fromProcess() Env {
        return .{
            .current_desktop = getenv("XDG_CURRENT_DESKTOP") orelse "",
            .hyprland = getenv("HYPRLAND_INSTANCE_SIGNATURE") != null,
            .niri = getenv("NIRI_SOCKET") != null,
            .sway = getenv("SWAYSOCK") != null,
            .i3 = getenv("I3SOCK") != null,
            .systemd = std.c.access("/run/systemd/system", 0) == 0,
            .session_id = getenv("XDG_SESSION_ID"),
        };
    }

    pub fn desktop(self: Env) Desktop {
        // A compositor's own socket is the surest sign; XDG_CURRENT_DESKTOP is often stale
        // in a terminal started from another session.
        if (self.hyprland) return .hyprland;
        if (self.niri) return .niri;
        if (self.sway) return .sway;
        var names = std.mem.tokenizeScalar(u8, self.current_desktop, ':');
        while (names.next()) |name| {
            const known = [_]struct { []const u8, Desktop }{
                .{ "GNOME", .gnome },       .{ "Unity", .gnome }, .{ "Budgie", .budgie },
                .{ "KDE", .kde },           .{ "XFCE", .xfce },   .{ "X-Cinnamon", .cinnamon },
                .{ "Cinnamon", .cinnamon }, .{ "MATE", .mate },   .{ "LXQt", .lxqt },
                .{ "Hyprland", .hyprland }, .{ "niri", .niri },   .{ "sway", .sway },
                .{ "i3", .i3 },
            };
            for (known) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
        }
        if (self.i3) return .i3;
        return .other;
    }
};

fn getenv(name: [:0]const u8) ?[]const u8 {
    const value = std.mem.span(std.c.getenv(name) orelse return null);
    return if (value.len == 0) null else value;
}

fn installed(name: []const u8) bool {
    const path = utils.toolPath(std.heap.page_allocator, name) orelse return false;
    std.heap.page_allocator.free(path);
    return true;
}

/// A command line with no allocation behind it.
pub const Plan = struct {
    args: [8][]const u8 = undefined,
    len: usize = 0,

    pub fn argv(self: *const Plan) []const []const u8 {
        return self.args[0..self.len];
    }
};

/// Stands for $XDG_SESSION_ID; a candidate that needs it is skipped when it isn't set.
const session_id = "\x00session";

const Candidates = []const []const []const u8;

fn candidates(command: Command, desktop: Desktop, systemd: bool) Candidates {
    return switch (command) {
        .lock => switch (desktop) {
            .hyprland => &.{&.{"hyprlock"}},
            .niri, .sway => &.{&.{ "swaylock", "-f" }},
            .i3 => &.{&.{"i3lock"}},
            .xfce => &.{&.{"xflock4"}},
            .cinnamon => &.{&.{ "cinnamon-screensaver-command", "--lock" }},
            .mate => &.{&.{ "mate-screensaver-command", "--lock" }},
            .gnome, .budgie, .kde, .lxqt, .other => &.{},
        },
        .sleep => if (systemd) &.{&.{ "systemctl", "suspend" }} else &.{},
        .restart => if (systemd) &.{&.{ "systemctl", "reboot" }} else &.{},
        .shut_down => if (systemd) &.{&.{ "systemctl", "poweroff" }} else &.{},
        .log_out => switch (desktop) {
            .gnome => &.{&.{ "gnome-session-quit", "--logout", "--no-prompt" }},
            .budgie => &.{ &.{ "budgie-session-quit", "--logout", "--no-prompt" }, &.{ "gnome-session-quit", "--logout", "--no-prompt" } },
            .kde => &.{
                &.{ "qdbus6", "org.kde.Shutdown", "/Shutdown", "logout" },
                &.{ "qdbus", "org.kde.Shutdown", "/Shutdown", "logout" },
                &.{ "dbus-send", "--session", "--type=method_call", "--dest=org.kde.Shutdown", "/Shutdown", "org.kde.Shutdown.logout" },
            },
            .xfce => &.{&.{ "xfce4-session-logout", "--logout", "--fast" }},
            .cinnamon => &.{&.{ "cinnamon-session-quit", "--logout", "--no-prompt" }},
            .mate => &.{&.{ "mate-session-save", "--logout" }},
            .lxqt => &.{&.{ "lxqt-leave", "--logout" }},
            .hyprland => &.{&.{ "hyprctl", "dispatch", "exit" }},
            .niri => &.{&.{ "niri", "msg", "action", "quit", "--skip-confirmation" }},
            .sway => &.{&.{ "swaymsg", "exit" }},
            .i3 => &.{&.{ "i3-msg", "exit" }},
            .other => &.{},
        },
        .empty_trash => &.{&.{ "gio", "trash", "--empty" }},
    };
}

/// Tried after the desktop's own tools. logind, systemd's or elogind, does these on any
/// desktop; GNOME, KDE and idle daemons such as hypridle and swayidle lock on lock-session.
fn fallbacks(command: Command) Candidates {
    return switch (command) {
        .lock => &.{ &.{ "loginctl", "lock-session" }, &.{ "xdg-screensaver", "lock" } },
        .sleep => &.{&.{ "loginctl", "suspend" }},
        .restart => &.{&.{ "loginctl", "reboot" }},
        .shut_down => &.{&.{ "loginctl", "poweroff" }},
        .log_out => &.{&.{ "loginctl", "terminate-session", session_id }},
        .empty_trash => &.{},
    };
}

/// The first command line for `command` whose tool `has` finds, or null when none is there.
pub fn resolve(command: Command, env: Env, has: *const fn ([]const u8) bool) ?Plan {
    for ([_]Candidates{ candidates(command, env.desktop(), env.systemd), fallbacks(command) }) |list| {
        outer: for (list) |candidate| {
            var plan: Plan = .{};
            for (candidate) |arg| {
                plan.args[plan.len] = if (std.mem.eql(u8, arg, session_id)) env.session_id orelse continue :outer else arg;
                plan.len += 1;
            }
            if (has(plan.args[0])) return plan;
        }
    }
    return null;
}

/// Empties the home trash and the trash of every mounted volume, as the freedesktop trash
/// specification lays them out: $XDG_DATA_HOME/Trash, $mount/.Trash/$uid and
/// $mount/.Trash-$uid, each with files/ and info/.
fn emptyXdgTrash(allocator: std.mem.Allocator) !void {
    const home_trash = if (getenv("XDG_DATA_HOME")) |data|
        try std.fmt.allocPrint(allocator, "{s}/Trash", .{data})
    else if (getenv("HOME")) |home|
        try std.fmt.allocPrint(allocator, "{s}/.local/share/Trash", .{home})
    else
        return error.NoHome;
    defer allocator.free(home_trash);
    emptyTrashDir(home_trash);

    const mounts = readProcFile(allocator, "/proc/self/mounts") catch return;
    defer allocator.free(mounts);
    const uid = std.c.getuid();
    var lines = std.mem.tokenizeScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        const raw_point = fields.next() orelse continue;
        var point_buf: [std.fs.max_path_bytes]u8 = undefined;
        const point = unescapeMountPoint(raw_point, &point_buf) orelse continue;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = if (std.mem.eql(u8, point, "/")) "" else point;
        if (std.fmt.bufPrint(&path_buf, "{s}/.Trash/{d}", .{ root, uid })) |path| emptyTrashDir(path) else |_| {}
        if (std.fmt.bufPrint(&path_buf, "{s}/.Trash-{d}", .{ root, uid })) |path| emptyTrashDir(path) else |_| {}
    }
}

fn emptyTrashDir(path: []const u8) void {
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    var trash = std.Io.Dir.cwd().openDir(io, path, .{}) catch return;
    defer trash.close(io);
    for ([_][]const u8{ "files", "info" }) |sub| {
        trash.deleteTree(io, sub) catch |err| {
            utils.log.info("empty trash: can't clear {s}/{s}: {}", .{ path, sub, err });
            continue;
        };
        trash.createDirPath(io, sub) catch {};
    }
    trash.deleteFile(io, "directorysizes") catch {};
}

fn readProcFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.Reader.init(file, io, &buf);
    return reader.interface.allocRemaining(allocator, .limited(4 * 1024 * 1024));
}

/// /proc/self/mounts writes space, tab, newline and backslash in paths as \040-style octal.
fn unescapeMountPoint(raw: []const u8, out: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (len += 1) {
        if (len >= out.len) return null;
        if (raw[i] == '\\' and i + 3 < raw.len) {
            out[len] = std.fmt.parseInt(u8, raw[i + 1 .. i + 4], 8) catch return null;
            i += 4;
        } else {
            out[len] = raw[i];
            i += 1;
        }
    }
    return out[0..len];
}

// ---------------------------------------------------------------------------------------
// Windows

const windows = struct {
    const BOOL = i32;
    const HANDLE = *anyopaque;

    extern "user32" fn LockWorkStation() callconv(.winapi) BOOL;
    extern "user32" fn ExitWindowsEx(flags: u32, reason: u32) callconv(.winapi) BOOL;
    extern "powrprof" fn SetSuspendState(hibernate: u8, force: u8, wake_events_disabled: u8) callconv(.winapi) u8;
    extern "shell32" fn SHEmptyRecycleBinW(hwnd: ?*anyopaque, root_path: ?[*:0]const u16, flags: u32) callconv(.winapi) i32;
    extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn LookupPrivilegeValueW(system: ?[*:0]const u16, name: [*:0]const u16, luid: *Luid) callconv(.winapi) BOOL;
    extern "advapi32" fn AdjustTokenPrivileges(token: HANDLE, disable_all: BOOL, new: *const TokenPrivileges, length: u32, previous: ?*anyopaque, returned: ?*u32) callconv(.winapi) BOOL;

    const Luid = extern struct { low: u32, high: i32 };
    const TokenPrivileges = extern struct { count: u32, luid: Luid, attributes: u32 };

    const EWX_LOGOFF = 0x0;
    const EWX_SHUTDOWN = 0x1;
    const EWX_REBOOT = 0x2;
    const EWX_POWEROFF = 0x8;
    // SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_MINOR_OTHER | SHTDN_REASON_FLAG_PLANNED
    const reason_planned = 0x80000000;
    const SHERB_NOCONFIRMATION = 0x1;
    const SHERB_NOPROGRESSUI = 0x2;
    const SHERB_NOSOUND = 0x4;
    const S_OK = 0;
    // E_UNEXPECTED: what SHEmptyRecycleBinW returns when the bin is already empty.
    const E_UNEXPECTED: i32 = @bitCast(@as(u32, 0x8000FFFF));

    fn run(command: Command) !void {
        switch (command) {
            .lock => if (LockWorkStation() == 0) return error.LockFailed,
            .sleep => if (SetSuspendState(0, 0, 0) == 0) return error.SleepFailed,
            .log_out => if (ExitWindowsEx(EWX_LOGOFF, 0) == 0) return error.LogOutFailed,
            .restart => {
                try enableShutdownPrivilege();
                if (ExitWindowsEx(EWX_REBOOT, reason_planned) == 0) return error.RestartFailed;
            },
            .shut_down => {
                try enableShutdownPrivilege();
                if (ExitWindowsEx(EWX_SHUTDOWN | EWX_POWEROFF, reason_planned) == 0) return error.ShutDownFailed;
            },
            .empty_trash => {
                const result = SHEmptyRecycleBinW(null, null, SHERB_NOCONFIRMATION | SHERB_NOPROGRESSUI | SHERB_NOSOUND);
                if (result != S_OK and result != E_UNEXPECTED) return error.EmptyRecycleBinFailed;
            },
        }
    }

    /// Restart and shut down need SeShutdownPrivilege, which every account holds but no
    /// process has switched on.
    fn enableShutdownPrivilege() !void {
        const TOKEN_ADJUST_PRIVILEGES = 0x20;
        const TOKEN_QUERY = 0x8;
        const SE_PRIVILEGE_ENABLED = 0x2;
        const current_process: HANDLE = @ptrFromInt(std.math.maxInt(usize));
        var token: HANDLE = undefined;
        if (OpenProcessToken(current_process, TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &token) == 0) return error.NoProcessToken;
        defer std.os.windows.CloseHandle(@ptrCast(token));
        var privileges: TokenPrivileges = .{ .count = 1, .luid = undefined, .attributes = SE_PRIVILEGE_ENABLED };
        if (LookupPrivilegeValueW(null, std.unicode.utf8ToUtf16LeStringLiteral("SeShutdownPrivilege"), &privileges.luid) == 0) return error.NoShutdownPrivilege;
        if (AdjustTokenPrivileges(token, 0, &privileges, 0, null, null) == 0) return error.NoShutdownPrivilege;
    }
};

// ---------------------------------------------------------------------------------------
// macOS

const macos = struct {
    fn run(command: Command, allocator: std.mem.Allocator) !void {
        switch (command) {
            .lock => {
                // What the menu bar's Lock Screen calls. CGSession, the old way, is gone
                // since Big Sur; if this private symbol goes too, turning the display off
                // locks when a password is required after sleep.
                if (lockScreenImmediate()) return;
                return utils.spawnTool("/usr/bin/pmset", &.{"displaysleepnow"}, allocator);
            },
            .sleep => return utils.spawnTool("/usr/bin/pmset", &.{"sleepnow"}, allocator),
            // Apple events to loginwindow do these without the 60-second countdown dialog.
            .log_out => return osascript("tell application \"loginwindow\" to \u{00AB}event aevtrlgo\u{00BB}", allocator),
            .restart => return osascript("tell application \"loginwindow\" to \u{00AB}event aevtrrst\u{00BB}", allocator),
            .shut_down => return osascript("tell application \"loginwindow\" to \u{00AB}event aevtrsdn\u{00BB}", allocator),
            .empty_trash => return osascript("tell application \"Finder\" to empty trash", allocator),
        }
    }

    fn osascript(script: []const u8, allocator: std.mem.Allocator) !void {
        return utils.spawnTool("/usr/bin/osascript", &.{ "-e", script }, allocator);
    }

    fn lockScreenImmediate() bool {
        var login = std.DynLib.open("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login") catch return false;
        defer login.close();
        const lock = login.lookup(*const fn () callconv(.c) c_int, "SACLockScreenImmediate") orelse return false;
        _ = lock();
        return true;
    }
};

// ---------------------------------------------------------------------------------------
// Tests

test "queries match the start of a title, a word in it, or a keyword" {
    try std.testing.expect(matches(.shut_down, "shut"));
    try std.testing.expect(matches(.shut_down, "DOWN"));
    try std.testing.expect(matches(.shut_down, "poweroff"));
    try std.testing.expect(matches(.restart, "reboot"));
    try std.testing.expect(matches(.log_out, "sign out"));
    try std.testing.expect(matches(.lock, " lock screen "));
    try std.testing.expect(matches(.empty_trash, "trash"));
    try std.testing.expect(matches(.sleep, "susp"));
    try std.testing.expect(!matches(.sleep, "s"));
    try std.testing.expect(!matches(.restart, "art"));
    try std.testing.expect(!matches(.shut_down, "firefox"));
}

test "commands you can't take back need a second Enter" {
    var search: Search = .{ .enabled = true };
    try std.testing.expectEqualStrings("Shut down", search.label(.shut_down));
    // The first Enter arms it and runs nothing, so this test is safe to run.
    try std.testing.expect(try search.activate(.shut_down, std.testing.allocator) == .armed);
    try std.testing.expectEqualStrings("Press Enter again to shut down", search.label(.shut_down));
    try std.testing.expectEqualStrings("Restart", search.label(.restart));
    try std.testing.expect(info(.lock).confirm == null);
    try std.testing.expect(info(.sleep).confirm == null);
    for ([_]Command{ .log_out, .restart, .shut_down, .empty_trash }) |command| try std.testing.expect(info(command).confirm != null);
}

test "the desktop comes from compositor sockets first, then XDG_CURRENT_DESKTOP" {
    try std.testing.expectEqual(Desktop.gnome, (Env{ .current_desktop = "ubuntu:GNOME" }).desktop());
    try std.testing.expectEqual(Desktop.budgie, (Env{ .current_desktop = "Budgie:GNOME" }).desktop());
    try std.testing.expectEqual(Desktop.cinnamon, (Env{ .current_desktop = "X-Cinnamon" }).desktop());
    try std.testing.expectEqual(Desktop.kde, (Env{ .current_desktop = "KDE" }).desktop());
    try std.testing.expectEqual(Desktop.hyprland, (Env{ .current_desktop = "KDE", .hyprland = true }).desktop());
    try std.testing.expectEqual(Desktop.i3, (Env{ .i3 = true }).desktop());
    try std.testing.expectEqual(Desktop.other, (Env{ .current_desktop = "COSMIC" }).desktop());
}

fn expectPlan(expected: []const []const u8, plan: ?Plan) !void {
    const got = plan orelse return error.TestExpectedPlan;
    try std.testing.expectEqual(expected.len, got.len);
    for (expected, got.argv()) |want, have| try std.testing.expectEqualStrings(want, have);
}

const Tools = struct {
    var present: []const []const u8 = &.{};
    fn has(name: []const u8) bool {
        for (present) |tool| if (std.mem.eql(u8, tool, name)) return true;
        return false;
    }
};

test "power commands follow the init system, not the distribution" {
    Tools.present = &.{ "systemctl", "loginctl" };
    try expectPlan(&.{ "systemctl", "suspend" }, resolve(.sleep, .{ .systemd = true }, Tools.has));
    try expectPlan(&.{ "loginctl", "poweroff" }, resolve(.shut_down, .{ .systemd = false }, Tools.has));
    Tools.present = &.{};
    try std.testing.expect(resolve(.restart, .{ .systemd = false }, Tools.has) == null);
}

test "lock and log out follow the desktop, with logind as the fallback" {
    Tools.present = &.{ "hyprlock", "hyprctl", "loginctl", "swaylock", "qdbus6" };
    try expectPlan(&.{"hyprlock"}, resolve(.lock, .{ .hyprland = true }, Tools.has));
    try expectPlan(&.{ "hyprctl", "dispatch", "exit" }, resolve(.log_out, .{ .hyprland = true }, Tools.has));
    try expectPlan(&.{ "swaylock", "-f" }, resolve(.lock, .{ .sway = true }, Tools.has));
    try expectPlan(&.{ "loginctl", "lock-session" }, resolve(.lock, .{ .current_desktop = "GNOME" }, Tools.has));
    try expectPlan(&.{ "qdbus6", "org.kde.Shutdown", "/Shutdown", "logout" }, resolve(.log_out, .{ .current_desktop = "KDE" }, Tools.has));
    // No session manager of its own: end the logind session, when there is one to name.
    try expectPlan(&.{ "loginctl", "terminate-session", "4" }, resolve(.log_out, .{ .current_desktop = "COSMIC", .session_id = "4" }, Tools.has));
    try std.testing.expect(resolve(.log_out, .{ .current_desktop = "COSMIC" }, Tools.has) == null);
}

test "mount points in /proc/self/mounts are unescaped" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/media/USB Disk", unescapeMountPoint("/media/USB\\040Disk", &buf).?);
    try std.testing.expectEqualStrings("/", unescapeMountPoint("/", &buf).?);
}

test "each platform's commands compile" {
    _ = &run;
}

test "every command has an icon" {
    for (all) |command| try std.testing.expect(std.mem.indexOf(u8, info(command).svg, "<svg") != null);
}
