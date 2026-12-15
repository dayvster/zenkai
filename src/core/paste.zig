const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const system_commands = @import("system_commands.zig");

pub fn available() bool {
    return switch (builtin.os.tag) {
        .windows, .macos => true,
        .linux => linux.plan() != null,
        else => false,
    };
}

pub fn rememberTarget() void {
    switch (builtin.os.tag) {
        .windows => windows.remember(),
        .macos => macos.remember(),
        else => {},
    }
}

pub fn restoreTarget() void {
    switch (builtin.os.tag) {
        .windows => windows.restore(),
        .macos => macos.restore(),
        else => {},
    }
}

pub fn sendPaste(allocator: std.mem.Allocator) !void {
    switch (builtin.os.tag) {
        .windows => return windows.sendPaste(),
        .macos => return macos.sendPaste(),
        .linux => {
            const found = linux.plan() orelse return error.NoPasteTool;
            return utils.spawnTool(found.argv()[0], found.argv()[1..], allocator);
        },
        else => return error.UnsupportedPlatform,
    }
}

pub const Plan = system_commands.Plan;

pub const Env = struct {
    wayland: bool = false,
    x11: bool = false,
    desktop: system_commands.Desktop = .other,
    ydotoold: bool = false,

    pub fn fromProcess() Env {
        return .{
            .wayland = std.c.getenv("WAYLAND_DISPLAY") != null,
            .x11 = std.c.getenv("DISPLAY") != null,
            .desktop = system_commands.Env.fromProcess().desktop(),
            .ydotoold = ydotoolSocketExists(),
        };
    }
};

fn candidates(env: Env) []const []const []const u8 {
    const wtype: []const []const u8 = &.{ "wtype", "-M", "ctrl", "-k", "v", "-m", "ctrl" };
    const xdotool: []const []const u8 = &.{ "xdotool", "key", "--clearmodifiers", "ctrl+v" };
    const ydotool: []const []const u8 = &.{ "ydotool", "key", "29:1", "47:1", "47:0", "29:0" };

    if (env.wayland) {
        return switch (env.desktop) {
            .gnome, .budgie, .kde => &.{ydotool},
            else => &.{ wtype, ydotool },
        };
    }
    if (env.x11) return &.{ xdotool, ydotool };
    return &.{};
}

pub fn resolve(env: Env, has: *const fn ([]const u8) bool) ?Plan {
    for (candidates(env)) |candidate| {
        if (std.mem.eql(u8, candidate[0], "ydotool") and !env.ydotoold) continue;
        if (!has(candidate[0])) continue;
        var found: Plan = .{};
        for (candidate) |arg| {
            found.args[found.len] = arg;
            found.len += 1;
        }
        return found;
    }
    return null;
}

const linux = struct {
    var cached: ??Plan = null;

    fn plan() ?Plan {
        if (cached == null) cached = resolve(Env.fromProcess(), installed);
        return cached.?;
    }

    fn installed(name: []const u8) bool {
        const path = utils.toolPath(std.heap.page_allocator, name) orelse return false;
        std.heap.page_allocator.free(path);
        return true;
    }
};

fn ydotoolSocketExists() bool {
    if (std.c.getenv("YDOTOOL_SOCKET")) |path| return std.c.access(path, 0) == 0;
    if (std.c.getenv("XDG_RUNTIME_DIR")) |dir| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&buf, "{s}/.ydotool_socket", .{std.mem.span(dir)}, 0)) |path| {
            if (std.c.access(path, 0) == 0) return true;
        } else |_| {}
    }
    return std.c.access("/tmp/.ydotool_socket", 0) == 0;
}

const windows = struct {
    const HWND = *anyopaque;

    extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
    extern "user32" fn SetForegroundWindow(hwnd: HWND) callconv(.winapi) i32;
    extern "user32" fn IsWindow(hwnd: HWND) callconv(.winapi) i32;
    extern "user32" fn GetWindowThreadProcessId(hwnd: HWND, process_id: *u32) callconv(.winapi) u32;
    extern "user32" fn SendInput(count: u32, inputs: [*]const Input, size: i32) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

    const INPUT_KEYBOARD = 1;
    const KEYEVENTF_KEYUP = 0x2;
    const VK_CONTROL = 0x11;
    const VK_V = 0x56;

    const KeyboardInput = extern struct {
        vk: u16,
        scan: u16 = 0,
        flags: u32 = 0,
        time: u32 = 0,
        extra_info: usize = 0,
    };
    const MouseInput = extern struct { dx: i32, dy: i32, data: u32, flags: u32, time: u32, extra_info: usize };
    const Input = extern struct {
        type: u32 = INPUT_KEYBOARD,
        data: extern union { ki: KeyboardInput, mi: MouseInput },
    };

    var target: ?HWND = null;

    fn remember() void {
        const hwnd = GetForegroundWindow() orelse return;
        var pid: u32 = 0;
        _ = GetWindowThreadProcessId(hwnd, &pid);
        if (pid == GetCurrentProcessId()) return;
        target = hwnd;
    }

    fn restore() void {
        const hwnd = target orelse return;
        if (IsWindow(hwnd) != 0) _ = SetForegroundWindow(hwnd);
    }

    fn key(vk: u16, up: bool) Input {
        return .{ .data = .{ .ki = .{ .vk = vk, .flags = if (up) KEYEVENTF_KEYUP else 0 } } };
    }

    fn sendPaste() !void {
        const inputs = [_]Input{ key(VK_CONTROL, false), key(VK_V, false), key(VK_V, true), key(VK_CONTROL, true) };
        if (SendInput(inputs.len, &inputs, @sizeOf(Input)) != inputs.len) return error.SendInputFailed;
    }
};

const macos = struct {
    const objc = utils.macos;
    const Ref = *const anyopaque;

    extern "ApplicationServices" fn CGPreflightPostEventAccess() bool;
    extern "ApplicationServices" fn CGRequestPostEventAccess() bool;
    extern "ApplicationServices" fn CGEventCreateKeyboardEvent(source: ?Ref, key: u16, down: bool) ?Ref;
    extern "ApplicationServices" fn CGEventSetFlags(event: Ref, flags: u64) void;
    extern "ApplicationServices" fn CGEventPost(tap: u32, event: Ref) void;
    extern "CoreFoundation" fn CFRelease(value: Ref) void;

    const kVK_ANSI_V = 0x09;
    const kCGEventFlagMaskCommand = 0x00100000;
    const kCGHIDEventTap = 0;
    const NSApplicationActivateIgnoringOtherApps: usize = 1 << 1;

    var target: objc.Object = null;

    fn remember() void {
        const workspace = objc.send(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
        const app = objc.send(objc.Object, workspace, "frontmostApplication", .{});
        if (app == null) return;
        if (objc.send(i32, app, "processIdentifier", .{}) == std.c.getpid()) return;
        if (target != null) objc.send(void, target, "release", .{});
        target = objc.send(objc.Object, app, "retain", .{});
    }

    fn restore() void {
        if (target == null) return;
        _ = objc.send(u8, target, "activateWithOptions:", .{NSApplicationActivateIgnoringOtherApps});
    }

    fn sendPaste() !void {
        if (!CGPreflightPostEventAccess()) {
            _ = CGRequestPostEventAccess();
            return error.NoAccessibilityAccess;
        }
        for ([_]bool{ true, false }) |down| {
            const event = CGEventCreateKeyboardEvent(null, kVK_ANSI_V, down) orelse return error.OutOfMemory;
            defer CFRelease(event);
            CGEventSetFlags(event, kCGEventFlagMaskCommand);
            CGEventPost(kCGHIDEventTap, event);
        }
    }
};

fn expectPlan(expected: []const []const u8, found: ?Plan) !void {
    const got = found orelse return error.TestExpectedPlan;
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

test "Wayland pastes with wtype, then ydotool" {
    Tools.present = &.{ "wtype", "ydotool", "xdotool" };
    try expectPlan(&.{ "wtype", "-M", "ctrl", "-k", "v", "-m", "ctrl" }, resolve(.{ .wayland = true, .x11 = true, .desktop = .hyprland, .ydotoold = true }, Tools.has));
    try expectPlan(&.{ "wtype", "-M", "ctrl", "-k", "v", "-m", "ctrl" }, resolve(.{ .wayland = true, .desktop = .sway }, Tools.has));
    Tools.present = &.{ "ydotool", "xdotool" };
    try expectPlan(&.{ "ydotool", "key", "29:1", "47:1", "47:0", "29:0" }, resolve(.{ .wayland = true, .desktop = .niri, .ydotoold = true }, Tools.has));
    Tools.present = &.{"xdotool"};
    try std.testing.expect(resolve(.{ .wayland = true, .x11 = true, .desktop = .niri }, Tools.has) == null);
}

test "GNOME and KDE on Wayland need ydotool with its daemon running" {
    Tools.present = &.{ "wtype", "ydotool" };
    try std.testing.expect(resolve(.{ .wayland = true, .desktop = .kde }, Tools.has) == null);
    try expectPlan(&.{ "ydotool", "key", "29:1", "47:1", "47:0", "29:0" }, resolve(.{ .wayland = true, .desktop = .gnome, .ydotoold = true }, Tools.has));
}

test "X11 pastes with xdotool, then ydotool" {
    Tools.present = &.{ "xdotool", "ydotool" };
    try expectPlan(&.{ "xdotool", "key", "--clearmodifiers", "ctrl+v" }, resolve(.{ .x11 = true, .desktop = .xfce }, Tools.has));
    Tools.present = &.{"ydotool"};
    try expectPlan(&.{ "ydotool", "key", "29:1", "47:1", "47:0", "29:0" }, resolve(.{ .x11 = true, .ydotoold = true }, Tools.has));
    Tools.present = &.{};
    try std.testing.expect(resolve(.{ .x11 = true }, Tools.has) == null);
    try std.testing.expect(resolve(.{}, Tools.has) == null);
}

test "each platform's paste compiles" {
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 8) 40 else 28), @sizeOf(windows.Input));
    _ = &sendPaste;
    _ = &rememberTarget;
    _ = &restoreTarget;
}
