//! Aliases and favourites for the main search, kept in shortcuts.conf next to zenkai.conf.
//!
//! Both point at a `Target`, written as `kind:value` (`app:Firefox`, `system:lock`). That
//! string is how anything outside the list names a row of the main search, so later features
//! such as hotkeys per command can store the same targets.

const std = @import("std");
const fsutils = @import("utils").fsutils;

pub const file_name = "shortcuts.conf";

pub const Kind = enum {
    /// An application or menu entry, by the name the list shows.
    app,
    /// A system command, by its name in system_commands.Command, such as `lock`.
    system,
    /// Text put in the search bar, such as `clip:`.
    query,
    /// A shell command line.
    run,
};

pub const Target = struct {
    kind: Kind,
    value: []const u8,

    /// Parses `kind:value`. The value is borrowed from `text`.
    pub fn parse(text: []const u8) ?Target {
        const trimmed = std.mem.trim(u8, text, " \t\r");
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return null;
        const kind = std.meta.stringToEnum(Kind, trimmed[0..colon]) orelse return null;
        const value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
        if (value.len == 0) return null;
        return .{ .kind = kind, .value = value };
    }

    pub fn eql(a: Target, b: Target) bool {
        return a.kind == b.kind and std.mem.eql(u8, a.value, b.value);
    }

    pub fn format(self: Target, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{t}:{s}", .{ self.kind, self.value });
    }

    fn dupe(self: Target, allocator: std.mem.Allocator) !Target {
        return .{ .kind = self.kind, .value = try allocator.dupe(u8, self.value) };
    }
};

pub const Alias = struct {
    keyword: []const u8,
    target: Target,
};

/// A keyword is one word: what you type before pressing Enter.
pub fn validKeyword(keyword: []const u8) bool {
    if (keyword.len == 0 or keyword.len > 64) return false;
    for (keyword) |c| if (std.ascii.isWhitespace(c) or c == '=') return false;
    return true;
}

const header =
    \\# zenkai aliases and favourites. zenkai rewrites this file when you change them from the
    \\# actions menu (Ctrl+K), keeping only this header's comments.
    \\#
    \\#   alias KEYWORD = TARGET   type KEYWORD and press Enter to run TARGET
    \\#   favourite TARGET         listed first when the search is empty, in this order
    \\#
    \\# TARGET is one of:
    \\#   app:NAME      an application, by the name zenkai shows
    \\#   system:NAME   lock, sleep, log_out, restart, shut_down or empty_trash
    \\#   query:TEXT    puts TEXT in the search bar, such as query:clip:
    \\#   run:COMMAND   runs a shell command
    \\
    \\
;

pub const Shortcuts = struct {
    allocator: std.mem.Allocator,
    aliases: std.ArrayList(Alias) = .empty,
    favourites: std.ArrayList(Target) = .empty,
    /// Where `save` writes; set by `load`.
    path: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) Shortcuts {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Shortcuts) void {
        self.clear();
        self.aliases.deinit(self.allocator);
        self.favourites.deinit(self.allocator);
        if (self.path) |path| self.allocator.free(path);
        self.* = undefined;
    }

    fn clear(self: *Shortcuts) void {
        for (self.aliases.items) |entry| {
            self.allocator.free(entry.keyword);
            self.allocator.free(entry.target.value);
        }
        for (self.favourites.items) |target| self.allocator.free(target.value);
        self.aliases.clearRetainingCapacity();
        self.favourites.clearRetainingCapacity();
    }

    /// Reads `dir_path/shortcuts.conf`, replacing what was loaded before. A missing file is
    /// the same as an empty one.
    pub fn load(self: *Shortcuts, dir_path: []const u8) void {
        const path = std.fs.path.join(self.allocator, &.{ dir_path, file_name }) catch return;
        if (self.path) |old| self.allocator.free(old);
        self.path = path;
        self.reload();
    }

    /// Reads the file again, for edits made by hand while zenkai kept running.
    pub fn reload(self: *Shortcuts) void {
        const path = self.path orelse return;
        self.clear();
        const content = fsutils.readFile(self.allocator, path, 256 * 1024) catch return;
        defer self.allocator.free(content);
        self.parse(content);
    }

    /// Adds the aliases and favourites in `content`, skipping lines it can't read.
    pub fn parse(self: *Shortcuts, content: []const u8) void {
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (word(line, "alias")) |rest| {
                const eq = std.mem.indexOfScalar(u8, rest, '=') orelse continue;
                const keyword = std.mem.trim(u8, rest[0..eq], " \t");
                const target = Target.parse(rest[eq + 1 ..]) orelse continue;
                if (!validKeyword(keyword) or self.alias(keyword) != null) continue;
                self.appendAlias(keyword, target) catch return;
            } else if (word(line, "favourite") orelse word(line, "favorite")) |rest| {
                const target = Target.parse(rest) orelse continue;
                if (self.isFavourite(target)) continue;
                self.appendFavourite(target) catch return;
            }
        }
    }

    fn word(line: []const u8, name: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, line, name) or line.len == name.len) return null;
        if (line[name.len] != ' ' and line[name.len] != '\t') return null;
        return line[name.len + 1 ..];
    }

    fn appendAlias(self: *Shortcuts, keyword: []const u8, target: Target) !void {
        const owned_keyword = try self.allocator.dupe(u8, keyword);
        errdefer self.allocator.free(owned_keyword);
        const owned = try target.dupe(self.allocator);
        errdefer self.allocator.free(owned.value);
        try self.aliases.append(self.allocator, .{ .keyword = owned_keyword, .target = owned });
    }

    fn appendFavourite(self: *Shortcuts, target: Target) !void {
        const owned = try target.dupe(self.allocator);
        errdefer self.allocator.free(owned.value);
        try self.favourites.append(self.allocator, owned);
    }

    pub fn serialize(self: *const Shortcuts, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll(header);
        for (self.aliases.items) |entry| try writer.print("alias {s} = {f}\n", .{ entry.keyword, entry.target });
        if (self.aliases.items.len > 0 and self.favourites.items.len > 0) try writer.writeByte('\n');
        for (self.favourites.items) |target| try writer.print("favourite {f}\n", .{target});
        return try out.toOwnedSlice();
    }

    /// Writes the file beside itself and renames it over the old one, so a failed write
    /// never leaves half a file.
    pub fn save(self: *const Shortcuts) !void {
        const path = self.path orelse return error.NotLoaded;
        const content = try self.serialize(self.allocator);
        defer self.allocator.free(content);
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{path});
        defer self.allocator.free(tmp_path);
        const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| fsutils.makeDir(io, dir) catch {};
        {
            var file = try std.Io.Dir.createFile(cwd, io, tmp_path, .{});
            defer file.close(io);
            try file.writeStreamingAll(io, content);
        }
        try std.Io.Dir.rename(cwd, tmp_path, cwd, path, io);
    }

    /// The target of the alias typed in full, ignoring case.
    pub fn alias(self: *const Shortcuts, keyword: []const u8) ?Target {
        for (self.aliases.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.keyword, keyword)) return entry.target;
        }
        return null;
    }

    /// The first keyword that runs `target`.
    pub fn aliasFor(self: *const Shortcuts, target: Target) ?[]const u8 {
        for (self.aliases.items) |entry| {
            if (entry.target.eql(target)) return entry.keyword;
        }
        return null;
    }

    /// Gives `target` the alias `keyword`, replacing its first alias if it has one. An empty
    /// keyword removes that alias. A keyword can only run one target, so another target
    /// using it loses it.
    pub fn setAlias(self: *Shortcuts, target: Target, keyword: []const u8) !void {
        const trimmed = std.mem.trim(u8, keyword, " \t\r\n");
        if (trimmed.len > 0 and !validKeyword(trimmed)) return error.InvalidAlias;
        var own: ?usize = null;
        var i: usize = 0;
        while (i < self.aliases.items.len) {
            const entry = self.aliases.items[i];
            if (own == null and entry.target.eql(target)) {
                own = i;
                i += 1;
            } else if (trimmed.len > 0 and std.ascii.eqlIgnoreCase(entry.keyword, trimmed)) {
                self.removeAliasAt(i);
            } else i += 1;
        }
        if (own) |index| {
            if (trimmed.len == 0) return self.removeAliasAt(index);
            const owned = try self.allocator.dupe(u8, trimmed);
            self.allocator.free(self.aliases.items[index].keyword);
            self.aliases.items[index].keyword = owned;
        } else if (trimmed.len > 0) {
            try self.appendAlias(trimmed, target);
        }
    }

    fn removeAliasAt(self: *Shortcuts, index: usize) void {
        const entry = self.aliases.orderedRemove(index);
        self.allocator.free(entry.keyword);
        self.allocator.free(entry.target.value);
    }

    pub fn isFavourite(self: *const Shortcuts, target: Target) bool {
        for (self.favourites.items) |each| {
            if (each.eql(target)) return true;
        }
        return false;
    }

    /// Adds `target` to the end of the favourites, or takes it out. Returns whether it is a
    /// favourite now.
    pub fn toggleFavourite(self: *Shortcuts, target: Target) !bool {
        for (self.favourites.items, 0..) |each, i| {
            if (each.eql(target)) {
                const removed = self.favourites.orderedRemove(i);
                self.allocator.free(removed.value);
                return false;
            }
        }
        try self.appendFavourite(target);
        return true;
    }
};

test "targets parse and print as kind:value" {
    const firefox = Target.parse(" app:Firefox Web Browser ").?;
    try std.testing.expectEqual(Kind.app, firefox.kind);
    try std.testing.expectEqualStrings("Firefox Web Browser", firefox.value);
    try std.testing.expectEqualStrings("dev:", Target.parse("query: dev: ").?.value);
    try std.testing.expectEqualStrings("notify-send hi", Target.parse("run: notify-send hi").?.value);
    try std.testing.expect(Target.parse("app:") == null);
    try std.testing.expect(Target.parse("window:Firefox") == null);
    try std.testing.expect(Target.parse("Firefox") == null);
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{Target{ .kind = .system, .value = "lock" }});
    try std.testing.expectEqualStrings("system:lock", text);
}

test "shortcuts.conf round-trips and skips what it can't read" {
    const a = std.testing.allocator;
    var store = Shortcuts.init(a);
    defer store.deinit();
    store.parse(
        \\# comment
        \\alias ff = app:Firefox
        \\alias FF = app:Chromium
        \\alias two words = app:Nope
        \\alias c = query:clip:
        \\alias broken
        \\favourite system:lock
        \\favorite app:Firefox
        \\favourite app:Firefox
        \\something else
    );
    try std.testing.expectEqual(@as(usize, 2), store.aliases.items.len);
    try std.testing.expectEqualStrings("Firefox", store.alias("Ff").?.value);
    try std.testing.expectEqual(Kind.query, store.alias("c").?.kind);
    try std.testing.expect(store.alias("f") == null);
    try std.testing.expectEqual(@as(usize, 2), store.favourites.items.len);
    try std.testing.expectEqual(Kind.system, store.favourites.items[0].kind);

    const text = try store.serialize(a);
    defer a.free(text);
    try std.testing.expect(std.mem.endsWith(u8, text,
        \\alias ff = app:Firefox
        \\alias c = query:clip:
        \\
        \\favourite system:lock
        \\favourite app:Firefox
        \\
    ));
    var again = Shortcuts.init(a);
    defer again.deinit();
    again.parse(text);
    try std.testing.expectEqual(@as(usize, 2), again.aliases.items.len);
    try std.testing.expectEqual(@as(usize, 2), again.favourites.items.len);
}

test "setting an alias replaces the target's own and takes the keyword from others" {
    const a = std.testing.allocator;
    var store = Shortcuts.init(a);
    defer store.deinit();
    const firefox: Target = .{ .kind = .app, .value = "Firefox" };
    const lock: Target = .{ .kind = .system, .value = "lock" };
    try store.setAlias(firefox, " ff ");
    try std.testing.expectEqualStrings("ff", store.aliasFor(firefox).?);
    try store.setAlias(firefox, "fox");
    try std.testing.expectEqual(@as(usize, 1), store.aliases.items.len);
    try std.testing.expect(store.alias("ff") == null);
    try store.setAlias(lock, "FOX");
    try std.testing.expect(store.aliasFor(firefox) == null);
    try std.testing.expect(store.alias("fox").?.eql(lock));
    try std.testing.expectError(error.InvalidAlias, store.setAlias(firefox, "two words"));
    try store.setAlias(lock, "");
    try std.testing.expectEqual(@as(usize, 0), store.aliases.items.len);
}

test "favourites toggle and keep their order" {
    const a = std.testing.allocator;
    var store = Shortcuts.init(a);
    defer store.deinit();
    const firefox: Target = .{ .kind = .app, .value = "Firefox" };
    const lock: Target = .{ .kind = .system, .value = "lock" };
    try std.testing.expect(try store.toggleFavourite(firefox));
    try std.testing.expect(try store.toggleFavourite(lock));
    try std.testing.expect(store.isFavourite(firefox));
    try std.testing.expect(!try store.toggleFavourite(firefox));
    try std.testing.expect(!store.isFavourite(firefox));
    try std.testing.expect(try store.toggleFavourite(firefox));
    try std.testing.expect(store.favourites.items[0].eql(lock));
    try std.testing.expect(store.favourites.items[1].eql(firefox));
}

test "save writes a file that load reads back" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);
    var store = Shortcuts.init(a);
    defer store.deinit();
    store.load(dir);
    try store.setAlias(.{ .kind = .run, .value = "systemctl --user restart pipewire" }, "pw");
    _ = try store.toggleFavourite(.{ .kind = .query, .value = "clip:" });
    try store.save();
    var again = Shortcuts.init(a);
    defer again.deinit();
    again.load(dir);
    try std.testing.expectEqualStrings("systemctl --user restart pipewire", again.alias("pw").?.value);
    try std.testing.expectEqualStrings("clip:", again.favourites.items[0].value);
}
