//! The plugin index and `zenkai --install`.
//!
//! An index is one JSON file listing plugins and, for each, the files to download with their
//! SHA-256. It can live at an HTTPS URL (the default is a GitHub repository) or in a local
//! file. A plugin's `base` is a folder URL, or a path relative to the index, so one
//! `index.json` beside a `plugins/` folder works both from GitHub and from a checkout.
//!
//! The hashes only prove the files are the ones the index lists. Installed plugins run in the
//! same Lua sandbox as every other plugin.
const std = @import("std");
const builtin = @import("builtin");

pub const default_index = "https://raw.githubusercontent.com/dayvster/zenkai-plugins/main/index.json";

/// Written into each plugin folder that `--install` creates; `--uninstall` and `--update` only
/// touch folders that have it, never a plugin someone put there by hand.
pub const marker_file = ".zenkai-install.json";

pub const File = struct {
    path: []const u8,
    sha256: []const u8,
};

pub const Entry = struct {
    name: []const u8,
    version: []const u8 = "",
    description: []const u8 = "",
    author: []const u8 = "",
    homepage: []const u8 = "",
    platforms: ?[]const []const u8 = null,
    base: []const u8,
    files: []const File,

    pub fn supportsPlatform(self: Entry, platform: []const u8) bool {
        const platforms = self.platforms orelse return true;
        for (platforms) |p| if (std.ascii.eqlIgnoreCase(p, platform)) return true;
        return false;
    }
};

pub const Index = struct {
    version: u32 = 1,
    plugins: []const Entry = &.{},
};

pub const Marker = struct {
    name: []const u8,
    version: []const u8 = "",
    index: []const u8 = "",
};

pub const max_index_bytes = 4 * 1024 * 1024;
pub const max_file_bytes = 2 * 1024 * 1024;
pub const max_plugin_bytes = 16 * 1024 * 1024;
pub const max_files = 256;

pub const Error = error{
    InsecureUrl,
    DownloadFailed,
    HttpStatus,
    TooLarge,
    PluginNotFound,
    UnsupportedPlatform,
    InvalidName,
    InvalidPath,
    MissingManifest,
    ManifestMismatch,
    HashMismatch,
    InvalidHash,
    NotInstalledFromIndex,
    InvalidIndex,
};

/// Downloads an HTTPS URL or reads a local file. One client is reused for every download.
pub const Fetcher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: ?std.http.Client = null,

    pub fn deinit(self: *Fetcher) void {
        if (self.client) |*client| client.deinit();
    }

    pub fn get(self: *Fetcher, location: []const u8, limit: usize) ![]u8 {
        if (std.mem.startsWith(u8, location, "http://")) return error.InsecureUrl;
        if (!std.mem.startsWith(u8, location, "https://")) {
            return std.Io.Dir.cwd().readFileAlloc(self.io, location, self.allocator, .limited(limit)) catch |err| switch (err) {
                error.StreamTooLong => error.TooLarge,
                else => err,
            };
        }
        if (self.client == null) self.client = .{ .allocator = self.allocator, .io = self.io };
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        defer body.deinit();
        var limited = LimitedWriter{ .inner = &body.writer, .left = limit, .interface = .{ .vtable = &.{ .drain = LimitedWriter.drain }, .buffer = &.{} } };
        const result = self.client.?.fetch(.{
            .location = .{ .url = location },
            .response_writer = &limited.interface,
            .keep_alive = true,
        }) catch |err| {
            if (limited.over) return error.TooLarge;
            return err;
        };
        if (result.status != .ok) return error.HttpStatus;
        return body.toOwnedSlice();
    }
};

/// Passes bytes through to `inner` until `left` runs out.
const LimitedWriter = struct {
    inner: *std.Io.Writer,
    left: usize,
    over: bool = false,
    interface: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LimitedWriter = @fieldParentPtr("interface", w);
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| total += try self.take(chunk);
        const last = data[data.len - 1];
        for (0..splat) |_| total += try self.take(last);
        return total;
    }

    fn take(self: *LimitedWriter, chunk: []const u8) std.Io.Writer.Error!usize {
        if (chunk.len > self.left) {
            self.over = true;
            return error.WriteFailed;
        }
        self.left -= chunk.len;
        try self.inner.writeAll(chunk);
        return chunk.len;
    }
};

pub fn parseIndex(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(Index) {
    // Editors on Windows like to start files with a byte order mark.
    const body = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
    return std.json.parseFromSlice(Index, allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch error.InvalidIndex;
}

/// Plugin names become folder names: letters, digits, `-` and `_`, up to 64.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// A file's path inside its plugin folder: relative, `/`-separated, no `.` or `..` parts.
pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 200 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return true;
}

/// Where `file` of a plugin whose `base` is given lives, for an index read from `index`.
pub fn resolve(allocator: std.mem.Allocator, index: []const u8, base: []const u8, file: []const u8) ![]u8 {
    const folder = if (std.mem.startsWith(u8, base, "https://") or std.mem.startsWith(u8, base, "http://"))
        try allocator.dupe(u8, base)
    else blk: {
        const remote = std.mem.startsWith(u8, index, "https://") or std.mem.startsWith(u8, index, "http://");
        const cut = if (remote) std.mem.lastIndexOfScalar(u8, index, '/') else std.mem.lastIndexOfAny(u8, index, "/\\");
        const dir = if (cut) |i| index[0 .. i + 1] else "";
        break :blk try std.mem.concat(allocator, u8, &.{ dir, base });
    };
    defer allocator.free(folder);
    const separator: []const u8 = if (folder.len == 0 or folder[folder.len - 1] == '/' or folder[folder.len - 1] == '\\') "" else "/";
    return std.mem.concat(allocator, u8, &.{ folder, separator, file });
}

fn hexDigest(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn find(index: Index, name: []const u8) ?Entry {
    for (index.plugins) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry;
    return null;
}

pub const Installed = struct {
    name: []const u8,
    version: []const u8,
    files: usize,
    replaced: bool,
};

/// Downloads `entry`, checks every hash and the manifest, then puts it in `plugins_dir/<name>`,
/// replacing an earlier copy. Nothing changes on disk unless every check passes.
pub fn install(fetcher: *Fetcher, index_location: []const u8, entry: Entry, plugins_dir: []const u8) !Installed {
    const a = fetcher.allocator;
    const io = fetcher.io;
    if (!validName(entry.name)) return error.InvalidName;
    if (!entry.supportsPlatform(@tagName(builtin.os.tag))) return error.UnsupportedPlatform;
    if (entry.files.len == 0 or entry.files.len > max_files) return error.InvalidIndex;

    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const contents = try scratch.alloc([]u8, entry.files.len);
    var total: usize = 0;
    var manifest: ?[]const u8 = null;
    for (entry.files, contents) |file, *content| {
        if (!validPath(file.path)) return error.InvalidPath;
        if (file.sha256.len != 64) return error.InvalidHash;
        const location = try resolve(scratch, index_location, entry.base, file.path);
        const data = try fetcher.get(location, max_file_bytes);
        defer a.free(data);
        total += data.len;
        if (total > max_plugin_bytes) return error.TooLarge;
        const digest = hexDigest(data);
        if (!std.ascii.eqlIgnoreCase(&digest, file.sha256)) return error.HashMismatch;
        content.* = try scratch.dupe(u8, data);
        if (std.mem.eql(u8, file.path, "manifest.json")) manifest = content.*;
    }
    const manifest_text = manifest orelse return error.MissingManifest;
    {
        const Name = struct { name: []const u8 };
        const parsed = std.json.parseFromSlice(Name, scratch, manifest_text, .{ .ignore_unknown_fields = true }) catch return error.ManifestMismatch;
        if (!std.mem.eql(u8, parsed.value.name, entry.name)) return error.ManifestMismatch;
    }

    // Write a staging folder beside the target, then swap it in.
    const root = std.Io.Dir.cwd();
    try root.createDirPath(io, plugins_dir);
    const target = try std.fs.path.join(scratch, &.{ plugins_dir, entry.name });
    const staging = try std.mem.concat(scratch, u8, &.{ target, ".installing" });
    root.deleteTree(io, staging) catch {};
    try root.createDirPath(io, staging);
    errdefer root.deleteTree(io, staging) catch {};
    for (entry.files, contents) |file, content| {
        const path = try std.fs.path.join(scratch, &.{ staging, file.path });
        if (std.fs.path.dirname(path)) |dir| try root.createDirPath(io, dir);
        try root.writeFile(io, .{ .sub_path = path, .data = content });
    }
    const marker = try std.json.Stringify.valueAlloc(scratch, Marker{ .name = entry.name, .version = entry.version, .index = index_location }, .{ .whitespace = .indent_2 });
    try root.writeFile(io, .{ .sub_path = try std.fs.path.join(scratch, &.{ staging, marker_file }), .data = marker });

    var replaced = false;
    if (root.access(io, target, .{})) |_| {
        replaced = true;
        try root.deleteTree(io, target);
    } else |_| {}
    try root.rename(staging, root, target, io);
    return .{ .name = entry.name, .version = entry.version, .files = entry.files.len, .replaced = replaced };
}

/// Reads the marker `--install` left in `plugins_dir/<name>`; null for a plugin put there by hand.
pub fn readMarker(allocator: std.mem.Allocator, io: std.Io, plugins_dir: []const u8, name: []const u8) ?std.json.Parsed(Marker) {
    const path = std.fs.path.join(allocator, &.{ plugins_dir, name, marker_file }) catch return null;
    defer allocator.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch return null;
    defer allocator.free(text);
    return std.json.parseFromSlice(Marker, allocator, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

/// Removes a plugin that `--install` put in `plugins_dir`.
pub fn uninstall(allocator: std.mem.Allocator, io: std.Io, plugins_dir: []const u8, name: []const u8) !void {
    if (!validName(name)) return error.InvalidName;
    const marker = readMarker(allocator, io, plugins_dir, name) orelse return error.NotInstalledFromIndex;
    marker.deinit();
    const path = try std.fs.path.join(allocator, &.{ plugins_dir, name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteTree(io, path);
}

/// The names of plugins in `plugins_dir` that `--install` put there, sorted.
pub fn installedNames(allocator: std.mem.Allocator, io: std.Io, plugins_dir: []const u8) ![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var dir = std.Io.Dir.cwd().openDir(io, plugins_dir, .{ .iterate = true }) catch return names.toOwnedSlice(allocator);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .directory or !validName(item.name)) continue;
        const marker = readMarker(allocator, io, plugins_dir, item.name) orelse continue;
        marker.deinit();
        try names.append(allocator, try allocator.dupe(u8, item.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return names.toOwnedSlice(allocator);
}

pub fn freeNames(allocator: std.mem.Allocator, names: []const []u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

/// Every word of `term` appears in the plugin's name, description or author.
pub fn matches(entry: Entry, term: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, term, ' ');
    while (words.next()) |word| {
        if (std.ascii.findIgnoreCase(entry.name, word) == null and
            std.ascii.findIgnoreCase(entry.description, word) == null and
            std.ascii.findIgnoreCase(entry.author, word) == null) return false;
    }
    return true;
}

test "names and paths that could leave the plugin folder are refused" {
    try std.testing.expect(validName("hello-world_2"));
    try std.testing.expect(!validName("../x"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("a b"));
    try std.testing.expect(validPath("main.lua"));
    try std.testing.expect(validPath("lib/util.lua"));
    try std.testing.expect(!validPath("../main.lua"));
    try std.testing.expect(!validPath("/etc/passwd"));
    try std.testing.expect(!validPath("lib//x.lua"));
    try std.testing.expect(!validPath("C:\\x.lua"));
    try std.testing.expect(!validPath("lib/./x.lua"));
}

test "files resolve against the index, or against an absolute base" {
    const a = std.testing.allocator;
    const cases = .{
        .{ "https://raw.githubusercontent.com/o/r/main/index.json", "plugins/demo/", "main.lua", "https://raw.githubusercontent.com/o/r/main/plugins/demo/main.lua" },
        .{ "https://example.com/index.json", "https://cdn.example.com/demo", "main.lua", "https://cdn.example.com/demo/main.lua" },
        .{ "C:\\reg\\index.json", "plugins/demo", "main.lua", "C:\\reg\\plugins/demo/main.lua" },
        .{ "index.json", "plugins/demo/", "lib/x.lua", "plugins/demo/lib/x.lua" },
    };
    inline for (cases) |case| {
        const got = try resolve(a, case[0], case[1], case[2]);
        defer a.free(got);
        try std.testing.expectEqualStrings(case[3], got);
    }
}

test "install checks hashes and the manifest, and replaces earlier copies" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const manifest = "{\"name\":\"demo\",\"main\":\"main.lua\"}";
    const main_lua = "function on_query(q) end";
    try tmp.dir.createDirPath(io, "registry/plugins/demo");
    try tmp.dir.writeFile(io, .{ .sub_path = "registry/plugins/demo/manifest.json", .data = manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "registry/plugins/demo/main.lua", .data = main_lua });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const index_path = try std.fs.path.join(a, &.{ root, "registry", "index.json" });
    defer a.free(index_path);
    const plugins_dir = try std.fs.path.join(a, &.{ root, "installed" });
    defer a.free(plugins_dir);

    const manifest_hash = hexDigest(manifest);
    const main_hash = hexDigest(main_lua);
    const index_text = try std.fmt.allocPrint(a,
        \\{{"version":1,"plugins":[{{"name":"demo","version":"1.2.0","description":"A demo","base":"plugins/demo/",
        \\"files":[{{"path":"manifest.json","sha256":"{s}"}},{{"path":"main.lua","sha256":"{s}"}}]}},
        \\{{"name":"bad","base":"plugins/demo/","files":[{{"path":"manifest.json","sha256":"{s}"}},{{"path":"main.lua","sha256":"{s}"}}]}},
        \\{{"name":"evil","base":"plugins/demo/","files":[{{"path":"../manifest.json","sha256":"{s}"}}]}}]}}
    , .{ &manifest_hash, &main_hash, &manifest_hash, &manifest_hash, &manifest_hash });
    defer a.free(index_text);
    try tmp.dir.writeFile(io, .{ .sub_path = "registry/index.json", .data = index_text });

    var fetcher: Fetcher = .{ .allocator = a, .io = io };
    defer fetcher.deinit();
    const text = try fetcher.get(index_path, max_index_bytes);
    defer a.free(text);
    const index = try parseIndex(a, text);
    defer index.deinit();
    try std.testing.expectEqual(@as(usize, 3), index.value.plugins.len);
    try std.testing.expect(matches(index.value.plugins[0], "DEMO a"));

    // A file whose hash doesn't match: nothing is installed.
    try std.testing.expectError(error.HashMismatch, install(&fetcher, index_path, find(index.value, "bad").?, plugins_dir));
    try std.testing.expectError(error.InvalidPath, install(&fetcher, index_path, find(index.value, "evil").?, plugins_dir));
    const none = try installedNames(a, io, plugins_dir);
    defer freeNames(a, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const first = try install(&fetcher, index_path, find(index.value, "Demo").?, plugins_dir);
    try std.testing.expect(!first.replaced);
    const again = try install(&fetcher, index_path, find(index.value, "demo").?, plugins_dir);
    try std.testing.expect(again.replaced);
    const installed = try tmp.dir.readFileAlloc(io, "installed/demo/main.lua", a, .limited(1024));
    defer a.free(installed);
    try std.testing.expectEqualStrings(main_lua, installed);
    const marker = readMarker(a, io, plugins_dir, "demo").?;
    defer marker.deinit();
    try std.testing.expectEqualStrings("1.2.0", marker.value.version);
    const names = try installedNames(a, io, plugins_dir);
    defer freeNames(a, names);
    try std.testing.expectEqual(@as(usize, 1), names.len);

    // A plugin someone put there by hand isn't removed.
    try tmp.dir.createDirPath(io, "installed/mine");
    try std.testing.expectError(error.NotInstalledFromIndex, uninstall(a, io, plugins_dir, "mine"));
    try uninstall(a, io, plugins_dir, "demo");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "installed/demo", .{}));

    try std.testing.expectError(error.InsecureUrl, fetcher.get("http://example.com/index.json", 10));
}
