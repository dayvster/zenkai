const std = @import("std");
pub const HttpResult = struct { body: ?[]const u8 = null, status: []const u8 };

/// One copy in the background service's clipboard history.
pub const ClipboardEntry = struct {
    id: u64,
    text: []const u8,
    pinned: bool = false,
    /// Unix time in seconds.
    copied_at: i64 = 0,
};

pub const ClipboardEdit = enum { pin, unpin, delete, clear };

/// Clipboard history, provided by the background service. Plain launches have none.
pub const ClipboardHost = struct {
    entries: *const fn () []const ClipboardEntry,
    /// The id is ignored for `clear`. False when no entry has that id.
    edit: *const fn (ClipboardEdit, u64) bool,
};

fn apiHttpGet(L: *lua.lua_State) callconv(.c) c_int {
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const get = g_active_manager.http_get orelse {
        lua.lua_pushnil(L);
        _ = lua.lua_pushstring(L, "HTTP unavailable");
        return 2;
    };
    const result = get(std.mem.span(raw));
    if (result.body) |body| {
        _ = lua.lua_pushlstring(L, body.ptr, body.len);
    } else lua.lua_pushnil(L);
    _ = lua.lua_pushlstring(L, result.status.ptr, result.status.len);
    return 2;
}
const builtin = @import("builtin");
const lua = @import("lua_capi");
const utils = @import("utils");
const config = @import("config");
const types = @import("types.zig");
const sandbox = @import("sandbox.zig");
const loader = @import("loader.zig");
const filesystem = @import("filesystem.zig");
pub const files = filesystem;
pub const views = @import("views.zig");
pub const registry = @import("registry.zig");

test {
    std.testing.refAllDecls(utils.app_icons);
    std.testing.refAllDecls(filesystem);
    std.testing.refAllDecls(views);
    std.testing.refAllDecls(registry);
}

pub const Manifest = types.Manifest;
pub const Hook = types.Hook;
pub const Plugin = types.Plugin;
pub const PluginResult = types.PluginResult;
pub const ResultAction = types.ResultAction;
pub const ResultType = types.ResultType;
pub const setupSandbox = sandbox.setupSandbox;
pub const callPluginMethod = sandbox.callPluginMethod;

pub fn setActiveManager(pm: *PluginManager) void {
    g_active_manager = pm;
}

var g_active_manager: *PluginManager = undefined;
var g_active_plugin_index: usize = undefined;
var g_active_results: ?*std.ArrayList(PluginResult) = null;
var g_next_result_identifier: usize = 0;
var g_pending_open_url: ?[]const u8 = null;

fn supportsCurrentPlatform(platforms: ?[][]const u8) bool {
    const supported = platforms orelse return true;
    const current_platform = @tagName(builtin.os.tag);
    for (supported) |platform| {
        if (std.ascii.eqlIgnoreCase(platform, current_platform)) return true;
    }
    return false;
}

fn apiAddResult(L: *lua.lua_State) callconv(.c) c_int {
    // Results belong to a query, never to deferred initialization/lifecycle work.
    const results = g_active_results orelse return 0;
    const title = if (lua.lua_tostring(L, 1)) |s| std.mem.sliceTo(s, 0) else "";
    const subtitle = if (lua.lua_tostring(L, 2)) |s| std.mem.sliceTo(s, 0) else "";
    const icon = if (lua.lua_tostring(L, 3)) |s| std.mem.sliceTo(s, 0) else "";
    const result_type_str = if (lua.lua_tostring(L, 4)) |s| std.mem.sliceTo(s, 0) else "";
    const exec = if (lua.lua_tostring(L, 5)) |s| std.mem.sliceTo(s, 0) else "";
    const allocator = g_active_manager.allocator;

    const result_type: types.ResultType = if (std.mem.eql(u8, result_type_str, "NoReturn"))
        .NoReturn
    else
        .ExecCmd;

    var tracked = struct {
        title: ?[]u8 = null,
        subtitle: ?[]u8 = null,
        icon: ?[]u8 = null,
        exec: ?[]u8 = null,
    }{};

    defer {
        if (tracked.title) |t| allocator.free(t);
        if (tracked.subtitle) |s| allocator.free(s);
        if (tracked.icon) |i| allocator.free(i);
        if (tracked.exec) |e| allocator.free(e);
    }

    tracked.title = allocator.dupe(u8, title) catch |err| {
        utils.log.info("plugin add_result OOM (title): {}", .{err});
        return 0;
    };
    tracked.subtitle = allocator.dupe(u8, subtitle) catch |err| {
        utils.log.info("plugin add_result OOM (subtitle): {}", .{err});
        return 0;
    };
    tracked.icon = allocator.dupe(u8, icon) catch |err| {
        utils.log.info("plugin add_result OOM (icon): {}", .{err});
        return 0;
    };
    tracked.exec = if (exec.len > 0) allocator.dupe(u8, exec) catch |err| {
        utils.log.info("plugin add_result OOM (exec): {}", .{err});
        return 0;
    } else null;

    results.append(allocator, .{
        .plugin_index = g_active_plugin_index,
        .id = g_next_result_identifier,
        .title = tracked.title.?,
        .subtitle = tracked.subtitle.?,
        .icon = tracked.icon.?,
        .exec = tracked.exec,
        .result_type = result_type,
    }) catch |err| {
        utils.log.info("plugin add_result OOM (append): {}", .{err});
        return 0;
    };

    tracked = .{};
    lua.lua_pushinteger(L, @as(i64, @intCast(g_next_result_identifier)));
    g_next_result_identifier += 1;
    return 1;
}

fn apiOpenUrl(L: *lua.lua_State) callconv(.c) c_int {
    if (g_pending_open_url) |url| {
        g_active_manager.allocator.free(url);
        g_pending_open_url = null;
    }
    if (lua.lua_tostring(L, 1)) |raw_url| {
        const url = std.mem.sliceTo(raw_url, 0);
        g_pending_open_url = g_active_manager.allocator.dupe(u8, url) catch null;
    }
    return 0;
}

fn apiLog(L: *lua.lua_State) callconv(.c) c_int {
    if (lua.lua_tostring(L, 1)) |msg| {
        utils.log.info("plugin: {s}", .{std.mem.sliceTo(msg, 0)});
    }
    return 0;
}

fn apiCopyText(L: *lua.lua_State) callconv(.c) c_int {
    const raw_text = lua.lua_tostring(L, 1) orelse return 0;
    if (g_active_manager.copy_text) |copy| {
        copy(std.mem.sliceTo(raw_text, 0));
        lua.lua_pushboolean(L, 1);
    } else {
        lua.lua_pushboolean(L, 0);
    }
    return 1;
}

fn apiPasteText(L: *lua.lua_State) callconv(.c) c_int {
    const raw_text = lua.lua_tostring(L, 1) orelse return 0;
    const paste = g_active_manager.paste_text orelse {
        lua.lua_pushboolean(L, 0);
        return 1;
    };
    const pasted = paste(std.mem.sliceTo(raw_text, 0));
    if (pasted) g_active_manager.close_requested = true;
    lua.lua_pushboolean(L, if (pasted) 1 else 0);
    return 1;
}

/// api.clipboard_history() returns the copies, newest first, each as
/// { id, text, pinned, time }; or nil and a message when the background service isn't
/// running, which is the only place clipboard history exists.
fn apiClipboardHistory(L: *lua.lua_State) callconv(.c) c_int {
    const host = g_active_manager.clipboard_history orelse {
        lua.lua_pushnil(L);
        const message = "Clipboard history needs the background service: zenkai --service";
        _ = lua.lua_pushlstring(L, message.ptr, message.len);
        return 2;
    };
    lua.lua_newtable(L);
    for (host.entries(), 0..) |entry, i| {
        lua.lua_newtable(L);
        lua.lua_pushinteger(L, @intCast(entry.id));
        lua.lua_setfield(L, -2, "id");
        pushLuaStrField(L, "text", entry.text);
        lua.lua_pushboolean(L, if (entry.pinned) 1 else 0);
        lua.lua_setfield(L, -2, "pinned");
        lua.lua_pushinteger(L, entry.copied_at);
        lua.lua_setfield(L, -2, "time");
        lua.lua_rawseti(L, -2, @intCast(i + 1));
    }
    return 1;
}

/// api.clipboard_edit(action, id): action is "pin", "unpin", "delete" or "clear" (which
/// keeps pinned entries and ignores the id). Returns true when something changed.
fn apiClipboardEdit(L: *lua.lua_State) callconv(.c) c_int {
    const host = g_active_manager.clipboard_history orelse return 0;
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const edit = std.meta.stringToEnum(ClipboardEdit, std.mem.sliceTo(raw, 0)) orelse return 0;
    const id = lua.lua_tointeger(L, 2);
    lua.lua_pushboolean(L, if (host.edit(edit, if (id > 0) @intCast(id) else 0)) 1 else 0);
    return 1;
}

fn apiOpenBrowser(L: *lua.lua_State) callconv(.c) c_int {
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const url = std.mem.sliceTo(raw, 0);
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) {
        lua.lua_pushboolean(L, 0);
        return 1;
    }
    const allocator = g_active_manager.allocator;
    const opened = if (comptime builtin.os.tag == .windows)
        utils.openTarget(url, allocator)
    else
        utils.spawnTool(if (builtin.os.tag == .macos) "/usr/bin/open" else "xdg-open", &.{url}, allocator);
    opened catch |err| {
        utils.log.info("browser open failed: {}", .{err});
        lua.lua_pushboolean(L, 0);
        return 1;
    };
    lua.lua_pushboolean(L, 1);
    return 1;
}

fn apiBrowserIcon(L: *lua.lua_State) callconv(.c) c_int {
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const allocator = g_active_manager.allocator;
    const icon = utils.app_icons.browser(allocator, std.mem.sliceTo(raw, 0)) catch {
        _ = lua.lua_pushstring(L, "internet-web-browser");
        return 1;
    };
    defer allocator.free(icon);
    _ = lua.lua_pushlstring(L, icon.ptr, icon.len);
    return 1;
}

fn apiClose(_: *lua.lua_State) callconv(.c) c_int {
    g_active_manager.close_requested = true;
    return 0;
}

// Opens the settings window in a new process of this same binary, so it works whether or
// not `zenkai` is on PATH. Returns true when the process was started.
fn apiOpenSettings(L: *lua.lua_State) callconv(.c) c_int {
    const allocator = g_active_manager.allocator;
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    const started = blk: {
        const exe = std.process.executablePathAlloc(io, allocator) catch |err| break :blk err;
        defer allocator.free(exe);
        utils.spawnTool(exe, &.{"--settings"}, allocator) catch |err| break :blk err;
    };
    if (started) |_| {
        lua.lua_pushboolean(L, 1);
    } else |err| {
        utils.log.info("open settings failed: {}", .{err});
        lua.lua_pushboolean(L, 0);
    }
    return 1;
}

// The sandbox removes `os`, so this is the only wall clock plugins get: Unix time in milliseconds.
fn apiNow(L: *lua.lua_State) callconv(.c) c_int {
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    const ns = std.Io.Clock.real.now(io).nanoseconds;
    lua.lua_pushinteger(L, @intCast(@divFloor(ns, std.time.ns_per_ms)));
    return 1;
}

fn apiAddAction(L: *lua.lua_State) callconv(.c) c_int {
    const results = g_active_results orelse return 0;
    const result_id = lua.lua_tointeger(L, 1);
    const title = lua.lua_tostring(L, 2) orelse return 0;
    const action_id = lua.lua_tointeger(L, 3);
    const raw_icon = lua.lua_tostring(L, 4);
    if (result_id < 0 or action_id < 0) return 0;
    const a = g_active_manager.allocator;
    for (results.items) |*result| {
        if (result.id != result_id or result.plugin_index != g_active_plugin_index or result.actions.items.len >= 64) continue;
        const name = a.dupe(u8, std.mem.sliceTo(title, 0)) catch return 0;
        const icon = a.dupe(u8, if (raw_icon) |raw| std.mem.sliceTo(raw, 0) else "") catch {
            a.free(name);
            return 0;
        };
        result.actions.append(a, .{ .name = name, .icon = icon, .id = @intCast(action_id) }) catch {
            a.free(name);
            a.free(icon);
        };
        break;
    }
    return 0;
}

fn apiSetPreview(L: *lua.lua_State) callconv(.c) c_int {
    const results = g_active_results orelse return 0;
    const id = lua.lua_tointeger(L, 1);
    const raw = lua.lua_tostring(L, 2) orelse return 0;
    if (id < 0) return 0;
    const path = std.mem.span(raw);
    if (path.len == 0 or path.len > 32768 or !std.fs.path.isAbsolute(path)) return 0;
    for (results.items) |*result| {
        if (result.id != id or result.plugin_index != g_active_plugin_index) continue;
        const owned = g_active_manager.allocator.dupe(u8, path) catch return 0;
        if (result.preview_path) |old| g_active_manager.allocator.free(old);
        result.preview_path = owned;
        break;
    }
    return 0;
}

fn apiSetQuery(L: *lua.lua_State) callconv(.c) c_int {
    if (g_active_results != null) return 0;
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const pm = g_active_manager;
    const query = pm.allocator.dupe(u8, std.mem.sliceTo(raw, 0)) catch return 0;
    if (pm.pending_query) |previous| pm.allocator.free(previous);
    pm.pending_query = query;
    return 0;
}

fn pushFilesystemError(L: *lua.lua_State, err: anyerror) c_int {
    lua.lua_pushnil(L);
    const message = filesystem.errorMessage(err);
    _ = lua.lua_pushlstring(L, message.ptr, message.len);
    return 2;
}

fn pushPathInfo(L: *lua.lua_State, path: []const u8, name: []const u8, is_dir: bool, is_link: bool) void {
    lua.lua_newtable(L);
    pushLuaStrField(L, "path", path);
    pushLuaStrField(L, "name", name);
    pushLuaStrField(L, "parent", std.fs.path.dirname(path) orelse path);
    lua.lua_pushboolean(L, if (is_dir) 1 else 0);
    lua.lua_setfield(L, -2, "is_dir");
    lua.lua_pushboolean(L, if (is_link) 1 else 0);
    lua.lua_setfield(L, -2, "is_link");
    const a = g_active_manager.allocator;
    const icon = std.fmt.allocPrint(a, "native-file:{s}", .{path}) catch return;
    defer a.free(icon);
    pushLuaStrField(L, "icon", icon);
}

fn apiPathInfo(L: *lua.lua_State) callconv(.c) c_int {
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const a = g_active_manager.allocator;
    const path = filesystem.absolute(a, std.mem.sliceTo(raw, 0)) catch |err| return pushFilesystemError(L, err);
    defer a.free(path);
    const is_dir = filesystem.isDirectory(path) catch |err| return pushFilesystemError(L, err);
    pushPathInfo(L, path, std.fs.path.basename(path), is_dir, false);
    return 1;
}

fn apiReadDir(L: *lua.lua_State) callconv(.c) c_int {
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    const offset = lua.lua_tointeger(L, 2);
    const filter = if (lua.lua_tostring(L, 3)) |value| std.mem.sliceTo(value, 0) else "";
    var listing = filesystem.list(g_active_manager.allocator, std.mem.sliceTo(raw, 0), @intCast(@max(offset, 0)), filter) catch |err| return pushFilesystemError(L, err);
    defer listing.deinit();
    lua.lua_newtable(L);
    pushLuaStrField(L, "path", listing.path);
    pushLuaStrField(L, "parent", std.fs.path.dirname(listing.path) orelse listing.path);
    lua.lua_pushboolean(L, if (listing.more) 1 else 0);
    lua.lua_setfield(L, -2, "more");
    lua.lua_newtable(L);
    for (listing.entries, 0..) |entry, i| {
        pushPathInfo(L, entry.path, entry.name, entry.is_dir, entry.is_link);
        lua.lua_rawseti(L, -2, @intCast(i + 1));
    }
    lua.lua_setfield(L, -2, "entries");
    return 1;
}

fn readPluginFile(L: *lua.lua_State, limit: usize) ![]u8 {
    const raw = lua.lua_tostring(L, 1) orelse return error.InvalidPath;
    const a = g_active_manager.allocator;
    const path = try filesystem.absolute(a, std.mem.span(raw));
    defer a.free(path);
    return utils.fsutils.readFile(a, path, limit);
}

fn apiReadText(L: *lua.lua_State) callconv(.c) c_int {
    const text = readPluginFile(L, 256 * 1024) catch |err| return pushFilesystemError(L, err);
    defer g_active_manager.allocator.free(text);
    if (!std.unicode.utf8ValidateSlice(text)) return pushFilesystemError(L, error.InvalidEncoding);
    _ = lua.lua_pushlstring(L, text.ptr, text.len);
    return 1;
}

fn validateJson(value: std.json.Value, depth: usize, remaining: *usize) !void {
    if (depth > 24 or remaining.* == 0) return error.JsonTooLarge;
    remaining.* -= 1;
    switch (value) {
        .array => |array| for (array.items) |item| try validateJson(item, depth + 1, remaining),
        .object => |object| for (object.values()) |item| try validateJson(item, depth + 1, remaining),
        else => {},
    }
}

fn pushJson(L: *lua.lua_State, value: std.json.Value) void {
    switch (value) {
        .null => lua.lua_pushnil(L),
        .bool => |v| lua.lua_pushboolean(L, if (v) 1 else 0),
        .integer => |v| lua.lua_pushinteger(L, v),
        .float => |v| lua.lua_pushnumber(L, v),
        .string, .number_string => |v| {
            _ = lua.lua_pushlstring(L, v.ptr, v.len);
        },
        .array => |array| {
            lua.lua_newtable(L);
            for (array.items, 0..) |item, i| {
                pushJson(L, item);
                lua.lua_rawseti(L, -2, @intCast(i + 1));
            }
        },
        .object => |object| {
            lua.lua_newtable(L);
            var it = object.iterator();
            while (it.next()) |entry| {
                _ = lua.lua_pushlstring(L, entry.key_ptr.ptr, entry.key_ptr.len);
                pushJson(L, entry.value_ptr.*);
                lua.lua_settable(L, -3);
            }
        },
    }
}

fn apiReadJson(L: *lua.lua_State) callconv(.c) c_int {
    const a = g_active_manager.allocator;
    const text = readPluginFile(L, 8 * 1024 * 1024) catch |err| return pushFilesystemError(L, err);
    defer a.free(text);
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{ .max_value_len = 256 * 1024 }) catch |err| return pushFilesystemError(L, err);
    defer parsed.deinit();
    var remaining: usize = 100000;
    validateJson(parsed.value, 0, &remaining) catch |err| return pushFilesystemError(L, err);
    pushJson(L, parsed.value);
    return 1;
}

fn apiOpenPath(L: *lua.lua_State) callconv(.c) c_int {
    const raw = lua.lua_tostring(L, 1) orelse return 0;
    filesystem.open(g_active_manager.allocator, std.mem.sliceTo(raw, 0)) catch |err| return pushFilesystemError(L, err);
    lua.lua_pushboolean(L, 1);
    return 1;
}

fn apiFileAction(L: *lua.lua_State) callconv(.c) c_int {
    const pm = g_active_manager;
    if (!pm.handling_action) return pushFilesystemError(L, error.ActionRequired);
    const callback = pm.file_action orelse return pushFilesystemError(L, error.ActionUnavailable);
    const action = lua.lua_tostring(L, 1) orelse return 0;
    const path = lua.lua_tostring(L, 2) orelse return 0;
    const result = callback(pm.allocator, std.mem.span(action), std.mem.span(path)) catch |err| return pushFilesystemError(L, err);
    if (result) |value| {
        defer pm.allocator.free(value);
        _ = lua.lua_pushlstring(L, value.ptr, value.len);
        return 1;
    }
    lua.lua_pushnil(L);
    _ = lua.lua_pushstring(L, "cancelled");
    return 2;
}

fn apiExec(L: *lua.lua_State) callconv(.c) c_int {
    const allocator = g_active_manager.allocator;
    const arg_count = lua.lua_gettop(L);
    if (arg_count < 1) return 0;

    const raw_bin = lua.lua_tostring(L, 1) orelse return 0;
    const bin = std.mem.sliceTo(raw_bin, 0);
    if (bin.len == 0) return 0;

    var args_list = std.ArrayList([]const u8).empty;
    defer args_list.deinit(allocator);

    for (1..@as(usize, @intCast(arg_count))) |i| {
        const index = @as(c_int, @intCast(i + 1));
        if (lua.lua_tostring(L, index)) |raw_arg| {
            const arg = std.mem.sliceTo(raw_arg, 0);
            args_list.append(allocator, arg) catch return 0;
        }
    }

    utils.spawnTool(bin, args_list.items, allocator) catch |err| {
        utils.log.info("plugin exec failed: {}", .{err});
        lua.lua_pushnil(L);
        _ = lua.lua_pushstring(L, "Unable to start this application");
        return 2;
    };
    lua.lua_pushboolean(L, 1);
    return 1;
}

fn apiRun(L: *lua.lua_State) callconv(.c) c_int {
    const allocator = g_active_manager.allocator;
    const arg_count = lua.lua_gettop(L);
    if (arg_count < 1) return 0;

    const raw_bin = lua.lua_tostring(L, 1) orelse return 0;
    const bin = std.mem.sliceTo(raw_bin, 0);
    if (bin.len == 0) return 0;

    var args_list = std.ArrayList([]const u8).empty;
    defer args_list.deinit(allocator);

    for (1..@as(usize, @intCast(arg_count))) |i| {
        const index = @as(c_int, @intCast(i + 1));
        if (lua.lua_tostring(L, index)) |raw_arg| {
            const arg = std.mem.sliceTo(raw_arg, 0);
            args_list.append(allocator, arg) catch return 0;
        }
    }

    const out = allocator.alloc(u8, 64 * 1024) catch return 0;
    defer allocator.free(out);

    const timeout_ms = sandbox.runTimeLeft(L, 2000);
    if (timeout_ms == 0) {
        utils.log.info("plugin run skipped, out of time for this call: '{s}'", .{bin});
        lua.lua_pushnil(L);
        return 1;
    }
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    const started = std.Io.Clock.awake.now(io);
    const run_result = utils.runToolTimed(bin, args_list.items, out, timeout_ms, allocator);
    sandbox.spendRunTime(L, @intCast(@max(0, started.untilNow(io, .awake).toMilliseconds())));
    const result = run_result catch |err| {
        if (err == error.RunTimeout) {
            utils.log.info("plugin run timed out: '{s}'", .{bin});
        } else {
            utils.log.info("plugin run failed: {}", .{err});
        }
        lua.lua_pushnil(L);
        return 1;
    };

    if (result.truncated) {
        utils.log.info("plugin run output truncated for '{s}' (max {d} bytes)", .{ bin, out.len });
    }

    _ = lua.lua_pushlstring(L, out[0..result.bytes].ptr, result.bytes);
    // Second value lets plugins tell a failed command from empty output; nil if killed by a signal.
    if (result.exit_code) |code| lua.lua_pushinteger(L, code) else lua.lua_pushnil(L);
    return 2;
}

fn pushLuaStrField(L: *lua.lua_State, key: [*:0]const u8, value: []const u8) void {
    _ = lua.lua_pushlstring(L, value.ptr, value.len);
    lua.lua_setfield(L, -2, key);
}

fn tryLoadPluginConfig(self: *PluginManager, L: *lua.lua_State, path: []const u8, plugin_name: []const u8) bool {
    const config_content = loader.readFile(self.allocator, path) catch return false;
    defer self.allocator.free(config_content);

    const parsed = std.json.parseFromSlice(types.PluginConfig, self.allocator, config_content, .{ .allocate = .alloc_always }) catch |err| {
        utils.log.info("plugin '{s}': invalid config {s}: {}", .{ plugin_name, path, err });
        return false;
    };
    defer parsed.deinit();

    lua.lua_newtable(L);
    if (parsed.value.commands) |commands| {
        lua.lua_newtable(L);
        for (commands, 0..) |cmd, i| {
            lua.lua_newtable(L);
            pushLuaStrField(L, "title", cmd.title);
            if (cmd.subtitle) |subtitle| pushLuaStrField(L, "subtitle", subtitle);
            if (cmd.exec.len > 0) pushLuaStrField(L, "exec", cmd.exec);
            if (cmd.icon) |icon| pushLuaStrField(L, "icon", icon);
            if (cmd.url) |url| pushLuaStrField(L, "url", url);
            if (cmd.text) |text| pushLuaStrField(L, "text", text);
            lua.lua_rawseti(L, -2, @as(i64, @intCast(i + 1)));
        }
        lua.lua_setfield(L, -2, "commands");
    }
    if (parsed.value.replace) |replace| {
        lua.lua_pushboolean(L, if (replace) 1 else 0);
        lua.lua_setfield(L, -2, "replace");
    }
    inline for (.{ "roots", "exclude", "editor", "terminal", "profiles" }) |key| {
        if (@field(parsed.value, key)) |values| {
            lua.lua_newtable(L);
            for (values, 0..) |value, i| {
                _ = lua.lua_pushlstring(L, value.ptr, value.len);
                lua.lua_rawseti(L, -2, @intCast(i + 1));
            }
            lua.lua_setfield(L, -2, key);
        }
    }
    if (parsed.value.include_hidden) |hidden| {
        lua.lua_pushboolean(L, if (hidden) 1 else 0);
        lua.lua_setfield(L, -2, "include_hidden");
    }
    lua.lua_setglobal(L, "plugin_config");
    return true;
}

fn loadPluginConfig(self: *PluginManager, L: *lua.lua_State, plugins_base_dir: []const u8, dir_name: []const u8, plugin_name: []const u8) void {
    if (config.configDir(self.allocator) catch null) |cfg_dir| {
        defer self.allocator.free(cfg_dir);
        const user_file = std.fmt.allocPrint(self.allocator, "{s}.json", .{plugin_name}) catch return;
        defer self.allocator.free(user_file);
        const user_path = std.fs.path.join(self.allocator, &.{ cfg_dir, user_file }) catch return;
        defer self.allocator.free(user_path);
        if (tryLoadPluginConfig(self, L, user_path, plugin_name)) return;
    }

    const plugin_config_path = std.fs.path.join(self.allocator, &.{ plugins_base_dir, dir_name, "config.json" }) catch return;
    defer self.allocator.free(plugin_config_path);
    _ = tryLoadPluginConfig(self, L, plugin_config_path, plugin_name);
}

// View calls are queued and applied after the hook returns.

pub const ViewOp = union(enum) {
    push: *views.View,
    replace: *views.View,
    pop,
    toast: struct { text: []u8, style: views.Toast },
};

fn queueView(L: *lua.lua_State, replace: bool) c_int {
    const pm = g_active_manager;
    // Queries can't open views.
    if (g_active_results != null or lua.lua_type(L, 1) != lua.LUA_TTABLE) {
        lua.lua_pushboolean(L, 0);
        return 1;
    }
    const view = views.parse(pm.allocator, L, 1) catch |err| {
        utils.log.info("plugin view rejected: {}", .{err});
        lua.lua_pushnil(L);
        const message = switch (err) {
            error.UnknownKind => "type must be list, grid, detail or form",
            else => "invalid view",
        };
        _ = lua.lua_pushlstring(L, message.ptr, message.len);
        return 2;
    };
    pm.next_view_slot += 1;
    view.slot = pm.next_view_slot;
    view.plugin_index = g_active_plugin_index;
    views.store(L, 1, view.slot);
    pm.view_ops.append(pm.allocator, if (replace) .{ .replace = view } else .{ .push = view }) catch {
        views.release(L, view.slot);
        view.deinit(pm.allocator);
        lua.lua_pushboolean(L, 0);
        return 1;
    };
    pm.view_opened = true;
    lua.lua_pushboolean(L, 1);
    return 1;
}

/// api.push_view(view): Esc goes back.
fn apiPushView(L: *lua.lua_State) callconv(.c) c_int {
    return queueView(L, false);
}

/// api.replace_view(view): swaps the top view, or opens one if none is open.
fn apiReplaceView(L: *lua.lua_State) callconv(.c) c_int {
    return queueView(L, true);
}

fn apiPopView(_: *lua.lua_State) callconv(.c) c_int {
    const pm = g_active_manager;
    pm.view_ops.append(pm.allocator, .pop) catch {};
    return 0;
}

/// api.toast(text, style): style is "info" (default), "success" or "failure".
fn apiToast(L: *lua.lua_State) callconv(.c) c_int {
    const pm = g_active_manager;
    var len: usize = 0;
    const raw = lua.lua_tolstring(L, 1, &len) orelse return 0;
    const style_name = if (lua.lua_tostring(L, 2)) |s| std.mem.span(s) else "info";
    const style: views.Toast = if (std.mem.eql(u8, style_name, "error")) .failure else std.meta.stringToEnum(views.Toast, style_name) orelse .info;
    const text = pm.allocator.dupe(u8, raw[0..@min(len, 512)]) catch return 0;
    pm.view_ops.append(pm.allocator, .{ .toast = .{ .text = text, .style = style } }) catch pm.allocator.free(text);
    return 0;
}

pub fn freeViewOp(allocator: std.mem.Allocator, op: ViewOp) void {
    switch (op) {
        .push, .replace => |view| view.deinit(allocator),
        .pop => {},
        .toast => |toast| allocator.free(toast.text),
    }
}

fn setupAPI(L: *lua.lua_State) void {
    lua.lua_newtable(L);
    pushLuaStrField(L, "platform", @tagName(builtin.os.tag));
    // Each call counts against a per-hook-call limit for its kind; see sandbox.api_call_limits.
    inline for (.{
        .{ "read_text", apiReadText, .filesystem },
        .{ "read_json", apiReadJson, .filesystem },
        .{ "file_action", apiFileAction, .desktop },
        .{ "set_preview", apiSetPreview, .other },
        .{ "http_get", apiHttpGet, .network },
        .{ "add_result", apiAddResult, .other },
        .{ "add_action", apiAddAction, .other },
        .{ "set_query", apiSetQuery, .other },
        .{ "path_info", apiPathInfo, .filesystem },
        .{ "read_dir", apiReadDir, .filesystem },
        .{ "open_path", apiOpenPath, .desktop },
        .{ "log", apiLog, .other },
        .{ "open_url", apiOpenUrl, .desktop },
        .{ "copy_text", apiCopyText, .desktop },
        .{ "paste_text", apiPasteText, .desktop },
        .{ "open_browser", apiOpenBrowser, .desktop },
        .{ "browser_icon", apiBrowserIcon, .other },
        .{ "close", apiClose, .other },
        .{ "now", apiNow, .other },
        .{ "open_settings", apiOpenSettings, .desktop },
        .{ "exec", apiExec, .process },
        .{ "run", apiRun, .process },
        .{ "clipboard_history", apiClipboardHistory, .other },
        .{ "clipboard_edit", apiClipboardEdit, .desktop },
        .{ "push_view", apiPushView, .other },
        .{ "replace_view", apiReplaceView, .other },
        .{ "pop_view", apiPopView, .other },
        .{ "toast", apiToast, .other },
    }) |entry| {
        lua.lua_pushcfunction(L, sandbox.limited(entry[2], entry[1]));
        lua.lua_setfield(L, -2, entry[0]);
    }
    lua.lua_setglobal(L, "api");
}

pub fn setup(allocator: std.mem.Allocator, plugin_filter: []const []const u8) PluginManager {
    var pm = PluginManager.init(allocator);
    pm.plugin_filter = plugin_filter;
    return pm;
}

const PendingPlugin = struct {
    manifest: std.json.Parsed(Manifest),
    base_dir: []const u8,
    dir_name: []const u8,

    fn deinit(self: PendingPlugin, allocator: std.mem.Allocator) void {
        self.manifest.deinit();
        allocator.free(self.base_dir);
        allocator.free(self.dir_name);
    }
};

/// Plugin directories in search order. When two directories contain a plugin with the same
/// name, the earlier one wins, so user directories override bundled plugins.
pub fn pluginDirs(allocator: std.mem.Allocator, io: std.Io) ![][]u8 {
    var dirs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (dirs.items) |dir| allocator.free(dir);
        dirs.deinit(allocator);
    }
    const user_dirs = if (comptime builtin.os.tag == .windows)
        [_]?[]u8{config.userPluginConfigDir(allocator) catch null}
    else
        [_]?[]u8{ config.userPluginDataDir(allocator) catch null, config.userPluginConfigDir(allocator) catch null };
    for (user_dirs) |maybe_dir| {
        const dir = maybe_dir orelse continue;
        dirs.append(allocator, dir) catch |err| {
            allocator.free(dir);
            return err;
        };
    }
    for (loader.standard_plugin_dirs) |dir_path| {
        if (std.fs.path.isAbsolute(dir_path)) {
            try dirs.append(allocator, try allocator.dupe(u8, dir_path));
            continue;
        }
        const exe_dir = std.process.executableDirPathAlloc(io, allocator) catch continue;
        defer allocator.free(exe_dir);
        const resolved = try std.fs.path.join(allocator, &.{ exe_dir, dir_path });
        dirs.append(allocator, resolved) catch |err| {
            allocator.free(resolved);
            return err;
        };
    }
    return try dirs.toOwnedSlice(allocator);
}

pub fn freePluginDirs(allocator: std.mem.Allocator, dirs: []const []u8) void {
    for (dirs) |dir| allocator.free(dir);
    allocator.free(dirs);
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

pub const PluginInfo = struct {
    name: []const u8,
    description: []const u8,
};

/// Plugins available on this platform, read from their manifests without loading any Lua.
pub fn listPlugins(allocator: std.mem.Allocator, io: std.Io) ![]PluginInfo {
    const dirs = try pluginDirs(allocator, io);
    defer freePluginDirs(allocator, dirs);
    return listPluginsIn(allocator, io, dirs);
}

/// Sorted by name; a name found in several directories is listed once, like loading does.
fn listPluginsIn(allocator: std.mem.Allocator, io: std.Io, dirs: []const []const u8) ![]PluginInfo {
    var list: std.ArrayList(PluginInfo) = .empty;
    errdefer {
        for (list.items) |info| {
            allocator.free(info.name);
            allocator.free(info.description);
        }
        list.deinit(allocator);
    }

    for (dirs) |dir_path| {
        var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const manifest_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name, "manifest.json" });
            defer allocator.free(manifest_path);
            const source = loader.readFile(allocator, manifest_path) catch continue;
            defer allocator.free(source);
            const parsed = std.json.parseFromSlice(Manifest, allocator, source, .{}) catch continue;
            defer parsed.deinit();
            const manifest = parsed.value;
            if (manifest.name.len == 0 or (manifest.disabled orelse false) or !supportsCurrentPlatform(manifest.platforms)) continue;

            var seen = false;
            for (list.items) |info| seen = seen or std.mem.eql(u8, info.name, manifest.name);
            if (seen) continue;

            const name = try allocator.dupe(u8, manifest.name);
            errdefer allocator.free(name);
            const description = try allocator.dupe(u8, manifest.description orelse "");
            errdefer allocator.free(description);
            try list.append(allocator, .{ .name = name, .description = description });
        }
    }
    std.mem.sort(PluginInfo, list.items, {}, struct {
        fn lessThan(_: void, a: PluginInfo, b: PluginInfo) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return try list.toOwnedSlice(allocator);
}

pub fn freePluginList(allocator: std.mem.Allocator, list: []const PluginInfo) void {
    for (list) |info| {
        allocator.free(info.name);
        allocator.free(info.description);
    }
    allocator.free(list);
}

pub fn matchesActivation(prefixes: []const []const u8, query: []const u8) bool {
    for (prefixes) |prefix| {
        if (prefix.len > 0 and query.len >= prefix.len and
            std.ascii.eqlIgnoreCase(query[0..prefix.len], prefix)) return true;
    }
    return false;
}

fn logPlugins(pm: *PluginManager) void {
    if (utils.log.verbose) {
        utils.log.info("loaded {d} plugin(s)", .{pm.plugins.items.len});
        for (pm.plugins.items) |plugin| {
            var hooks_buffer: [128]u8 = undefined;
            var cursor: usize = 0;
            inline for (std.meta.tags(Hook)) |hook_tag| {
                if (plugin.hooks.contains(hook_tag)) {
                    const tag_name = @tagName(hook_tag);
                    if (cursor > 0 and cursor + 2 <= hooks_buffer.len) {
                        hooks_buffer[cursor] = ',';
                        hooks_buffer[cursor + 1] = ' ';
                        cursor += 2;
                    }
                    if (cursor + tag_name.len <= hooks_buffer.len) {
                        @memcpy(hooks_buffer[cursor..][0..tag_name.len], tag_name);
                        cursor += tag_name.len;
                    }
                }
            }
            utils.log.info("  plugin '{s}' hooks: {s}", .{ plugin.manifest.name, hooks_buffer[0..cursor] });
        }
    }
}

pub const PluginManager = struct {
    allocator: std.mem.Allocator,
    plugins: std.ArrayList(Plugin),
    clipboard_cmd: ?[]const u8,
    url_handler: ?[]const u8,
    copy_text: ?*const fn ([]const u8) void = null,
    paste_text: ?*const fn ([]const u8) bool = null,
    http_get: ?*const fn ([]const u8) HttpResult = null,
    file_action: ?*const fn (std.mem.Allocator, []const u8, []const u8) anyerror!?[]u8 = null,
    clipboard_history: ?ClipboardHost = null,
    handling_action: bool = false,

    close_requested: bool = false,
    pending_query: ?[]u8 = null,
    view_ops: std.ArrayList(ViewOp) = .empty,
    /// Keeps the launcher open after the hook that set it.
    view_opened: bool = false,
    next_view_slot: i64 = 0,
    pending: std.ArrayList(PendingPlugin) = .empty,
    plugin_filter: []const []const u8 = &.{},
    // From the config's disabled_plugins; ignored when --plugin names plugins explicitly.
    disabled_plugins: []const []const u8 = &.{},
    initialized: bool = false,

    pub fn ensureInitialized(self: *PluginManager) void {
        if (self.initialized) return;
        self.initialized = true;
        setActiveManager(self);
        self.discoverAndLoad(self.plugin_filter);
        self.dispatchStartup();
        logPlugins(self);
    }

    fn activateForQuery(self: *PluginManager, query: []const u8) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const pending = self.pending.items[i];
            if (!matchesActivation(pending.manifest.value.activation_prefixes.?, query)) {
                i += 1;
                continue;
            }
            // Remove before loading so a failure is not retried on every keypress.
            _ = self.pending.orderedRemove(i);
            defer pending.deinit(self.allocator);
            self.loadPlugin(pending.base_dir, pending.dir_name, false);
        }
        self.dispatchStartup();
    }

    pub fn init(allocator: std.mem.Allocator) PluginManager {
        return .{
            .allocator = allocator,
            .plugins = std.ArrayList(Plugin).empty,
            .clipboard_cmd = null,
            .url_handler = null,
        };
    }

    pub fn deinit(self: *PluginManager) void {
        defer if (self.pending_query) |query| self.allocator.free(query);
        g_active_manager = self;
        self.dispatchClose();
        self.dispatchShutdown();
        for (self.view_ops.items) |op| freeViewOp(self.allocator, op);
        self.view_ops.deinit(self.allocator);
        for (self.plugins.items) |plugin| {
            lua.lua_close(plugin.state);
            self.allocator.free(plugin.manifest.name);
            self.allocator.free(plugin.manifest.main);
            self.allocator.free(plugin.dir_path);
            if (plugin.manifest.version) |v| self.allocator.free(v);
            if (plugin.manifest.description) |d| self.allocator.free(d);
            if (plugin.manifest.author) |a| self.allocator.free(a);
        }
        self.plugins.deinit(self.allocator);
        for (self.pending.items) |pending| pending.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        if (self.clipboard_cmd) |c| self.allocator.free(c);
        if (self.url_handler) |h| self.allocator.free(h);
    }

    fn scanPluginDir(self: *PluginManager, io: std.Io, dir_path: []const u8, plugin_filter: []const []const u8) void {
        var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var iter = dir.iterate();
        while (true) {
            const entry = iter.next(io) catch break orelse break;
            if (entry.kind != .directory or std.mem.eql(u8, entry.name, registry.work_dir)) continue;
            const filtered = if (plugin_filter.len > 0) blk: {
                var matched = false;
                for (plugin_filter) |name| {
                    if (std.mem.eql(u8, entry.name, name)) {
                        matched = true;
                        break;
                    }
                }
                break :blk !matched;
            } else false;
            if (filtered) continue;
            self.loadPlugin(dir_path, entry.name, true);
        }
    }

    pub fn discoverAndLoad(self: *PluginManager, plugin_filter: []const []const u8) void {
        g_active_manager = self;
        const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
        const dirs = pluginDirs(self.allocator, io) catch return;
        defer freePluginDirs(self.allocator, dirs);
        for (dirs) |dir_path| scanPluginDir(self, io, dir_path, plugin_filter);
    }

    pub fn loadPlugin(self: *PluginManager, plugins_base_dir: []const u8, dir_name: []const u8, allow_lazy: bool) void {
        var tracked = struct {
            name: ?[]const u8 = null,
            main: ?[]const u8 = null,
            version: ?[]const u8 = null,
            description: ?[]const u8 = null,
            author: ?[]const u8 = null,
            dir_path: ?[]const u8 = null,
            lua_state: ?*lua.lua_State = null,
        }{};

        defer {
            if (tracked.name) |v| self.allocator.free(v);
            if (tracked.main) |v| self.allocator.free(v);
            if (tracked.version) |v| self.allocator.free(v);
            if (tracked.description) |v| self.allocator.free(v);
            if (tracked.author) |v| self.allocator.free(v);
            if (tracked.dir_path) |v| self.allocator.free(v);
            if (tracked.lua_state) |s| lua.lua_close(s);
        }

        const manifest_path = std.fs.path.join(self.allocator, &.{ plugins_base_dir, dir_name, "manifest.json" }) catch return;
        defer self.allocator.free(manifest_path);

        const manifest_content = loader.readFile(self.allocator, manifest_path) catch {
            utils.log.info("plugin '{s}': manifest not readable", .{dir_name});
            return;
        };
        defer self.allocator.free(manifest_content);

        const parsed = std.json.parseFromSlice(Manifest, self.allocator, manifest_content, .{ .allocate = .alloc_always }) catch |err| {
            utils.log.info("plugin '{s}': invalid manifest: {}", .{ dir_name, err });
            return;
        };

        const parsed_manifest = parsed.value;
        if (!supportsCurrentPlatform(parsed_manifest.platforms)) {
            parsed.deinit();
            return;
        }
        if ((parsed_manifest.disabled orelse false) or parsed_manifest.name.len == 0 or parsed_manifest.main.len == 0) {
            utils.log.info("plugin '{s}': disabled or missing name/main", .{dir_name});
            parsed.deinit();
            return;
        }
        if (self.plugin_filter.len == 0 and containsName(self.disabled_plugins, parsed_manifest.name)) {
            utils.log.info("plugin '{s}': disabled in config", .{parsed_manifest.name});
            parsed.deinit();
            return;
        }

        for (self.pending.items) |pending| {
            if (std.mem.eql(u8, pending.manifest.value.name, parsed_manifest.name)) {
                parsed.deinit();
                return;
            }
        }
        for (self.plugins.items) |existing| {
            if (std.mem.eql(u8, existing.manifest.name, parsed_manifest.name)) {
                parsed.deinit();
                return;
            }
        }
        if (allow_lazy) {
            if (parsed_manifest.activation_prefixes) |prefixes| {
                // Empty/invalid declarations fall back to ordinary startup.
                var valid = prefixes.len > 0;
                for (prefixes) |prefix| if (prefix.len == 0) {
                    valid = false;
                };
                if (valid) {
                    const base = self.allocator.dupe(u8, plugins_base_dir) catch {
                        parsed.deinit();
                        return;
                    };
                    const name = self.allocator.dupe(u8, dir_name) catch {
                        self.allocator.free(base);
                        parsed.deinit();
                        return;
                    };
                    self.pending.append(self.allocator, .{ .manifest = parsed, .base_dir = base, .dir_name = name }) catch {
                        self.allocator.free(base);
                        self.allocator.free(name);
                        parsed.deinit();
                    };
                    return;
                }
            }
        }

        const plugin_name = self.allocator.dupe(u8, parsed_manifest.name) catch {
            parsed.deinit();
            return;
        };
        tracked.name = plugin_name;
        const plugin_main = self.allocator.dupe(u8, parsed_manifest.main) catch {
            parsed.deinit();
            return;
        };
        tracked.main = plugin_main;
        tracked.version = if (parsed_manifest.version) |v| self.allocator.dupe(u8, v) catch null else null;
        tracked.description = if (parsed_manifest.description) |d| self.allocator.dupe(u8, d) catch null else null;
        tracked.author = if (parsed_manifest.author) |a| self.allocator.dupe(u8, a) catch null else null;
        parsed.deinit();

        for (self.plugins.items) |existing| {
            if (std.mem.eql(u8, existing.manifest.name, plugin_name)) {
                return;
            }
        }

        const main_path = std.fs.path.join(self.allocator, &.{ plugins_base_dir, dir_name, plugin_main }) catch return;
        defer self.allocator.free(main_path);

        const lua_content = loader.readScript(self.allocator, main_path) catch {
            utils.log.info("plugin '{s}': main file not readable", .{dir_name});
            return;
        };
        defer self.allocator.free(lua_content);

        const lua_state = lua.luaL_newstateOrPanic();
        tracked.lua_state = lua_state;
        lua.luaL_openlibs(lua_state);
        sandbox.setupSandbox(lua_state);
        setupAPI(lua_state);
        loadPluginConfig(self, lua_state, plugins_base_dir, dir_name, plugin_name);

        sandbox.limitInstructions(lua_state, sandbox.load_instruction_limit);
        const lua_ok = lua.luaL_loadbufferx(lua_state, lua_content.ptr, lua_content.len, "plugin", null) == lua.LUA_OK and
            lua.lua_pcall(lua_state, 0, 0, 0) == lua.LUA_OK;

        if (!lua_ok) {
            utils.log.info("plugin '{s}': lua error: {s}", .{ dir_name, std.mem.sliceTo(lua.lua_tostring(lua_state, -1) orelse "unknown error", 0) });
            return;
        }

        var detected_hooks = std.EnumSet(Hook){};
        inline for (std.meta.tags(Hook)) |tag| {
            _ = lua.lua_getglobal(lua_state, @tagName(tag));
            if (lua.lua_isfunction(lua_state, -1)) {
                detected_hooks.insert(tag);
            }
            lua.lua_pop(lua_state, 1);
        }

        const dir_path = std.fs.path.join(self.allocator, &.{ plugins_base_dir, dir_name }) catch return;
        tracked.dir_path = dir_path;

        self.plugins.append(self.allocator, .{
            .manifest = .{
                .name = plugin_name,
                .version = tracked.version,
                .main = plugin_main,
                .description = tracked.description,
                .author = tracked.author,
                .disabled = false,
            },
            .dir_path = dir_path,
            .state = lua_state,
            .hooks = detected_hooks,
        }) catch return;

        tracked = .{};
        utils.log.info("loaded plugin '{s}' with {d} hook(s)", .{ plugin_name, detected_hooks.count() });
    }

    pub fn queryAll(self: *PluginManager, query: []const u8, out_results: *std.ArrayList(PluginResult)) void {
        setActiveManager(self);
        self.ensureInitialized();
        self.activateForQuery(query);
        g_active_results = out_results;
        defer g_active_results = null;
        g_next_result_identifier = 0;

        for (self.plugins.items, 0..) |*plugin, index| {
            if (!plugin.hooks.contains(.on_query)) continue;

            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_query");
            _ = lua.lua_pushlstring(plugin.state, query.ptr, query.len);
            sandbox.callPluginMethod(plugin, 1, "query error");
        }

        self.dispatchResults(out_results.items.len);
    }

    /// Caller owns the ops; pass each view to `releaseView` once it's off screen.
    pub fn takeViewOps(self: *PluginManager) []ViewOp {
        return self.view_ops.toOwnedSlice(self.allocator) catch &.{};
    }

    pub fn releaseView(self: *PluginManager, view: *views.View) void {
        if (view.plugin_index < self.plugins.items.len) views.release(self.plugins.items[view.plugin_index].state, view.slot);
        view.deinit(self.allocator);
    }

    pub fn viewEvent(self: *PluginManager, view: *const views.View, event: views.Event) void {
        setActiveManager(self);
        self.close_requested = false;
        self.view_opened = false;
        if (view.plugin_index >= self.plugins.items.len) return;
        const plugin = &self.plugins.items[view.plugin_index];
        const L = plugin.state;
        const top = lua.lua_gettop(L);
        defer lua.lua_settop(L, top);
        g_active_plugin_index = view.plugin_index;
        const handling = event != .search;
        if (handling) self.handling_action = true;
        defer if (handling) {
            self.handling_action = false;
        };
        const argument_count = views.prepare(L, view.slot, event) orelse return;
        sandbox.callPluginMethod(plugin, argument_count, "view error");
        self.flushOpenUrl();
    }

    pub fn handleSelect(self: *PluginManager, result: *const PluginResult) void {
        setActiveManager(self);
        self.close_requested = false;
        self.view_opened = false;
        switch (result.result_type) {
            .NoReturn => {},
            .ExecCmd => {
                if (result.exec) |cmd| {
                    if (cmd.len > 0) {
                        const argv = utils.tokenizeCommandLine(self.allocator, cmd) catch |err| {
                            utils.log.info("plugin exec parse failed: {}", .{err});
                            return;
                        };
                        defer {
                            for (argv) |arg| self.allocator.free(arg);
                            self.allocator.free(argv);
                        }
                        utils.executeArgv(self.allocator, argv) catch |err| {
                            utils.log.info("plugin exec failed: {}", .{err});
                        };
                    }
                }
            },
        }

        const plugin = &self.plugins.items[result.plugin_index];
        if (plugin.hooks.contains(.on_open)) {
            _ = lua.lua_getglobal(plugin.state, "on_open");
            _ = lua.lua_pushinteger(plugin.state, @as(i64, @intCast(result.id)));
            sandbox.callPluginMethod(plugin, 1, "open error");
        }

        self.flushOpenUrl();
    }

    fn flushOpenUrl(self: *PluginManager) void {
        if (g_pending_open_url) |url| {
            defer self.allocator.free(url);
            g_pending_open_url = null;

            if (url.len > 1023) return;

            if (comptime builtin.os.tag == .windows) {
                utils.openTarget(url, self.allocator) catch |err| {
                    utils.log.info("plugin URL open failed: {}", .{err});
                };
            } else {
                if (self.clipboard_cmd) |clip_cmd| {
                    if (clip_cmd.len > 0) {
                        self.writeToClipboard(clip_cmd, url);
                        return;
                    }
                }

                const handler: []const u8 = if (self.url_handler) |h|
                    h
                else if (builtin.os.tag == .macos)
                    "open"
                else
                    "xdg-open";

                utils.spawnTool(handler, &.{url}, self.allocator) catch |err| {
                    utils.log.info("url open failed: {}", .{err});
                };
            }
        }
    }

    pub fn handleAction(self: *PluginManager, result: *const PluginResult, id: usize) void {
        if (self.handling_action) return;
        self.handling_action = true;
        defer self.handling_action = false;
        setActiveManager(self);
        self.close_requested = false;
        self.view_opened = false;
        const plugin = &self.plugins.items[result.plugin_index];
        if (!plugin.hooks.contains(.on_action)) return;
        _ = lua.lua_getglobal(plugin.state, "on_action");
        _ = lua.lua_pushinteger(plugin.state, @intCast(result.id));
        _ = lua.lua_pushinteger(plugin.state, @intCast(id));
        sandbox.callPluginMethod(plugin, 2, "action error");
        self.flushOpenUrl();
    }

    fn writeToClipboard(self: *PluginManager, clip_cmd: []const u8, url: []const u8) void {
        var pipefd: [2]c_int = undefined;
        if (std.c.pipe(&pipefd) != 0) return;

        const pid = std.c.fork();
        if (pid < 0) {
            _ = std.c.close(pipefd[0]);
            _ = std.c.close(pipefd[1]);
            return;
        }

        if (pid == 0) {
            _ = std.c.close(pipefd[1]);
            _ = std.c.dup2(pipefd[0], 0);
            if (pipefd[0] != 0) _ = std.c.close(pipefd[0]);

            var buf: [1024:0]u8 = undefined;
            if (clip_cmd.len >= buf.len) std.process.exit(1);
            @memcpy(buf[0..clip_cmd.len], clip_cmd);
            buf[clip_cmd.len] = 0;
            const sh = @as([*:0]const u8, "sh");
            const c = @as([*:0]const u8, "-c");
            const argv = [_:null]?[*:0]u8{
                @constCast(sh),
                @constCast(c),
                @as([*:0]u8, @ptrCast(&buf)),
                null,
            };
            _ = std.c.execve("/bin/sh", &argv, utils.environ);
            std.c._exit(1);
        }

        _ = std.c.close(pipefd[0]);
        _ = std.c.write(pipefd[1], url.ptr, url.len);
        _ = std.c.close(pipefd[1]);

        const thread_data = self.allocator.create(ThreadData) catch return;
        thread_data.* = .{
            .pid = @as(i32, @intCast(pid)),
            .allocator = self.allocator,
        };
        const thread = std.Thread.spawn(.{}, reapChild, .{thread_data}) catch |err| {
            self.allocator.destroy(thread_data);
            var status: c_int = 0;
            _ = std.c.waitpid(@as(i32, @intCast(pid)), &status, 0);
            utils.log.info("clipboard reap thread failed: {}", .{err});
            return;
        };
        thread.detach();
    }

    pub fn dispatchStartup(self: *PluginManager) void {
        for (self.plugins.items, 0..) |*plugin, index| {
            if (plugin.startup_delivered) continue;
            plugin.startup_delivered = true;
            if (!plugin.hooks.contains(.on_startup)) continue;
            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_startup");
            sandbox.callPluginMethod(plugin, 0, "startup error");
        }
    }

    pub fn dispatchKeyPress(self: *PluginManager, key: []const u8) void {
        for (self.plugins.items, 0..) |*plugin, index| {
            if (!plugin.hooks.contains(.on_keypress)) continue;
            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_keypress");
            _ = lua.lua_pushlstring(plugin.state, key.ptr, key.len);
            sandbox.callPluginMethod(plugin, 1, "keypress error");
        }
    }

    pub fn dispatchIdle(self: *PluginManager) void {
        for (self.plugins.items, 0..) |*plugin, index| {
            if (!plugin.hooks.contains(.on_idle)) continue;
            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_idle");
            sandbox.callPluginMethod(plugin, 0, "idle error");
        }
    }

    pub fn dispatchResults(self: *PluginManager, count: usize) void {
        for (self.plugins.items, 0..) |*plugin, index| {
            if (!plugin.hooks.contains(.on_results)) continue;
            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_results");
            _ = lua.lua_pushinteger(plugin.state, @as(i64, @intCast(count)));
            sandbox.callPluginMethod(plugin, 1, "results error");
        }
    }

    pub fn dispatchClose(self: *PluginManager) void {
        for (self.plugins.items, 0..) |*plugin, index| {
            if (!plugin.hooks.contains(.on_close)) continue;
            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_close");
            sandbox.callPluginMethod(plugin, 0, "close error");
        }
    }

    pub fn dispatchShutdown(self: *PluginManager) void {
        for (self.plugins.items, 0..) |*plugin, index| {
            if (!plugin.hooks.contains(.on_shutdown)) continue;
            g_active_plugin_index = index;
            _ = lua.lua_getglobal(plugin.state, "on_shutdown");
            sandbox.callPluginMethod(plugin, 0, "shutdown error");
        }
    }
};

const ThreadData = struct {
    pid: i32,
    allocator: std.mem.Allocator,
};

fn reapChild(data: *ThreadData) void {
    var status: c_int = 0;
    _ = std.c.waitpid(data.pid, &status, 0);
    data.allocator.destroy(data);
}

test "plugins in disabled_plugins are skipped unless selected with --plugin" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "quiet");
    try tmp.dir.writeFile(io, .{ .sub_path = "quiet/manifest.json", .data =
        \\{"name":"quiet","main":"main.lua","activation_prefixes":["q:"]}
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    var pm = PluginManager.init(a);
    defer pm.deinit();
    pm.initialized = true;
    pm.disabled_plugins = &.{"quiet"};
    pm.loadPlugin(base, "quiet", true);
    try std.testing.expectEqual(@as(usize, 0), pm.pending.items.len);

    pm.plugin_filter = &.{"quiet"};
    pm.loadPlugin(base, "quiet", true);
    try std.testing.expectEqual(@as(usize, 1), pm.pending.items.len);
}

test "listPlugins reads manifests, keeps the first of duplicate names and sorts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const manifests = .{
        .{ "user/calc/manifest.json", "{\"name\":\"calculator\",\"main\":\"main.lua\",\"description\":\"mine\"}" },
        .{ "bundled/calc/manifest.json", "{\"name\":\"calculator\",\"main\":\"main.lua\",\"description\":\"bundled\"}" },
        .{ "bundled/b/manifest.json", "{\"name\":\"browser\",\"main\":\"main.lua\"}" },
        .{ "bundled/off/manifest.json", "{\"name\":\"off\",\"main\":\"main.lua\",\"disabled\":true}" },
        .{ "bundled/elsewhere/manifest.json", "{\"name\":\"elsewhere\",\"main\":\"main.lua\",\"platforms\":[\"plan9\"]}" },
        .{ "bundled/broken/manifest.json", "not json" },
    };
    inline for (manifests) |m| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(m[0]).?);
        try tmp.dir.writeFile(io, .{ .sub_path = m[0], .data = m[1] });
    }
    const user = try tmp.dir.realPathFileAlloc(io, "user", a);
    defer a.free(user);
    const bundled = try tmp.dir.realPathFileAlloc(io, "bundled", a);
    defer a.free(bundled);

    const list = try listPluginsIn(a, io, &.{ user, bundled, "/nonexistent/zenkai/plugins" });
    defer freePluginList(a, list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("browser", list[0].name);
    try std.testing.expectEqualStrings("", list[0].description);
    try std.testing.expectEqualStrings("calculator", list[1].name);
    try std.testing.expectEqualStrings("mine", list[1].description);
}

test "lazy plugin loads on first matching query and starts once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lazy");
    try tmp.dir.writeFile(io, .{ .sub_path = "lazy/manifest.json", .data =
        \\{"name":"lazy","main":"main.lua","version":null,"description":null,"author":null,"disabled":false,"activation_prefixes":["test:"]}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "lazy/main.lua", .data =
        \\starts = 0
        \\queries = 0
        \\function on_startup() starts = starts + 1 end
        \\function on_query(q)
        \\  queries = queries + 1
        \\  api.add_result(tostring(starts) .. ":" .. tostring(queries), "", "", "NoReturn")
        \\end
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var pm = PluginManager.init(a);
    defer pm.deinit();
    pm.initialized = true; // This fixture supplies discovery, without user plugins.
    pm.loadPlugin(base, "lazy", true);
    try std.testing.expectEqual(@as(usize, 1), pm.pending.items.len);
    try std.testing.expectEqual(@as(usize, 0), pm.plugins.items.len);
    var results: std.ArrayList(PluginResult) = .empty;
    defer {
        for (results.items) |r| {
            a.free(r.title);
            a.free(r.subtitle);
            a.free(r.icon);
            if (r.exec) |exec| a.free(exec);
        }
        results.deinit(a);
    }
    pm.queryAll("browser", &results);
    try std.testing.expectEqual(@as(usize, 0), pm.plugins.items.len);
    pm.queryAll("TEST: first", &results);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    try std.testing.expectEqual(@as(usize, 0), pm.pending.items.len);
    try std.testing.expectEqualStrings("1:1", results.items[0].title);
    try std.testing.expectEqual(@as(usize, 0), results.items[0].plugin_index);
    pm.queryAll("test: second", &results);
    try std.testing.expectEqualStrings("1:2", results.items[1].title);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
}

test "lazy failures are attempted once and empty prefixes preserve ordinary loading" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "broken");
    try tmp.dir.writeFile(io, .{ .sub_path = "broken/manifest.json", .data =
        \\{"name":"broken","main":"main.lua","version":null,"description":null,"author":null,"disabled":false,"activation_prefixes":["bad:"]}
    });
    // Deliberately invalid Lua must not be read/executed during discovery.
    try tmp.dir.writeFile(io, .{ .sub_path = "broken/main.lua", .data = "this is not Lua" });
    try tmp.dir.createDirPath(io, "ordinary");
    try tmp.dir.writeFile(io, .{ .sub_path = "ordinary/manifest.json", .data =
        \\{"name":"ordinary","main":"main.lua","version":null,"description":null,"author":null,"disabled":false,"activation_prefixes":[]}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ordinary/main.lua", .data = "function on_startup() end" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var pm = PluginManager.init(a);
    defer pm.deinit();
    pm.initialized = true;
    pm.loadPlugin(base, "broken", true);
    pm.loadPlugin(base, "broken", true); // Duplicates must not queue twice.
    try std.testing.expectEqual(@as(usize, 1), pm.pending.items.len);
    pm.loadPlugin(base, "ordinary", true);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    var results: std.ArrayList(PluginResult) = .empty;
    defer results.deinit(a);
    pm.queryAll("bad: first", &results);
    try std.testing.expectEqual(@as(usize, 0), pm.pending.items.len);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    pm.queryAll("bad: again", &results);
    try std.testing.expectEqual(@as(usize, 1), pm.plugins.items.len);
    try std.testing.expect(pm.plugins.items[0].startup_delivered);
}

fn runLuaTest(L: *lua.lua_State, source: [:0]const u8) !void {
    try std.testing.expectEqual(lua.LUA_OK, lua.luaL_loadstring(L, source));
    const status = lua.lua_pcall(L, 0, 0, 0);
    if (status != lua.LUA_OK) {
        if (lua.lua_tostring(L, -1)) |message| std.debug.print("{s}\n", .{message});
    }
    try std.testing.expectEqual(lua.LUA_OK, status);
}

test "bundled productivity plugins filter, encode URLs and copy exact text" {
    const a = std.testing.allocator;
    const cases = .{
        .{
            "clipboard",
            \\api.now = function() return 1000 * 1000 end
            \\local history = nil
            \\api.clipboard_history = function()
            \\  if not history then return nil, "needs the service" end
            \\  return history
            \\end
            \\on_query("clip:")
            \\assert(results[1].title == "Clipboard history is off" and results[1].subtitle == "needs the service")
            \\history = {
            \\  { id = 7, text = "  first line\n second ", pinned = false, time = 1000 - 30 },
            \\  { id = 9, text = "pinned token", pinned = true, time = 1000 - 7200 },
            \\}
            \\results = {}
            \\on_query("clip:")
            \\assert(#results == 2)
            \\assert(results[1].title == "pinned token" and results[1].subtitle == "Pinned · 2 h ago · 12 characters")
            \\assert(results[2].title == "first line second" and results[2].subtitle == "just now · 2 lines")
            \\results = {}
            \\on_query("clip: SECOND")
            \\assert(#results == 1 and results[1].title == "first line second")
            \\local edits = {}
            \\api.clipboard_edit = function(action, id) edits[#edits + 1] = action .. ":" .. tostring(id) end
            \\api.set_query = function(query) requeried = query end
            \\on_action(1, 2)
            \\assert(edits[1] == "pin:7" and requeried == "clip: SECOND")
            \\api.close = function() closed = true end
            \\on_open(1)
            \\assert(copied == "  first line\n second " and closed and not pasted)
            \\copied, closed, paste_works = nil, nil, true
            \\on_open(1)
            \\assert(pasted == "  first line\n second " and not copied and not closed)
            \\pasted = nil
            \\on_action(1, 1)
            \\assert(copied == "  first line\n second " and closed and not pasted)
            \\results = {}
            \\on_query("clip: nothing like this")
            \\assert(#results == 1 and results[1].title == "No copies match")
        },
        .{
            "calculator",
            \\on_query("2 + 3 * 4")
            \\assert(results[1].title == "14")
            \\assert(results[1].subtitle == "2 + 3 * 4 = · Enter to copy")
            \\on_open(1)
            \\assert(copied == "14")
            \\results = {}
            \\on_query("  100   cm to m ")
            \\assert(results[1].subtitle == "100 cm to m = · Enter to copy")
            \\assert(math.abs(eval_math("sin(pi / 2)") - 1) < 1e-9)
            \\assert(eval_math("sqrt(144) + max(2, 3)") == 15)
            \\assert(eval_math("1e3 + 2.5e-1") == 1000.25)
            \\assert(eval_math("-2^2") == -4 and eval_math("2^-2") == 0.25)
            \\assert(eval_math("sqrt(-1)") == nil and eval_math("sin()") == nil)
            \\assert(eval_math("min(1,2,3)") == nil and eval_math("os.execute(1)") == nil)
            \\assert(eval_math(string.rep("(", 40) .. "1" .. string.rep(")", 40)) == nil)
            \\assert(math.abs(calculate("100 cm to m") - 1) < 1e-9)
            \\assert(math.abs(calculate("32 f to c")) < 1e-9)
            \\assert(math.abs(calculate("0 c to f") - 32) < 1e-9)
            \\assert(calculate("-274 c to k") == nil)
            \\assert(calculate("2 kg to m") == nil)
            \\assert(calculate("1 GiB to MiB") == 1024)
            \\assert(calculate("8 Mb to MB") == 1)
            \\assert(calculate("15% of 200") == 30)
            \\local requests = 0
            \\api.http_get = function(url)
            \\  requests = requests + 1
            \\  assert(url == "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR")
            \\  return '[{"date":"2026-10-23","base":"USD","quote":"EUR","rate":0.9}]', "ok"
            \\end
            \\assert(calculate("10 USD to EUR") == 9)
            \\assert(calculate("20 USD to EUR") == 18 and requests == 1)
            \\api.http_get = function() return nil, "pending" end
            \\local value, unit, detail = calculate("10 GBP to EUR")
            \\assert(value == nil and detail == "Fetching exchange rate…")
            \\results = {}
            \\on_query("foo2bar3")
            \\assert(#results == 0)
            \\on_query("1 / 0")
            \\on_query("10 ^ 10000")
            \\assert(#results == 0)
        },
        .{
            "quicklinks",
            \\on_query("link:")
            \\assert(#results == 2 and results[1].kind == "NoReturn")
            \\results = {}
            \\on_query("LINK: a&b #c")
            \\assert(#results == 2)
            \\on_open(1)
            \\assert(opened == "https://www.google.com/search?q=a%26b%20%23c")
            \\plugin_config = {replace = true, commands = {
            \\  {title = "Docs", url = "https://example.com/docs"},
            \\  {title = "Bad", url = "javascript:alert(1)"}
            \\}}
            \\results = {}
            \\on_query("link: docs")
            \\assert(#results == 1)
            \\on_open(1)
            \\assert(opened == "https://example.com/docs")
            \\results = {}
            \\on_query("unrelated")
            \\assert(#results == 0)
        },
        .{
            "snippets",
            \\plugin_config = {commands = {{title = "Greeting", text = "hello\nworld", subtitle = "email"}}}
            \\on_query("SNIP: email")
            \\assert(#results == 1)
            \\on_open(1)
            \\assert(copied == "hello\nworld")
            \\results = {}
            \\on_query("snip: missing")
            \\on_open(1)
            \\assert(#results == 0)
        },
        .{
            "url",
            \\local accepted = {
            \\  ["www.google.com"] = "https://www.google.com",
            \\  [" example.com/path?q=a&b=2#here "] = "https://example.com/path?q=a&b=2#here",
            \\  ["HTTP://EXAMPLE.COM:8080/a"] = "http://example.com:8080/a",
            \\  ["localhost:3000/test"] = "http://localhost:3000/test",
            \\  ["https://127.0.0.1:443/"] = "https://127.0.0.1:443/",
            \\  ["xn--bcher-kva.de"] = "https://xn--bcher-kva.de"
            \\}
            \\for input, expected in pairs(accepted) do assert(normalize_url(input) == expected, input) end
            \\for _, input in ipairs({"", "hello world", "google", "foo..com", "-foo.com", "foo-.com",
            \\  "javascript:alert(1)", "file:///tmp/test", "ftp://example.com", "https://",
            \\  "https://user@example.com", "example.com:0", "example.com:65536", "999.1.2.3",
            \\  "https://example.com/a\nb", "C:\\Windows", "1 + 2", "http://example.com\\evil"}) do
            \\  assert(normalize_url(input) == nil, input)
            \\end
            \\on_query("www.google.com")
            \\assert(#results == 1)
            \\on_open(1)
            \\assert(opened_browser == "https://www.google.com" and results[1].icon == "browser-https")
            \\opened_browser = nil
            \\on_query("not a URL")
            \\on_open(1)
            \\assert(opened_browser == nil)
        },
        .{
            "browser",
            \\api.run = function(_, cmd)
            \\  if cmd == "bookmarks" then
            \\    return "1:a\tFirefox\tDocs\thttps://example.com/docs\tToolbar\t\n" ..
            \\      "1:b\tFirefox\tWork\t\tToolbar\tF\n", 0
            \\  end
            \\  return "", 1
            \\end
            \\on_query("bm: docs")
            \\assert(#results == 1 and results[1].title == "Docs")
            \\on_action(1, 1)
            \\assert(copied == "https://example.com/docs")
            \\results = {}
            \\on_query("hist: zig")
            \\assert(#results == 1 and results[1].title == "Could not reach the browser")
            \\results = {}
            \\api.run = function() return nil end
            \\on_query("tab:")
            \\assert(#results == 1 and results[1].title == "zenkai-web-bridge is not available")
        },
        .{
            "devtoolbox",
            \\api.now = function() return 1700000000123 end
            \\api.set_query = function(query) next_query = query end
            \\local function titles(query)
            \\  results = {}
            \\  on_query(query)
            \\  local list = {}
            \\  for i, r in ipairs(results) do list[i] = r.title end
            \\  return list
            \\end
            \\assert(#titles("unrelated") == 0 and #titles("dev:") == 8)
            \\on_open(1)
            \\assert(next_query == "dev: b64 " and copied == nil)
            \\local t = titles("DEV: hash abc")
            \\assert(t[1] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
            \\assert(t[2] == "a9993e364706816aba3e25717850c26c9cd0d89d")
            \\assert(t[3] == "900150983cd24fb0d6963f7d28e17f72")
            \\on_open(1)
            \\assert(copied == t[1] and results[1].kind == "NoReturn")
            \\t = titles("dev: b64 aGVsbG8=")
            \\assert(t[1] == "YUdWc2JHOD0=" and t[2] == "hello")
            \\assert(titles("dev: url a b&c")[1] == "a%20b%26c")
            \\t = titles("dev: ts 1700000000")
            \\assert(t[1] == "2023-11-14T22:13:20Z" and t[3] == "1700000000000")
            \\assert(titles("dev: ts")[2] == "1700000000")
            \\assert(titles("dev: ts 2023-11-14 22:13:20")[2] == "1700000000")
            \\t = titles("dev: color #f80")
            \\assert(t[1] == "#ff8800" and t[2] == "rgb(255, 136, 0)" and t[3] == "hsl(32, 100%, 50%)")
            \\t = titles("dev: case XMLHttpRequest")
            \\assert(t[1] == "xml_http_request" and t[2] == "xmlHttpRequest" and t[4] == "xml-http-request")
            \\t = titles("dev: json { \"a\" : [1, true] }")
            \\assert(t[1] == "{\"a\":[1,true]}" and t[2] == "Pretty-printed (6 lines)")
            \\on_open(2)
            \\assert(copied == "{\n  \"a\": [\n    1,\n    true\n  ]\n}")
            \\assert(titles("dev: json [1,]")[1] == "Invalid JSON")
            \\assert(titles("dev: json [" .. ("1,"):rep(600) .. "1]")[1] == "JSON too large")
            \\assert(titles("dev: hash " .. ("x"):rep(120))[1] == "Input too long")
            \\local uuid = titles("dev: uuid")[1]
            \\assert(uuid:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"), uuid)
            \\assert(titles("dev: zz")[1] == "No tool named \"zz\"")
        },
        .{
            "settings",
            \\api.open_settings = function() opened_settings = true end
            \\for _, query in ipairs({ "set", "  Settings ", "pref", "zenkai s" }) do
            \\  results = {}
            \\  on_query(query)
            \\  assert(#results == 1 and results[1].title == "Zenkai Settings", query)
            \\end
            \\for _, query in ipairs({ "se", "setx", "firefox", "" }) do
            \\  results = {}
            \\  on_query(query)
            \\  assert(#results == 0, query)
            \\end
            \\on_open(1)
            \\assert(opened_settings)
        },
        .{
            "emoji",
            \\on_query("fire")
            \\assert(#results == 0)
            \\on_query(":fire")
            \\assert(results[1].title == "Fire" and results[1].icon == "glyph:🔥" and results[1].kind == "NoReturn")
            \\on_open(1)
            \\assert(copied == "🔥")
            \\on_action(1, 3)
            \\assert(copied == "U+1F525")
            \\results = {}
            \\on_query("EMOJI: red heart")
            \\assert(results[1].icon:find("❤", 1, true))
            \\results = {}
            \\on_query(":heart")
            \\assert(results[1].icon == "glyph:❤️", results[1].title)
            \\results = {}
            \\on_query(":laugh")
            \\local joy = false
            \\for _, r in ipairs(results) do if r.icon == "glyph:😂" then joy = true end end
            \\assert(joy)
            \\results = {}
            \\on_query(":")
            \\assert(#results == 40)
            \\results = {}
            \\on_query(":e")
            \\assert(#results == 50)
            \\results = {}
            \\on_query(":zzzzq")
            \\assert(#results == 1 and results[1].title == "No emoji found")
        },
    };
    inline for (cases) |case| {
        const manifest_source = try loader.readFile(a, "external/plugins/" ++ case[0] ++ "/manifest.json");
        defer a.free(manifest_source);
        const manifest = try std.json.parseFromSlice(Manifest, a, manifest_source, .{});
        defer manifest.deinit();
        try std.testing.expectEqualStrings(case[0], manifest.value.name);
        const L = lua.luaL_newstateOrPanic();
        defer lua.lua_close(L);
        lua.luaL_openlibs(L);
        setupSandbox(L);
        try runLuaTest(L,
            \\results = {}
            \\api = {
            \\  add_result = function(title, subtitle, icon, kind)
            \\    results[#results + 1] = {title = title, subtitle = subtitle, icon = icon, kind = kind}
            \\    return #results
            \\  end,
            \\  add_action = function() end,
            \\  copy_text = function(text) copied = text end,
            \\  paste_text = function(text) if paste_works then pasted = text end return paste_works == true end,
            \\  open_url = function(url) opened = url end,
            \\  open_browser = function(url) opened_browser = url end,
            \\  browser_icon = function(scheme) return "browser-" .. scheme end,
            \\  log = function() end
            \\}
        );
        const source = try loader.readScript(a, "external/plugins/" ++ case[0] ++ "/main.lua");
        defer a.free(source);
        const terminated = try a.dupeSentinel(u8, source, 0);
        defer a.free(terminated);
        try runLuaTest(L, terminated);
        try runLuaTest(L, case[1]);
    }
}

test "api.run returns output and exit code" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var pm = PluginManager.init(std.testing.allocator);
    defer pm.deinit();
    setActiveManager(&pm);
    const L = lua.luaL_newstateOrPanic();
    defer lua.lua_close(L);
    lua.luaL_openlibs(L);
    setupAPI(L);
    try runLuaTest(L,
        \\local output, code = api.run("echo", "hi")
        \\assert(output == "hi\n" and code == 0)
        \\output, code = api.run("false")
        \\assert(output == "" and code == 1)
    );
}

test "api.now returns Unix time in milliseconds" {
    var pm = PluginManager.init(std.testing.allocator);
    defer pm.deinit();
    setActiveManager(&pm);
    const L = lua.luaL_newstateOrPanic();
    defer lua.lua_close(L);
    lua.luaL_openlibs(L);
    setupAPI(L);
    // 2024-01-01 and 2100-01-01: catches seconds, nanoseconds or a zero clock.
    try runLuaTest(L,
        \\local now = api.now()
        \\assert(math.type(now) == "integer")
        \\assert(now > 1704067200000 and now < 4102444800000, now)
    );
}

test "emoji plugin queries stay within the instruction limit" {
    const a = std.testing.allocator;
    const L = lua.luaL_newstateOrPanic();
    defer lua.lua_close(L);
    lua.luaL_openlibs(L);
    setupSandbox(L);
    try runLuaTest(L,
        \\results = {}
        \\api = {
        \\  add_result = function(title) results[#results + 1] = title return #results end,
        \\  add_action = function() end,
        \\  copy_text = function() end,
        \\}
    );
    const source = try loader.readScript(a, "external/plugins/emoji/main.lua");
    defer a.free(source);
    const terminated = try a.dupeSentinel(u8, source, 0);
    defer a.free(terminated);
    try runLuaTest(L, terminated);
    // Broad queries are the expensive ones: they match most of the ~1,900 emoji.
    inline for (.{ ":", ":e", ":a", ":s", ":fa", ":face", ":man", ":ing", ":heart", "emoji: red heart", ":zzzzq" }) |query| {
        try runLuaTest(L, "results = {}");
        sandbox.limitInstructions(L, sandbox.instruction_limit);
        try runLuaTest(L, "on_query(\"" ++ query ++ "\")");
    }
}

test "devtoolbox inputs at their size limits stay within the instruction limit" {
    const a = std.testing.allocator;
    const L = lua.luaL_newstateOrPanic();
    defer lua.lua_close(L);
    lua.luaL_openlibs(L);
    setupSandbox(L);
    try runLuaTest(L,
        \\results = {}
        \\api = {
        \\  add_result = function(title) results[#results + 1] = title return #results end,
        \\  add_action = function() end,
        \\  now = function() return 0 end,
        \\}
    );
    const source = try loader.readScript(a, "external/plugins/devtoolbox/main.lua");
    defer a.free(source);
    const terminated = try a.dupeSentinel(u8, source, 0);
    defer a.free(terminated);
    try runLuaTest(L, terminated);
    // The most expensive input each tool accepts; JSON is bounded by tokens, not bytes.
    inline for (.{
        "\"dev: hash \" .. (\"x\"):rep(119)",
        "\"dev: b64 \" .. (\"QUJD\"):rep(250)",
        "\"dev: case \" .. (\"aB \"):rep(666)",
        "\"dev: url \" .. (\"%41\"):rep(666)",
        "\"dev: json [\" .. (\"1,\"):rep(5000) .. \"1]\"",
        "\"dev: json [\" .. (\"1,\"):rep(248) .. \"1]\"",
        "\"dev: json \" .. (\"[\"):rep(240) .. (\"]\"):rep(240)",
    }) |query| {
        try runLuaTest(L, "results = {}");
        sandbox.limitInstructions(L, sandbox.instruction_limit);
        try runLuaTest(L, "on_query(" ++ query ++ ")");
    }
}

test "api.paste_text closes the launcher only when it pastes" {
    const a = std.testing.allocator;
    var pm = PluginManager.init(a);
    defer pm.deinit();
    setActiveManager(&pm);
    const Probe = struct {
        var pasted: bool = false;
        var can: bool = false;
        fn paste(text: []const u8) bool {
            pasted = can and std.mem.eql(u8, text, "from history");
            return can;
        }
    };
    const L = lua.luaL_newstateOrPanic();
    defer lua.lua_close(L);
    lua.luaL_openlibs(L);
    setupAPI(L);
    try runLuaTest(L, "assert(api.paste_text('from history') == false)");
    pm.paste_text = Probe.paste;
    try runLuaTest(L, "assert(api.paste_text('from history') == false)");
    try std.testing.expect(!pm.close_requested);
    Probe.can = true;
    try runLuaTest(L, "assert(api.paste_text('from history') == true)");
    try std.testing.expect(Probe.pasted and pm.close_requested);
}

test "NoReturn selection invokes its Lua hook and native clipboard callback" {
    const a = std.testing.allocator;
    var pm = PluginManager.init(a);
    defer pm.deinit();
    setActiveManager(&pm);
    const Probe = struct {
        var copied: bool = false;
        fn copy(text: []const u8) void {
            copied = std.mem.eql(u8, text, "copied from Lua");
        }
    };
    Probe.copied = false;
    pm.copy_text = Probe.copy;
    const L = lua.luaL_newstateOrPanic();
    setupAPI(L);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data =
        \\{"commands":[{"title":"Docs","url":"https://example.com"},{"title":"Text","text":"hello\nworld"}]}
    });
    const config_path = try tmp.dir.realPathFileAlloc(std.testing.io, "config.json", a);
    defer a.free(config_path);
    try std.testing.expect(tryLoadPluginConfig(&pm, L, config_path, "clipboard-test"));
    lua.luaL_openlibs(L);
    try runLuaTest(L,
        \\assert(plugin_config.commands[1].url == "https://example.com")
        \\assert(plugin_config.commands[2].text == "hello\nworld")
    );
    try runLuaTest(L, "function on_open(id) api.copy_text('copied from Lua'); api.close() end");
    try pm.plugins.append(a, .{
        .manifest = .{
            .name = try a.dupe(u8, "clipboard-test"),
            .main = try a.dupe(u8, "main.lua"),
            .version = null,
            .description = null,
            .author = null,
            .disabled = false,
        },
        .dir_path = try a.dupe(u8, "."),
        .state = L,
        .hooks = std.EnumSet(Hook).initOne(.on_open),
    });
    pm.handleSelect(&.{ .plugin_index = 0, .id = 7, .title = "", .subtitle = "", .icon = "", .result_type = .NoReturn });
    try std.testing.expect(Probe.copied);
    try std.testing.expect(pm.close_requested);
    try runLuaTest(L, "function on_open(id) end");
    pm.handleSelect(&.{ .plugin_index = 0, .id = 8, .title = "", .subtitle = "", .icon = "", .result_type = .NoReturn });
    try std.testing.expect(!pm.close_requested);
}

test "files plugin browses native paths and dispatches actions without shell parsing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "child folder", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a space & quote'.txt", .data = "hello" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var pm = PluginManager.init(a);
    defer pm.deinit();
    pm.initialized = true;
    setActiveManager(&pm);
    const L = lua.luaL_newstateOrPanic();
    lua.luaL_openlibs(L);
    setupSandbox(L);
    setupAPI(L);
    try pm.plugins.append(a, .{
        .manifest = .{ .name = try a.dupe(u8, "files"), .main = try a.dupe(u8, "main.lua"), .version = null, .description = null, .author = null, .disabled = false },
        .dir_path = try a.dupe(u8, "."),
        .state = L,
        .hooks = std.EnumSet(Hook).initMany(&.{ .on_query, .on_open, .on_action }),
    });
    _ = lua.lua_pushlstring(L, root.ptr, root.len);
    lua.lua_setglobal(L, "fixture_root");
    try runLuaTest(L, "plugin_config = { roots = {fixture_root} }");
    const source = try loader.readFile(a, "external/plugins/files/main.lua");
    defer a.free(source);
    const terminated = try a.dupeSentinel(u8, source, 0);
    defer a.free(terminated);
    try runLuaTest(L, terminated);
    var results: std.ArrayList(PluginResult) = .empty;
    defer {
        for (results.items) |*result| result.deinit(a);
        results.deinit(a);
    }
    pm.queryAll(root, &results);
    try std.testing.expectEqual(@as(usize, 3), results.items.len);
    try std.testing.expectEqualStrings("..", results.items[0].title);
    try std.testing.expectEqualStrings("child folder", results.items[1].title);
    try std.testing.expectEqualStrings("a space & quote'.txt", results.items[2].title);
    try std.testing.expect(results.items[0].preview_path == null);
    try std.testing.expectEqualStrings(results.items[2].subtitle, results.items[2].preview_path.?);
    try std.testing.expect(std.mem.startsWith(u8, results.items[2].icon, "native-file:"));
    try std.testing.expectEqual(@as(usize, 9), results.items[2].actions.items.len);
    const Probe = struct {
        var expected: []const u8 = "";
        var copied = false;
        var operation: []const u8 = "";
        var cancel = true;
        fn copy(value: []const u8) void {
            copied = std.mem.eql(u8, expected, value);
        }
        fn fileAction(allocator: std.mem.Allocator, action: []const u8, path: []const u8) !?[]u8 {
            try std.testing.expectEqualStrings(operation, action);
            try std.testing.expectEqualStrings(expected, path);
            return if (cancel) null else try allocator.dupe(u8, path);
        }
    };
    Probe.expected = results.items[2].subtitle;
    Probe.copied = false;
    pm.copy_text = Probe.copy;
    pm.handleAction(&results.items[2], 2);
    try std.testing.expect(Probe.copied);
    try std.testing.expect(!pm.close_requested);
    pm.file_action = Probe.fileAction;
    Probe.operation = "new_file";
    Probe.cancel = true;
    pm.handleAction(&results.items[2], 6);
    try std.testing.expect(pm.pending_query == null);
    Probe.operation = "rename";
    Probe.cancel = false;
    pm.handleAction(&results.items[2], 8);
    try std.testing.expectEqualStrings(Probe.expected, pm.pending_query.?);
    a.free(pm.pending_query.?);
    pm.pending_query = null;
    try runLuaTest(L, "local result = api.file_action('trash', fixture_root); assert(result == nil)");
    pm.handleSelect(&results.items[1]);
    const next = pm.pending_query orelse return error.MissingQuery;
    pm.pending_query = null;
    defer a.free(next);
    try std.testing.expect(std.mem.indexOf(u8, next, "child folder") != null);
    for (results.items) |*result| result.deinit(a);
    results.clearRetainingCapacity();
    pm.queryAll(next, &results);
    try std.testing.expectEqualStrings("Empty folder", results.items[1].title);
    try std.testing.expectEqual(@as(usize, 2), results.items[1].actions.items.len);
    for (results.items) |*result| result.deinit(a);
    results.clearRetainingCapacity();
    pm.queryAll("file: SPACE", &results);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("a space & quote'.txt", results.items[0].title);
    for (results.items) |*result| result.deinit(a);
    results.clearRetainingCapacity();
    const partial = try std.fs.path.join(a, &.{ root, "a sp" });
    defer a.free(partial);
    pm.queryAll(partial, &results);
    try std.testing.expectEqualStrings("a space & quote'.txt", results.items[1].title);
    try runLuaTest(L, "local ok, message = api.open_path(fixture_root .. '/missing-file'); assert(ok == nil and message ~= nil)");
}

test "plugin views are copied, queued and call back into Lua" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "views");
    try tmp.dir.writeFile(io, .{ .sub_path = "views/manifest.json", .data =
        \\{"name":"views","main":"main.lua"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "views/main.lua", .data =
        \\log = {}
        \\function on_query(q)
        \\  -- A query can list results but not open views.
        \\  assert(api.push_view({ type = "detail" }) == false)
        \\  api.add_result("open", "", "", "NoReturn")
        \\end
        \\function on_open(id)
        \\  assert(api.push_view({
        \\    type = "list", title = "Pick", columns = 99,
        \\    items = {
        \\      { title = "One", subtitle = "first", keywords = "uno", detail = "# One",
        \\        on_select = function(item) log[#log + 1] = "select " .. item.title end,
        \\        actions = { { title = "Copy", icon = "edit-copy", run = function(item) log[#log + 1] = "copy " .. item.title end } } },
        \\      { title = "Two", actions = { { title = "Only", run = function() log[#log + 1] = "only" end } } },
        \\    },
        \\    actions = { { title = "Refresh", run = function() log[#log + 1] = "refresh"; api.pop_view() end } },
        \\  }))
        \\  local ok, message = api.push_view({ type = "carousel" })
        \\  assert(ok == nil and message:find("type must be"))
        \\  api.push_view({ type = "form", submit = "Save", fields = {
        \\    { id = "name", label = "Name", required = true, value = "x" },
        \\    { id = "kind", options = { "a", { value = "b", title = "Bee" } }, value = "b" },
        \\    { id = "on", type = "checkbox", value = true },
        \\  }, on_submit = function(values)
        \\    log[#log + 1] = "submit " .. values.name .. " " .. values.kind .. " " .. tostring(values.on)
        \\    api.toast("Saved", "success")
        \\  end })
        \\end
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var pm = PluginManager.init(a);
    defer pm.deinit();
    pm.initialized = true;
    pm.loadPlugin(base, "views", true);

    var results: std.ArrayList(PluginResult) = .empty;
    defer {
        for (results.items) |*r| r.deinit(a);
        results.deinit(a);
    }
    pm.queryAll("anything", &results);
    try std.testing.expectEqual(@as(usize, 0), pm.view_ops.items.len);
    pm.handleSelect(&results.items[0]);
    try std.testing.expect(pm.view_opened);

    const ops = pm.takeViewOps();
    defer a.free(ops);
    try std.testing.expectEqual(@as(usize, 2), ops.len);
    const list = ops[0].push;
    defer pm.releaseView(list);
    const form = ops[1].push;
    defer pm.releaseView(form);

    try std.testing.expectEqual(views.Kind.list, list.kind);
    try std.testing.expectEqual(@as(u8, 12), list.columns);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("first", list.items[0].subtitle);
    try std.testing.expectEqualStrings("# One", list.items[0].detail.?);
    try std.testing.expect(list.items[0].selectable and !list.items[1].selectable);
    try std.testing.expectEqualStrings("edit-copy", list.items[0].actions[0].icon);
    try std.testing.expect(views.View.itemMatches(list.items[0], "UNO"));

    try std.testing.expectEqual(views.Kind.form, form.kind);
    try std.testing.expectEqualStrings("Save", form.submit_title);
    try std.testing.expect(form.fields[0].required);
    try std.testing.expectEqual(views.FieldKind.dropdown, form.fields[1].kind);
    try std.testing.expectEqualStrings("Bee", form.fields[1].options[1].title);
    try std.testing.expectEqual(views.FieldKind.checkbox, form.fields[2].kind);
    try std.testing.expect(form.fields[2].checked);

    pm.viewEvent(list, .{ .select = 0 });
    pm.viewEvent(list, .{ .item_action = .{ .item = 0, .action = 0 } });
    // An item without on_select runs its first action.
    pm.viewEvent(list, .{ .select = 1 });
    pm.viewEvent(list, .{ .action = 0 });
    pm.viewEvent(list, .{ .select = 9 }); // out of range: nothing happens
    pm.viewEvent(form, .{ .submit = &.{
        .{ .id = "name", .text = "Note" },
        .{ .id = "kind", .text = "b" },
        .{ .id = "on", .checked = true, .is_bool = true },
    } });

    const after = pm.takeViewOps();
    defer {
        for (after) |op| freeViewOp(a, op);
        a.free(after);
    }
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expect(after[0] == .pop);
    try std.testing.expectEqualStrings("Saved", after[1].toast.text);
    try std.testing.expectEqual(views.Toast.success, after[1].toast.style);

    const L = pm.plugins.items[0].state;
    try runLuaTest(L,
        \\assert(#log == 5, #log)
        \\assert(log[1] == "select One")
        \\assert(log[2] == "copy One")
        \\assert(log[3] == "only")
        \\assert(log[4] == "refresh")
        \\assert(log[5] == "submit Note b true")
    );
}

fn newSandboxedState() *lua.lua_State {
    const L = lua.luaL_newstateOrPanic();
    lua.luaL_openlibs(L);
    setupSandbox(L);
    setupAPI(L);
    return L;
}

/// Runs global `f` the way a hook call runs and returns the error message.
fn callLimited(L: *lua.lua_State) ![]const u8 {
    _ = lua.lua_getglobal(L, "f");
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    if (lua.lua_pcall(L, 0, 0, 0) == lua.LUA_OK) return error.TestUnexpectedResult;
    const message = lua.lua_tostring(L, -1) orelse return error.TestUnexpectedResult;
    lua.lua_pop(L, 1);
    return std.mem.span(message);
}

test "the instruction limit cannot be caught by pcall, xpcall, coroutines or print" {
    const cases = [_][:0]const u8{
        "function f() while true do end end",
        "function f() while true do pcall(function() while true do end end) end end",
        "function f() while true do pcall(error) end end",
        "function f() while true do xpcall(function() while true do end end, function(e) return e end) end end",
        "function f() xpcall(function() while true do end end, function() while true do end end) end",
        "function f() while true do coroutine.resume(coroutine.create(function() while true do end end)) end end",
        "function f() while true do pcall(coroutine.wrap(function() while true do end end)) end end",
        // Created at load time, before any hook call armed a limit.
        "co = coroutine.create(function() while true do coroutine.yield() end end)\n" ++
            "function f() while true do coroutine.resume(co) end end",
        "early = coroutine.wrap(function() while true do end end)\n" ++
            "function f() while true do pcall(early) end end",
        // Each coroutine runs just under a check interval: without charging
        // resumes, 30^6 of them would run uncounted.
        \\local function spin(depth)
        \\  for _ = 1, 30 do
        \\    if depth < 6 then pcall(coroutine.resume, coroutine.create(spin), depth + 1) end
        \\    for _ = 1, 20 do end
        \\  end
        \\end
        \\function f() while true do pcall(spin, 0) end end
        ,
        "function f() local t = setmetatable({}, {__tostring = function() while true do end end}) while true do print(t) end end",
        "function f() local t <close> = setmetatable({}, {__close = function() while true do end end}) while true do end end",
        // Lua leaves hooks off in a coroutine the limit stopped.
        "co = coroutine.create(function() local t <close> = setmetatable({}, {__close = function() while true do end end}) while true do end end)\n" ++
            "function f() coroutine.resume(co) coroutine.close(co) while true do coroutine.close(co) end end",
    };
    for (cases) |source| {
        const L = newSandboxedState();
        defer lua.lua_close(L);
        try runLuaTest(L, source);
        const message = try callLimited(L);
        if (std.mem.indexOf(u8, message, "instruction limit") == null) {
            std.debug.print("{s}\n{s}\n", .{ source, message });
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(sandbox.instructionsExhausted(L));

        // The next hook call starts with a fresh budget, in every thread.
        sandbox.limitInstructions(L, sandbox.instruction_limit);
        try runLuaTest(L,
            \\function f()
            \\  local total = 0
            \\  for i = 1, 1000 do total = total + i end
            \\  local co = coroutine.wrap(function() for i = 1, 100 do coroutine.yield(i) end end)
            \\  for _ = 1, 100 do total = total + co() end
            \\  result = total
            \\end
        );
        _ = lua.lua_getglobal(L, "f");
        sandbox.limitInstructions(L, sandbox.instruction_limit);
        try std.testing.expectEqual(lua.LUA_OK, lua.lua_pcall(L, 0, 0, 0));
        try std.testing.expect(!sandbox.instructionsExhausted(L));
    }
}

test "plugins cannot set __gc, which Lua runs with hooks off" {
    const L = newSandboxedState();
    defer lua.lua_close(L);
    try runLuaTest(L,
        \\local ok, message = pcall(setmetatable, {}, {__gc = function() while true do end end})
        \\assert(not ok and message:find("__gc"), message)
        \\ok = pcall(setmetatable, {}, {__gc = true})
        \\assert(not ok)
        \\local t = setmetatable({}, {__index = {x = 1}})
        \\assert(t.x == 1 and getmetatable(t).__index.x == 1)
        \\collectgarbage()
    );
}

test "a coroutine the limit stopped cannot be closed in a later hook call" {
    const L = newSandboxedState();
    defer lua.lua_close(L);
    try runLuaTest(L,
        \\co = coroutine.create(function()
        \\  local t <close> = setmetatable({}, {__close = function() while true do end end})
        \\  while true do end
        \\end)
        \\function f() pcall(coroutine.resume, co) end
    );
    // f itself may return before its own next check; the coroutine is what tripped.
    _ = callLimited(L) catch {};
    try std.testing.expect(sandbox.instructionsExhausted(L));
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    try runLuaTest(L, "function f() local ok, message = coroutine.close(co) closed = not ok and message end");
    _ = lua.lua_getglobal(L, "f");
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    try std.testing.expectEqual(lua.LUA_OK, lua.lua_pcall(L, 0, 0, 0));
    _ = lua.lua_getglobal(L, "closed");
    try std.testing.expectEqualStrings("plugin exceeded instruction limit", std.mem.span(lua.lua_tostring(L, -1).?));
}

test "coroutine.wrap, coroutine.close and xpcall keep their behaviour in the sandbox" {
    const L = newSandboxedState();
    defer lua.lua_close(L);
    try runLuaTest(L,
        \\local gen = coroutine.wrap(function(a, b)
        \\  local c = coroutine.yield(a + b)
        \\  return c * 2, "done"
        \\end)
        \\assert(gen(1, 2) == 3)
        \\local x, y = gen(5)
        \\assert(x == 10 and y == "done")
        \\local ok, message = pcall(gen)
        \\assert(not ok and message:find("dead"), message)
        \\local failing = coroutine.wrap(function() error({code = 7}) end)
        \\local ok2, err = pcall(failing)
        \\assert(not ok2 and err.code == 7)
        \\local co = coroutine.create(function(v) return v + 1 end)
        \\local ok3, v = coroutine.resume(co, 1)
        \\assert(ok3 and v == 2)
        \\assert(coroutine.close(co) == true)
        \\local closed = false
        \\local paused = coroutine.create(function()
        \\  local t <close> = setmetatable({}, {__close = function() closed = true end})
        \\  coroutine.yield()
        \\end)
        \\coroutine.resume(paused)
        \\assert(coroutine.close(paused) and closed)
        \\local a, b, c = xpcall(function(x) return x, x + 1 end, print, 1)
        \\assert(a == true and b == 1 and c == 2)
        \\local ok4, handled = xpcall(function() error("boom", 0) end, function(e) return "handled " .. e end)
        \\assert(ok4 == false and handled == "handled boom", handled)
        \\local ok5, failed = xpcall(error, function() error("again", 0) end, "first")
        \\assert(ok5 == false and failed == "again", failed)
    );
}

test "a plugin whose main file never returns is not loaded" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "spin");
    try tmp.dir.writeFile(io, .{ .sub_path = "spin/manifest.json", .data =
        \\{"name":"spin","main":"main.lua","version":null,"description":null,"author":null,"disabled":false}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "spin/main.lua", .data = "while true do pcall(function() while true do end end) end" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var pm = PluginManager.init(a);
    defer pm.deinit();
    pm.initialized = true;
    setActiveManager(&pm);
    pm.loadPlugin(base, "spin", false);
    try std.testing.expectEqual(@as(usize, 0), pm.plugins.items.len);
}

test "host API calls are capped per hook call, even under pcall" {
    var pm = PluginManager.init(std.testing.allocator);
    defer pm.deinit();
    setActiveManager(&pm);
    const L = newSandboxedState();
    defer lua.lua_close(L);
    try runLuaTest(L,
        \\function f()
        \\  for i = 1, 64 do assert(api.path_info("."), i) end
        \\  local ok, message = pcall(api.path_info, ".")
        \\  assert(not ok and message:find("64 filesystem"), message)
        \\  -- Catching the error does not buy more calls.
        \\  assert(not pcall(api.read_dir, "."))
        \\  -- Other kinds have their own limits.
        \\  for _ = 1, 2047 do api.now() end
        \\  assert(pcall(api.now))
        \\  assert(not pcall(api.now))
        \\  calls_done = true
        \\end
    );
    _ = lua.lua_getglobal(L, "f");
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    try std.testing.expectEqual(lua.LUA_OK, lua.lua_pcall(L, 0, 0, 0));
    // The next hook call gets its calls back.
    try runLuaTest(L, "function f() assert(api.path_info('.')); api.now() end");
    _ = lua.lua_getglobal(L, "f");
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    try std.testing.expectEqual(lua.LUA_OK, lua.lua_pcall(L, 0, 0, 0));
}

test "api.run calls share one time limit per hook call" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var pm = PluginManager.init(std.testing.allocator);
    defer pm.deinit();
    setActiveManager(&pm);
    const L = newSandboxedState();
    defer lua.lua_close(L);
    try runLuaTest(L,
        \\function f()
        \\  assert(api.run("sleep", "1.2") == "")
        \\  -- 0.8 s are left, so this one is stopped early.
        \\  assert(api.run("sleep", "5") == nil)
        \\  assert(api.run("echo", "hi") == nil)
        \\end
    );
    _ = lua.lua_getglobal(L, "f");
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    const io = std.Io.Threaded.io(std.Io.Threaded.global_single_threaded);
    const started = std.Io.Clock.awake.now(io);
    try std.testing.expectEqual(lua.LUA_OK, lua.lua_pcall(L, 0, 0, 0));
    const elapsed = started.untilNow(io, .awake).toMilliseconds();
    try std.testing.expect(elapsed >= 1900 and elapsed < 3000);
    sandbox.limitInstructions(L, sandbox.instruction_limit);
    try runLuaTest(L, "assert(api.run('echo', 'hi') == 'hi\\n')");
}
