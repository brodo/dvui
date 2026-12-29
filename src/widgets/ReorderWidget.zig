const std = @import("std");
const dvui = @import("../dvui.zig");

const Options = dvui.Options;
const Rect = dvui.Rect;
const RectScale = dvui.RectScale;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;

const ReorderWidget = @This();

pub const InitOptions = struct {
    /// If not null, drags give up mouse capture and set this drag name
    drag_name: ?[]const u8 = null,
};

wd: WidgetData,
init_opts: InitOptions,
id_reorderable: ?usize = null, // matches Reorderable.reorder_id
drag_point: ?dvui.Point.Physical = null, // non null if we started the drag
drag_button: ?dvui.enums.Button = null, // non null if we started the drag
drag_ending: bool = false,
reorderable_size: Size = .{},
found_slot: bool = false,

pub fn init(self: *ReorderWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    const defaults = Options{ .name = "Reorder" };
    const wd = WidgetData.init(src, .{}, defaults.override(opts));
    self.* = .{
        .wd = wd,
        .init_opts = init_opts,
        .id_reorderable = dvui.dataGet(null, wd.id, "_id_reorderable", usize),
        .drag_point = dvui.dataGet(null, wd.id, "_drag_point", dvui.Point.Physical),
        .drag_button = dvui.dataGet(null, wd.id, "_drag_button", dvui.enums.Button),
        .reorderable_size = dvui.dataGet(null, wd.id, "_reorderable_size", dvui.Size) orelse .{},
    };

    if (self.drag_button) |b| {
        if (self.drag_point != null and dvui.dragCancelled(.{ .button = b }) != null) {
            // the drag was cancelled: the reorderable goes back to its place
            // and nothing is dropped
            self.id_reorderable = null;
            self.drag_point = null;
            self.drag_button = null;
            dvui.refresh(null, @src(), wd.id);
        } else if (self.drag_point != null and dvui.currentWindow().dragging.slot(b).state != .dragging) {
            self.drag_ending = true;
            dvui.captureMouse(null, 0);
        }
    }

    self.data().register();
    self.data().borderAndBackground(.{});

    dvui.parentSet(self.widget());
}

// this means we should watch for a drop, not that we started it
fn dragging(self: *ReorderWidget) bool {
    return self.drag_ending or dvui.captured(self.wd.id) or dvui.dragName(self.init_opts.drag_name);
}

pub fn needFinalSlot(self: *ReorderWidget) bool {
    if (self.dragging()) {
        return !self.found_slot;
    }

    return false;
}

pub fn finalSlot(self: *ReorderWidget) bool {
    if (self.needFinalSlot()) {
        var r = self.reorderable(@src(), .{ .last_slot = true }, .{});
        defer r.deinit();

        if (r.insertBefore()) {
            return true;
        }
    }

    return false;
}

pub fn widget(self: *ReorderWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *ReorderWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *ReorderWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    _ = id;
    return dvui.placeIn(self.data().contentRect().justSize(), min_size, e, g);
}

pub fn screenRectScale(self: *ReorderWidget, rect: Rect) RectScale {
    return self.data().contentRectScale().rectToRectScale(rect);
}

pub fn minSizeForChild(self: *ReorderWidget, s: Size) void {
    self.data().minSizeMax(self.data().options.padSize(s));
}

pub fn matchEvent(self: *ReorderWidget, event: *dvui.Event) bool {
    return dvui.eventMatch(event, .{ .id = self.wd.id, .r = self.data().borderRectScale().r, .drag_name = self.init_opts.drag_name });
}

pub fn processEvents(self: *ReorderWidget) void {
    const evts = dvui.events();
    for (evts) |*e| {
        if (!self.matchEvent(e))
            continue;

        self.processEvent(e);
    }
}

pub fn processEvent(self: *ReorderWidget, e: *dvui.Event) void {
    switch (e.evt) {
        .mouse => |me| {
            // if we are the drag source, update where the mouse is and possibly scroll
            if (self.drag_point != null and me.action == .motion) {
                self.drag_point = e.evt.mouse.p;

                dvui.scrollDrag(.{
                    .mouse_pt = e.evt.mouse.p,
                    .screen_rect = self.wd.rectScale().r,
                });
            }

            // detect a drag end that is over us
            // if nobody catches it, dvui.Window will end the drag on an unhandled mouse up
            if (self.dragging() and self.data().borderRectScale().r.contains(dvui.currentWindow().mouse_pt)) {
                if (me.action == .release and me.button.pointer()) {
                    e.handle(@src(), self.data());
                    self.drag_ending = true;
                    dvui.captureMouse(null, e.num);
                    dvui.dragEnd(me.button);
                }
            }
        },
        else => {},
    }
}

pub fn deinit(self: *ReorderWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (self.drag_ending) {
        self.id_reorderable = null;
        self.drag_point = null;
        self.drag_button = null;
        dvui.refresh(null, @src(), self.data().id);
    }

    if (self.id_reorderable) |idr| {
        dvui.dataSet(null, self.data().id, "_id_reorderable", idr);
    } else {
        dvui.dataRemove(null, self.data().id, "_id_reorderable");
    }

    if (self.drag_point) |dp| {
        dvui.dataSet(null, self.data().id, "_drag_point", dp);
        dvui.dataSet(null, self.data().id, "_drag_button", self.drag_button.?);
    } else {
        dvui.dataRemove(null, self.data().id, "_drag_point");
        dvui.dataRemove(null, self.data().id, "_drag_button");
    }

    dvui.dataSet(null, self.data().id, "_reorderable_size", self.reorderable_size);

    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
    dvui.parentReset(self.data().id, self.data().parent);
}

/// e must be of type Mouse
pub fn dragStart(self: *ReorderWidget, reorder_id: usize, e: dvui.Event) void {
    self.id_reorderable = reorder_id;
    self.drag_point = e.evt.mouse.p;
    self.drag_button = e.evt.mouse.button;
    self.found_slot = true;
    dvui.captureMouse(self.data(), e.num);
    if (self.init_opts.drag_name) |dn| {
        // set drag_name to start cross-widget drag
        dvui.currentWindow().dragging.slot(e.evt.mouse.button).name = dn;
        dvui.captureMouse(null, e.num);
    }
}

pub const draggableInitOptions = struct {
    tvg_bytes: ?[]const u8 = null,
    rect: ?dvui.Rect.Physical = null,
    reorderable: ?*Reorderable = null,
};

pub fn draggable(src: std.builtin.SourceLocation, init_opts: draggableInitOptions, opts: dvui.Options) ?dvui.Event {
    var iw: dvui.IconWidget = undefined;
    iw.init(src, "reorder_drag_icon", init_opts.tvg_bytes orelse dvui.entypo.menu, .{}, opts);
    var ret: ?dvui.Event = null;
    loop: for (dvui.events()) |*e| {
        if (!iw.matchEvent(e))
            continue;

        switch (e.evt) {
            .mouse => |me| {
                if (me.action == .press and me.button.pointer()) {
                    e.handle(@src(), iw.data());
                    dvui.captureMouse(iw.data(), e.num);
                    const reo_rect: ?dvui.Rect.Physical = if (init_opts.reorderable) |reo| reo.data().rectScale().r else null;
                    const rect: dvui.Rect.Physical = init_opts.rect orelse reo_rect orelse iw.data().rectScale().r;
                    dvui.dragPreStart(me.button, me.p, .{ .offset = rect.topLeft().diff(me.p), .size = rect.size() });
                } else if (me.action == .motion) {
                    if (dvui.captured(iw.data().id)) {
                        e.handle(@src(), iw.data());
                        if (dvui.dragging(me, null)) |_| {
                            ret = e.*;
                            if (init_opts.reorderable) |reo| {
                                reo.reorder.dragStart(reo.data().id.asUsize(), e.*); // reorder grabs capture
                            }
                            break :loop;
                        }
                    }
                }
            },
            else => {},
        }
    }
    iw.draw();
    iw.deinit();
    return ret;
}

pub fn reorderable(self: *ReorderWidget, src: std.builtin.SourceLocation, init_opts: Reorderable.InitOptions, opts: Options) *Reorderable {
    const ret = dvui.widgetAlloc(Reorderable);
    ret.init(src, self, init_opts, opts);
    ret.install();
    return ret;
}

pub const Reorderable = struct {
    pub const InitOptions = struct {

        // set to true for a reorderable that represents a final empty slot in
        // the list shown during dragging
        last_slot: bool = false,

        // if null, uses widget id
        // if non-null, must be unique among reorderables in a single reorder
        reorder_id: ?usize = null,

        // if false, caller responsible for drawing something when targetRectScale() returns true
        draw_target: bool = true,

        // if false, caller responsible for calling reinstall() when targetRectScale() returns true
        reinstall: bool = true,
    };

    wd: WidgetData,
    reorder: *ReorderWidget,
    init_options: Reorderable.InitOptions,
    options: Options,
    installed: bool = false,
    floating_widget: ?dvui.FloatingWidget = null,
    target_rs: ?dvui.RectScale = null,
    layout: dvui.BasicLayout = .{},

    pub fn init(self: *Reorderable, src: std.builtin.SourceLocation, reorder: *ReorderWidget, init_opts: Reorderable.InitOptions, opts: Options) void {
        const defaults = Options{ .name = "Reorderable" };
        const options = defaults.override(opts);
        self.* = .{
            .reorder = reorder,
            .init_options = init_opts,
            .options = options,
            .wd = WidgetData.init(src, .{}, options.override(.{ .rect = .{} })),
        };
    }

    // can call this after init before install
    pub fn floating(self: *Reorderable) bool {
        // if drag_point is non-null, id_reorderable is non-null
        if (self.reorder.drag_point != null and self.reorder.id_reorderable.? == (self.init_options.reorder_id orelse self.data().id.asUsize())) {
            return true;
        }

        return false;
    }

    pub fn install(self: *Reorderable) void {
        self.installed = true;
        if (self.reorder.drag_ending or dvui.captured(self.reorder.data().id) or (self.reorder.init_opts.drag_name != null and dvui.dragName(self.reorder.init_opts.drag_name.?))) {
            if (self.reorder.drag_point != null and self.reorder.id_reorderable.? == (self.init_options.reorder_id orelse self.data().id.asUsize())) {
                const topleft = dvui.currentWindow().mouse_pt.plus(dvui.dragOffset(self.reorder.drag_button.?));
                // we are being dragged - put in floating widget
                self.reinstall1();

                self.floating_widget = @as(dvui.FloatingWidget, undefined);
                self.floating_widget.?.init(@src(), .{ .mouse_events = false }, .{ .rect = Rect.fromPoint(.cast(topleft.toNatural())), .min_size_content = self.reorder.reorderable_size });

                self.reinstall2();
            } else {
                if (self.init_options.last_slot) {
                    self.wd = WidgetData.init(self.data().src, .{}, self.options.override(.{ .min_size_content = self.reorder.reorderable_size }));
                } else {
                    self.wd = WidgetData.init(self.data().src, .{}, self.options);
                }
                const rs = self.data().rectScale();

                if (!self.reorder.found_slot and rs.r.contains(dvui.currentWindow().mouse_pt)) {
                    // user is dragging something over this rect
                    self.target_rs = rs;
                    self.reorder.found_slot = true;

                    if (self.init_options.draw_target) {
                        rs.r.fill(.{}, .{ .color = .{ .color = dvui.themeGet().focus }, .fade = 1.0 });
                    }

                    if (self.init_options.reinstall and !self.init_options.last_slot) {
                        self.reinstall();
                    }
                }

                if (self.target_rs == null or self.init_options.last_slot) {
                    self.data().register();
                    dvui.parentSet(self.widget());
                }
            }
        } else {
            self.wd = WidgetData.init(self.data().src, .{}, self.options);
            self.reorder.reorderable_size = self.wd.rect.size();

            self.wd.register();
            dvui.parentSet(self.widget());
        }
    }

    pub fn targetRectScale(self: *Reorderable) ?dvui.RectScale {
        return self.target_rs;
    }

    pub fn removed(self: *Reorderable) bool {
        if (self.reorder.drag_ending and self.reorder.drag_point != null and self.reorder.id_reorderable.? == (self.init_options.reorder_id orelse self.data().id.asUsize())) {
            return true;
        }

        return false;
    }

    // must be called after install()
    pub fn insertBefore(self: *Reorderable) bool {
        if (!self.installed) {
            dvui.log.err("Reorderable.insertBefore() must be called after install()", .{});
            std.debug.assert(false);
        }

        if (self.reorder.drag_ending and self.target_rs != null) {
            return true;
        }

        return false;
    }

    pub fn reinstall(self: *Reorderable) void {
        self.reinstall1();
        self.reinstall2();
    }

    pub fn reinstall1(self: *Reorderable) void {
        // send our target rect to the parent for sizing
        self.data().minSizeMax(self.data().rect.size());
        self.data().minSizeReportToParent();
    }

    pub fn reinstall2(self: *Reorderable) void {
        // reinstall ourselves getting the next rect from parent
        const id = self.wd.id;
        self.wd = WidgetData.init(self.wd.src, .{ .id_override = id }, self.options);
        self.wd.register();
        dvui.parentSet(self.widget());
    }

    pub fn widget(self: *Reorderable) Widget {
        return Widget.init(self, Reorderable.data, Reorderable.rectFor, Reorderable.screenRectScale, Reorderable.minSizeForChild);
    }

    pub fn data(self: *Reorderable) *WidgetData {
        return self.wd.validate();
    }

    pub fn rectFor(self: *Reorderable, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
        return self.layout.rectFor(self.data().contentRect().justSize(), id, min_size, e, g);
    }

    pub fn screenRectScale(self: *Reorderable, rect: Rect) RectScale {
        return self.data().contentRectScale().rectToRectScale(rect);
    }

    pub fn minSizeForChild(self: *Reorderable, s: Size) void {
        const ms = self.layout.minSizeForChild(s);
        self.data().minSizeMax(self.data().options.padSize(ms));
    }

    pub fn deinit(self: *Reorderable) void {
        defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
        defer self.* = undefined;

        self.data().minSizeSetAndRefresh();
        self.data().minSizeReportToParent();

        dvui.parentReset(self.data().id, self.data().parent);

        if (self.floating_widget) |*fw| {
            fw.deinit();
        }
    }
};

pub fn reorderSlice(comptime T: type, slice: []T, removed_idx: usize, insert_before_idx: usize) void {
    const ri = removed_idx;
    const ibi = insert_before_idx;

    const removed = slice[ri];
    if (ri < ibi) {
        // moving down, shift others up
        for (ri..ibi - 1) |i| {
            slice[i] = slice[i + 1];
        }
        slice[ibi - 1] = removed;
    } else {
        // moving up, shift others down
        for (ibi..ri, 0..) |_, i| {
            slice[ri - i] = slice[ri - i - 1];
        }
        slice[ibi] = removed;
    }
}

test {
    @import("std").testing.refAllDecls(@This());
}

/// A list of three rows, each with a handle tagged "handle0".., that a drag
/// reorders, and what the frames saw.
const EscapeList = struct {
    var items: [3]u8 = .{ 'a', 'b', 'c' };
    var drag_name: ?[]const u8 = null;
    var cancels: usize = 0;
    var escapes_unhandled: usize = 0;
    var removed_seen = false;
    var dropped_seen = false;
    const tags = [_][]const u8{ "handle0", "handle1", "handle2" };

    fn reset(name: ?[]const u8) void {
        items = .{ 'a', 'b', 'c' };
        drag_name = name;
        cancels = 0;
        escapes_unhandled = 0;
        removed_seen = false;
        dropped_seen = false;
    }

    fn frame() !dvui.App.Result {
        if (dvui.dragCancelled(.{}) != null) cancels += 1;
        for (dvui.events()) |e| {
            if (e.evt == .key and e.evt.key.code == .escape and !e.handled) escapes_unhandled += 1;
        }

        var removed: ?usize = null;
        var insert: ?usize = null;
        {
            var reorder = dvui.reorder(@src(), .{ .drag_name = drag_name }, .{ .expand = .both });
            defer reorder.deinit();
            var vbox = dvui.box(@src(), .{}, .{ .expand = .both });
            defer vbox.deinit();

            for (items, 0..) |item, i| {
                var r = reorder.reorderable(@src(), .{}, .{ .id_extra = i, .expand = .horizontal });
                defer r.deinit();
                if (r.removed()) {
                    removed = i;
                } else if (r.insertBefore()) {
                    insert = i;
                }
                var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
                defer hbox.deinit();
                dvui.label(@src(), "{c}", .{item}, .{});
                _ = draggable(@src(), .{ .reorderable = r }, .{ .tag = tags[i], .min_size_content = .all(22) });
            }
            if (reorder.finalSlot()) insert = items.len;
        }

        if (removed != null) removed_seen = true;
        if (insert != null) dropped_seen = true;
        if (removed) |ri| if (insert) |ibi| reorderSlice(u8, &items, ri, ibi);
        return .ok;
    }

    /// Press the first row's handle, drag it over the last row, and press
    /// Escape there if `escape`, then release.
    fn dragFirstOntoLast(escape: bool) !void {
        const cw = dvui.currentWindow();
        try dvui.testing.settle(frame);
        const from = dvui.tagGet("handle0").?.rect.center();
        const to = dvui.tagGet("handle2").?.rect.center();

        _ = try cw.addEventMouseMotion(.{ .pt = from });
        _ = try cw.addEventMouseButton(.left, .press);
        _ = try dvui.testing.step(frame);
        _ = try cw.addEventMouseMotion(.{ .pt = from.plus(.{ .y = 10 }) });
        _ = try dvui.testing.step(frame);
        _ = try cw.addEventMouseMotion(.{ .pt = to });
        _ = try dvui.testing.step(frame);
        try std.testing.expect(cw.dragging.any());

        if (escape) {
            try dvui.testing.pressKey(.escape, .none);
            _ = try dvui.testing.step(frame);
            try std.testing.expect(!cw.dragging.any());
            _ = try dvui.testing.step(frame);
        }

        _ = try cw.addEventMouseButton(.left, .release);
        try dvui.testing.settle(frame);
    }
};

test "a drag of a row dropped on the last row moves it there" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    EscapeList.reset(null);

    try EscapeList.dragFirstOntoLast(false);

    try std.testing.expect(EscapeList.dropped_seen);
    try std.testing.expect(!std.mem.eql(u8, "abc", &EscapeList.items));
    try std.testing.expectEqual(0, EscapeList.cancels);
}

test "Escape during a drag of a row puts it back, drops nothing, and is taken" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    for ([_]?[]const u8{ null, "escape-list" }) |name| {
        EscapeList.reset(name);
        try EscapeList.dragFirstOntoLast(true);

        try std.testing.expectEqualStrings("abc", &EscapeList.items);
        try std.testing.expect(!EscapeList.removed_seen);
        try std.testing.expect(!EscapeList.dropped_seen);
        try std.testing.expectEqual(1, EscapeList.cancels);
        try std.testing.expectEqual(0, EscapeList.escapes_unhandled);
        // no row floats: each handle is drawn in the list again
        try dvui.testing.expectVisible("handle0");
    }
}

test "Escape with no drag reaches the widgets" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    EscapeList.reset(null);

    try dvui.testing.settle(EscapeList.frame);
    try dvui.testing.pressKey(.escape, .none);
    _ = try dvui.testing.step(EscapeList.frame);

    try std.testing.expectEqual(2, EscapeList.escapes_unhandled);
    try std.testing.expectEqual(0, EscapeList.cancels);
}
