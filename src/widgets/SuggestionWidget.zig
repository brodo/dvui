pub const SuggestionWidget = @This();

/// Is for the floating menu widget that might open
options: Options,
init_options: InitOptions,

subwindow_id: dvui.Id,
menu: MenuWidget,
drop: ?*FloatingMenuWidget = null,
drop_mi: ?MenuItemWidget = null,
drop_mi_index: usize = 0,
selected_index: usize = 0, // 0 indexed
activate_selected: bool = false,

pub var defaults: Options = .{
    .role = .suggestion,
    .name = "Suggestions",
};

pub const InitOptions = struct {
    rs: RectScale,
    text_entry_id: dvui.Id,
};

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *SuggestionWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    self.* = .{
        .subwindow_id = dvui.subwindowCurrentId(),
        .options = defaults.override(opts),
        .init_options = init_opts,
        // SAFETY: Set bellow
        .selected_index = undefined,
        // SAFETY: Set bellow
        .menu = undefined,
    };
    self.menu.init(src, .{ .dir = .horizontal }, .{ .role = .none, .rect = .{}, .id_extra = self.options.idExtra(), .name = "Suggestions Menu" });
    self.selected_index = dvui.dataGet(null, self.menu.data().id, "_selected", usize) orelse 0;
}

// Use this to see if dropped will return true without installing the
// floatingMenu which changes the current subwindow
pub fn willOpen(self: *SuggestionWidget) bool {
    return self.menu.submenus_activated;
}

pub fn open(self: *SuggestionWidget) void {
    self.menu.submenus_activated = true;
}

pub fn close(self: *SuggestionWidget) void {
    self.menu.close(); // focuses the originating subwindow
}

pub fn dropped(self: *SuggestionWidget) bool {
    if (self.drop != null) {
        // protect against calling this multiple times
        return true;
    }

    if (self.menu.submenus_activated) {
        // stay_above_parent true means touch editing handles will go above these suggestions
        self.drop = dvui.floatingMenu(@src(), .{ .stay_above_parent = true, .from = self.init_options.rs.r.toNatural() }, self.options);
        if (dvui.firstFrame(self.drop.?.data().id)) {
            // don't take focus away from text_entry when showing the suggestions
            dvui.focusWidget(self.init_options.text_entry_id, null, null);
        }
    }

    if (self.drop != null) {
        return true;
    }

    return false;
}

pub fn addChoiceLabel(self: *SuggestionWidget, label_str: []const u8) bool {
    var mi = self.addChoice();

    dvui.labelNoFmt(@src(), label_str, .{}, .{});

    var ret: bool = false;
    if (mi.activeRect()) |_| {
        self.close();
        ret = true;
    }

    mi.deinit();

    return ret;
}

pub fn addChoice(self: *SuggestionWidget) *MenuItemWidget {
    return self.addChoiceOptions(.{}, .{});
}

/// A choice as `addChoice` adds it, with the item's options: `item_opts`, of
/// which `highlight_only` is always set, as the text entry keeps the focus,
/// and `opts`, which override the item's own, as a `tag` or an `id_extra`.
pub fn addChoiceOptions(self: *SuggestionWidget, item_opts: MenuItemWidget.InitOptions, opts: Options) *MenuItemWidget {
    var init_opts = item_opts;
    init_opts.highlight_only = true;
    self.drop_mi = @as(MenuItemWidget, undefined); // Must be a non-null value for the `.?` bellow
    self.drop_mi.?.init(@src(), init_opts, (Options{
        .role = .list_item,
        .label = .{ .label_widget = .next },
        .id_extra = self.drop_mi_index,
        .expand = .horizontal,
        .padding = .{},
    }).override(opts));
    self.drop_mi.?.processEvents();
    if (self.drop_mi.?.data().id == dvui.focusedWidgetId()) {
        self.selected_index = self.drop_mi_index;

        // keep text entry subwindow focused, helps in touch environments so
        // the textEntry will keep requesting text input during a finger
        // press/release
        dvui.focusSubwindow(self.subwindow_id, null);
    }
    if (self.selected_index == self.drop_mi_index) {
        if (self.activate_selected) {
            self.drop_mi.?.activated = true;
            self.drop_mi.?.show_active = true;
        } else {
            self.drop_mi.?.highlight = true;
        }
    }
    self.drop_mi.?.drawBackground();

    self.drop_mi_index += 1;

    return &self.drop_mi.?;
}

pub fn deinit(self: *SuggestionWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (self.selected_index > (self.drop_mi_index -| 1)) {
        self.selected_index = self.drop_mi_index -| 1;
        dvui.refresh(null, @src(), self.menu.data().id);
    }
    dvui.dataSet(null, self.menu.data().id, "_selected", self.selected_index);
    if (self.drop != null) {
        self.drop.?.deinit();
        self.drop = null;
    }
    self.menu.deinit();
}

const Options = dvui.Options;
const RectScale = dvui.RectScale;

const MenuWidget = dvui.MenuWidget;
const MenuItemWidget = dvui.MenuItemWidget;
const FloatingMenuWidget = dvui.FloatingMenuWidget;

const std = @import("std");
const dvui = @import("../dvui.zig");

test {
    @import("std").testing.refAllDecls(@This());
}

const TestKeys = struct {
    const entries: []const []const u8 = &.{ "one", "two" };
    /// The presses of Escape no widget handled.
    var escapes: usize = 0;

    fn frame() !dvui.App.Result {
        _ = dvui.button(@src(), "before", .{}, .{ .tag = "before" });
        var te: dvui.TextEntryWidget = undefined;
        te.init(@src(), .{}, .{ .tag = "te" });
        const sug = dvui.suggestion(&te, .{ .open_on_focus = false, .open_on_text_change = false });
        te.draw();
        if (sug.dropped()) {
            for (entries, 0..) |entry, i| {
                var buf: [16]u8 = undefined;
                const tag = std.fmt.bufPrint(&buf, "item.{d}", .{i}) catch unreachable;
                const mi = sug.addChoiceOptions(.{}, .{ .tag = tag });
                dvui.labelNoFmt(@src(), entry, .{}, .{});
                mi.deinit();
            }
        }
        sug.deinit();
        te.deinit();
        _ = dvui.button(@src(), "after", .{}, .{ .tag = "after" });
        for (dvui.events()) |*e| {
            if (e.handled or e.evt != .key) continue;
            if (e.evt.key.code == .escape and e.evt.key.action == .down) escapes += 1;
        }
        return .ok;
    }

    fn key(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }

    /// Gives the entry the focus, its list closed.
    fn start() !void {
        escapes = 0;
        try dvui.testing.settle(frame);
        try dvui.testing.moveTo("te");
        try dvui.testing.click(.left);
        try dvui.testing.settle(frame);
        try dvui.testing.expectFocused("te");
        try std.testing.expect(!listOpen());
    }

    fn listOpen() bool {
        return dvui.currentWindow().subwindows.stack.items.len > 1;
    }
};

test "Escape closes an open list, and is left to the window while it is closed" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestKeys.start();

    try TestKeys.key(.escape, .none);
    try std.testing.expectEqual(@as(usize, 1), TestKeys.escapes);

    try TestKeys.key(.down, .none);
    try std.testing.expect(TestKeys.listOpen());
    try TestKeys.key(.escape, .none);
    try std.testing.expect(!TestKeys.listOpen());
    try std.testing.expectEqual(@as(usize, 1), TestKeys.escapes);
    try dvui.testing.expectFocused("te");
}

test "Tab and Shift+Tab close an open list and move the focus as they do with none" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestKeys.start();

    try TestKeys.key(.down, .none);
    try std.testing.expect(TestKeys.listOpen());
    try TestKeys.key(.tab, .none);
    try std.testing.expect(!TestKeys.listOpen());
    try dvui.testing.expectFocused("after");

    try TestKeys.key(.tab, .lshift);
    try dvui.testing.expectFocused("te");
    try TestKeys.key(.down, .none);
    try std.testing.expect(TestKeys.listOpen());
    try TestKeys.key(.tab, .lshift);
    try std.testing.expect(!TestKeys.listOpen());
    try dvui.testing.expectFocused("before");
}

test "the options of a choice reach its item" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestKeys.start();

    try TestKeys.key(.down, .none);
    try std.testing.expect(TestKeys.listOpen());
    try dvui.testing.expectVisible("item.0");
    try dvui.testing.expectVisible("item.1");
}
