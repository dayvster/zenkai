//! `zenkai --install NAME`, `--uninstall NAME`, `--search [TERM]`, `--update` and
//! `--installed`: the plugin index from the command line (plugins/registry.zig). These run
//! before Qt starts and exit.
const std = @import("std");
const builtin = @import("builtin");
const plugins = @import("plugins");
const config = @import("config");
const registry = plugins.registry;

const Command = enum { install, uninstall, search, update, installed };

const usage =
    \\Plugin index:
    \\  zenkai --search [TERM]        List plugins in the index (all, or those matching TERM)
    \\  zenkai --install NAME...      Download plugins from the index and install them
    \\  zenkai --uninstall NAME...    Remove plugins installed with --install
    \\  zenkai --update               Reinstall installed plugins whose index version changed
    \\  zenkai --installed            List plugins installed with --install
    \\  --index=URL|PATH              Use another index (default: the zenkai-plugins repository)
    \\
;

/// Runs a plugin index command when the arguments have one. Returns false otherwise.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) bool {
    var command: ?Command = null;
    var index: []const u8 = registry.default_index;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--index=")) {
            index = arg["--index=".len..];
        } else if (std.mem.startsWith(u8, arg, "--") and arg.len > 2) {
            const name = arg[2..];
            const eq = std.mem.indexOfScalar(u8, name, '=');
            const flag = std.meta.stringToEnum(Command, if (eq) |i| name[0..i] else name) orelse continue;
            command = flag;
            if (eq) |i| names.append(gpa, name[i + 1 ..]) catch {};
        } else if (command != null) {
            names.append(gpa, arg) catch {};
        }
    }
    const cmd = command orelse return false;
    var out: Output = .{};
    const ok = execute(gpa, io, &out, cmd, index, names.items) catch |err| blk: {
        out.print("zenkai: {s}\n", .{describe(err)});
        break :blk false;
    };
    std.process.exit(if (ok) 0 else 1);
}

fn pluginsDir(gpa: std.mem.Allocator) ![]u8 {
    // The first directory zenkai loads user plugins from (plugins.pluginDirs).
    return if (comptime builtin.os.tag == .windows) config.userPluginConfigDir(gpa) else config.userPluginDataDir(gpa);
}

fn execute(gpa: std.mem.Allocator, io: std.Io, out: *Output, cmd: Command, index_location: []const u8, names: []const []const u8) !bool {
    const dir = try pluginsDir(gpa);
    defer gpa.free(dir);
    var fetcher: registry.Fetcher = .{ .allocator = gpa, .io = io };
    defer fetcher.deinit();

    switch (cmd) {
        .uninstall => {
            if (names.len == 0) return missingName(out, "--uninstall");
            var ok = true;
            for (names) |name| {
                registry.uninstall(gpa, io, dir, name) catch |err| {
                    out.print("{s}: {s}\n", .{ name, describe(err) });
                    ok = false;
                    continue;
                };
                out.print("Removed {s}\n", .{name});
            }
            return ok;
        },
        .installed => {
            const installed = try registry.installedNames(gpa, io, dir);
            defer registry.freeNames(gpa, installed);
            if (installed.len == 0) out.print("No plugins installed with --install in {s}\n", .{dir});
            for (installed) |name| {
                const marker = registry.readMarker(gpa, io, dir, name) orelse continue;
                defer marker.deinit();
                out.print("{s:<24} {s}\n", .{ name, marker.value.version });
            }
            return true;
        },
        else => {},
    }

    if (cmd == .install and names.len == 0) return missingName(out, "--install");
    const text = fetcher.get(index_location, registry.max_index_bytes) catch |err| {
        out.print("Couldn't read the plugin index at {s}: {s}\n", .{ index_location, describe(err) });
        return false;
    };
    defer gpa.free(text);
    const index = registry.parseIndex(gpa, text) catch {
        out.print("The plugin index at {s} isn't valid JSON in the expected shape.\n", .{index_location});
        return false;
    };
    defer index.deinit();

    switch (cmd) {
        .search => {
            const term = if (names.len > 0) names[0] else "";
            var shown: usize = 0;
            for (index.value.plugins) |entry| {
                if (!registry.matches(entry, term)) continue;
                const elsewhere = !entry.supportsPlatform(@tagName(builtin.os.tag));
                out.print("{s:<20} {s:<8} {s}{s}\n", .{ entry.name, entry.version, entry.description, if (elsewhere) " (not for this platform)" else "" });
                shown += 1;
            }
            if (shown == 0) out.print("No plugins match \"{s}\".\n", .{term});
            return true;
        },
        .install => {
            var ok = true;
            for (names) |name| {
                const entry = registry.find(index.value, name) orelse {
                    out.print("{s}: not in the index. Try zenkai --search {s}\n", .{ name, name });
                    ok = false;
                    continue;
                };
                const done = registry.install(&fetcher, index_location, entry, dir) catch |err| {
                    out.print("{s}: {s}. Nothing was changed.\n", .{ entry.name, describe(err) });
                    ok = false;
                    continue;
                };
                out.print("{s} {s} {s} ({d} files) in {s}\n", .{ if (done.replaced) "Reinstalled" else "Installed", done.name, done.version, done.files, dir });
            }
            if (ok) out.print("It loads the next time zenkai opens.\n", .{});
            return ok;
        },
        .update => {
            const installed = try registry.installedNames(gpa, io, dir);
            defer registry.freeNames(gpa, installed);
            var ok = true;
            var updated: usize = 0;
            for (installed) |name| {
                const marker = registry.readMarker(gpa, io, dir, name) orelse continue;
                defer marker.deinit();
                const entry = registry.find(index.value, name) orelse continue;
                if (std.mem.eql(u8, entry.version, marker.value.version)) continue;
                const done = registry.install(&fetcher, index_location, entry, dir) catch |err| {
                    out.print("{s}: {s}. Kept {s}.\n", .{ name, describe(err), marker.value.version });
                    ok = false;
                    continue;
                };
                out.print("Updated {s} {s} -> {s}\n", .{ name, marker.value.version, done.version });
                updated += 1;
            }
            if (updated == 0 and ok) out.print("Everything is up to date.\n", .{});
            return ok;
        },
        .uninstall, .installed => unreachable,
    }
}

fn missingName(out: *Output, flag: []const u8) bool {
    out.print("{s} needs a plugin name.\n\n{s}", .{ flag, usage });
    return false;
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.InsecureUrl => "plain http isn't allowed; use https",
        error.HttpStatus => "the server didn't return the file",
        error.TooLarge => "a file is larger than allowed",
        error.UnsupportedPlatform => "it doesn't support this platform",
        error.InvalidName => "that isn't a valid plugin name",
        error.InvalidPath => "the index lists a file path outside the plugin folder",
        error.MissingManifest => "the index doesn't list a manifest.json for it",
        error.ManifestMismatch => "its manifest.json has a different name",
        error.HashMismatch => "a downloaded file doesn't match its SHA-256 in the index",
        error.InvalidHash => "the index has an invalid SHA-256",
        error.NotInstalledFromIndex => "it wasn't installed with --install, so it's left alone",
        error.InvalidIndex => "the index isn't valid",
        error.FileNotFound => "file not found",
        error.AccessDenied => "access denied",
        error.UnknownHostName, error.ConnectionRefused, error.NetworkUnreachable, error.ConnectionResetByPeer => "couldn't connect; check the network",
        else => @errorName(err),
    };
}

/// Prints to the console. zenkai is a GUI program on Windows, so it has no console of its
/// own: it attaches to the terminal it was started from.
const Output = struct {
    handle: ?*anyopaque = null,
    ready: bool = false,

    fn print(self: *Output, comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        self.write(text);
    }

    fn write(self: *Output, text: []const u8) void {
        if (comptime builtin.os.tag != .windows) {
            var written: usize = 0;
            while (written < text.len) {
                const n = std.c.write(1, text[written..].ptr, text.len - written);
                if (n <= 0) return;
                written += @intCast(n);
            }
            return;
        }
        if (!self.ready) {
            self.ready = true;
            self.handle = win.GetStdHandle(win.std_output);
            if (self.handle == null or self.handle == win.invalid) {
                _ = win.AttachConsole(win.attach_parent);
                const name = std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$");
                self.handle = win.CreateFileW(name, win.generic_write, win.share_write, null, win.open_existing, 0, null);
            }
        }
        const handle = self.handle orelse return;
        if (handle == win.invalid) return;
        var written: u32 = 0;
        _ = win.WriteFile(handle, text.ptr, @intCast(text.len), &written, null);
    }
};

const win = struct {
    const invalid: *anyopaque = @ptrFromInt(std.math.maxInt(usize));
    const std_output: u32 = @bitCast(@as(i32, -11));
    const attach_parent: u32 = 0xFFFFFFFF;
    const generic_write: u32 = 0x40000000;
    const share_write: u32 = 2;
    const open_existing: u32 = 3;
    extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn AttachConsole(pid: u32) callconv(.winapi) i32;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn WriteFile(handle: *anyopaque, buffer: [*]const u8, len: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
};

test "plain launches aren't plugin index commands" {
    try std.testing.expect(!run(std.testing.allocator, std.testing.io, &.{ "--theme=dark", "--plugin=calculator" }));
}
