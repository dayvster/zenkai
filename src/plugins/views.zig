//! Views a plugin opens on top of the launcher with `api.push_view(view)`.
//!
//! A view is a Lua table. Its text is copied into a `View` here, so the UI never reads Lua,
//! and the table itself is kept in the plugin's `_zenkai_views` global so its callbacks
//! (`on_select`, `run`, `on_submit`, `on_search`) can be called later by position.
const std = @import("std");
const lua = @import("lua_capi");

pub const Kind = enum { list, grid, detail, form };

pub const Action = struct {
    title: []const u8,
    icon: []const u8 = "",
};

pub const Meta = struct {
    label: []const u8,
    value: []const u8,
};

pub const Item = struct {
    title: []const u8,
    subtitle: []const u8 = "",
    icon: []const u8 = "",
    /// Drawn large instead of an icon, for an emoji or a symbol in a grid.
    glyph: []const u8 = "",
    /// `#rrggbb`: a color swatch instead of an icon.
    color: []const u8 = "",
    keywords: []const u8 = "",
    /// Markdown shown beside a list while this item is selected.
    detail: ?[]const u8 = null,
    actions: []const Action = &.{},
    selectable: bool = false,
};

pub const FieldKind = enum { text, textarea, password, checkbox, dropdown };

pub const Option = struct {
    value: []const u8,
    title: []const u8,
};

pub const Field = struct {
    id: []const u8,
    kind: FieldKind = .text,
    label: []const u8 = "",
    placeholder: []const u8 = "",
    value: []const u8 = "",
    checked: bool = false,
    required: bool = false,
    options: []const Option = &.{},
};

/// What a form sends back: the text of a text field or the chosen option's value, or a checkbox.
pub const FieldValue = struct {
    id: []const u8,
    text: []const u8 = "",
    checked: bool = false,
    is_bool: bool = false,
};

pub const Toast = enum { info, success, failure };

pub const View = struct {
    arena: std.heap.ArenaAllocator,
    /// Key of the view's table in the plugin's `_zenkai_views`.
    slot: i64 = 0,
    plugin_index: usize = 0,
    kind: Kind = .list,
    title: []const u8 = "",
    placeholder: []const u8 = "",
    markdown: []const u8 = "",
    metadata: []const Meta = &.{},
    items: []const Item = &.{},
    columns: u8 = 5,
    fields: []const Field = &.{},
    submit_title: []const u8 = "Submit",
    actions: []const Action = &.{},
    /// The plugin filters with `on_search(text)` instead of the built-in filter.
    has_search: bool = false,

    pub fn deinit(self: *View, gpa: std.mem.Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// The item matches every word of `query` in its title, subtitle or keywords.
    pub fn itemMatches(item: Item, query: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t");
        while (words.next()) |word| {
            if (!containsIgnoreCase(item.title, word) and !containsIgnoreCase(item.subtitle, word) and
                !containsIgnoreCase(item.keywords, word)) return false;
        }
        return true;
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

pub const max_items = 5000;
pub const max_fields = 64;
pub const max_actions = 32;
pub const max_text = 512 * 1024;

pub const ParseError = error{ NotATable, UnknownKind, OutOfMemory };

/// Copies the view table at `index` of `L`.
pub fn parse(gpa: std.mem.Allocator, L: *lua.lua_State, index: c_int) ParseError!*View {
    if (lua.lua_type(L, index) != lua.LUA_TTABLE) return error.NotATable;
    const view = try gpa.create(View);
    view.* = .{ .arena = .init(gpa) };
    errdefer view.deinit(gpa);
    const a = view.arena.allocator();
    const t = absIndex(L, index);

    const kind_name = try string(a, L, t, "type", 32);
    view.kind = if (kind_name.len == 0) .list else std.meta.stringToEnum(Kind, kind_name) orelse return error.UnknownKind;
    view.title = try string(a, L, t, "title", 256);
    view.placeholder = try string(a, L, t, "placeholder", 256);
    view.markdown = try string(a, L, t, "markdown", max_text);
    view.submit_title = try string(a, L, t, "submit", 64);
    if (view.submit_title.len == 0) view.submit_title = "Submit";
    const columns = integer(L, t, "columns") orelse 5;
    view.columns = @intCast(std.math.clamp(columns, 1, 12));
    view.has_search = fieldType(L, t, "on_search") == lua.LUA_TFUNCTION;
    view.actions = try actions(a, L, t);

    if (fieldType(L, t, "metadata") == lua.LUA_TTABLE) {
        _ = lua.lua_getfield(L, t, "metadata");
        defer lua.lua_pop(L, 1);
        const list = absIndex(L, -1);
        var metadata: std.ArrayList(Meta) = .empty;
        var i: i64 = 1;
        while (i <= 64) : (i += 1) {
            if (lua.lua_rawgeti(L, list, i) != lua.LUA_TTABLE) {
                lua.lua_pop(L, 1);
                break;
            }
            const entry = absIndex(L, -1);
            try metadata.append(a, .{ .label = try string(a, L, entry, "label", 128), .value = try string(a, L, entry, "value", 4096) });
            lua.lua_pop(L, 1);
        }
        view.metadata = metadata.items;
    }

    if (fieldType(L, t, "items") == lua.LUA_TTABLE) {
        _ = lua.lua_getfield(L, t, "items");
        defer lua.lua_pop(L, 1);
        const list = absIndex(L, -1);
        var items: std.ArrayList(Item) = .empty;
        var i: i64 = 1;
        while (i <= max_items) : (i += 1) {
            if (lua.lua_rawgeti(L, list, i) != lua.LUA_TTABLE) {
                lua.lua_pop(L, 1);
                break;
            }
            const entry = absIndex(L, -1);
            var item: Item = .{
                .title = try string(a, L, entry, "title", 1024),
                .subtitle = try string(a, L, entry, "subtitle", 1024),
                .icon = try string(a, L, entry, "icon", 4096),
                .glyph = try string(a, L, entry, "glyph", 64),
                .color = try string(a, L, entry, "color", 16),
                .keywords = try string(a, L, entry, "keywords", 1024),
                .actions = try actions(a, L, entry),
                .selectable = fieldType(L, entry, "on_select") == lua.LUA_TFUNCTION,
            };
            if (fieldType(L, entry, "detail") == lua.LUA_TSTRING) item.detail = try string(a, L, entry, "detail", max_text);
            try items.append(a, item);
            lua.lua_pop(L, 1);
        }
        view.items = items.items;
    }

    if (fieldType(L, t, "fields") == lua.LUA_TTABLE) {
        _ = lua.lua_getfield(L, t, "fields");
        defer lua.lua_pop(L, 1);
        const list = absIndex(L, -1);
        var fields: std.ArrayList(Field) = .empty;
        var i: i64 = 1;
        while (i <= max_fields) : (i += 1) {
            if (lua.lua_rawgeti(L, list, i) != lua.LUA_TTABLE) {
                lua.lua_pop(L, 1);
                break;
            }
            const entry = absIndex(L, -1);
            try fields.append(a, try field(a, L, entry, i));
            lua.lua_pop(L, 1);
        }
        view.fields = fields.items;
    }
    return view;
}

fn field(a: std.mem.Allocator, L: *lua.lua_State, entry: c_int, position: i64) !Field {
    const kind_name = try string(a, L, entry, "type", 32);
    var result: Field = .{
        .id = try string(a, L, entry, "id", 128),
        .kind = std.meta.stringToEnum(FieldKind, kind_name) orelse .text,
        .label = try string(a, L, entry, "label", 256),
        .placeholder = try string(a, L, entry, "placeholder", 256),
        .required = boolean(L, entry, "required"),
    };
    if (result.id.len == 0) result.id = try std.fmt.allocPrint(a, "{d}", .{position});
    switch (fieldType(L, entry, "value")) {
        lua.LUA_TBOOLEAN => result.checked = boolean(L, entry, "value"),
        else => result.value = try string(a, L, entry, "value", max_text),
    }
    if (fieldType(L, entry, "options") == lua.LUA_TTABLE) {
        _ = lua.lua_getfield(L, entry, "options");
        defer lua.lua_pop(L, 1);
        const list = absIndex(L, -1);
        var options: std.ArrayList(Option) = .empty;
        var i: i64 = 1;
        while (i <= 500) : (i += 1) {
            const kind = lua.lua_rawgeti(L, list, i);
            defer lua.lua_pop(L, 1);
            if (kind == lua.LUA_TSTRING or kind == lua.LUA_TNUMBER) {
                const text = try topString(a, L, 256);
                try options.append(a, .{ .value = text, .title = text });
            } else if (kind == lua.LUA_TTABLE) {
                const option = absIndex(L, -1);
                const value = try string(a, L, option, "value", 256);
                const title = try string(a, L, option, "title", 256);
                try options.append(a, .{ .value = value, .title = if (title.len > 0) title else value });
            } else break;
        }
        result.options = options.items;
        if (result.kind == .text and options.items.len > 0) result.kind = .dropdown;
    }
    return result;
}

fn actions(a: std.mem.Allocator, L: *lua.lua_State, t: c_int) ![]const Action {
    if (fieldType(L, t, "actions") != lua.LUA_TTABLE) return &.{};
    _ = lua.lua_getfield(L, t, "actions");
    defer lua.lua_pop(L, 1);
    const list = absIndex(L, -1);
    var result: std.ArrayList(Action) = .empty;
    var i: i64 = 1;
    while (i <= max_actions) : (i += 1) {
        if (lua.lua_rawgeti(L, list, i) != lua.LUA_TTABLE) {
            lua.lua_pop(L, 1);
            break;
        }
        const entry = absIndex(L, -1);
        try result.append(a, .{ .title = try string(a, L, entry, "title", 256), .icon = try string(a, L, entry, "icon", 4096) });
        lua.lua_pop(L, 1);
    }
    return result.items;
}

fn absIndex(L: *lua.lua_State, index: c_int) c_int {
    return if (index < 0) lua.lua_gettop(L) + index + 1 else index;
}

fn fieldType(L: *lua.lua_State, t: c_int, key: [*:0]const u8) c_int {
    const kind = lua.lua_getfield(L, t, key);
    lua.lua_pop(L, 1);
    return kind;
}

fn boolean(L: *lua.lua_State, t: c_int, key: [*:0]const u8) bool {
    _ = lua.lua_getfield(L, t, key);
    defer lua.lua_pop(L, 1);
    return lua.lua_toboolean(L, -1) != 0;
}

fn integer(L: *lua.lua_State, t: c_int, key: [*:0]const u8) ?i64 {
    const kind = lua.lua_getfield(L, t, key);
    defer lua.lua_pop(L, 1);
    if (kind != lua.LUA_TNUMBER) return null;
    return lua.lua_tointeger(L, -1);
}

/// The string or number at `t[key]`, cut at `limit` bytes, or "" for anything else.
fn string(a: std.mem.Allocator, L: *lua.lua_State, t: c_int, key: [*:0]const u8, limit: usize) ![]const u8 {
    const kind = lua.lua_getfield(L, t, key);
    defer lua.lua_pop(L, 1);
    if (kind != lua.LUA_TSTRING and kind != lua.LUA_TNUMBER) return "";
    return topString(a, L, limit);
}

fn topString(a: std.mem.Allocator, L: *lua.lua_State, limit: usize) ![]const u8 {
    var len: usize = 0;
    const raw = lua.lua_tolstring(L, -1, &len) orelse return "";
    return try a.dupe(u8, utf8Prefix(raw[0..len], limit));
}

/// The longest prefix of `text` of at most `limit` bytes that doesn't split a UTF-8 sequence.
fn utf8Prefix(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

// The callbacks below find a function in the view's table and leave it, with its arguments,
// on top of the stack. Each returns the number of arguments pushed, or null when the view or
// the function is gone. The caller restores the stack top afterwards.

pub const registry = "_zenkai_views";

/// Stores the table at `index` as view `slot`.
pub fn store(L: *lua.lua_State, index: c_int, slot: i64) void {
    const t = absIndex(L, index);
    if (lua.lua_getglobal(L, registry) != lua.LUA_TTABLE) {
        lua.lua_pop(L, 1);
        lua.lua_newtable(L);
        lua.lua_pushvalue(L, -1);
        lua.lua_setglobal(L, registry);
    }
    lua.lua_pushvalue(L, t);
    lua.lua_rawseti(L, -2, slot);
    lua.lua_pop(L, 1);
}

pub fn release(L: *lua.lua_State, slot: i64) void {
    if (lua.lua_getglobal(L, registry) == lua.LUA_TTABLE) {
        lua.lua_pushnil(L);
        lua.lua_rawseti(L, -2, slot);
    }
    lua.lua_pop(L, 1);
}

/// Pushes view `slot`'s table; false (with nothing pushed) when it's gone.
fn pushView(L: *lua.lua_State, slot: i64) bool {
    if (lua.lua_getglobal(L, registry) != lua.LUA_TTABLE) {
        lua.lua_pop(L, 1);
        return false;
    }
    if (lua.lua_rawgeti(L, -1, slot) != lua.LUA_TTABLE) {
        lua.lua_pop(L, 2);
        return false;
    }
    lua.lua_remove(L, -2);
    return true;
}

/// Pushes `t[key][position]` (1-based) if it's a table.
fn pushEntry(L: *lua.lua_State, t: c_int, key: [*:0]const u8, position: usize) bool {
    if (lua.lua_getfield(L, t, key) != lua.LUA_TTABLE) {
        lua.lua_pop(L, 1);
        return false;
    }
    if (lua.lua_rawgeti(L, -1, @intCast(position + 1)) != lua.LUA_TTABLE) {
        lua.lua_pop(L, 2);
        return false;
    }
    lua.lua_remove(L, -2);
    return true;
}

/// Pushes `t[key]` if it's a function.
fn pushFunction(L: *lua.lua_State, t: c_int, key: [*:0]const u8) bool {
    if (lua.lua_getfield(L, t, key) != lua.LUA_TFUNCTION) {
        lua.lua_pop(L, 1);
        return false;
    }
    return true;
}

pub const Event = union(enum) {
    /// Enter on an item: its `on_select(item)`, or else its first action.
    select: usize,
    item_action: struct { item: usize, action: usize },
    /// One of the view's own actions.
    action: usize,
    submit: []const FieldValue,
    search: []const u8,
};

/// Pushes the function for `event` and its arguments; returns how many arguments.
pub fn prepare(L: *lua.lua_State, slot: i64, event: Event) ?c_int {
    if (!pushView(L, slot)) return null;
    const view = lua.lua_gettop(L);
    switch (event) {
        .select => |position| {
            if (!pushEntry(L, view, "items", position)) return null;
            const item = lua.lua_gettop(L);
            if (pushFunction(L, item, "on_select")) {
                lua.lua_pushvalue(L, item);
                return 1;
            }
            if (!pushEntry(L, item, "actions", 0)) return null;
            if (!pushFunction(L, -1, "run")) return null;
            lua.lua_pushvalue(L, item);
            return 1;
        },
        .item_action => |target| {
            if (!pushEntry(L, view, "items", target.item)) return null;
            const item = lua.lua_gettop(L);
            if (!pushEntry(L, item, "actions", target.action)) return null;
            if (!pushFunction(L, -1, "run")) return null;
            lua.lua_pushvalue(L, item);
            return 1;
        },
        .action => |position| {
            if (!pushEntry(L, view, "actions", position)) return null;
            if (!pushFunction(L, -1, "run")) return null;
            return 0;
        },
        .submit => |values| {
            if (!pushFunction(L, view, "on_submit")) return null;
            lua.lua_createtable(L, 0, @intCast(@min(values.len, 64)));
            for (values) |value| {
                if (value.is_bool) {
                    lua.lua_pushboolean(L, if (value.checked) 1 else 0);
                } else {
                    _ = lua.lua_pushlstring(L, value.text.ptr, value.text.len);
                }
                _ = lua.lua_pushlstring(L, value.id.ptr, value.id.len);
                lua.lua_insert(L, -2);
                lua.lua_settable(L, -3);
            }
            return 1;
        },
        .search => |text| {
            if (!pushFunction(L, view, "on_search")) return null;
            _ = lua.lua_pushlstring(L, text.ptr, text.len);
            return 1;
        },
    }
}

test "utf8Prefix never splits a character" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("ab", 4));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\u{e9}", 2));
    try std.testing.expectEqualStrings("a\u{e9}", utf8Prefix("a\u{e9}b", 3));
}

test "itemMatches needs every word somewhere in the item" {
    const item: Item = .{ .title = "Grinning face", .keywords = "smile happy" };
    try std.testing.expect(View.itemMatches(item, ""));
    try std.testing.expect(View.itemMatches(item, "GRIN happy"));
    try std.testing.expect(!View.itemMatches(item, "grin sad"));
}
