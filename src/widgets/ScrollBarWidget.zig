const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Rect = dvui.Rect;
const ScrollInfo = dvui.ScrollInfo;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;
const AccessKit = dvui.AccessKit;

const enums = dvui.enums;

const ScrollBarWidget = @This();

pub var defaults: Options = .{
    .name = "ScrollBar",
    .role = .scroll_bar,
    .min_size_content = .{ .w = 10, .h = 10 },
};

pub const InitOptions = struct {
    scroll_info: *ScrollInfo,
    direction: enums.Direction = .vertical,
    focus_id: ?dvui.Id = null,
};

wd: WidgetData,
grabRect: Rect = Rect{},
si: *ScrollInfo,
focus_id: ?dvui.Id = null,
dir: enums.Direction,
highlight: bool = false,

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *ScrollBarWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    self.* = .{
        .si = init_opts.scroll_info,
        .focus_id = init_opts.focus_id,
        .dir = init_opts.direction,
        .wd = WidgetData.init(src, .{}, defaults.override(opts)),
    };

    self.data().register();
    self.data().borderAndBackground(.{});

    // read each frame, so that it is kept while the drag runs
    const drag_offset = dvui.dataGet(null, self.data().id, "_drag_offset", f32);
    if (dvui.dragCancelled(.{ .id = self.data().id }) != null) {
        // the drag of the thumb was cancelled: it goes back where it began
        if (drag_offset) |off| self.si.scrollToOffset(self.dir, off);
        dvui.refresh(null, @src(), self.data().id);
    }

    self.grabRect = self.data().contentRect();
    switch (self.dir) {
        .vertical => {
            self.grabRect.h = @min(self.grabRect.h, @max(20.0, self.grabRect.h * self.si.visibleFraction(self.dir)));
            const insideH = self.data().contentRect().h - self.grabRect.h;
            self.grabRect.y += insideH * self.si.offsetFraction(self.dir);
        },
        .horizontal => {
            self.grabRect.w = @min(self.grabRect.w, @max(20.0, self.grabRect.w * self.si.visibleFraction(self.dir)));
            const insideH = self.data().contentRect().w - self.grabRect.w;
            self.grabRect.x += insideH * self.si.offsetFraction(self.dir);
        },
    }

    const grabrs = self.data().parent.screenRectScale(self.grabRect);
    self.processEvents(grabrs.r);

    if (self.data().accesskit_node()) |ak_node| {
        switch (self.dir) {
            .horizontal => {
                AccessKit.nodeSetLabel(ak_node, "Horizontal");
                AccessKit.nodeSetOrientation(ak_node, AccessKit.Orientation.horizontal);
                AccessKit.nodeSetNumericValue(ak_node, self.si.viewport.x);
                AccessKit.nodeSetMinNumericValue(ak_node, 0);
                AccessKit.nodeSetMaxNumericValue(ak_node, self.si.virtual_size.w - self.si.viewport.w);
                AccessKit.nodeSetNumericValueStep(ak_node, 1); // AK TODO: What should these steps be?
                AccessKit.nodeSetNumericValueJump(ak_node, 100);

                AccessKit.nodeAddAction(ak_node, AccessKit.Action.click);
                AccessKit.nodeAddAction(ak_node, AccessKit.Action.focus);
                AccessKit.nodeAddAction(ak_node, AccessKit.Action.scroll_to_point); // AK TODO: Not implemented
                AccessKit.nodeAddAction(ak_node, AccessKit.Action.set_value);
            },

            .vertical => {
                AccessKit.nodeSetLabel(ak_node, "Vertical");
                AccessKit.nodeSetOrientation(ak_node, AccessKit.Orientation.vertical);
                AccessKit.nodeSetNumericValue(ak_node, self.si.viewport.y);
                AccessKit.nodeSetMinNumericValue(ak_node, 0);
                AccessKit.nodeSetMaxNumericValue(ak_node, self.si.virtual_size.h - self.si.viewport.h);
                AccessKit.nodeSetNumericValueStep(ak_node, 1);
                AccessKit.nodeSetNumericValueJump(ak_node, 100);

                AccessKit.nodeAddAction(ak_node, AccessKit.Action.click);
                AccessKit.nodeAddAction(ak_node, AccessKit.Action.focus);
                AccessKit.nodeAddAction(ak_node, AccessKit.Action.scroll_to_point); // AK TODO: Not implemented
                AccessKit.nodeAddAction(ak_node, AccessKit.Action.set_value);
            },
        }
    }
}

pub fn data(self: *ScrollBarWidget) *WidgetData {
    return self.wd.validate();
}

pub fn processEvents(self: *ScrollBarWidget, grabrs: Rect.Physical) void {
    const rs = self.data().borderRectScale();
    const evts = dvui.events();
    for (evts) |*e| {
        if (!dvui.eventMatchSimple(e, self.data()))
            continue;

        switch (e.evt) {
            .mouse => |me| {
                switch (me.action) {
                    .focus => {
                        if (self.focus_id) |fid| {
                            e.handle(@src(), self.data());
                            dvui.focusWidget(fid, null, e.num);
                        }
                    },
                    .press => {
                        if (me.button.pointer()) {
                            e.handle(@src(), self.data());
                            if (grabrs.contains(me.p)) {
                                // capture and start drag
                                dvui.captureMouse(self.data(), e.num);
                                // where a cancel of the drag puts the thumb back
                                dvui.dataSet(null, self.data().id, "_drag_offset", self.si.offset(self.dir));
                                switch (self.dir) {
                                    .vertical => dvui.dragPreStart(me.button, me.p, .{ .cursor = .arrow, .offset = .{ .y = me.p.y - (grabrs.y + grabrs.h / 2) } }),
                                    .horizontal => dvui.dragPreStart(me.button, me.p, .{ .cursor = .arrow, .offset = .{ .x = me.p.x - (grabrs.x + grabrs.w / 2) } }),
                                }
                            } else {
                                if (if (self.dir == .vertical) (me.p.y < grabrs.y) else (me.p.x < grabrs.x)) {
                                    // clicked above grab
                                    self.si.scrollPageUp(self.dir);
                                } else {
                                    // clicked below grab
                                    self.si.scrollPageDown(self.dir);
                                }

                                dvui.refresh(null, @src(), self.data().id);
                            }
                        }
                    },
                    .release => {
                        if (me.button.pointer()) {
                            e.handle(@src(), self.data());
                            // stop possible drag and capture
                            dvui.captureMouse(null, e.num);
                            dvui.dragEnd(me.button);
                        }
                    },
                    .motion => {
                        if (dvui.captured(self.data().id)) {
                            e.handle(@src(), self.data());
                            // move if dragging
                            if (dvui.dragging(me, null)) |dps| {
                                _ = dps;
                                const min = switch (self.dir) {
                                    .vertical => rs.r.y + grabrs.h / 2,
                                    .horizontal => rs.r.x + grabrs.w / 2,
                                };
                                const max = switch (self.dir) {
                                    .vertical => rs.r.y + rs.r.h - grabrs.h / 2,
                                    .horizontal => rs.r.x + rs.r.w - grabrs.w / 2,
                                };
                                const grabmid = switch (self.dir) {
                                    .vertical => me.p.y - dvui.dragOffset(me.button).y,
                                    .horizontal => me.p.x - dvui.dragOffset(me.button).x,
                                };
                                var f: f32 = 0;
                                if (max > min) {
                                    f = (grabmid - min) / (max - min);
                                }
                                self.si.scrollToFraction(self.dir, f);
                                dvui.refresh(null, @src(), self.data().id);
                            }
                        }
                    },
                    .position => {
                        dvui.cursorSet(.arrow);
                        self.highlight = true;
                    },
                    .wheel_x => |ticks| {
                        if (self.dir == .horizontal) {
                            e.handle(@src(), self.data());
                            self.si.scrollByOffset(self.dir, -ticks);
                            dvui.refresh(null, @src(), self.data().id);
                        }
                    },
                    .wheel_y => |ticks| {
                        // Don't care about the direction, because "normal" wheel on
                        // horizontal scrollBar seems still natural to be scrolled
                        e.handle(@src(), self.data());
                        self.si.scrollByOffset(self.dir, -ticks);
                        dvui.refresh(null, @src(), self.data().id);
                    },
                    .pinch_begin,
                    .pinch_update,
                    .pinch_end,
                    => {},
                }
            },
            else => {},
        }
    }
}

pub const Grab = struct {
    rect: Rect.Physical,
    color: dvui.Color,

    pub fn draw(self: Grab) void {
        var corners = dvui.CornerRect.all(100).finalize(null);
        self.rect.fill(corners.scale(1, dvui.CornerRect.Physical), .{ .color = .{ .color = self.color }, .fade = 1.0 });
    }
};

pub fn grab(self: *ScrollBarWidget) Grab {
    const text = self.data().options.color(.text).toColor();
    const hover_t = dvui.hoverFade(self.data().id, self.highlight);
    const fill = if (dvui.captured(self.data().id))
        text.opacity(0.3)
    else
        text.opacity(0.5).lerp(text.opacity(0.3), hover_t);

    return .{
        .rect = self.data().parent.screenRectScale(self.grabRect.insetAll(2)).r,
        .color = fill,
    };
}

pub fn deinit(self: *ScrollBarWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
}

test {
    @import("std").testing.refAllDecls(@This());
}

test "Escape during a drag of the thumb scrolls back where the drag began" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const fns = struct {
        var si: ScrollInfo = .{ .virtual_size = .{ .w = 100, .h = 1600 }, .viewport = .{ .w = 100, .h = 400 } };
        var thumb: dvui.Point.Physical = .{};

        fn frame() !dvui.App.Result {
            var bar: ScrollBarWidget = undefined;
            bar.init(@src(), .{ .scroll_info = &si }, .{ .expand = .vertical, .min_size_content = .{ .w = 10 } });
            const g = bar.grab();
            thumb = g.rect.center();
            g.draw();
            bar.deinit();
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    const cw = dvui.currentWindow();
    const start = fns.thumb;

    _ = try cw.addEventMouseMotion(.{ .pt = start });
    _ = try cw.addEventMouseButton(.left, .press);
    _ = try dvui.testing.step(fns.frame);
    _ = try cw.addEventMouseMotion(.{ .pt = start.plus(.{ .y = 200 }) });
    _ = try dvui.testing.step(fns.frame);
    _ = try dvui.testing.step(fns.frame);
    try std.testing.expect(fns.si.viewport.y > 0);

    try dvui.testing.pressKey(.escape, .none);
    _ = try dvui.testing.step(fns.frame);
    try std.testing.expectEqual(0, fns.si.viewport.y);

    _ = try cw.addEventMouseMotion(.{ .pt = start.plus(.{ .y = 300 }) });
    _ = try dvui.testing.step(fns.frame);
    _ = try cw.addEventMouseButton(.left, .release);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(0, fns.si.viewport.y);
}
