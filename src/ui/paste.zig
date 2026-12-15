const std = @import("std");
const qt = @import("libqt6zig");
const log = @import("utils").log;
const keys = @import("../core/paste.zig");

const focus_delay_ms = 150;
const quit_delay_ms = 600;

var g_pending = false;
var g_busy = false;
var g_quit_after = false;
var g_timer: ?qt.QTimer = null;

pub fn available() bool {
    return keys.available();
}

pub fn pasteText(text: []const u8) bool {
    if (!keys.available()) return false;
    qt.QApplication.clipboard().setText(text);
    g_pending = true;
    return true;
}

pub fn cancel() void {
    g_pending = false;
}

pub fn takeOverClose(hide: ?*const fn () void) bool {
    if (g_busy) return true;
    if (!g_pending) return false;
    g_pending = false;
    g_busy = true;
    g_quit_after = hide == null;
    if (hide) |hide_launcher| hide_launcher() else @import("window.zig").hideForPaste();
    keys.restoreTarget();
    startTimer(focus_delay_ms, onFocused);
    return true;
}

fn startTimer(ms: i32, callback: *const fn (qt.QTimer) callconv(.c) void) void {
    if (g_timer) |old| old.deleteLater();
    const timer = qt.QTimer.new();
    timer.setSingleShot(true);
    timer.onTimeout(callback);
    timer.start(ms);
    g_timer = timer;
}

fn onFocused(_: qt.QTimer) callconv(.c) void {
    keys.sendPaste(std.heap.page_allocator) catch |err| log.info("paste: {}; the text is still on the clipboard", .{err});
    if (g_quit_after) {
        startTimer(quit_delay_ms, onDone);
    } else {
        g_busy = false;
    }
}

fn onDone(_: qt.QTimer) callconv(.c) void {
    g_busy = false;
    qt.QApplication.quit();
}

test "a waiting paste hides the launcher and holds off other closes" {
    var argc: i32 = 1;
    var arg = "zenkai".*;
    var argv = [_][:0]u8{&arg};
    const app = qt.QApplication.new(std.heap.page_allocator, &argc, &argv);
    defer app.delete();
    const Window = @import("window.zig").Window;
    var window: Window = undefined;
    window.init(std.testing.allocator, &.{}, .{ .no_animations = true }, true, true, app);
    defer window.deinit();
    window.show();

    try std.testing.expect(!takeOverClose(null));
    g_pending = true;
    try std.testing.expect(takeOverClose(null));
    try std.testing.expect(!window.widget.isVisible());
    try std.testing.expect(takeOverClose(null));

    if (g_timer) |timer| timer.delete();
    g_timer = null;
    g_busy = false;
    try std.testing.expect(!takeOverClose(null));
}
