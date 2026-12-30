/// Turns off normal tab navigation.  Use for things where tab should go to the
/// group as a whole, but within the group focus moves via key up/left/down/right.
///
/// Widgets inside the group are ordered by their Options.tab_index.
///
/// FocusGroupWidget does no layout.
const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Rect = dvui.Rect;
const RectScale = dvui.RectScale;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;

const FocusGroupWidget = @This();

init_opts: InitOptions,
wd: WidgetData,
child_rect_union: ?Rect = null,

last_focus: dvui.Id,

remember_focus: ?dvui.Id,
/// The widget Tab enters the group at, set by `enterAt`.
enter_at: ?dvui.Id = null,
tab_index_prev: []dvui.TabIndex,
tab_index: std.ArrayList(dvui.TabIndex) = .empty,
tab_index_group: dvui.Id,

pub const InitOptions = struct {
    /// If true wrap focus around the first/last.  If false, focus stops at
    /// first/last.
    wrap: bool = false,
    /// If horizontal, left/right moves focus.  If vertical, up/down.  If null,
    /// up/down/left/right are used with tabIndexDirection for directional
    /// focus movement.
    nav_key_dir: ?dvui.enums.Direction = null,
    /// If not null, set by `deinit` to the widget an arrow key without Ctrl
    /// moved the focus to in this frame, and to null where none did.  A group
    /// of choices, as radio buttons, selects the choice it names, so that the
    /// selection follows the arrows and Ctrl with an arrow moves the focus
    /// alone.
    arrowed_out: ?*?dvui.Id = null,
};

pub fn init(self: *FocusGroupWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    const id = dvui.parentGet().extendId(src, opts.idExtra());
    const rect: Rect = dvui.dataGet(null, id, "_rect", Rect) orelse .{};
    const defaults = Options{ .name = "Focus Group", .rect = rect, .expand = if (rect.empty()) .both else .none };
    self.* = .{
        .init_opts = init_opts,
        .wd = WidgetData.init(src, .{}, defaults.override(opts)),
        .last_focus = dvui.lastFocusedIdInFrame(),
        .tab_index_prev = dvui.dataGetSlice(null, id, "_tab_prev", []dvui.TabIndex) orelse &.{},
        .remember_focus = dvui.dataGet(null, id, "_remember_focus", dvui.Id) orelse null,
        .tab_index_group = dvui.TabIndexGroup.current,
    };
    if (init_opts.arrowed_out) |out| out.* = null;
    dvui.parentSet(self.widget());
    self.data().register();

    // only register ourselves if there is no focus group already registered
    const cw = dvui.currentWindow();
    if (cw.subwindows.get(dvui.subwindowCurrentId())) |sw| {
        if (sw.focus_group == null) {

            // put ourselves in the tab index so the whole focus group can be focused by tab
            // but only if we contain focusable widgets
            // null rect so we aren't hit by tabIndexDirection
            if (self.tab_index_prev.len > 0)
                dvui.tabIndexSet(self.data().id, self.data().options.tab_index, null);

            if (self.data().id == dvui.focusedWidgetId()) {
                // if we got focused, focus our remembered focus or first id
                if (self.remember_focus) |focused_id| {
                    // focused_id could be us - floating menus do this so the
                    // first arrow down selects the first menu item
                    dvui.focusWidget(focused_id, null, null);
                } else {
                    self.focusNext(null);
                }
            }

            sw.focus_group = self;
            //std.debug.print("subwindow {x} focus group {x}\n", .{ sw.id.asU64(), self.data().id.asU64() });
        } else {
            //dvui.log.debug("Focus group {x} inactive because nested inside focus group {x}", .{ self.data().id, sw.focus_group.?.data().id });
        }
    }
}

/// Tab enters the group at the widget `id` in the next frames, as radio
/// buttons are entered at the one selected, in place of the widget that had
/// the focus last, or the first.  Called each frame before `deinit`, as once
/// the widget is drawn and its id known; a frame with no call enters at the
/// widget that had the focus last.
pub fn enterAt(self: *FocusGroupWidget, id: dvui.Id) void {
    self.enter_at = id;
}

pub fn focusNext(self: *FocusGroupWidget, event_num: ?u16) void {
    dvui.tabIndexNextEx(event_num, self.tab_index_prev, self.tab_index_group, true);
}

pub fn focusPrev(self: *FocusGroupWidget, event_num: ?u16) void {
    dvui.tabIndexPrevEx(event_num, self.tab_index_prev, self.tab_index_group, true);
}

pub fn widget(self: *FocusGroupWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *FocusGroupWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *FocusGroupWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    const ret = self.data().parent.rectFor(id, min_size, e, g);
    if (self.child_rect_union) |u| {
        self.child_rect_union = u.unionWith(ret);
    } else {
        self.child_rect_union = ret;
    }
    return ret;
}

pub fn screenRectScale(self: *FocusGroupWidget, rect: Rect) RectScale {
    return self.data().parent.screenRectScale(rect);
}

pub fn minSizeForChild(self: *FocusGroupWidget, s: Size) void {
    self.data().parent.minSizeForChild(s);
}

pub fn deinit(self: *FocusGroupWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;

    const cw = dvui.currentWindow();

    // only deregister ourselves if we were the one registered
    // also do unhandled arrow events
    if (cw.subwindows.get(dvui.subwindowCurrentId())) |sw| {
        if (sw.focus_group == self) {
            sw.focus_group = null;
            //std.debug.print("subwindow {x} focus group null\n", .{sw.id.asU64()});

            var focus_id = dvui.lastFocusedIdInFrameSince(self.last_focus);
            if (self.enter_at orelse focus_id) |fid| dvui.dataSet(null, self.data().id, "_remember_focus", fid);
            const evts = dvui.events();
            for (evts) |*e| {
                if (!dvui.eventMatch(e, .{ .id = self.data().id, .focus_id = focus_id, .r = self.data().borderRectScale().r }))
                    continue;

                switch (e.evt) {
                    .key => |ke| {
                        if (ke.action != .down and ke.action != .repeat)
                            continue;

                        const from = dvui.focusedWidgetId();
                        defer if (self.init_opts.arrowed_out) |out| {
                            const to = dvui.focusedWidgetId();
                            if (e.handled and to != null and to != from and !ke.mod.control()) out.* = to;
                        };

                        if (self.init_opts.nav_key_dir) |key_dir| {
                            if ((ke.code == .up and key_dir != .horizontal) or (ke.code == .left and key_dir != .vertical)) {
                                e.handle(@src(), self.data());
                                self.focusPrev(e.num);
                                if (dvui.focusedWidgetId() == null) {
                                    if (self.init_opts.wrap) {
                                        // wrap around
                                        self.focusPrev(e.num);
                                    } else {
                                        // go back to where we were
                                        self.focusNext(e.num);
                                    }
                                }
                                focus_id = dvui.focusedWidgetId();
                            } else if ((ke.code == .down and key_dir != .horizontal) or (ke.code == .right and key_dir != .vertical)) {
                                e.handle(@src(), self.data());
                                self.focusNext(e.num);
                                if (dvui.focusedWidgetId() == null) {
                                    if (self.init_opts.wrap) {
                                        // wrap around
                                        self.focusNext(e.num);
                                    } else {
                                        // go back to where we were
                                        self.focusPrev(e.num);
                                    }
                                }
                                focus_id = dvui.focusedWidgetId();
                            }
                        } else {
                            if (ke.code == .up) {
                                e.handle(@src(), self.data());
                                dvui.tabIndexDirectionEx(std.math.pi * 1.5, e.num, self.tab_index_prev);
                                focus_id = dvui.focusedWidgetId();
                                continue;
                            }

                            if (ke.code == .down) {
                                e.handle(@src(), self.data());
                                dvui.tabIndexDirectionEx(std.math.pi * 0.5, e.num, self.tab_index_prev);
                                focus_id = dvui.focusedWidgetId();
                                continue;
                            }

                            if (ke.code == .left) {
                                e.handle(@src(), self.data());
                                dvui.tabIndexDirectionEx(std.math.pi, e.num, self.tab_index_prev);
                                focus_id = dvui.focusedWidgetId();
                                continue;
                            }

                            if (ke.code == .right) {
                                e.handle(@src(), self.data());
                                dvui.tabIndexDirectionEx(0.0, e.num, self.tab_index_prev);
                                focus_id = dvui.focusedWidgetId();
                                continue;
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }

    dvui.dataSetSlice(null, self.data().id, "_tab_prev", self.tab_index.items);
    self.tab_index.deinit(cw.arena());

    if (self.child_rect_union) |u| {
        dvui.dataSet(null, self.data().id, "_rect", u);
    }
    dvui.parentReset(self.data().id, self.data().parent);
}

test {
    @import("std").testing.refAllDecls(@This());
}

/// A radio button before a group of three, "a", "b" and "c", the one `selected` on, which
/// selects the one an arrow without Ctrl moves the focus to; Tab enters it at the one
/// selected where `entered` is true.
const TestRadios = struct {
    var selected: usize = 2;
    var entered = true;
    var arrowed: usize = 0;

    fn frame() !dvui.App.Result {
        var col = dvui.box(@src(), .{}, .{});
        defer col.deinit();
        _ = dvui.radio(@src(), false, "before", .{ .tag = "before" });
        var to: ?dvui.Id = null;
        var group = dvui.radioGroup(@src(), .{ .nav_key_dir = .vertical, .arrowed_out = &to }, .{});
        var ids: [3]dvui.Id = undefined;
        for ([_][]const u8{ "a", "b", "c" }, 0..) |tag, k| {
            var wd: WidgetData = undefined;
            if (dvui.radio(@src(), selected == k, tag, .{ .id_extra = k, .tag = tag, .data_out = &wd })) selected = k;
            ids[k] = wd.id;
        }
        if (entered) group.enterAt(ids[selected]);
        group.deinit();
        if (to) |id| for (ids, 0..) |each, k| if (each == id) {
            selected = k;
            arrowed += 1;
        };
        return .ok;
    }

    fn start(at: usize, enter: bool) !void {
        selected = at;
        entered = enter;
        arrowed = 0;
        try dvui.testing.settle(frame);
        try dvui.testing.moveTo("before");
        try dvui.testing.click(.left);
        try dvui.testing.settle(frame);
    }

    fn key(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }
};

test "Tab enters a group at the widget enterAt names, and at the first without it" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    try TestRadios.start(1, false);
    try TestRadios.key(.tab, .none);
    try dvui.testing.expectFocused("a");

    try TestRadios.start(2, true);
    try TestRadios.key(.tab, .none);
    try dvui.testing.expectFocused("c");
    try TestRadios.key(.tab, .lshift);
    try dvui.testing.expectFocused("before");

    // The focus left at "b" by Ctrl, Tab comes back to the one selected.
    try TestRadios.key(.tab, .none);
    try TestRadios.key(.up, .lcontrol);
    try dvui.testing.expectFocused("b");
    try TestRadios.key(.tab, .lshift);
    try TestRadios.key(.tab, .none);
    try dvui.testing.expectFocused("c");
}

test "an arrow without Ctrl is said to have moved the focus, with Ctrl and at an end it is not" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    try TestRadios.start(2, true);
    try TestRadios.key(.tab, .none);
    try TestRadios.key(.up, .none);
    try dvui.testing.expectFocused("b");
    try std.testing.expectEqual(1, TestRadios.selected);
    try std.testing.expectEqual(1, TestRadios.arrowed);

    try TestRadios.key(.up, .lcontrol);
    try dvui.testing.expectFocused("a");
    try std.testing.expectEqual(1, TestRadios.selected);

    // No wrap: Up at the first leaves the focus there, and nothing is said.
    try TestRadios.key(.up, .none);
    try dvui.testing.expectFocused("a");
    try std.testing.expectEqual(1, TestRadios.arrowed);

    try TestRadios.key(.down, .none);
    try dvui.testing.expectFocused("b");
    try std.testing.expectEqual(1, TestRadios.selected);
    try std.testing.expectEqual(2, TestRadios.arrowed);
}
