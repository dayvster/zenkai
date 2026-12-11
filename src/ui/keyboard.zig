const qt = @import("libqt6zig");
const List = @import("list.zig").List;

const QShortcut = qt.QShortcut;
const QKeySequence = qt.QKeySequence;
const QWidget = qt.QWidget;
const QLineEdit = qt.QLineEdit;
const QKeyEvent = qt.QKeyEvent;
const search_bar = @import("search_bar.zig");
const actions = @import("action_menu.zig");
const views = @import("plugin_views.zig");

var L: *List = undefined;
var action_parent: QWidget = undefined;
fn onActions(_: QShortcut) callconv(.c) void {
    if (views.active()) return views.showActions();
    @import("action_menu.zig").show(L, action_parent);
}
fn onPreview(_: QShortcut) callconv(.c) void {
    @import("window.zig").togglePreview();
}
var search_widget: QLineEdit = undefined;

fn currentRow() ?i32 {
    var idx = L.view.currentIndex();
    defer idx.delete();
    if (!idx.isValid()) return null;
    return idx.row();
}

fn focusSearch() void {
    var invalid = List.invalidIndex();
    defer invalid.delete();
    L.view.setCurrentIndex(invalid);
    search_widget.setFocus();
}

fn onEnter(_: QShortcut) callconv(.c) void {
    if (actions.isOpen()) {
        actions.activate();
        return;
    }
    if (views.active()) return views.enter();
    if (L.run_mode) {
        L.launchRunCommand(search_bar.currentText());
        return;
    }
    L.launchSelected();
}

fn onSubmit(_: QShortcut) callconv(.c) void {
    if (views.active()) return views.submit();
    onEnter(undefined);
}

fn onUp(_: QShortcut) callconv(.c) void {
    if (actions.isOpen()) {
        actions.navigate(-1);
        return;
    }
    if (views.active()) return views.navigate(-1);
    const row = currentRow() orelse {
        if (L.indices.items.len > 0) L.selectRow(@intCast(L.indices.items.len - 1));
        return;
    };
    if (row > 0) {
        L.selectRow(row - 1);
    } else {
        L.selectRow(@intCast(L.indices.items.len - 1));
    }
}

fn onDown(_: QShortcut) callconv(.c) void {
    if (actions.isOpen()) {
        actions.navigate(1);
        return;
    }
    if (views.active()) return views.navigate(1);
    const row = currentRow() orelse {
        if (L.indices.items.len > 0) L.selectRow(0);
        return;
    };
    if (row < L.indices.items.len - 1) {
        L.selectRow(row + 1);
    } else {
        L.selectRow(0);
    }
}

fn bind(window: QWidget, key: []const u8, handler: *const fn (QShortcut) callconv(.c) void) void {
    const seq = QKeySequence.new2(key);
    defer seq.delete();
    const s = QShortcut.new2(seq, window);
    s.onActivated(handler);
}

fn scrollToTop() void {
    if (L.indices.items.len > 0) L.selectRow(0);
}

fn scrollToEnd() void {
    if (L.indices.items.len > 0) L.selectRow(@intCast(L.indices.items.len - 1));
}

fn onSearchKeyPress(edit: QLineEdit, event: QKeyEvent) callconv(.c) void {
    if (views.active()) {
        const key = event.key();
        if (key == qt.qnamespace_enums.Key.Key_Left and views.navigateSideways(-1)) return;
        if (key == qt.qnamespace_enums.Key.Key_Right and views.navigateSideways(1)) return;
        edit.superKeyPressEvent(event);
        return;
    }
    if (event.modifiers() & qt.qnamespace_enums.KeyboardModifier.ControlModifier == 0) {
        if (event.key() == qt.qnamespace_enums.Key.Key_Home or event.key() == qt.qnamespace_enums.Key.Key_End) {
            edit.superKeyPressEvent(event);
            return;
        }
    }
    switch (event.key()) {
        qt.qnamespace_enums.Key.Key_Home => scrollToTop(),
        qt.qnamespace_enums.Key.Key_End => scrollToEnd(),
        else => {
            if (L.plugin_manager) |pm| {
                const key_text = event.text(L.allocator);
                defer L.allocator.free(key_text);
                if (key_text.len > 0) pm.dispatchKeyPress(key_text);
            }
            edit.superKeyPressEvent(event);
        },
    }
}

fn onEscape(_: QShortcut) callconv(.c) void {
    if (actions.isOpen()) {
        actions.close();
        return;
    }
    if (views.back()) return;
    @import("close.zig").close();
}

fn onFocusSearch(_: QShortcut) callconv(.c) void {
    search_widget.setFocus();
    search_widget.selectAll();
}

fn onPageUp(_: QShortcut) callconv(.c) void {
    if (actions.isOpen()) {
        actions.navigate(-8);
        return;
    }
    if (views.active()) return views.navigate(-8);
    const row = currentRow() orelse {
        if (L.indices.items.len > 0) L.selectRow(@intCast(L.indices.items.len - 1));
        return;
    };
    const target = @max(row - 10, 0);
    L.selectRow(target);
}

fn onPageDown(_: QShortcut) callconv(.c) void {
    if (actions.isOpen()) {
        actions.navigate(8);
        return;
    }
    if (views.active()) return views.navigate(8);
    const row = currentRow() orelse {
        if (L.indices.items.len > 0) L.selectRow(0);
        return;
    };
    const max_row = @as(i32, @intCast(@max(L.indices.items.len, 1) - 1));
    const target = @min(row + 10, max_row);
    L.selectRow(target);
}

fn onTab(_: QShortcut) callconv(.c) void {
    if (views.active()) {
        _ = views.tab(1);
        return;
    }
    if (L.indices.items.len > 0) {
        if (currentRow() == null) L.selectRow(0);
    }
    L.view.setFocus();
}

fn onShiftTab(_: QShortcut) callconv(.c) void {
    if (views.active()) {
        _ = views.tab(-1);
        return;
    }
    focusSearch();
}

fn makeActionHandler(comptime n: usize) *const fn (QShortcut) callconv(.c) void {
    const H = struct {
        fn handler(_: QShortcut) callconv(.c) void {
            if (actions.isOpen()) {
                actions.activateCustom(n);
                return;
            }
            if (views.active()) return views.runAction(n);
            L.launchAction(n);
        }
    };
    return H.handler;
}

pub const Keyboard = struct {
    pub fn setup(window: QWidget, list: *List, search: QLineEdit) void {
        L = list;
        action_parent = window;
        bind(window, "Ctrl+K", onActions);
        bind(window, "Ctrl+P", onPreview);
        search_widget = search;
        bind(window, "Return", onEnter);
        bind(window, "Enter", onEnter);
        bind(window, "Ctrl+Return", onSubmit);
        bind(window, "Ctrl+Enter", onSubmit);
        bind(window, "Up", onUp);
        bind(window, "Down", onDown);
        bind(window, "Escape", onEscape);
        bind(window, "Ctrl+L", onFocusSearch);
        bind(window, "PgUp", onPageUp);
        bind(window, "PgDown", onPageDown);
        search.onKeyPressEvent(onSearchKeyPress);
        bind(window, "Tab", onTab);
        bind(window, "Shift+Tab", onShiftTab);
        inline for (0..10) |i| {
            var key_buf: [6]u8 = .{ 'C', 't', 'r', 'l', '+', if (i < 9) '1' + @as(u8, @intCast(i)) else '0' };
            bind(window, &key_buf, makeActionHandler(i));
        }
    }
};
