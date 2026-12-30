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

    /// Microseconds the pointer rests in `active_rect` before the tooltip
    /// shows, in place of `Window.tooltip_rest`'s.  Null takes the window's,
    /// and shows it at once where the window has none.
    delay: ?i32 = null,

    /// Microseconds the tooltip fades in over as it shows, at once where
    /// `dvui.reduce_motion` is set.  Null: it shows at once.
    fade: ?i32 = null,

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
/// Will show when the mouse rested in the active rect (see
/// `Window.tooltip_rest` and `InitOptions.delay`), and while the keyboard's
/// focus is on the widget `InitOptions.focus_id` names.  It waits by a timer,
/// with no frame drawn until the one that shows it.
///
/// Will stop as the mouse leaves the active rect.  An interactive one stops
/// once the mouse is outside the active rect AND outside
/// FloatingTooltipWidget's rect AND no nested FloatingTooltipWidget is still
/// showing.  One that is not interactive stops at a key but a modifier, at
/// Ctrl, at a press of the pointer and after `TooltipRest.stay_ms`, and the
/// pointer shows it again only once it left the active rect and came back.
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
    var on = false;
    var moved = false;
    for (evts) |*e| {
        if (!dvui.eventMatch(e, .{ .id = self.data().id, .r = self.init_options.active_rect })) {
            continue;
        }

        if (e.evt == .mouse) switch (e.evt.mouse.action) {
            .position => on = true,
            .motion => moved = true,
            else => {},
        };
    }

    const interactive = self.init_options.interactive;
    if (on and ((interactive and self.showing) or self.pointerRested(moved))) {
        self.mouse_good_this_frame = true;
        if (!self.showing) {
            self.showing = true;
            // a tooltip shown at the focus hides as the pointer begins to show this one
            dvui.currentWindow().tooltip_by_pointer = self.data().id;
            dvui.refresh(null, @src(), self.data().id);
        }
    } else if (!interactive) {
        // shown only while the pointer shows it, or the focus does
        self.showing = false;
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

/// The pointer in `active_rect`, kept in the tooltip's data in each frame it
/// is there, which dvui drops in the first frame it is not.
const Rest = struct {
    /// The frame time it came to rest at.
    since: i128,
    /// Nanoseconds it waits before the tooltip shows.
    wait_ns: i128,
    /// The frame time the tooltip showed at.
    shown_ns: ?i128 = null,
    /// Whether a key, a press of the pointer or `TooltipRest.stay_ms` took
    /// the tooltip away, which keeps it away until the pointer leaves.
    gone: bool = false,
};

/// A wait this much before its time is taken as done, since the loop of a
/// backend may wake a little early for the timer it was given.
const rest_slack_ns = 5 * std.time.ns_per_ms;

/// Whether the pointer, in `active_rect` this frame, rested there its wait,
/// with nothing since that took the tooltip away.  `moved`: whether it moved
/// there this frame, which starts the wait again before the tooltip shows.
/// The wait and the stay are each a timer, so the frames between draw nothing.
fn pointerRested(self: *FloatingTooltipWidget, moved: bool) bool {
    const cw = dvui.currentWindow();
    const id = self.data().id;
    const now = cw.frame_time_ns;
    const ms = std.time.ns_per_ms;
    const window_rest = cw.tooltip_rest;
    const rest_ns: i128 = if (self.init_options.delay) |d|
        @as(i128, d) * std.time.ns_per_us
    else if (window_rest) |t| @as(i128, t.rest_ms) * ms else 0;
    const kept = dvui.dataGet(null, id, "_rest", Rest);
    var r = kept orelse r: {
        const after_one = cw.tooltip_pointer_shown or
            if (cw.tooltip_pointer_ns) |at| now - at < rest_ns else false;
        const next = if (window_rest) |t| if (after_one) @as(i128, t.next_ms) * ms else null else null;
        break :r Rest{ .since = now, .wait_ns = next orelse rest_ns };
    };
    if (moved and r.shown_ns == null and !r.gone) r.since = now;
    if (!self.init_options.interactive and (keyPressed() or pointerPressed())) r.gone = true;
    const stay_ns: ?i128 = if (window_rest) |t| if (t.stay_ms) |s| @as(i128, s) * ms else null else null;
    if (r.shown_ns == null and !r.gone and now - r.since + rest_slack_ns >= r.wait_ns) r.shown_ns = now;
    if (r.shown_ns) |at| if (stay_ns) |s| if (now - at + rest_slack_ns >= s) {
        r.gone = true;
    };
    // the time of the next change, asked for in each frame until it comes; the
    // data, which a frame without the pointer here doesn't keep, goes with it
    const due: ?i128 = if (r.gone) null else if (r.shown_ns) |at|
        if (stay_ns) |s| at + s - now else null
    else
        r.since + r.wait_ns - now;
    if (due) |d| dvui.timer(id.update("_rest"), micros(d));
    dvui.dataSet(null, id, "_rest", r);
    const shows = r.shown_ns != null and !r.gone;
    if (shows) cw.tooltip_pointer_shown = true;
    return shows;
}

fn micros(ns: i128) i32 {
    const us = std.math.divCeil(i128, ns, std.time.ns_per_us) catch unreachable;
    return @intCast(std.math.clamp(us, 1, std.math.maxInt(i32)));
}

/// Whether a pointer was pressed this frame.
fn pointerPressed() bool {
    for (dvui.events()) |*e| switch (e.evt) {
        .mouse => |me| if (me.action == .press) return true,
        else => {},
    };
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

    if (self.init_options.fade) |fade| {
        self.animate = @as(dvui.AnimateWidget, undefined);
        self.animate.?.init(@src(), .{ .duration = fade, .kind = .alpha }, .{});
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

/// The frames of `TestTips.frame` as a backend's loop draws them, on the
/// testing backend's clock, for the tests of `Window.tooltip_rest`.
const TestLoop = struct {
    const ms = std.time.ns_per_ms;
    /// The tooltip a frame showed, by its index in `TestTips.tips`, and the
    /// milliseconds since the first frame when it was drawn.
    const Frame = struct { ?usize, u32 };

    fn showing() ?usize {
        for (TestTips.tips, 0..) |tip, i| if (TestTips.shown(tip)) return i;
        return null;
    }

    /// The frames drawn, each at the time the one before asked for, until one
    /// asks for none.  Of the frames asked for at once, the last is kept.
    fn frames(out: *std.ArrayList(Frame)) !void {
        out.clearRetainingCapacity();
        const cw = dvui.currentWindow();
        const start = cw.frame_time_ns;
        for (0..20) |_| {
            const at: u32 = @intCast(@divFloor(cw.frame_time_ns - start + ms / 2, ms));
            _ = try TestTips.frame();
            const wait = try cw.end(.{});
            // a frame asked for at once still moves the clock, as a loop's does
            try cw.begin(cw.frame_time_ns + @as(i128, @max(1, wait orelse 0)) * std.time.ns_per_us);
            if (wait == 0) continue;
            try out.appendBounded(.{ showing(), at });
            if (wait == null) return;
        }
        return error.NeverRests;
    }

    /// The frames a loop draws in the next `ns`, the clock moved to its end.
    fn run(ns: i128) !void {
        const cw = dvui.currentWindow();
        const end_ns = cw.frame_time_ns + ns;
        for (0..20) |_| {
            _ = try TestTips.frame();
            const wait = try cw.end(.{});
            const next = cw.frame_time_ns + @as(i128, @max(1, wait orelse 0)) * std.time.ns_per_us;
            if (wait == null or next > end_ns) return cw.begin(end_ns);
            try cw.begin(next);
        }
        return error.NeverRests;
    }

    /// The pointer moved to `tag`, `dx` right of its centre.
    fn move(tag: []const u8, dx: f32) !void {
        const r = (try dvui.testing.tagGet(tag)).rect;
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = r.center().plus(.{ .x = dx }) });
    }

    /// The pointer moved away from every widget.
    fn away() !void {
        const r = dvui.windowRectPixels();
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = .{ .x = r.w - 10, .y = r.h - 10 } });
    }
};

test "the pointer shows a tooltip once it rested, waiting by a timer with no frame between" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{
        .tooltip_rest = .{ .rest_ms = 500, .next_ms = 100, .stay_ms = 3000 },
    } });
    defer t.deinit();
    // the fades of the hover end at once, so that the frames left are the tooltip's
    dvui.reduce_motion = true;
    defer dvui.reduce_motion = false;
    var buffer: [20]TestLoop.Frame = undefined;
    var seen: std.ArrayList(TestLoop.Frame) = .initBuffer(&buffer);
    try dvui.testing.settle(TestTips.frame);
    try TestLoop.away();
    try TestLoop.frames(&seen);

    // a frame as the pointer comes, the next as it rested, and the last as
    // the tooltip's stay ends
    try TestLoop.move("first", 0);
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{ .{ null, 0 }, .{ 0, 500 }, .{ null, 3500 } }, seen.items);

    // a move that stays on the widget doesn't bring it back
    try TestLoop.move("first", 2);
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{.{ null, 0 }}, seen.items);

    // the pointer off and on again does, and a move before it shows starts
    // the wait again
    try TestLoop.away();
    try TestLoop.run(1000 * TestLoop.ms);
    try TestLoop.move("first", 0);
    try TestLoop.run(300 * TestLoop.ms);
    try std.testing.expectEqual(null, TestLoop.showing());
    try TestLoop.move("first", 2);
    try TestLoop.run(300 * TestLoop.ms);
    try std.testing.expectEqual(null, TestLoop.showing());
    try TestLoop.run(250 * TestLoop.ms);
    try std.testing.expectEqual(0, TestLoop.showing());

    // a tooltip under the pointer doesn't keep itself
    const tip = (try dvui.testing.tagGet("first.tip")).rect;
    _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = tip.center() });
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{.{ null, 0 }}, seen.items);
}

test "the next tooltip shows sooner where the pointer comes from one shown" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{
        .tooltip_rest = .{ .rest_ms = 500, .next_ms = 100 },
    } });
    defer t.deinit();
    dvui.reduce_motion = true;
    defer dvui.reduce_motion = false;
    var buffer: [20]TestLoop.Frame = undefined;
    var seen: std.ArrayList(TestLoop.Frame) = .initBuffer(&buffer);
    try dvui.testing.settle(TestTips.frame);
    try TestLoop.away();
    try TestLoop.frames(&seen);

    // with no stay, it stays while the pointer does
    try TestLoop.move("first", 0);
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{ .{ null, 0 }, .{ 0, 500 } }, seen.items);
    try TestLoop.run(10_000 * TestLoop.ms);
    try std.testing.expectEqual(0, TestLoop.showing());

    // straight from it to the next
    try TestLoop.move("second", 0);
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{ .{ null, 0 }, .{ 1, 100 } }, seen.items);

    // within the rest after it went
    try TestLoop.away();
    try TestLoop.run(400 * TestLoop.ms);
    try TestLoop.move("third", 0);
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{ .{ null, 0 }, .{ 2, 100 } }, seen.items);

    // and not after it
    try TestLoop.away();
    try TestLoop.run(600 * TestLoop.ms);
    try TestLoop.move("first", 0);
    try TestLoop.frames(&seen);
    try std.testing.expectEqualSlices(TestLoop.Frame, &.{ .{ null, 0 }, .{ 0, 500 } }, seen.items);
}

test "a key, Escape, Ctrl and a press of the pointer take a tooltip of the pointer away until it leaves" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{
        .tooltip_rest = .{ .rest_ms = 500, .next_ms = 100 },
    } });
    defer t.deinit();
    dvui.reduce_motion = true;
    defer dvui.reduce_motion = false;
    var buffer: [20]TestLoop.Frame = undefined;
    var seen: std.ArrayList(TestLoop.Frame) = .initBuffer(&buffer);
    try dvui.testing.settle(TestTips.frame);

    const Way = enum { key, escape, control, press };
    for ([_]Way{ .key, .escape, .control, .press }) |way| {
        try TestLoop.away();
        try TestLoop.run(1000 * TestLoop.ms);
        try TestLoop.move("first", 0);
        try TestLoop.frames(&seen);
        try std.testing.expectEqual(0, TestLoop.showing());
        // a modifier alone keeps it
        try dvui.testing.pressKey(.left_shift, .none);
        try TestLoop.frames(&seen);
        try std.testing.expectEqual(0, TestLoop.showing());
        switch (way) {
            .key => try dvui.testing.pressKey(.a, .none),
            .escape => try dvui.testing.pressKey(.escape, .none),
            .control => try dvui.testing.pressKey(.left_control, .lcontrol),
            .press => try dvui.testing.click(.left),
        }
        try TestLoop.frames(&seen);
        try std.testing.expectEqual(null, TestLoop.showing());
        // the pointer still on it, it rests again without it
        try TestLoop.move("first", 2);
        try TestLoop.run(1000 * TestLoop.ms);
        try std.testing.expectEqual(null, TestLoop.showing());
        try TestLoop.frames(&seen);
        try std.testing.expectEqual(null, TestLoop.showing());
    }
    // off and on again, it shows
    try TestLoop.away();
    try TestLoop.run(1000 * TestLoop.ms);
    try TestLoop.move("first", 0);
    try TestLoop.frames(&seen);
    try std.testing.expectEqual(0, TestLoop.showing());
}
