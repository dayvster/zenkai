//! Shows the views plugins open with `api.push_view` (plugins/views.zig) in place of the app
//! list, one on top of the other: Esc goes back to the one below, and from the first one back
//! to the launcher. The search bar filters list and grid views.
const std = @import("std");
const qt = @import("libqt6zig");
const plugins = @import("plugins");
const icon_loader = @import("icon_loader.zig");

const View = plugins.views.View;
const a = std.heap.page_allocator;

const Input = union(enum) {
    line: qt.QLineEdit,
    text: qt.QPlainTextEdit,
    check: qt.QCheckBox,
    combo: qt.QComboBox,

    fn widget(self: Input) qt.QWidget {
        return switch (self) {
            inline else => |w| .{ .ptr = @ptrCast(w.ptr) },
        };
    }
};

const Page = struct {
    view: *View,
    root: qt.QWidget,
    list: ?qt.QListWidget = null,
    /// The Markdown of a detail view, or the selected item's `detail` beside a list.
    markdown: ?qt.QTextBrowser = null,
    inputs: []Input = &.{},
    /// The search text under this view, put back when it closes.
    saved_query: []const u8 = &.{},

    fn input(self: *const Page, w: qt.QWidget) ?usize {
        for (self.inputs, 0..) |item, i| if (item.widget().ptr == w.ptr) return i;
        return null;
    }
};

pub const Host = struct {
    window: qt.QWidget,
    /// Holds the pages, below the search bar.
    container: qt.QWidget,
    layout: qt.QVBoxLayout,
    /// The launcher's own list, hidden while a view is open.
    content: qt.QWidget,
    search: qt.QLineEdit,
    manager: *const ?*plugins.PluginManager,
    default_placeholder: []const u8,
    /// Puts a query in the launcher's search bar and runs it (api.set_query from a view).
    set_query: *const fn ([]const u8) void,
};

var host: ?Host = null;
var stack: std.ArrayList(Page) = .empty;
var toast_label: ?qt.QLabel = null;
var toast_timer: ?qt.QTimer = null;

pub fn init(h: Host) void {
    host = h;
    h.layout.setContentsMargins(0, 0, 0, 0);
    h.layout.setSpacing(0);
    h.container.hide();
}

pub fn deinit() void {
    while (stack.items.len > 0) dropTop();
    stack.deinit(a);
    stack = .empty;
    if (toast_timer) |timer| timer.delete();
    toast_timer = null;
    toast_label = null;
    host = null;
}

pub fn active() bool {
    return stack.items.len > 0;
}

fn top() ?*Page {
    return if (stack.items.len > 0) &stack.items[stack.items.len - 1] else null;
}

/// Applies what the last plugin hook queued: views opened, replaced or closed, and toasts.
/// Returns true when the plugin asked the launcher to close.
pub fn apply() bool {
    const h = host orelse return false;
    const pm = h.manager.* orelse return false;
    const ops = pm.takeViewOps();
    defer pm.allocator.free(ops);
    for (ops) |op| switch (op) {
        .push => |view| push(view, false),
        .replace => |view| push(view, true),
        .pop => pop(),
        .toast => |toast| {
            defer pm.allocator.free(toast.text);
            showToast(toast.text, toast.style);
        },
    };
    if (pm.pending_query) |query| {
        pm.pending_query = null;
        defer pm.allocator.free(query);
        if (active()) clear();
        h.set_query(query);
    }
    return pm.close_requested;
}

/// Closes every view, back to the launcher's list.
pub fn clear() void {
    while (active()) pop();
}

fn push(view: *View, replace: bool) void {
    const h = host.?;
    // A replaced view hands over what it saved; a new one saves the search text under it.
    var saved: ?[]const u8 = null;
    if (replace) if (top()) |current| if (current.view.plugin_index == view.plugin_index) {
        saved = current.saved_query;
        current.saved_query = &.{};
        dropTop();
    };
    const fresh = saved == null;
    if (top()) |below| below.root.hide();
    var page = build(view);
    page.saved_query = saved orelse h.search.text(a);
    stack.append(a, page) catch {
        destroy(&page);
        return;
    };
    show(fresh);
}

fn pop() void {
    const h = host orelse return;
    const page = top() orelse return;
    const query = page.saved_query;
    page.saved_query = &.{};
    defer a.free(query);
    dropTop();
    show(false);
    // The search text from before the view opened, which also filters the view below again.
    h.search.setText(query);
    h.search.selectAll();
}

fn dropTop() void {
    var page = stack.pop() orelse return;
    destroy(&page);
}

fn destroy(page: *Page) void {
    page.root.hide();
    page.root.deleteLater();
    a.free(page.inputs);
    a.free(page.saved_query);
    if (host) |h| if (h.manager.*) |pm| {
        pm.releaseView(page.view);
        return;
    };
}

/// Shows the top view, or the launcher's list when there is none.
fn show(fresh: bool) void {
    const h = host orelse return;
    const page = top() orelse {
        h.container.hide();
        h.content.show();
        h.search.setReadOnly(false);
        h.search.setPlaceholderText(h.default_placeholder);
        h.search.setFocus();
        return;
    };
    h.content.hide();
    h.container.show();
    page.root.show();
    const view = page.view;
    const filters = view.kind == .list or view.kind == .grid;
    if (fresh) h.search.setText("");
    h.search.setReadOnly(!filters);
    const placeholder = if (view.placeholder.len > 0) view.placeholder else if (view.title.len > 0) view.title else h.default_placeholder;
    h.search.setPlaceholderText(placeholder);
    switch (view.kind) {
        .form => if (page.inputs.len > 0) page.inputs[0].widget().setFocus() else h.search.setFocus(),
        else => h.search.setFocus(),
    }
    if (!fresh and filters and !view.has_search) {
        // A replaced list keeps the search text, so filter it by that.
        const text = h.search.text(a);
        defer a.free(text);
        filterItems(page, text);
    } else if (page.list) |list| selectFirstVisible(page, list);
}

fn build(view: *View) Page {
    const h = host.?;
    const root = qt.QWidget.new(h.container);
    root.setObjectName("pluginView");
    h.layout.addWidget(root);
    var page: Page = .{ .view = view, .root = root };
    switch (view.kind) {
        .detail => buildDetail(&page),
        .list, .grid => buildList(&page),
        .form => buildForm(&page),
    }
    return page;
}

fn markdownBrowser(parent: qt.QWidget) qt.QTextBrowser {
    const browser = qt.QTextBrowser.new(parent);
    browser.setObjectName("pluginMarkdown");
    browser.setOpenExternalLinks(true);
    browser.setFocusPolicy(qt.qnamespace_enums.FocusPolicy.NoFocus);
    return browser;
}

fn buildDetail(page: *Page) void {
    const row = qt.QHBoxLayout.new(page.root);
    row.setContentsMargins(0, 0, 0, 0);
    row.setSpacing(12);
    const browser = markdownBrowser(page.root);
    browser.setMarkdown(page.view.markdown);
    row.addWidget(browser);
    page.markdown = browser;
    if (page.view.metadata.len == 0) return;
    const side = qt.QWidget.new(page.root);
    side.setObjectName("pluginMetadata");
    side.setFixedWidth(200);
    const column = qt.QVBoxLayout.new(side);
    column.setContentsMargins(8, 8, 8, 8);
    column.setSpacing(2);
    for (page.view.metadata) |entry| {
        const label = qt.QLabel.new5(entry.label, side);
        label.setObjectName("pluginMetadataLabel");
        label.setTextFormat(qt.qnamespace_enums.TextFormat.PlainText);
        column.addWidget(label);
        const value = qt.QLabel.new5(entry.value, side);
        value.setObjectName("pluginMetadataValue");
        value.setTextFormat(qt.qnamespace_enums.TextFormat.PlainText);
        value.setWordWrap(true);
        value.setTextInteractionFlags(qt.qnamespace_enums.TextInteractionFlag.TextSelectableByMouse);
        column.addWidget(value);
        column.addSpacing(8);
    }
    column.addStretch();
    row.addWidget(side);
}

fn buildList(page: *Page) void {
    const view = page.view;
    const row = qt.QHBoxLayout.new(page.root);
    row.setContentsMargins(0, 0, 0, 0);
    row.setSpacing(12);
    const list = qt.QListWidget.new(page.root);
    list.setObjectName(if (view.kind == .grid) "pluginGrid" else "appList");
    list.setFocusPolicy(qt.qnamespace_enums.FocusPolicy.NoFocus);
    list.setVerticalScrollMode(qt.qabstractitemview_enums.ScrollMode.ScrollPerPixel);
    page.list = list;
    if (view.kind == .grid) {
        list.setViewMode(qt.qlistview_enums.ViewMode.IconMode);
        list.setResizeMode(qt.qlistview_enums.ResizeMode.Adjust);
        list.setMovement(qt.qlistview_enums.Movement.Static);
        list.setUniformItemSizes(true);
        list.setWordWrap(false);
        list.onResizeEvent(onGridResize);
    } else {
        const delegate = qt.QStyledItemDelegate.new2(list);
        delegate.onPaint(onPaintRow);
        list.setItemDelegate(delegate);
        const size = qt.QSize.new4(24, 24);
        defer size.delete();
        list.setIconSize(size);
    }
    var any_detail = false;
    for (view.items) |item| {
        const entry = qt.QListWidgetItem.new5(list);
        entry.setText(item.title);
        if (item.subtitle.len > 0) entry.setToolTip(item.subtitle);
        if (view.kind == .grid) entry.setTextAlignment(qt.qnamespace_enums.AlignmentFlag.AlignHCenter | qt.qnamespace_enums.AlignmentFlag.AlignTop);
        if (itemIcon(item)) |icon| {
            defer icon.delete();
            entry.setIcon(icon);
        }
        if (view.kind == .list) {
            const height = qt.QSize.new4(0, 40);
            defer height.delete();
            entry.setSizeHint(height);
        }
        any_detail = any_detail or item.detail != null;
    }
    row.addWidget3(list, 2, 0);
    if (view.kind == .list and any_detail) {
        const browser = markdownBrowser(page.root);
        row.addWidget3(browser, 3, 0);
        page.markdown = browser;
    }
    list.onCurrentRowChanged(onRowChanged);
    list.onItemClicked(onItemClicked);
    list.onItemDoubleClicked(onItemActivated);
}

fn itemIcon(item: plugins.views.Item) ?qt.QIcon {
    if (item.glyph.len > 0) return glyphIcon(item.glyph);
    if (item.color.len > 0) {
        const color = qt.QColor.new8(item.color);
        defer color.delete();
        if (color.isValid()) return swatchIcon(color);
    }
    if (item.icon.len == 0) return null;
    const icon = icon_loader.load(item.icon);
    if (!icon.isNull()) return icon;
    icon.delete();
    return null;
}

const pixmap_size = 96;

fn transparentPixmap() qt.QPixmap {
    const pixmap = qt.QPixmap.new2(pixmap_size, pixmap_size);
    const clear_color = qt.QColor.new15(0, 0, 0, 0);
    defer clear_color.delete();
    pixmap.fill1(clear_color);
    return pixmap;
}

/// An emoji or symbol drawn into an icon, so it scales with the grid like other icons.
fn glyphIcon(glyph: []const u8) qt.QIcon {
    const pixmap = transparentPixmap();
    defer pixmap.delete();
    {
        const painter = qt.QPainter.new();
        defer painter.delete();
        _ = painter.begin(pixmap);
        defer _ = painter.end();
        painter.setRenderHint(qt.qpainter_enums.RenderHint.TextAntialiasing);
        const font = qt.QFont.new();
        defer font.delete();
        font.setPixelSize(pixmap_size * 3 / 4);
        painter.setFont(font);
        const rect = qt.QRect.new6(0, 0, pixmap_size, pixmap_size);
        defer rect.delete();
        painter.drawText6(rect, qt.qnamespace_enums.AlignmentFlag.AlignCenter, glyph);
    }
    return untinted(pixmap);
}

fn swatchIcon(color: qt.QColor) qt.QIcon {
    const pixmap = transparentPixmap();
    defer pixmap.delete();
    {
        const painter = qt.QPainter.new();
        defer painter.delete();
        _ = painter.begin(pixmap);
        defer _ = painter.end();
        painter.setRenderHint(qt.qpainter_enums.RenderHint.Antialiasing);
        painter.setPen3(qt.qnamespace_enums.PenStyle.NoPen);
        const brush = qt.QBrush.new3(color);
        defer brush.delete();
        painter.setBrush(brush);
        const inset = pixmap_size / 10;
        painter.drawRoundedRect2(inset, inset, pixmap_size - 2 * inset, pixmap_size - 2 * inset, 14, 14);
    }
    return untinted(pixmap);
}

/// An icon that looks the same selected, where Qt would tint it with the highlight color.
fn untinted(pixmap: qt.QPixmap) qt.QIcon {
    const icon = qt.QIcon.new();
    icon.addPixmap2(pixmap, qt.qicon_enums.Mode.Normal);
    icon.addPixmap2(pixmap, qt.qicon_enums.Mode.Selected);
    return icon;
}

/// Paints a list row as usual, then its subtitle in the muted text color, right-aligned.
fn onPaintRow(delegate: qt.QStyledItemDelegate, painter: qt.QPainter, option: qt.QStyleOptionViewItem, index: qt.QModelIndex) callconv(.c) void {
    delegate.superPaint(painter, option, index);
    const page = top() orelse return;
    const row = index.row();
    if (row < 0 or row >= page.view.items.len) return;
    const subtitle = page.view.items[@intCast(row)].subtitle;
    if (subtitle.len == 0) return;
    const rect = option.rect();
    defer rect.delete();
    painter.save();
    defer painter.restore();
    const color = option.palette().color2(qt.qpalette_enums.ColorRole.PlaceholderText);
    painter.setPen(color);
    const width = @divTrunc(rect.width(), 2);
    painter.drawText7(rect.x() + rect.width() - width - 12, rect.y(), width, rect.height(), qt.qnamespace_enums.AlignmentFlag.AlignRight | qt.qnamespace_enums.AlignmentFlag.AlignVCenter, subtitle);
}

fn onGridResize(list: qt.QListWidget, event: qt.QResizeEvent) callconv(.c) void {
    list.superResizeEvent(event);
    const page = top() orelse return;
    if (page.list == null or page.list.?.ptr != list.ptr) return;
    const columns: i32 = page.view.columns;
    // Leave room for rounding and a scroll bar that may appear, so every column fits.
    const width = list.viewport().width() - 16;
    const cell = @max(@divTrunc(width, columns), 48);
    const grid = qt.QSize.new4(cell, cell + 4);
    defer grid.delete();
    list.setGridSize(grid);
    const icon = @max(cell - 36, 24);
    const icon_size = qt.QSize.new4(icon, icon);
    defer icon_size.delete();
    list.setIconSize(icon_size);
}

fn onRowChanged(list: qt.QListWidget, row: i32) callconv(.c) void {
    const page = top() orelse return;
    if (page.list == null or page.list.?.ptr != list.ptr) return;
    const browser = page.markdown orelse return;
    if (row < 0 or row >= page.view.items.len) {
        browser.setMarkdown("");
        return;
    }
    browser.setMarkdown(page.view.items[@intCast(row)].detail orelse "");
}

fn onItemClicked(list: qt.QListWidget, item: qt.QListWidgetItem) callconv(.c) void {
    list.setCurrentItem(item);
}

fn onItemActivated(list: qt.QListWidget, item: qt.QListWidgetItem) callconv(.c) void {
    list.setCurrentItem(item);
    enter();
}

fn buildForm(page: *Page) void {
    const view = page.view;
    const outer = qt.QVBoxLayout.new(page.root);
    outer.setContentsMargins(0, 0, 0, 0);
    const scroll = qt.QScrollArea.new(page.root);
    scroll.setObjectName("pluginForm");
    scroll.setWidgetResizable(true);
    scroll.setFrameShape(qt.qframe_enums.Shape.NoFrame);
    const body = qt.QWidget.new(scroll);
    body.setObjectName("pluginFormBody");
    const form = qt.QFormLayout.new(body);
    form.setContentsMargins(16, 12, 16, 12);
    form.setVerticalSpacing(10);
    form.setFieldGrowthPolicy(qt.qformlayout_enums.FieldGrowthPolicy.AllNonFixedFieldsGrow);
    const inputs = a.alloc(Input, view.fields.len) catch return;
    for (view.fields, 0..) |field, i| {
        if (i >= inputs.len) break;
        inputs[i] = switch (field.kind) {
            .text, .password => blk: {
                const edit = qt.QLineEdit.new(body);
                edit.setText(field.value);
                edit.setPlaceholderText(field.placeholder);
                if (field.kind == .password) edit.setEchoMode(qt.qlineedit_enums.EchoMode.Password);
                break :blk .{ .line = edit };
            },
            .textarea => blk: {
                const edit = qt.QPlainTextEdit.new(body);
                edit.setPlainText(field.value);
                edit.setPlaceholderText(field.placeholder);
                edit.setTabChangesFocus(true);
                edit.setMinimumHeight(90);
                break :blk .{ .text = edit };
            },
            .checkbox => blk: {
                const box = qt.QCheckBox.new4(if (field.placeholder.len > 0) field.placeholder else "", body);
                box.setChecked(field.checked);
                break :blk .{ .check = box };
            },
            .dropdown => blk: {
                const combo = qt.QComboBox.new(body);
                for (field.options, 0..) |option, j| {
                    combo.addItem(option.title);
                    if (std.mem.eql(u8, option.value, field.value)) combo.setCurrentIndex(@intCast(j));
                }
                break :blk .{ .combo = combo };
            },
        };
        var label_buf: [300]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ if (field.label.len > 0) field.label else field.id, if (field.required) " *" else "" }) catch field.label;
        form.addRow3(label, inputs[i].widget());
    }
    page.inputs = inputs;
    const hint = qt.QLabel.new5(view.submit_title, body);
    hint.setObjectName("pluginFormHint");
    {
        var buf: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "Ctrl+Enter: {s}", .{view.submit_title}) catch view.submit_title;
        hint.setText(text);
    }
    form.addRow5(hint);
    scroll.setWidget(body);
    outer.addWidget(scroll);
}

fn visibleRows(page: *const Page, list: qt.QListWidget) usize {
    _ = page;
    var count: usize = 0;
    var i: i32 = 0;
    while (i < list.count()) : (i += 1) {
        if (!list.item(i).isHidden()) count += 1;
    }
    return count;
}

fn selectFirstVisible(page: *Page, list: qt.QListWidget) void {
    _ = page;
    var i: i32 = 0;
    while (i < list.count()) : (i += 1) {
        if (!list.item(i).isHidden()) {
            list.setCurrentRow(i);
            return;
        }
    }
    list.setCurrentRow(-1);
}

/// The search bar's text changed while a view is open.
pub fn filter(text: []const u8) void {
    const h = host orelse return;
    const page = top() orelse return;
    const view = page.view;
    if (view.kind != .list and view.kind != .grid) return;
    if (view.has_search) {
        const pm = h.manager.* orelse return;
        pm.viewEvent(view, .{ .search = text });
        finishEvent();
        return;
    }
    filterItems(page, text);
}

fn filterItems(page: *Page, text: []const u8) void {
    const list = page.list orelse return;
    for (page.view.items, 0..) |item, i| {
        list.item(@intCast(i)).setHidden(!View.itemMatches(item, text));
    }
    selectFirstVisible(page, list);
}

fn finishEvent() void {
    if (apply()) @import("animation.zig").animateFadeOutAndClose();
}

/// Moves the selection, or the focus between form fields.
pub fn navigate(delta: i32) void {
    const page = top() orelse return;
    switch (page.view.kind) {
        .list, .grid => {
            const list = page.list orelse return;
            const step: i32 = if (page.view.kind == .grid) delta * page.view.columns else delta;
            moveSelection(list, step);
        },
        .detail => {
            const browser = page.markdown orelse return;
            const bar = browser.verticalScrollBar();
            bar.setValue(bar.value() + delta * 40);
        },
        .form => {
            const focused = focusedInput(page);
            if (focused) |i| switch (page.inputs[i]) {
                .combo => |combo| {
                    const next = std.math.clamp(combo.currentIndex() + std.math.sign(delta), 0, combo.count() - 1);
                    combo.setCurrentIndex(next);
                    return;
                },
                .text => |edit| {
                    edit.moveCursor(if (delta < 0) qt.qtextcursor_enums.MoveOperation.Up else qt.qtextcursor_enums.MoveOperation.Down);
                    return;
                },
                else => {},
            };
            focusField(page, delta);
        },
    }
}

/// Left and right in a grid move one tile. False when the key isn't for the view.
pub fn navigateSideways(delta: i32) bool {
    const page = top() orelse return false;
    if (page.view.kind != .grid) return false;
    moveSelection(page.list orelse return false, delta);
    return true;
}

fn moveSelection(list: qt.QListWidget, step: i32) void {
    const count = list.count();
    if (count == 0) return;
    var row = list.currentRow();
    var moved: i32 = 0;
    const direction: i32 = if (step < 0) -1 else 1;
    var target = row;
    while (moved < @as(i32, @intCast(@abs(step)))) {
        row += direction;
        if (row < 0 or row >= count) break;
        if (list.item(row).isHidden()) continue;
        target = row;
        moved += 1;
    }
    if (target < 0) {
        var i: i32 = 0;
        while (i < count) : (i += 1) if (!list.item(i).isHidden()) {
            target = i;
            break;
        };
    }
    if (target >= 0) {
        list.setCurrentRow(target);
        list.scrollToItem(list.item(target));
    }
}

fn focusedInput(page: *const Page) ?usize {
    for (page.inputs, 0..) |item, i| if (item.widget().hasFocus()) return i;
    return null;
}

/// Tab and Shift+Tab in a form. False outside forms.
pub fn focusField(page_opt: ?*Page, delta: i32) void {
    const page = page_opt orelse return;
    if (page.inputs.len == 0) return;
    const current: i32 = if (focusedInput(page)) |i| @intCast(i) else -1;
    const count: i32 = @intCast(page.inputs.len);
    const next = @mod(current + delta, count);
    page.inputs[@intCast(next)].widget().setFocus();
}

pub fn tab(delta: i32) bool {
    const page = top() orelse return false;
    if (page.view.kind != .form) return true;
    focusField(page, delta);
    return true;
}

fn selectedItem(page: *const Page) ?usize {
    const list = page.list orelse return null;
    const row = list.currentRow();
    if (row < 0 or row >= page.view.items.len or list.item(row).isHidden()) return null;
    return @intCast(row);
}

/// Enter: selects the item, or submits the form (a new line in a text area).
pub fn enter() void {
    const h = host orelse return;
    const pm = h.manager.* orelse return;
    const page = top() orelse return;
    switch (page.view.kind) {
        .list, .grid => {
            const item = selectedItem(page) orelse return;
            const entry = page.view.items[item];
            if (!entry.selectable and entry.actions.len == 0) return;
            pm.viewEvent(page.view, .{ .select = item });
            finishEvent();
        },
        .detail => {
            if (page.view.actions.len == 0) return;
            pm.viewEvent(page.view, .{ .action = 0 });
            finishEvent();
        },
        .form => {
            if (focusedInput(page)) |i| if (page.inputs[i] == .text) {
                page.inputs[i].text.insertPlainText("\n");
                return;
            };
            submit();
        },
    }
}

/// Ctrl+Enter: submits a form, or acts like Enter.
pub fn submit() void {
    const h = host orelse return;
    const pm = h.manager.* orelse return;
    const page = top() orelse return;
    if (page.view.kind != .form) return enter();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const values = scratch.alloc(plugins.views.FieldValue, page.inputs.len) catch return;
    for (page.view.fields[0..page.inputs.len], page.inputs, values) |field, input, *value| {
        value.* = .{ .id = field.id };
        switch (input) {
            .line => |edit| value.text = edit.text(scratch),
            .text => |edit| value.text = edit.toPlainText(scratch),
            .check => |box| {
                value.is_bool = true;
                value.checked = box.isChecked();
            },
            .combo => |combo| {
                const index = combo.currentIndex();
                value.text = if (index >= 0 and index < field.options.len) field.options[@intCast(index)].value else "";
            },
        }
        if (field.required and !value.is_bool and std.mem.trim(u8, value.text, " \t\r\n").len == 0) {
            const message = std.fmt.allocPrint(scratch, "{s} is required", .{if (field.label.len > 0) field.label else field.id}) catch "A required field is empty";
            showToast(message, .failure);
            input.widget().setFocus();
            return;
        }
    }
    pm.viewEvent(page.view, .{ .submit = values });
    finishEvent();
}

/// Esc: back one view. False when no view is open.
pub fn back() bool {
    if (!active()) return false;
    pop();
    return true;
}

const ActionChoice = union(enum) { item: usize, view: usize };

/// Runs the nth action (Ctrl+1 … Ctrl+0): the selected item's first, then the view's.
pub fn runAction(n: usize) void {
    const page = top() orelse return;
    const choice = actionAt(page, n) orelse return;
    runChoice(page, choice);
}

fn actionAt(page: *const Page, n: usize) ?ActionChoice {
    var index = n;
    if (selectedItem(page)) |item| {
        const own = page.view.items[item].actions.len;
        if (index < own) return .{ .item = index };
        index -= own;
    }
    if (index < page.view.actions.len) return .{ .view = index };
    return null;
}

fn runChoice(page: *Page, choice: ActionChoice) void {
    const h = host orelse return;
    const pm = h.manager.* orelse return;
    switch (choice) {
        .item => |action| pm.viewEvent(page.view, .{ .item_action = .{ .item = selectedItem(page) orelse return, .action = action } }),
        .view => |action| pm.viewEvent(page.view, .{ .action = action }),
    }
    finishEvent();
}

/// Ctrl+K: a menu of the selected item's actions and the view's.
pub fn showActions() void {
    const h = host orelse return;
    const page = top() orelse return;
    const menu = qt.QMenu.new(h.window);
    defer menu.delete();
    menu.setObjectName("pluginActions");
    var entries: std.ArrayList(struct { action: qt.QAction, choice: ActionChoice }) = .empty;
    defer entries.deinit(a);
    var shortcut: usize = 0;
    const item_actions: []const plugins.views.Action = if (selectedItem(page)) |item| page.view.items[item].actions else &.{};
    for (item_actions, 0..) |action, i| {
        const added = addMenuAction(menu, action, shortcut);
        shortcut += 1;
        entries.append(a, .{ .action = added, .choice = .{ .item = i } }) catch return;
    }
    if (item_actions.len > 0 and page.view.actions.len > 0) _ = menu.addSeparator();
    for (page.view.actions, 0..) |action, i| {
        const added = addMenuAction(menu, action, shortcut);
        shortcut += 1;
        entries.append(a, .{ .action = added, .choice = .{ .view = i } }) catch return;
    }
    if (entries.items.len == 0) {
        showToast("No actions here", .info);
        return;
    }
    const corner = qt.QPoint.new4(h.window.width() - 260, h.window.height() - 60 - @as(i32, @intCast(entries.items.len)) * 28);
    defer corner.delete();
    const global = h.window.mapToGlobal2(corner);
    defer global.delete();
    const chosen = menu.exec2(global);
    if (chosen.ptr == null) return;
    for (entries.items) |entry| if (entry.action.ptr == chosen.ptr) {
        runChoice(page, entry.choice);
        return;
    };
}

fn addMenuAction(menu: qt.QMenu, action: plugins.views.Action, position: usize) qt.QAction {
    var buf: [300]u8 = undefined;
    const label = if (position < 10)
        std.fmt.bufPrint(&buf, "{s}\tCtrl+{d}", .{ action.title, (position + 1) % 10 }) catch action.title
    else
        action.title;
    if (action.icon.len > 0) {
        const icon = icon_loader.load(action.icon);
        defer icon.delete();
        if (!icon.isNull()) return menu.addAction3(icon, label);
    }
    return menu.addAction2(label);
}

/// A short message over the bottom of the window.
pub fn showToast(text: []const u8, style: plugins.views.Toast) void {
    const h = host orelse return;
    if (toast_label == null) {
        const label = qt.QLabel.new(h.window);
        label.setTextFormat(qt.qnamespace_enums.TextFormat.PlainText);
        label.setAlignment(qt.qnamespace_enums.AlignmentFlag.AlignCenter);
        label.setAttribute2(qt.qnamespace_enums.WidgetAttribute.WA_TransparentForMouseEvents, true);
        toast_label = label;
        const timer = qt.QTimer.new();
        timer.setSingleShot(true);
        timer.onTimeout(onToastTimeout);
        toast_timer = timer;
    }
    const label = toast_label.?;
    label.setObjectName(switch (style) {
        .info => "toastInfo",
        .success => "toastSuccess",
        .failure => "toastFailure",
    });
    // A new object name only restyles after the style is applied again.
    label.style().unpolish(label);
    label.style().polish(label);
    label.setText(text);
    label.adjustSize();
    const width = @min(label.width() + 32, h.window.width() - 40);
    label.setGeometry(@divTrunc(h.window.width() - width, 2), h.window.height() - 104, width, 34);
    label.raise();
    label.show();
    toast_timer.?.start(2600);
}

fn onToastTimeout(_: qt.QTimer) callconv(.c) void {
    if (toast_label) |label| label.hide();
}

test "views stay closed until a plugin opens one" {
    try std.testing.expect(!active());
    try std.testing.expect(!back());
}

/// Fills in a text field of the open form; for tests.
pub fn setFieldText(index: usize, text: []const u8) void {
    const page = top() orelse return;
    if (index >= page.inputs.len) return;
    switch (page.inputs[index]) {
        .line => |edit| edit.setText(text),
        .text => |edit| edit.setPlainText(text),
        else => {},
    }
}
