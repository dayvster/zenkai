//! Regenerates the emoji table at the bottom of external/plugins/emoji/main.lua.
//!
//! Inputs (Unicode data, Unicode License v3):
//!   emoji-test.txt  https://unicode.org/Public/emoji/<version>/emoji-test.txt
//!   en.xml          https://github.com/unicode-org/cldr/blob/<release>/common/annotations/en.xml
//!
//! Usage:
//!   zig build gen-emoji -- emoji-test.txt en.xml external/plugins/emoji/main.lua
//!
//! Keeps fully-qualified emoji, drops skin-tone variants and components, and attaches
//! CLDR keywords so searches like "lol" or "love" find the right emoji.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const begin_marker = "-- BEGIN GENERATED EMOJI DATA";
const end_marker = "-- END GENERATED EMOJI DATA";
const max_input_bytes = 256 * 1024 * 1024;

const usage =
    \\Usage: zig build gen-emoji -- emoji-test.txt en.xml external/plugins/emoji/main.lua
    \\
;

const Entry = struct {
    char: []const u8,
    name: []const u8,
    search: []const u8,
    group: usize,
};

const Keywords = std.StringHashMapUnmanaged([]const []const u8);

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) {
        std.debug.print(usage, .{});
        std.process.exit(1);
    }

    const cwd = Io.Dir.cwd();
    const emoji_test = try cwd.readFileAlloc(io, args[1], a, .limited(max_input_bytes));
    const annotations = try cwd.readFileAlloc(io, args[2], a, .limited(max_input_bytes));
    const lua = try cwd.readFileAlloc(io, args[3], a, .limited(max_input_bytes));

    const result = try generate(a, emoji_test, annotations, lua);
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = result.lua });
    std.debug.print("{d} emoji in {d} groups (Emoji {s})\n", .{ result.emoji, result.groups, result.version });
}

const Result = struct {
    lua: []const u8,
    emoji: usize,
    groups: usize,
    version: []const u8,
};

fn generate(a: Allocator, emoji_test: []const u8, annotations: []const u8, lua: []const u8) !Result {
    const keywords = try loadKeywords(a, annotations);

    var version: []const u8 = "?";
    var group: ?[]const u8 = null;
    var groups: std.ArrayList([]const u8) = .empty;
    var entries: std.ArrayList(Entry) = .empty;

    var lines = std.mem.splitScalar(u8, emoji_test, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "# Version:")) {
            version = std.mem.trim(u8, line["# Version:".len..], " \t");
        }
        if (std.mem.startsWith(u8, line, "# group:")) {
            group = std.mem.trim(u8, line["# group:".len..], " \t");
            continue;
        }
        const parsed = parseLine(line) orelse continue;
        const current_group = group orelse continue;
        if (std.mem.eql(u8, current_group, "Component")) continue;
        if (std.mem.indexOf(u8, parsed.name, "skin tone") != null) continue;

        const group_index = for (groups.items, 0..) |known, i| {
            if (std.mem.eql(u8, known, current_group)) break i;
        } else blk: {
            try groups.append(a, current_group);
            break :blk groups.items.len - 1;
        };

        const lower_name = try lowercase(a, parsed.name);
        const words = lookupKeywords(a, keywords, parsed.char);

        var search: std.ArrayList(u8) = .empty;
        try search.appendSlice(a, lower_name);
        try search.append(a, '|');
        var first = true;
        for (words) |word| {
            if (std.mem.eql(u8, word, lower_name)) continue;
            if (!first) try search.append(a, ' ');
            try search.appendSlice(a, word);
            first = false;
        }

        try entries.append(a, .{
            .char = parsed.char,
            .name = parsed.name,
            .search = search.items,
            .group = group_index + 1,
        });
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, begin_marker ++ "\n");
    try out.print(a, "-- Unicode Emoji {s} and CLDR English annotations. Copyright (c) Unicode, Inc.\n", .{version});
    try out.appendSlice(a, "-- Distributed under the Unicode License v3: https://www.unicode.org/license.txt\n");
    try out.appendSlice(a, "-- Regenerate with tools/emoji/generate.zig; do not edit by hand.\n");
    try out.appendSlice(a, "EMOJI_GROUPS = {");
    for (groups.items, 0..) |name, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try appendLuaString(a, &out, name);
    }
    try out.appendSlice(a, "}\n");
    inline for (.{ .{ "EMOJI_CHARS", "char" }, .{ "EMOJI_NAMES", "name" }, .{ "EMOJI_SEARCH", "search" } }) |column| {
        try out.appendSlice(a, column[0] ++ " = {\n");
        for (entries.items) |entry| {
            try out.appendSlice(a, "  ");
            try appendLuaString(a, &out, @field(entry, column[1]));
            try out.appendSlice(a, ",\n");
        }
        try out.appendSlice(a, "}\n");
    }
    try out.appendSlice(a, "EMOJI_GROUP = {");
    for (entries.items, 0..) |entry, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{d}", .{entry.group});
    }
    try out.appendSlice(a, "}\n" ++ end_marker);

    const start = std.mem.indexOf(u8, lua, begin_marker) orelse return error.MissingBeginMarker;
    const end = (std.mem.indexOfPos(u8, lua, start, end_marker) orelse return error.MissingEndMarker) + end_marker.len;
    const updated = try std.mem.concat(a, u8, &.{ lua[0..start], out.items, lua[end..] });

    return .{ .lua = updated, .emoji = entries.items.len, .groups = groups.items.len, .version = version };
}

// ---- emoji-test.txt ------------------------------------------------------------

const Parsed = struct { char: []const u8, name: []const u8 };

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0b or c == 0x0c;
}

fn skipSpaces(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len and isSpace(line[i])) i += 1;
    return i;
}

/// Matches `^[0-9A-F ]+;\s*fully-qualified\s*#\s*(\S+)\s+E[\d.]+\s+(.+)$`.
fn parseLine(line: []const u8) ?Parsed {
    const semicolon = std.mem.indexOfScalar(u8, line, ';') orelse return null;
    if (semicolon == 0) return null;
    for (line[0..semicolon]) |c| {
        if (!(c == ' ' or (c >= '0' and c <= '9') or (c >= 'A' and c <= 'F'))) return null;
    }

    var i = skipSpaces(line, semicolon + 1);
    const status = "fully-qualified";
    if (!std.mem.startsWith(u8, line[i..], status)) return null;
    i = skipSpaces(line, i + status.len);
    if (i >= line.len or line[i] != '#') return null;
    i = skipSpaces(line, i + 1);

    const char_start = i;
    while (i < line.len and !isSpace(line[i])) i += 1;
    if (i == char_start) return null;
    const char = line[char_start..i];

    const after_char = skipSpaces(line, i);
    if (after_char == i or after_char >= line.len or line[after_char] != 'E') return null;
    i = after_char + 1;
    const version_start = i;
    while (i < line.len and (std.ascii.isDigit(line[i]) or line[i] == '.')) i += 1;
    if (i == version_start) return null;

    const name_start = skipSpaces(line, i);
    if (name_start == i or name_start >= line.len) return null;
    const name = std.mem.trim(u8, line[name_start..], " \t\r\n\x0b\x0c");
    if (name.len == 0) return null;
    return .{ .char = char, .name = name };
}

// ---- CLDR annotations (en.xml) -------------------------------------------------

fn lookupKeywords(a: Allocator, keywords: Keywords, char: []const u8) []const []const u8 {
    if (keywords.get(char)) |words| if (words.len > 0) return words;
    // Fall back to the emoji without its U+FE0F variation selector.
    const stripped = std.mem.replaceOwned(u8, a, char, "\u{FE0F}", "") catch return &.{};
    if (keywords.get(stripped)) |words| return words;
    return &.{};
}

fn loadKeywords(a: Allocator, xml: []const u8) !Keywords {
    var keywords: Keywords = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, i, '<')) |open| {
        const rest = xml[open..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            i = (std.mem.indexOfPos(u8, xml, open + 4, "-->") orelse return error.MalformedXml) + 3;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            i = (std.mem.indexOfPos(u8, xml, open, "]]>") orelse return error.MalformedXml) + 3;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "<?")) {
            i = (std.mem.indexOfPos(u8, xml, open, "?>") orelse return error.MalformedXml) + 2;
            continue;
        }
        const tag_end = try findTagEnd(xml, open);
        i = tag_end + 1;

        const tag = "<annotation";
        if (!std.mem.startsWith(u8, rest, tag)) continue;
        if (open + tag.len >= xml.len or !(isSpace(xml[open + tag.len]) or xml[open + tag.len] == '>' or xml[open + tag.len] == '/')) continue;

        const self_closing = xml[tag_end - 1] == '/';
        const attrs = xml[open + tag.len .. if (self_closing) tag_end - 1 else tag_end];
        var cp: ?[]const u8 = null;
        var is_tts = false;
        var attr_iter = AttrIterator{ .text = attrs };
        while (try attr_iter.next()) |attr| {
            if (std.mem.eql(u8, attr.name, "cp")) cp = try decodeEntities(a, attr.value);
            if (std.mem.eql(u8, attr.name, "type") and std.mem.eql(u8, attr.value, "tts")) is_tts = true;
        }
        if (self_closing) continue;

        const close = std.mem.indexOfPos(u8, xml, i, "</annotation") orelse return error.MalformedXml;
        const text = try decodeEntities(a, xml[i..close]);
        i = close;
        if (is_tts or text.len == 0) continue;
        const key = cp orelse continue;

        var words: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, text, '|');
        while (parts.next()) |part| {
            const word = std.mem.trim(u8, part, " \t\r\n\x0b\x0c");
            if (word.len == 0) continue;
            try words.append(a, try lowercase(a, word));
        }
        try keywords.put(a, key, words.items);
    }
    return keywords;
}

fn findTagEnd(xml: []const u8, open: usize) !usize {
    var quote: ?u8 = null;
    var i = open + 1;
    while (i < xml.len) : (i += 1) {
        const c = xml[i];
        if (quote) |q| {
            if (c == q) quote = null;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return error.MalformedXml;
}

const AttrIterator = struct {
    text: []const u8,
    pos: usize = 0,

    const Attr = struct { name: []const u8, value: []const u8 };

    fn next(self: *AttrIterator) !?Attr {
        const t = self.text;
        self.pos = skipSpaces(t, self.pos);
        if (self.pos >= t.len) return null;
        const name_start = self.pos;
        while (self.pos < t.len and t[self.pos] != '=' and !isSpace(t[self.pos])) self.pos += 1;
        const name = t[name_start..self.pos];
        self.pos = skipSpaces(t, self.pos);
        if (self.pos >= t.len or t[self.pos] != '=') return error.MalformedXml;
        self.pos = skipSpaces(t, self.pos + 1);
        if (self.pos >= t.len or (t[self.pos] != '"' and t[self.pos] != '\'')) return error.MalformedXml;
        const quote = t[self.pos];
        const value_start = self.pos + 1;
        const value_end = std.mem.indexOfScalarPos(u8, t, value_start, quote) orelse return error.MalformedXml;
        self.pos = value_end + 1;
        return .{ .name = name, .value = t[value_start..value_end] };
    }
};

fn decodeEntities(a: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '&') {
            try out.append(a, text[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, text, i, ';') orelse return error.MalformedXml;
        const entity = text[i + 1 .. semi];
        if (std.mem.eql(u8, entity, "amp")) {
            try out.append(a, '&');
        } else if (std.mem.eql(u8, entity, "lt")) {
            try out.append(a, '<');
        } else if (std.mem.eql(u8, entity, "gt")) {
            try out.append(a, '>');
        } else if (std.mem.eql(u8, entity, "quot")) {
            try out.append(a, '"');
        } else if (std.mem.eql(u8, entity, "apos")) {
            try out.append(a, '\'');
        } else if (entity.len > 1 and entity[0] == '#') {
            const code = if (entity[1] == 'x' or entity[1] == 'X')
                try std.fmt.parseInt(u21, entity[2..], 16)
            else
                try std.fmt.parseInt(u21, entity[1..], 10);
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(code, &buf);
            try out.appendSlice(a, buf[0..n]);
        } else {
            return error.UnknownXmlEntity;
        }
        i = semi + 1;
    }
    return out.items;
}

// ---- Text helpers --------------------------------------------------------------

fn appendLuaString(a: Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(a, '"');
    for (value) |c| {
        if (c == '\\' or c == '"') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
}

/// Lowercases ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic letters, which
/// covers every name and keyword in the English emoji data.
fn lowercase(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var view = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(lowerCodepoint(cp), &buf);
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

fn lowerCodepoint(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 0x20,
        0xC0...0xD6, 0xD8...0xDE => cp + 0x20,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177 => if (cp % 2 == 0) cp + 1 else cp,
        0x139...0x148, 0x179...0x17E => if (cp % 2 == 1) cp + 1 else cp,
        0x178 => 0xFF,
        0x386 => 0x3AC,
        0x388...0x38A => cp + 0x25,
        0x38C => 0x3CC,
        0x38E...0x38F => cp + 0x3F,
        0x391...0x3A1, 0x3A3...0x3AB => cp + 0x20,
        0x400...0x40F => cp + 0x50,
        0x410...0x42F => cp + 0x20,
        else => cp,
    };
}

// ---- Tests ---------------------------------------------------------------------

test "parseLine matches fully-qualified emoji only" {
    const line = "1F600                                                  ; fully-qualified     # 😀 E1.0 grinning face";
    const parsed = parseLine(line).?;
    try std.testing.expectEqualStrings("😀", parsed.char);
    try std.testing.expectEqualStrings("grinning face", parsed.name);
    try std.testing.expect(parseLine("263A                                                   ; unqualified         # ☺ E0.6 smiling face") == null);
    try std.testing.expect(parseLine("# subgroup: face-smiling") == null);
}

test "generate filters, attaches keywords and replaces the generated block" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const emoji_test =
        "# Version: 15.1\r\n" ++
        "# group: Smileys & Emotion\r\n" ++
        "1F600 ; fully-qualified # 😀 E1.0 grinning face\r\n" ++
        "263A FE0F ; fully-qualified # ☺️ E0.6 smiling face\r\n" ++
        "263A ; unqualified # ☺ E0.6 smiling face\r\n" ++
        "# group: People & Body\r\n" ++
        "1F44B 1F3FB ; fully-qualified # 👋🏻 E1.0 waving hand: light skin tone\r\n" ++
        "1F44B ; fully-qualified # 👋 E0.6 waving hand\r\n" ++
        "# group: Component\r\n" ++
        "1F3FB ; fully-qualified # 🏻 E1.0 light skin tone\r\n" ++
        "# group: Flags\r\n" ++
        "1F1E6 1F1FD ; fully-qualified # 🇦🇽 E2.0 flag: Åland Islands\r\n";
    const xml =
        \\<?xml version="1.0" encoding="UTF-8" ?>
        \\<!-- <annotation cp="😀">ignored</annotation> -->
        \\<ldml><annotations>
        \\<annotation cp="😀">face | Grin | grinning face</annotation>
        \\<annotation cp="😀" type="tts">grinning face</annotation>
        \\<annotation cp="☺">smile | &quot;relaxed&quot;</annotation>
        \\<annotation cp="&amp;">ampersand</annotation>
        \\</annotations></ldml>
    ;
    const lua = "before\n" ++ begin_marker ++ "\nold\n" ++ end_marker ++ "\nafter\n";
    const result = try generate(arena.allocator(), emoji_test, xml, lua);
    const expected = "before\n" ++ begin_marker ++ "\n" ++
        "-- Unicode Emoji 15.1 and CLDR English annotations. Copyright (c) Unicode, Inc.\n" ++
        "-- Distributed under the Unicode License v3: https://www.unicode.org/license.txt\n" ++
        "-- Regenerate with tools/emoji/generate.zig; do not edit by hand.\n" ++
        "EMOJI_GROUPS = {\"Smileys & Emotion\", \"People & Body\", \"Flags\"}\n" ++
        "EMOJI_CHARS = {\n  \"😀\",\n  \"☺️\",\n  \"👋\",\n  \"🇦🇽\",\n}\n" ++
        "EMOJI_NAMES = {\n  \"grinning face\",\n  \"smiling face\",\n  \"waving hand\",\n  \"flag: Åland Islands\",\n}\n" ++
        "EMOJI_SEARCH = {\n  \"grinning face|face grin\",\n  \"smiling face|smile \\\"relaxed\\\"\",\n  \"waving hand|\",\n  \"flag: åland islands|\",\n}\n" ++
        "EMOJI_GROUP = {1,1,2,3}\n" ++
        end_marker ++ "\nafter\n";
    try std.testing.expectEqualStrings(expected, result.lua);
    try std.testing.expectEqual(@as(usize, 4), result.emoji);
    try std.testing.expectEqual(@as(usize, 3), result.groups);
}
