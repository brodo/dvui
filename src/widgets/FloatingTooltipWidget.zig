const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Rect = dvui.Rect;
const RectScale = dvui.RectScale;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;

const FloatingTooltipWidget = @This();

// maintain a chain of all the nested FloatingTooltipWidgets
var tooltip_current: ?*FloatingTooltipWidget = null;

fn tooltipSet(tt: ?*FloatingTooltipWidget) ?*FloatingTooltipWidget {
    const ret = tooltip_current;
    tooltip_current = tt;
    return ret;
}

pub var defaults: Options = .{
    .name = "Tooltip",
    .style = .content,
    .corners = .default,
    .border = Rect.all(1),
    .background = true,
};

pub const Position = enum {
    /// Right of active_rect
    horizontal,
    /// Below active_rect
    vertical,
    /// Starts where mouse is but stays there
    sticky,
    /// Use Options.rect as natural coords
    absolute,
};

pub const InitOptions = struct {
    /// Show when mouse enters this physical rect.
    active_rect: Rect.Physical,

    /// How to position tooltip from `active_rect` or mouse.
    position: Position = .horizontal,

    /// True if the user should be able to hover the tooltips content without it disappearing.
    interactive: bool = false,

    /// Delay showing the tooltip for `delay` microseconds. Tooltip will fade in after 80% of `delay`.
    delay: ?i32 = null,

    /// Scale applied on top of `windowNaturalScale` (so 1.0 means natural
    /// scale).  If null, match the scale of the current parent.
    scale: ?f32 = null,

    /// The widget whose focus shows the tooltip too, as Windows and GTK show
    /// a control's tooltip at the keyboard's focus: while the widget has the
    /// focus and the keyboard moved it there, the tooltip shows after
    /// `delay`, placed by `active_rect` (`.sticky` places it below it, as
    /// `.vertical`).  A move of the focus by a click shows it only by the
    /// pointer.  It hides as the focus leaves the widget or a pointer is
    /// pressed, and until the focus leaves and comes back on Escape, Ctrl, any
    /// other key but a modifier pressed while it shows, and as the pointer
    /// begins to show another tooltip.  `dvui.tooltip` tells AccessKit its
    /// text as the widget's description where the widget has none.  Null for
    /// a tooltip the pointer alone shows.
    focus_id: ?dvui.Id = null,
};

parent_tooltip: ?*FloatingTooltipWidget = null,
/// SAFETY: Set by `install`
render_ftb: dvui.RenderFrontToBack = undefined,
wd: WidgetData,
/// SAFETY: Set by `install`
prev_windowInfo: dvui.subwindowCurrentSetReturn = undefined,
prev_scroll: ?*dvui.ScrollContainerWidget = undefined,
/// SAFETY: Set by `install`
prevClip: Rect.Physical = undefined,
scale_val: f32,
/// SAFETY: Set by `install`, so is only valid if `installed` is true
scaler: dvui.ScaleWidget = undefined,
animate: ?dvui.AnimateWidget = null,
options: Options,
init_options: InitOptions,
showing: bool = false,
mouse_good_this_frame: bool = false,
focus_good_this_frame: bool = false,
installed: bool = false,
tt_child_shown: bool = false,

/// FloatingTooltipWidget is a subwindow to show temporary floating tooltips,
/// possibly nested. It doesn't focus itself (as a subwindow).
///
/// Will show when the mouse is in the active rect, and while the keyboard's
/// focus is on the widget `InitOptions.focus_id` names.
///
/// Will stop if the mouse is outside the active rect AND outside
/// FloatingTooltipWidget's rect AND no nested FloatingTooltipWidget is still
/// showing.
///
/// Don't put menus or menuItems in this those depend on focus to work.
/// FloatingMenu is made for that.
///
/// Use FloatingWindowWidget for a floating window that the user can change
/// size, move around, and adjust stacking.
pub fn init(self: *FloatingTooltipWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts_in: Options) void {
    self.* = .{
        .wd = WidgetData.init(src, .{ .subwindow = true }, (Options{ .name = "FloatingTooltip" }).override(.{
            // passing options.rect will stop WidgetData.init from calling
            // rectFor/minSizeForChild which is important because we are outside
            // normal layout
            .rect = opts_in.rect orelse .{},
            // Identity only — the rest of `opts_in` styles the *content* (see
            // `self.options` below) and must not reach layout here. Without
            // these, every tooltip sharing a source location shares an id, so
            // one of them showing makes all of them show (`_showing` is keyed
            // by id) and they collide in `subwindowAdd`.
            .id_extra = opts_in.id_extra,
            .tag = opts_in.tag,
        })),
        // get scale from parent
        .scale_val = init_opts.scale orelse (dvui.parentGet().screenRectScale(Rect{}).s / dvui.windowNaturalScale()),
        .options = defaults.override(opts_in),
        .init_options = init_opts,
    };

    if (self.options.min_size_content) |msc| {
        self.options.min_size_content = msc.scale(self.scale_val, Size);
    }

    // if a rect got passed, we don't want to also pass it to scaler
    self.options.rect = null;
    // the tag names the tooltip, not the scaler in it
    self.options.tag = null;

    if (dvui.dataGet(null, self.wd.id, "_showing", bool)) |showing| self.showing = showing;
}

pub fn shown(self: *FloatingTooltipWidget) bool {
    // protect against this being called multiple times
    if (self.installed) {
        return true;
    }

    // check for mouse position in active_rect
    const evts = dvui.events();
    for (evts) |*e| {
        if (!dvui.eventMatch(e, .{ .id = self.data().id, .r = self.init_options.active_rect })) {
            continue;
        }

        if (e.evt == .mouse and e.evt.mouse.action == .position) {
            self.mouse_good_this_frame = true;
            if (!self.showing) {
                self.showing = true;
                // a tooltip shown at the focus hides as the pointer begins to show this one
                dvui.currentWindow().tooltip_by_pointer = self.data().id;
                dvui.refresh(null, @src(), self.data().id);
            }
        }
    }

    if (self.focusShows()) {
        self.focus_good_this_frame = true;
        self.showing = true;
    }

    if (self.showing) {
        const position = self.init_options.position;
        const at_focus = self.focus_good_this_frame and !self.mouse_good_this_frame;
        switch (if (position == .sticky and at_focus) .vertical else position) {
            .horizontal, .vertical => |o| {
                const ar = self.init_options.active_rect.toNatural();
                const r = Rect.Natural.fromPoint(ar.topLeft()).toSize(.cast(self.data().rect.size()));
                self.data().rect = .cast(dvui.placeOnScreen(dvui.windowRect(), ar, if (o == .horizontal) .horizontal else .vertical, r));
            },
            .sticky => {
                if (dvui.firstFrame(self.data().id)) {
                    const mp = dvui.currentWindow().mouse_pt.toNatural();
                    dvui.dataSet(null, self.data().id, "_sticky_pt", mp);
                } else {
                    const mp = dvui.dataGet(null, self.data().id, "_sticky_pt", dvui.Point.Natural) orelse dvui.Point.Natural{};
                    var r = Rect.Natural.fromPoint(mp).toSize(.cast(self.data().rect.size()));
                    r.x += 10;
                    r.y -= r.h + 10;
                    self.data().rect = .cast(dvui.placeOnScreen(dvui.windowRect(), .{}, .none, r));
                }
            },
            .absolute => {},
        }
        //std.debug.print("rect {}\n", .{self.data().rect});

        self.install();

        if (self.init_options.interactive) {
            // check for mouse position in tooltip window rect
            for (evts) |*e| {
                if (!dvui.eventMatch(e, .{ .id = self.data().id, .r = self.data().borderRectScale().r })) {
                    continue;
                }

                if (e.evt == .mouse and e.evt.mouse.action == .position) {
                    self.mouse_good_this_frame = true;
                }
            }
        }

        return true;
    }

    return false;
}

/// Whether the keyboard's focus shows the tooltip this frame.  See
/// `InitOptions.focus_id`.
fn focusShows(self: *FloatingTooltipWidget) bool {
    const focus_id = self.init_options.focus_id orelse return false;
    const id = self.data().id;
    const cw = dvui.currentWindow();
    if (dvui.focusedWidgetId() != focus_id or !cw.focus_by_keyboard) {
        dvui.dataRemove(null, id, "_focus_shown");
        dvui.dataRemove(null, id, "_focus_dismissed");
        return false;
    }
    if (dvui.dataGet(null, id, "_focus_dismissed", bool) != null) return false;
    // shown the frame before: a key or a tooltip of the pointer since hides it
    if (dvui.dataGet(null, id, "_focus_shown", bool) != null) {
        const by_pointer = cw.tooltip_by_pointer orelse cw.tooltip_by_pointer_prev;
        if ((by_pointer != null and by_pointer.? != id) or keyPressed()) {
            dvui.dataRemove(null, id, "_focus_shown");
            dvui.dataSet(null, id, "_focus_dismissed", true);
            dvui.refresh(null, @src(), id);
            return false;
        }
    }
    dvui.dataSet(null, id, "_focus_shown", true);
    return true;
}

/// Whether a key was pressed this frame that hides a tooltip shown at the
/// focus: any but a modifier, and Ctrl, which Windows dismisses a tooltip by.
fn keyPressed() bool {
    for (dvui.events()) |*e| switch (e.evt) {
        .key => |ke| if (ke.action != .up) switch (ke.code) {
            .left_control, .right_control => return true,
            else => if (!ke.code.isModifier()) return true,
        },
        else => {},
    };
    return false;
}

pub fn install(self: *FloatingTooltipWidget) void {
    self.installed = true;

    self.data().register();
    dvui.parentSet(self.widget());

    // standard subwindow stuff
    {
        const rs = self.data().rectScale();
        self.render_ftb.initReset();
        self.prev_windowInfo = dvui.subwindowCurrentSet(self.data().id, null);
        dvui.subwindowAdd(self.data().id, self.data().rect, rs.r, false, self.prev_windowInfo.id, true);
        dvui.captureMouseMaintain(.{ .id = self.data().id, .rect = rs.r, .subwindow_id = self.data().id });
        self.prevClip = dvui.clipGet();
        dvui.clipSet(dvui.windowRectPixels()); // break out of whatever clipping we were in
        self.prev_scroll = dvui.ScrollContainerWidget.scrollSet(null);
    }

    self.parent_tooltip = tooltipSet(self);

    if (self.init_options.delay) |delay| {
        self.animate = @as(dvui.AnimateWidget, undefined);
        self.animate.?.init(@src(), .{ .duration = delay, .kind = .alpha, .easing = easing }, .{});
    }
    // scaler is what is drawing our background/border/box_shadow
    self.scaler.init(@src(), .{ .scale = &self.scale_val }, self.options.override(.{ .expand = .both }));
}

pub fn widget(self: *FloatingTooltipWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *FloatingTooltipWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *FloatingTooltipWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    _ = id;
    return dvui.placeIn(self.data().contentRect().justSize(), min_size, e, g);
}

pub fn screenRectScale(self: *FloatingTooltipWidget, rect: Rect) RectScale {
    return self.data().contentRectScale().rectToRectScale(rect);
}

pub fn minSizeForChild(self: *FloatingTooltipWidget, s: Size) void {
    self.data().minSizeMax(self.data().options.padSize(s));
}

pub fn deinit(self: *FloatingTooltipWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (!self.installed) {
        return;
    }

    // check if we should still be shown
    if (self.mouse_good_this_frame or (self.init_options.interactive and self.tt_child_shown)) {
        dvui.dataSet(null, self.data().id, "_showing", true);
        var parent: ?*FloatingTooltipWidget = self.parent_tooltip;
        while (parent) |p| {
            p.tt_child_shown = true;
            parent = p.parent_tooltip;
        }
    } else {
        // don't store showing if mouse is outside trigger and tooltip which will close it next frame
        dvui.dataRemove(null, self.data().id, "_showing");
        // shown at the focus, it is shown again by the focus next frame
        if (!self.focus_good_this_frame) dvui.refresh(null, @src(), self.data().id); // refresh with new hidden state
    }

    self.scaler.deinit();
    if (self.animate) |*animate| {
        animate.deinit();
    }
    self.data().minSizeSetAndRefresh();

    // outside normal layout, don't call minSizeForChild or self.data().minSizeReportToParent();

    _ = tooltipSet(self.parent_tooltip);
    dvui.parentReset(self.data().id, self.data().parent);

    // standard subwindow stuff
    {
        _ = dvui.ScrollContainerWidget.scrollSet(self.prev_scroll);
        _ = dvui.subwindowCurrentSet(self.prev_windowInfo.id, self.prev_windowInfo.rect);
        dvui.clipSet(self.prevClip);
        self.render_ftb.deinit();
    }
}

// Return 0 until 80% of time then fade in remaining 20% linearly.
pub fn easing(t: f32) f32 {
    return @max(0, (t - 0.8) / 0.2);
}

test {
    @import("std").testing.refAllDecls(@This());
}

const TestTips = struct {
    const names = [_][]const u8{ "first", "second", "third" };
    const tips = [_][]const u8{ "first.tip", "second.tip", "third.tip" };

    /// Three buttons, each with a tooltip its focus shows too.
    fn frame() !dvui.App.Result {
        for (names, tips, 0..) |name, tip, i| {
            var bw: dvui.ButtonWidget = undefined;
            bw.init(@src(), .{}, .{ .tag = name, .id_extra = i });
            bw.processEvents();
            bw.drawBackground();
            dvui.labelNoFmt(@src(), name, .{}, .{});
            bw.drawFocus();
            const at: InitOptions = .{ .active_rect = bw.data().borderRectScale().r, .focus_id = bw.data().id };
            bw.deinit();
            dvui.tooltip(@src(), at, "{s}", .{tip}, .{ .tag = tip, .id_extra = i });
        }
        return .ok;
    }

    fn shown(tip: []const u8) bool {
        const t = dvui.tagGet(tip) orelse return false;
        return t.visible;
    }

    /// The pointer away from every widget.
    fn away() !void {
        const r = dvui.windowRectPixels();
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = .{ .x = r.w - 10, .y = r.h - 10 } });
        try dvui.testing.settle(frame);
    }

    fn key(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }
};

test "a tooltip shows at the focus the keyboard moved, at its widget, until a key or the focus leaves" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try dvui.testing.settle(TestTips.frame);
    try TestTips.away();

    // a click moves the focus and shows no tooltip once the pointer leaves
    try dvui.testing.moveTo("first");
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestTips.frame);
    try dvui.testing.expectFocused("first");
    try TestTips.away();
    try std.testing.expect(!TestTips.shown("first.tip"));

    // Tab shows the tooltip of the widget it reaches, beside the widget
    try TestTips.key(.tab, .none);
    try dvui.testing.expectFocused("second");
    try std.testing.expect(TestTips.shown("second.tip"));
    try std.testing.expect(!TestTips.shown("first.tip"));
    const button = (try dvui.testing.tagGet("second")).rect;
    const tip = (try dvui.testing.tagGet("second.tip")).rect;
    // at the button's right end, where the pointer is not
    try std.testing.expect(tip.x > button.x + button.w / 2);
    try std.testing.expect(tip.y <= button.y + button.h and tip.y + tip.h >= button.y);

    // a modifier alone keeps it; Escape hides it until the focus comes back
    try TestTips.key(.left_shift, .none);
    try std.testing.expect(TestTips.shown("second.tip"));
    try TestTips.key(.escape, .none);
    try std.testing.expect(!TestTips.shown("second.tip"));
    try TestTips.key(.tab, .lshift);
    try dvui.testing.expectFocused("first");
    try std.testing.expect(TestTips.shown("first.tip"));
    try std.testing.expect(!TestTips.shown("second.tip"));
    try TestTips.key(.tab, .none);
    try std.testing.expect(TestTips.shown("second.tip"));

    // a key that acts hides it, and so does Ctrl
    try TestTips.key(.space, .none);
    try dvui.testing.expectFocused("second");
    try std.testing.expect(!TestTips.shown("second.tip"));
    try TestTips.key(.tab, .none);
    try std.testing.expect(TestTips.shown("third.tip"));
    try TestTips.key(.left_control, .lcontrol);
    try std.testing.expect(!TestTips.shown("third.tip"));

    // the pointer showing another tooltip hides it
    try TestTips.key(.tab, .lshift);
    try std.testing.expect(TestTips.shown("second.tip"));
    try dvui.testing.moveTo("first");
    try dvui.testing.settle(TestTips.frame);
    try std.testing.expect(TestTips.shown("first.tip"));
    try std.testing.expect(!TestTips.shown("second.tip"));
    try TestTips.away();
    try std.testing.expect(!TestTips.shown("second.tip"));

    // a press of the pointer hides it
    try TestTips.key(.tab, .none);
    try std.testing.expect(TestTips.shown("third.tip"));
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestTips.frame);
    try std.testing.expect(!TestTips.shown("third.tip"));
}

test "a tooltip without a focus_id shows by the pointer alone" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const Plain = struct {
        fn frame() !dvui.App.Result {
            var bw: dvui.ButtonWidget = undefined;
            bw.init(@src(), .{}, .{ .tag = "plain" });
            bw.processEvents();
            bw.drawBackground();
            bw.drawFocus();
            const r = bw.data().borderRectScale().r;
            bw.deinit();
            dvui.tooltip(@src(), .{ .active_rect = r }, "plain", .{}, .{ .tag = "plain.tip" });
            return .ok;
        }
    };
    try dvui.testing.settle(Plain.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Plain.frame);
    try dvui.testing.expectFocused("plain");
    try std.testing.expect(!TestTips.shown("plain.tip"));
}
