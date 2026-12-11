//! Enumerates the Windows Start menu app list (`shell:AppsFolder`) through the
//! Shell.Application COM automation object. This covers Store/UWP apps and other
//! entries that have no .lnk file on disk.

const std = @import("std");
const DesktopApp = @import("desktopapp").DesktopApp;

pub const StartApp = struct {
    name: []const u8,
    app_id: []const u8,
    target_path: []const u8,
    package_path: []const u8,
};

// ---- Minimal COM / OLE Automation bindings -------------------------------------

const HRESULT = i32;
const BSTR = [*:0]u16;

const GUID = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

const IID_NULL = GUID{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = @splat(0) };
const IID_IDispatch = GUID{
    .data1 = 0x00020400,
    .data2 = 0x0000,
    .data3 = 0x0000,
    .data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 },
};

const VT_EMPTY: u16 = 0;
const VT_I4: u16 = 3;
const VT_BSTR: u16 = 8;
const VT_DISPATCH: u16 = 9;

const VARIANT = extern struct {
    vt: u16 = VT_EMPTY,
    reserved1: u16 = 0,
    reserved2: u16 = 0,
    reserved3: u16 = 0,
    value: extern union {
        lVal: i32,
        bstrVal: ?BSTR,
        pdispVal: ?*IDispatch,
        // Matches the size and alignment of the real union (LONGLONG, DOUBLE, BRECORD).
        llVal: i64,
        record: [2]usize,
    } = .{ .record = .{ 0, 0 } },
};

const DISPPARAMS = extern struct {
    rgvarg: ?[*]VARIANT,
    rgdispidNamedArgs: ?[*]i32,
    cArgs: u32,
    cNamedArgs: u32,
};

const IDispatch = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IDispatch, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*IDispatch) callconv(.winapi) u32,
        Release: *const fn (*IDispatch) callconv(.winapi) u32,
        GetTypeInfoCount: *const fn (*IDispatch, *u32) callconv(.winapi) HRESULT,
        GetTypeInfo: *const fn (*IDispatch, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT,
        GetIDsOfNames: *const fn (*IDispatch, *const GUID, [*]const [*:0]const u16, u32, u32, [*]i32) callconv(.winapi) HRESULT,
        Invoke: *const fn (*IDispatch, i32, *const GUID, u32, u16, *DISPPARAMS, ?*VARIANT, ?*anyopaque, ?*u32) callconv(.winapi) HRESULT,
    };

    fn release(self: *IDispatch) void {
        _ = self.vtable.Release(self);
    }
};

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const CLSCTX_INPROC_SERVER: u32 = 0x1;
const CLSCTX_LOCAL_SERVER: u32 = 0x4;
const DISPATCH_METHOD: u16 = 0x1;
const DISPATCH_PROPERTYGET: u16 = 0x2;
const LOCALE_USER_DEFAULT: u32 = 0x0400;
const RPC_E_CHANGED_MODE: HRESULT = @bitCast(@as(u32, 0x80010106));
const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) HRESULT;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CLSIDFromProgID(prog_id: [*:0]const u16, clsid: *GUID) callconv(.winapi) HRESULT;
extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, context: u32, iid: *const GUID, result: *?*anyopaque) callconv(.winapi) HRESULT;
extern "oleaut32" fn SysAllocString(value: [*:0]const u16) callconv(.winapi) ?BSTR;
extern "oleaut32" fn SysStringLen(value: ?BSTR) callconv(.winapi) u32;
extern "oleaut32" fn SysFreeString(value: ?BSTR) callconv(.winapi) void;
extern "oleaut32" fn VariantClear(value: *VARIANT) callconv(.winapi) HRESULT;
extern "oleaut32" fn VariantChangeType(dest: *VARIANT, src: *const VARIANT, flags: u16, vt: u16) callconv(.winapi) HRESULT;

fn failed(hr: HRESULT) bool {
    return hr < 0;
}

fn check(hr: HRESULT) !void {
    if (failed(hr)) return error.ComCallFailed;
}

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// Owns a BSTR argument for the duration of a call.
const BstrArg = struct {
    variant: VARIANT,

    fn init(value: [*:0]const u16) !BstrArg {
        const bstr = SysAllocString(value) orelse return error.OutOfMemory;
        return .{ .variant = .{ .vt = VT_BSTR, .value = .{ .bstrVal = bstr } } };
    }

    fn deinit(self: *BstrArg) void {
        _ = VariantClear(&self.variant);
    }
};

fn callMember(object: *IDispatch, name: [*:0]const u16, flags: u16, args: []VARIANT, result: *VARIANT) HRESULT {
    const names = [_][*:0]const u16{name};
    var id: i32 = 0;
    const hr = object.vtable.GetIDsOfNames(object, &IID_NULL, &names, 1, LOCALE_USER_DEFAULT, @ptrCast(&id));
    if (failed(hr)) return hr;
    var params = DISPPARAMS{
        .rgvarg = if (args.len == 0) null else args.ptr,
        .rgdispidNamedArgs = null,
        .cArgs = @intCast(args.len),
        .cNamedArgs = 0,
    };
    return object.vtable.Invoke(object, id, &IID_NULL, LOCALE_USER_DEFAULT, flags, &params, result, null, null);
}

/// Calls a member and coerces the result to `vt`. The caller owns the returned VARIANT.
fn callAs(object: *IDispatch, name: [*:0]const u16, flags: u16, args: []VARIANT, vt: u16) !VARIANT {
    var value: VARIANT = .{};
    defer _ = VariantClear(&value);
    try check(callMember(object, name, flags, args, &value));
    var converted: VARIANT = .{};
    const hr = VariantChangeType(&converted, &value, 0, vt);
    if (failed(hr)) {
        _ = VariantClear(&converted);
        return error.ComCallFailed;
    }
    return converted;
}

fn getDispatch(object: *IDispatch, name: [*:0]const u16, flags: u16, args: []VARIANT) !*IDispatch {
    const converted = try callAs(object, name, flags, args, VT_DISPATCH);
    return converted.value.pdispVal orelse error.ComCallFailed;
}

/// Returns the member's value as a BSTR, or null when the call or conversion fails.
fn getString(object: *IDispatch, name: [*:0]const u16, flags: u16, args: []VARIANT) ?BSTR {
    const converted = callAs(object, name, flags, args, VT_BSTR) catch return null;
    return converted.value.bstrVal;
}

fn extendedProperty(item: *IDispatch, key: [*:0]const u16) ?BSTR {
    var arg = BstrArg.init(key) catch return null;
    defer arg.deinit();
    return getString(item, L("ExtendedProperty"), DISPATCH_METHOD, (&arg.variant)[0..1]);
}

fn isEmpty(value: ?BSTR) bool {
    return value == null or SysStringLen(value) == 0;
}

fn toUtf8(allocator: std.mem.Allocator, value: ?BSTR) ![]const u8 {
    const bstr = value orelse return "";
    return std.unicode.utf16LeToUtf8Alloc(allocator, bstr[0..SysStringLen(bstr)]);
}

// ---- Enumeration ---------------------------------------------------------------

fn alreadyKnown(name: []const u8, existing_apps: []const DesktopApp, entries: []const StartApp) bool {
    for (existing_apps) |app| {
        if (std.ascii.eqlIgnoreCase(app.name, name)) return true;
    }
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
    }
    return false;
}

pub fn enumerate(allocator: std.mem.Allocator, existing_apps: []const DesktopApp) ![]StartApp {
    const init_result = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    if (failed(init_result) and init_result != RPC_E_CHANGED_MODE) return error.StartAppsUnavailable;
    defer if (!failed(init_result)) CoUninitialize();

    return enumerateItems(allocator, existing_apps) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.StartAppsUnavailable,
    };
}

fn enumerateItems(allocator: std.mem.Allocator, existing_apps: []const DesktopApp) ![]StartApp {
    var shell_class: GUID = undefined;
    try check(CLSIDFromProgID(L("Shell.Application"), &shell_class));
    var shell_raw: ?*anyopaque = null;
    try check(CoCreateInstance(&shell_class, null, CLSCTX_INPROC_SERVER | CLSCTX_LOCAL_SERVER, &IID_IDispatch, &shell_raw));
    const shell: *IDispatch = @ptrCast(@alignCast(shell_raw orelse return error.ComCallFailed));
    defer shell.release();

    var folder_arg = try BstrArg.init(L("shell:AppsFolder"));
    const folder = blk: {
        defer folder_arg.deinit();
        break :blk try getDispatch(shell, L("Namespace"), DISPATCH_METHOD, (&folder_arg.variant)[0..1]);
    };
    defer folder.release();

    const items = try getDispatch(folder, L("Items"), DISPATCH_METHOD, &.{});
    defer items.release();

    const count_value = try callAs(items, L("Count"), DISPATCH_PROPERTYGET, &.{}, VT_I4);
    const count: i32 = count_value.value.lVal;

    var entries: std.ArrayList(StartApp) = .empty;
    errdefer entries.deinit(allocator);

    var index: i32 = 0;
    while (index < count) : (index += 1) {
        var item_arg: VARIANT = .{ .vt = VT_I4, .value = .{ .lVal = index } };
        const item = try getDispatch(items, L("Item"), DISPATCH_METHOD, (&item_arg)[0..1]);
        defer item.release();

        const name_bstr = getString(item, L("Name"), DISPATCH_PROPERTYGET, &.{});
        defer SysFreeString(name_bstr);
        if (isEmpty(name_bstr)) continue;

        const name = try toUtf8(allocator, name_bstr);
        if (alreadyKnown(name, existing_apps, entries.items)) {
            allocator.free(name);
            continue;
        }

        var app_id = extendedProperty(item, L("System.AppUserModel.ID"));
        defer SysFreeString(app_id);
        if (isEmpty(app_id)) {
            SysFreeString(app_id);
            app_id = getString(item, L("Path"), DISPATCH_PROPERTYGET, &.{});
        }

        const target = extendedProperty(item, L("System.Link.TargetParsingPath"));
        defer SysFreeString(target);

        const package_path = if (isEmpty(target)) extendedProperty(item, L("System.AppUserModel.PackageInstallPath")) else null;
        defer SysFreeString(package_path);

        try entries.append(allocator, .{
            .name = name,
            .app_id = try toUtf8(allocator, app_id),
            .target_path = try toUtf8(allocator, target),
            .package_path = try toUtf8(allocator, package_path),
        });
    }

    return entries.toOwnedSlice(allocator);
}
