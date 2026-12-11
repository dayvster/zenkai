//! Writes a plugin index (src/plugins/registry.zig) for a folder of plugins:
//!
//!     zig build plugin-index -- <registry folder>
//!
//! The folder holds `plugins/<name>/manifest.json` and the plugin's other files. Each plugin's
//! name, version, description, author and platforms come from its manifest; every file under
//! its folder is listed with its SHA-256. The result is written to `<registry folder>/index.json`.
const std = @import("std");

const Manifest = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    description: ?[]const u8 = null,
    author: ?[]const u8 = null,
    homepage: ?[]const u8 = null,
    platforms: ?[]const []const u8 = null,
};

const File = struct { path: []const u8, sha256: []const u8 };

const Entry = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    author: []const u8,
    homepage: ?[]const u8 = null,
    platforms: ?[]const []const u8 = null,
    base: []const u8,
    files: []const File,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) {
        std.debug.print("usage: zig build plugin-index -- <registry folder>\n", .{});
        std.process.exit(2);
    }
    const root = args[1];
    const plugins_path = try std.fs.path.join(a, &.{ root, "plugins" });
    var plugins_dir = try std.Io.Dir.cwd().openDir(io, plugins_path, .{ .iterate = true });
    defer plugins_dir.close(io);

    var entries: std.ArrayList(Entry) = .empty;
    var it = plugins_dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory) continue;
        var dir = try plugins_dir.openDir(io, item.name, .{ .iterate = true });
        defer dir.close(io);
        const manifest_text = try dir.readFileAlloc(io, "manifest.json", a, .limited(64 * 1024));
        const manifest = (try std.json.parseFromSlice(Manifest, a, manifest_text, .{ .ignore_unknown_fields = true })).value;
        if (!std.mem.eql(u8, manifest.name, item.name)) {
            std.debug.print("{s}: the folder must have the plugin's name ({s})\n", .{ item.name, manifest.name });
            std.process.exit(1);
        }
        var files: std.ArrayList(File) = .empty;
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |file| {
            if (file.kind != .file) continue;
            const data = try dir.readFileAlloc(io, file.path, a, .limited(2 * 1024 * 1024));
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            const path = try a.dupe(u8, file.path);
            std.mem.replaceScalar(u8, path, '\\', '/');
            try files.append(a, .{ .path = path, .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) });
        }
        std.mem.sort(File, files.items, {}, struct {
            fn less(_: void, x: File, y: File) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.less);
        try entries.append(a, .{
            .name = manifest.name,
            .version = manifest.version orelse "",
            .description = manifest.description orelse "",
            .author = manifest.author orelse "",
            .homepage = manifest.homepage,
            .platforms = manifest.platforms,
            .base = try std.fmt.allocPrint(a, "plugins/{s}/", .{item.name}),
            .files = files.items,
        });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    const json = try std.json.Stringify.valueAlloc(a, .{ .version = 1, .plugins = entries.items }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    const out = try std.fs.path.join(a, &.{ root, "index.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = try std.mem.concat(a, u8, &.{ json, "\n" }) });
    std.debug.print("{s}: {d} plugin(s)\n", .{ out, entries.items.len });
}
