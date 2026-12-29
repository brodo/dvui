fingers: [dvui.enums.Button.FINGERS]Finger = @splat(.{}),
/// Use this cursor from when a drag starts to when it ends.
cursor: ?dvui.enums.Cursor = null,
/// Whether a press of Escape ends every drag that runs as cancelled, as
/// `Window.dragCancel` does, and is taken: no widget sees the key, its
/// repeats or its release.  A drag Escape can't end is a fault on every
/// platform, so this is the default; a program that gives Escape a meaning
/// of its own during a drag sets it to false.
escape_cancels: bool = true,

const Dragging = @This();

pub var threshold: f32 = 3;

// drag info for each finger
pub const Finger = struct {
    state: State = .none,
    button: dvui.enums.Button = .none, // used to differentiate mouse buttons
    pt: Point.Physical = .{},
    /// Offset of point of interest from the mouse.  Useful during a drag to
    /// locate where to move the point of interest.
    offset: Point.Physical = .{},
    /// Size of the item being dragged.  offset plus this makes a screen rect
    /// saying where the dragged item is relative to the mouse.
    size: Size.Physical = .{},
    /// Used for cross-widget dragging.  See `matchName`.
    name: ?[]const u8 = null,
    /// Where the drag was pressed: the point given to `preStart` or `start`.
    origin: Point.Physical = .{},
    /// The drag was cancelled with its button held: the button's release is
    /// taken, so that it drops nothing and clicks nothing.
    release_taken: bool = false,
    /// The cancel of this finger's drag, for the frame that handles the
    /// events it came with.  See `cancelled`.
    cancel: ?Cancelled = null,
};

/// A drag ended by `Window.dragCancel` or by Escape, rather than by a release.
///
/// A widget that moved something during the drag puts it back where it was
/// at `origin`: a divider its place, a scroll thumb its offset; one that
/// would drop on the release drops nothing.
pub const Cancelled = struct {
    button: dvui.enums.Button,
    /// The name given to `preStart` or `start`, or set for a cross-widget drag.
    name: ?[]const u8,
    /// The widget that had the capture of the drag's pointer.
    capture: ?dvui.Id,
    /// Where the drag was pressed.
    origin: Point.Physical,
};

/// Which cancel `cancelled` asks for: each that is given must match.
pub const CancelledOptions = struct {
    /// Matches the drag of this button's pointer: the mouse, whatever its
    /// button, or this touch.
    button: ?dvui.enums.Button = null,
    /// Matches the drag of this name.
    name: ?[]const u8 = null,
    /// Matches the drag whose pointer this widget had captured.
    id: ?dvui.Id = null,
};

pub const State = enum {
    none,
    prestart,
    dragging,
};

/// Optional features you might want when doing a mouse/touch drag.
pub const StartOptions = struct {
    /// Use this cursor from when a drag starts to when it ends.
    cursor: ?dvui.enums.Cursor = null,

    /// Offset of point of interest from the mouse.  Useful during a drag to
    /// locate where to move the point of interest.
    offset: Point.Physical = .{},

    /// Size of the item being dragged.  offset plus this makes a screen rect
    /// saying where the dragged item is relative to the mouse.
    size: Size.Physical = .{},

    /// Used for cross-widget dragging.  See `matchName`.
    name: ?[]const u8 = null,
};

/// Prepare for a possible mouse drag.  This will detect a drag, and also a
/// normal click (mouse down and up without a drag).
///
/// * `dragging` will return a Point once mouse motion has moved at least
/// threshold (default 3) natural pixels away from `p`.
///
/// * if cursor is non-null and a drag starts, use that cursor while dragging
///
/// * offset given here can be retrieved later with `offset` - example is
/// dragging bottom right corner of floating window.  The drag can start
/// anywhere in the hit area (passing the offset to the true corner), then
/// during the drag, the `offset` is added to the current mouse location to
/// recover where to move the true corner.
///
/// See `start` to immediately start a drag.
pub fn preStart(self: *Dragging, button: dvui.enums.Button, p: Point.Physical, options: StartOptions) void {
    const f = button.finger();
    self.fingers[f].state = .prestart;
    self.fingers[f].button = button;
    self.fingers[f].pt = p;
    self.fingers[f].origin = p;
    self.fingers[f].release_taken = false;
    self.fingers[f].offset = options.offset;
    self.fingers[f].size = options.size;
    self.fingers[f].name = options.name;
    self.cursor = options.cursor;
}

/// Start a mouse drag from p.  Use when only dragging is possible (normal
/// click would do nothing), otherwise use `preStart`.
///
/// * if cursor is non-null, use that cursor while dragging
///
/// * offset given here can be retrieved later with `offset` - example is
/// dragging bottom right corner of floating window.  The drag can start
/// anywhere in the hit area (passing the offset to the true corner), then
/// during the drag, the `offset` is added to the current mouse location to
/// recover where to move the true corner.
pub fn start(self: *Dragging, button: dvui.enums.Button, p: Point.Physical, options: StartOptions) void {
    const f = button.finger();
    self.fingers[f].state = .dragging;
    self.fingers[f].button = button;
    self.fingers[f].pt = p;
    self.fingers[f].origin = p;
    self.fingers[f].release_taken = false;
    self.fingers[f].offset = options.offset;
    self.fingers[f].size = options.size;
    self.fingers[f].name = options.name;
    self.cursor = options.cursor;
}

/// Get offset previously given to `preStart` or `start`.
pub fn getOffset(self: *Dragging, button: dvui.enums.Button) Point.Physical {
    return self.fingers[button.finger()].offset;
}

/// Get rect from mouse position using offset and size previously given to
/// `preStart` or `start`.
pub fn getRect(self: *Dragging, button: dvui.enums.Button) dvui.Rect.Physical {
    const f = self.fingers[button.finger()];
    const topleft = f.pt.plus(f.offset);
    return dvui.Rect.Physical.fromPoint(topleft).toSize(f.size);
}

pub const GetOptions = struct {
    /// If a name is given, `get` returns null immediately if it doesn't match
    /// the name given to `preStart` or `start`.  This is useful for widgets
    /// that need multiple different kinds of drags.
    name: ?[]const u8 = null,

    /// Used to scale the `preStart` dragging to natural pixels on the screen.
    /// This ensures that the amount of movement needed to start the drag is
    /// consistent at different screen DPIs or OS scalings.
    ///
    /// Should be the value of `Window.natural_scale`
    // TODO: This isn't the nicest api and there should probably be a nicer and
    //       more consistent way to access the `Window` instance for this
    window_natural_scale: f32,
};

/// If a mouse drag is happening, return the pixel difference to p from the
/// previous dragging call or the drag starting location (from `preStart`
/// or `start`).  Otherwise return null, meaning a drag hasn't started yet.
///
/// If name is given, returns null immediately if it doesn't match the name /
/// given to `preStart` or `start`.  This is useful for widgets that need
/// multiple different kinds of drags.
pub fn get(self: *Dragging, button: dvui.enums.Button, p: Point.Physical, opts: GetOptions) ?Point.Physical {
    const f = button.finger();
    if (opts.name) |name| {
        if (!std.mem.eql(u8, name, self.fingers[f].name orelse "")) return null;
    }

    switch (self.fingers[f].state) {
        .none => return null,
        .dragging => {
            const dp = p.diff(self.fingers[f].pt);
            self.fingers[f].pt = p;
            return dp;
        },
        .prestart => {
            const dp = p.diff(self.fingers[f].pt);
            const dps = dp.scale(1 / opts.window_natural_scale, Point.Natural);
            if (@abs(dps.x) > threshold or @abs(dps.y) > threshold) {
                self.fingers[f].pt = p;
                self.fingers[f].state = .dragging;
                return dp;
            } else {
                return null;
            }
        },
    }
}

/// True if any finger is `dragging` and `start` (or `preStart`) was given name.
///
/// Use to know when a cross-widget drag is in progress.
pub fn matchName(self: *Dragging, name: ?[]const u8) bool {
    if (name) |n| {
        for (self.fingers) |f| {
            if (f.state == .dragging and f.name != null and std.mem.eql(u8, n, f.name.?)) return true;
        }
    }

    return false;
}

/// Stop any mouse drag.
pub fn end(self: *Dragging, button: dvui.enums.Button) void {
    const f = button.finger();
    self.fingers[f].state = .none;
    self.fingers[f].name = null;
}

/// End the drag of `button`'s pointer as cancelled, if one runs, and say so:
/// `cancelled` gives it until the frame's end, and the button's release is
/// taken.  `capture` is the widget that had the capture of the pointer.  A
/// press that has not moved far enough to be a drag (`preStart`) is left.
///
/// Use `Window.dragCancel`, which also releases the capture.
pub fn cancel(self: *Dragging, button: dvui.enums.Button, capture: ?dvui.Id) bool {
    const f = &self.fingers[button.finger()];
    if (f.state != .dragging) return false;
    f.cancel = .{ .button = f.button, .name = f.name, .capture = capture, .origin = f.origin };
    f.state = .none;
    f.name = null;
    f.release_taken = true;
    return true;
}

/// Whether any finger's drag runs, past `preStart`.
pub fn any(self: *const Dragging) bool {
    for (self.fingers) |f| {
        if (f.state == .dragging) return true;
    }
    return false;
}

/// The drag that was cancelled in this frame, by `Window.dragCancel` or by
/// Escape, that matches `opts`, or null.  A widget that moved something
/// during its drag calls it each frame, and puts it back where it was.
pub fn cancelled(self: *const Dragging, opts: CancelledOptions) ?Cancelled {
    for (self.fingers, 0..) |f, i| {
        const c = f.cancel orelse continue;
        if (opts.button) |b| if (b.finger() != i) continue;
        if (opts.id) |id| if (c.capture != id) continue;
        if (opts.name) |n| if (c.name == null or !std.mem.eql(u8, n, c.name.?)) continue;
        return c;
    }
    return null;
}

/// Whether the release of `button` is that of a drag that was cancelled, and
/// clear it.  `Window` takes such a release.
pub fn takeRelease(self: *Dragging, button: dvui.enums.Button) bool {
    const f = &self.fingers[button.finger()];
    defer f.release_taken = false;
    return f.release_taken;
}

/// Forget the cancels of this frame.  `Window.end` calls it.
pub fn frameEnd(self: *Dragging) void {
    for (&self.fingers) |*f| f.cancel = null;
}

pub fn slot(self: *Dragging, button: dvui.enums.Button) *Finger {
    return &self.fingers[button.finger()];
}

const std = @import("std");
const dvui = @import("dvui.zig");

const Point = dvui.Point;
const Size = dvui.Size;
