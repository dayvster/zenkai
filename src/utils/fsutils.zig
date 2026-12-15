const std = @import("std");
const builtin = @import("builtin");

pub const ReadDirOptions = struct {
    extensions: ?[]const []const u8 = null,
    recursive: bool = false,
    max_depth: u32 = 16,
};

pub fn readDir(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    options: ReadDirOptions,
) !std.ArrayList([]const u8) {
    var files: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (files.items) |p| allocator.free(p);
        files.deinit(allocator);
    }

    const expanded = try expandTilde(allocator, dir_path);
    defer allocator.free(expanded);

    try readDirInternal(allocator, expanded, options, &files, 0);
    return files;
}

pub fn dirExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir) {
            return false;
        }
        return false;
    };
    return true;
}

pub fn readFile(allocator: std.mem.Allocator, path: []const u8, max_size: usize) ![]u8 {
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    const cwd = std.Io.Dir.cwd();
    const file = try std.Io.Dir.openFile(cwd, io, path, .{});
    defer std.Io.File.close(file, io);

    const stat = try std.Io.Dir.statFile(cwd, io, path, .{});
    const size = @as(usize, @intCast(stat.size));
    if (size > max_size) return error.FileTooBig;

    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.Reader.init(file, io, &buf);
    return try reader.interface.readAlloc(allocator, size);
}

/// Writes `data` beside `path` and renames it over the original, so a crash mid-write
/// leaves the old file rather than a cut-off one.
pub fn writeFileReplacing(io: std.Io, path: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&buf, "{s}.tmp", .{path});
    const cwd = std.Io.Dir.cwd();
    errdefer cwd.deleteFile(io, tmp_path) catch {};
    {
        var file = try cwd.createFile(io, tmp_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, data);
    }
    try cwd.rename(tmp_path, cwd, path, io);
}

// Creates missing parents too: a fresh account may not have ~/.config yet.
pub fn makeDir(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
}

fn readDirInternal(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    options: ReadDirOptions,
    results: *std.ArrayList([]const u8),
    depth: u32,
) !void {
    if (depth > options.max_depth) return;

    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| {
        switch (err) {
            error.FileNotFound, error.AccessDenied, error.NotDir => return,
            else => return err,
        }
    };
    defer std.Io.Dir.close(dir, io);

    var iter = dir.iterate();

    while (try iter.next(io)) |entry| {
        const full_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        errdefer allocator.free(full_path);

        // Check if this entry matches the extension filter
        const matches_filter = filterExtensions(entry.name, options.extensions);

        if (entry.kind == .file or entry.kind == .sym_link) {
            if (matches_filter) {
                try results.append(allocator, full_path);
            } else {
                allocator.free(full_path);
            }
        } else if (entry.kind == .directory) {
            // If it matches the filter (e.g., .app bundle), add it and don't recurse into it
            if (matches_filter) {
                try results.append(allocator, full_path);
                // Don't free full_path - it's now owned by results
            } else if (options.recursive) {
                // Otherwise, recurse into it if recursive is enabled
                try readDirInternal(allocator, full_path, options, results, depth + 1);
                allocator.free(full_path);
            } else {
                allocator.free(full_path);
            }
        } else {
            allocator.free(full_path);
        }
    }
}

pub fn expandTilde(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0 or path[0] != '~') return try allocator.dupe(u8, path);
    const home = if (std.c.getenv("HOME")) |h|
        std.mem.sliceTo(h, 0)
    else if (std.c.getenv("USERPROFILE")) |h|
        std.mem.sliceTo(h, 0)
    else
        "/home";
    if (path.len == 1) return try allocator.dupe(u8, home);
    return try std.fmt.allocPrint(allocator, "{s}{s}", .{ home, path[1..] });
}

fn filterExtensions(filename: []const u8, extensions: ?[]const []const u8) bool {
    if (extensions == null) return true;
    for (extensions.?) |ext| {
        if (filename.len < ext.len) continue;
        const suffix = filename[filename.len - ext.len ..];
        if (comptime builtin.os.tag == .windows) {
            if (std.ascii.eqlIgnoreCase(suffix, ext)) return true;
        } else if (std.mem.eql(u8, suffix, ext)) {
            return true;
        }
    }
    return false;
}

test "writeFileReplacing swaps in the whole new file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "apps.json", .data = "old contents that are longer" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "apps.json" });
    defer a.free(path);

    try writeFileReplacing(io, path, "new");
    const got = try tmp.dir.readFileAlloc(io, "apps.json", a, .limited(64));
    defer a.free(got);
    try std.testing.expectEqualStrings("new", got);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "apps.json.tmp", .{}));

    // A failed write leaves the old file alone.
    const missing = try std.fs.path.join(a, &.{ root, "gone", "apps.json" });
    defer a.free(missing);
    try std.testing.expectError(error.FileNotFound, writeFileReplacing(io, missing, "x"));
    const kept = try tmp.dir.readFileAlloc(io, "apps.json", a, .limited(64));
    defer a.free(kept);
    try std.testing.expectEqualStrings("new", kept);
}
