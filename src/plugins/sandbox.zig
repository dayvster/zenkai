const std = @import("std");
const lua = @import("lua_capi");
const utils = @import("utils");
const types = @import("types.zig");

fn luaPrint(L: *lua.lua_State) callconv(.c) c_int {
    const argument_count = lua.lua_gettop(L);
    var buffer: [4096]u8 = undefined;
    var written: usize = 0;

    for (0..@as(usize, @intCast(argument_count))) |index| {
        const stack_index = @as(i32, @intCast(index + 1));
        _ = lua.lua_getglobal(L, "tostring");
        lua.lua_pushvalue(L, stack_index);

        if (lua.lua_pcall(L, 1, 1, 0) == lua.LUA_OK) {
            if (lua.lua_tostring(L, -1)) |raw_string| {
                const string_value = std.mem.sliceTo(raw_string, 0);
                if (index > 0 and written < buffer.len) {
                    buffer[written] = '\t';
                    written += 1;
                }
                const copy_length = @min(string_value.len, buffer.len - written);
                @memcpy(buffer[written..][0..copy_length], string_value[0..copy_length]);
                written += copy_length;
                lua.lua_pop(L, 1);
            }
        } else {
            lua.lua_pop(L, 1);
        }
    }

    if (written > 0) {
        utils.log.info("lua print: {s}", .{buffer[0..written]});
    }
    return 0;
}

/// Lua instructions a single hook call may run before it is stopped.
pub const instruction_limit = 50_000;
/// Running a plugin's main file builds its tables, so it gets more room.
pub const load_instruction_limit = 2_000_000;
/// Instructions between budget checks. Small, because a coroutine can run up
/// to this many before its first check, and each resume is charged this much.
const check_interval = 100;
const limit_message = "plugin exceeded instruction limit";

/// Host API calls a single hook call may make, by what they cost the launcher.
pub const ApiKind = enum {
    /// api.exec and api.run start processes; api.run blocks until its process exits.
    process,
    /// api.http_get.
    network,
    /// api.read_text, read_json, read_dir and path_info.
    filesystem,
    /// Calls that open windows or change the clipboard or files.
    desktop,
    /// Every other call: results, actions, views, logging.
    other,
};

pub const api_call_limits = std.EnumArray(ApiKind, u32).init(.{
    .process = 8,
    .network = 8,
    .filesystem = 64,
    .desktop = 8,
    .other = 2048,
});

/// Time all api.run calls in one hook call may block the launcher for, together.
pub const run_time_limit_ms = 2000;

/// What a plugin has spent since its current hook call started.
const Budget = struct {
    instruction_limit: u64,
    instructions: u64 = 0,
    exhausted: bool = false,
    api_calls: std.EnumArray(ApiKind, u32) = .initFill(0),
    run_time_ms: u64 = 0,
};

const budget_key = "zenkai.sandbox.budget";
/// Weak set of the threads the limit stopped.
const tripped_key = "zenkai.sandbox.tripped";

/// The budget of a sandboxed state, or null before `setupSandbox`.
fn findBudget(L: *lua.lua_State) ?*Budget {
    _ = lua.lua_getfield(L, lua.LUA_REGISTRYINDEX, budget_key);
    defer lua.lua_pop(L, 1);
    return @ptrCast(@alignCast(lua.lua_touserdata(L, -1) orelse return null));
}

/// Only for the hook, which is installed after the extra space is set: a
/// registry lookup every few instructions would slow every plugin down.
fn hookBudget(L: *lua.lua_State) *Budget {
    return @ptrCast(@alignCast(lua.lua_getextraspace(L).*.?));
}

const prelude =
    \\local charge, tripped, setmetatable, rawget, type, error, pcall = ...
    \\local create, resume, status, close = coroutine.create, coroutine.resume, coroutine.status, coroutine.close
    \\setmetatable(tripped, {__mode = "k"})
    \\-- A coroutine runs up to one check interval before its count reaches the
    \\-- budget, so every resume pays that up front.
    \\coroutine.resume = function(co, ...)
    \\  charge()
    \\  return resume(co, ...)
    \\end
    \\-- Lua leaves hooks off in a coroutine the limit stopped, and closing it
    \\-- would run its pending __close methods with no limit.
    \\local function safe_close(co)
    \\  if tripped[co] then return false, "plugin exceeded instruction limit" end
    \\  return close(co)
    \\end
    \\coroutine.close = safe_close
    \\local function unwrap(co, ok, ...)
    \\  if ok then return ... end
    \\  if status(co) == "dead" then safe_close(co) end
    \\  error((...), 0)
    \\end
    \\coroutine.wrap = function(f)
    \\  local co = create(f)
    \\  return function(...)
    \\    charge()
    \\    return unwrap(co, resume(co, ...))
    \\  end
    \\end
    \\-- When the limit raises the error, Lua runs the message handler before
    \\-- hooks are back on, so the handler runs after pcall returns instead.
    \\-- Without the debug library a plugin can't tell the difference.
    \\local function handled(handler, ok, ...)
    \\  if ok then return true, ... end
    \\  local _, result = pcall(handler, (...))
    \\  return false, result
    \\end
    \\xpcall = function(f, handler, ...)
    \\  return handled(handler, pcall(f, ...))
    \\end
    \\-- Lua runs finalizers with hooks off, so a __gc loop could never be stopped.
    \\_G.setmetatable = function(t, mt)
    \\  if type(mt) == "table" and rawget(mt, "__gc") ~= nil then
    \\    error("plugins cannot set __gc", 2)
    \\  end
    \\  return setmetatable(t, mt)
    \\end
;

/// Removes unsafe globals and arms the instruction and API limits. Call it after
/// the standard libraries are open and before any plugin code runs, so every
/// coroutine the plugin creates inherits the limit.
pub fn setupSandbox(L: *lua.lua_State) void {
    const removed_globals = .{ "os", "io", "loadfile", "dofile", "require", "package", "debug", "load", "loadstring" };
    inline for (removed_globals) |name| {
        lua.lua_pushnil(L);
        lua.lua_setglobal(L, @as([*:0]const u8, name));
    }

    lua.lua_pushcfunction(L, luaPrint);
    lua.lua_setglobal(L, "print");

    // Lua owns the budget, so it lives exactly as long as the state.
    const memory = lua.lua_newuserdatauv(L, @sizeOf(Budget), 0) orelse @panic("lua_newuserdatauv returned null");
    const budget: *Budget = @ptrCast(@alignCast(memory));
    budget.* = .{ .instruction_limit = load_instruction_limit };
    lua.lua_setfield(L, lua.LUA_REGISTRYINDEX, budget_key);
    lua.lua_getextraspace(L).* = budget;
    lua.lua_sethook(L, instructionHook, lua.LUA_MASKCOUNT, check_interval);

    if (lua.luaL_loadstring(L, prelude) != lua.LUA_OK) @panic("sandbox prelude does not compile");
    lua.lua_pushcfunction(L, chargeResume);
    lua.lua_newtable(L);
    lua.lua_pushvalue(L, -1);
    lua.lua_setfield(L, lua.LUA_REGISTRYINDEX, tripped_key);
    inline for (.{ "setmetatable", "rawget", "type", "error", "pcall" }) |name| {
        _ = lua.lua_getglobal(L, name);
    }
    if (lua.lua_pcall(L, 7, 0, 0) != lua.LUA_OK) @panic("sandbox prelude failed");
}

/// Starts a fresh budget for one hook call: `limit` instructions and the API call
/// limits. The budget is never switched off, so Lua that runs between hook calls
/// still spends what is left of the last one.
pub fn limitInstructions(L: *lua.lua_State, limit: u64) void {
    const budget = findBudget(L) orelse return;
    budget.* = .{ .instruction_limit = limit };
    lua.lua_sethook(L, instructionHook, lua.LUA_MASKCOUNT, check_interval);
}

/// True once the current hook call ran out of instructions.
pub fn instructionsExhausted(L: *lua.lua_State) bool {
    const budget = findBudget(L) orelse return false;
    return budget.exhausted;
}

fn instructionHook(L: *lua.lua_State, _: *lua.lua_Debug) callconv(.c) void {
    spend(L, hookBudget(L), check_interval);
    // A thread that tripped the limit during an earlier hook call is checking every instruction.
    if (lua.lua_gethookcount(L) != check_interval) lua.lua_sethook(L, instructionHook, lua.LUA_MASKCOUNT, check_interval);
}

fn chargeResume(L: *lua.lua_State) callconv(.c) c_int {
    spend(L, findBudget(L) orelse return 0, check_interval);
    return 0;
}

fn spend(L: *lua.lua_State, budget: *Budget, instructions: u64) void {
    if (!budget.exhausted) {
        budget.instructions += instructions;
        if (budget.instructions <= budget.instruction_limit) return;
        budget.exhausted = true;
    }
    // pcall, xpcall and coroutine.resume can catch this error, but whatever runs
    // next in this thread raises it again, up to the host's own pcall. Other
    // threads raise it at their next check.
    lua.lua_sethook(L, instructionHook, lua.LUA_MASKCOUNT, 1);
    if (lua.lua_getfield(L, lua.LUA_REGISTRYINDEX, tripped_key) == lua.LUA_TTABLE) {
        _ = lua.lua_pushthread(L);
        lua.lua_pushboolean(L, 1);
        lua.lua_rawset(L, -3);
    }
    lua.lua_pop(L, 1);
    _ = lua.lua_pushstring(L, limit_message);
    _ = lua.lua_error(L);
}

/// Wraps a host API function so each call counts against the limit for `kind`.
pub fn limited(comptime kind: ApiKind, comptime function: lua.lua_CFunction) lua.lua_CFunction {
    return struct {
        fn call(L: *lua.lua_State) callconv(.c) c_int {
            chargeApiCall(L, kind);
            return function(L);
        }
    }.call;
}

fn chargeApiCall(L: *lua.lua_State, kind: ApiKind) void {
    const budget = findBudget(L) orelse return;
    const used = budget.api_calls.getPtr(kind);
    const limit = api_call_limits.get(kind);
    if (used.* < limit) {
        used.* += 1;
        return;
    }
    _ = lua.luaL_error(L, "plugin exceeded the limit of %d %s API calls per call", @as(c_int, @intCast(limit)), @tagName(kind).ptr);
}

/// How long the next api.run may take, in milliseconds; 0 once the time is spent.
pub fn runTimeLeft(L: *lua.lua_State, per_call_ms: u64) u64 {
    const budget = findBudget(L) orelse return per_call_ms;
    return @min(per_call_ms, run_time_limit_ms -| budget.run_time_ms);
}

pub fn spendRunTime(L: *lua.lua_State, ms: u64) void {
    const budget = findBudget(L) orelse return;
    budget.run_time_ms +|= ms;
}

fn errorHandler(L: *lua.lua_State) callconv(.c) c_int {
    _ = lua.lua_pushvalue(L, 1);
    return 1;
}

pub fn callPluginMethod(plugin: *types.Plugin, argument_count: c_int, error_label: []const u8) void {
    lua.lua_pushcfunction(plugin.state, errorHandler);
    lua.lua_insert(plugin.state, -(argument_count + 2));
    const error_handler_index = lua.lua_gettop(plugin.state) - argument_count - 1;

    limitInstructions(plugin.state, instruction_limit);
    const result = lua.lua_pcall(plugin.state, argument_count, 0, error_handler_index);

    if (result != lua.LUA_OK) {
        const error_message = lua.lua_tostring(plugin.state, -1) orelse "unknown error";
        utils.log.info("plugin '{s}' {s}: {s}", .{ plugin.manifest.name, error_label, std.mem.sliceTo(error_message, 0) });
        lua.lua_pop(plugin.state, 2);
    } else {
        lua.lua_pop(plugin.state, 1);
    }
}
