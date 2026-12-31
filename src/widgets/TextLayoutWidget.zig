const builtin = @import("builtin");
const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Point = dvui.Point;
const Rect = dvui.Rect;
const RectScale = dvui.RectScale;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;
const FloatingWidget = dvui.FloatingWidget;
const AccessKit = dvui.AccessKit;

const TextLayoutWidget = @This();

/// When break_lines is true, you can't get both a min width and min height,
/// since the width will affect the height.  In this case, min width will be as
/// if break_lines was false, and min_height will be the height needed at the
/// current width.
///
/// In many cases on our first frame we have a width of zero, which would make
/// min height very large, so instead we assume we will get our min width (or
/// 500 if our min width is zero).
pub var defaults: Options = .{
    .name = "TextLayout",
    .role = .group,
    .padding = Rect.all(6),
    .background = true,
    .style = .content,
};

pub const InitOptions = struct {
    selection: ?*Selection = null,

    /// If true, break text on space to fit (or any character if width is < 10 Ms)
    break_lines: bool = true,

    /// If true, assume text (and text height) is the same as we saw last frame
    /// and only process what is needed for visibility (and copy).
    cache_layout: bool = false,

    /// Whether to enter touch editing mode on a touch-release (no drag) if we
    /// were not focused before the touch.
    touch_edit_just_focused: bool = true,

    /// If non null, overrides `Window.kerning` setting.
    kerning: ?bool = null,

    focused: ?bool = null,
    show_touch_draggables: bool = true,

    process_events_in_deinit: bool = true,

    /// Where the text a selection puts on the primary selection comes from,
    /// on a system that has one (`dvui.primarySelectionHas`).
    primary_selection: PrimarySelection = .laid_out,
};

/// Where the text a selection puts on the primary selection comes from. The
/// selection is put there once the person has made it or changed it, by the
/// mouse when the button is released and by the keyboard at each key, and not
/// again while it stays the same.
pub const PrimarySelection = enum {
    /// The layout puts the selected text it lays out there, in the frame after
    /// the selection was made.
    laid_out,
    /// The layout sets `primary_selection_due` in `addTextDone`, for the
    /// widget that owns the text to put it there, as `TextEntryWidget` does.
    owner,
    /// Nothing is put there, as for a password.
    none,
};

pub const Selection = struct {
    const Affinity = enum {
        before,
        after,
    };

    cursor: usize = 0,
    start: usize = 0,
    end: usize = 0,

    // if the characters on either side of cursor are split across lines:
    // - before means cursor is logically at the end of the first char
    // - after means the cursor is logically at the beginning of the second char
    affinity: Affinity = .after,

    pub fn empty(self: *Selection) bool {
        return self.start == self.end;
    }

    pub fn selectAll(self: *Selection) void {
        self.start = 0;
        self.cursor = 0;
        self.end = std.math.maxInt(usize);
    }

    pub fn moveCursor(self: *Selection, idx: usize, select: bool) void {
        //std.debug.print("moveCursor {d} {}\n", .{ idx, select });
        self.affinity = .after;
        if (select) {
            if (self.cursor == self.start) {
                // move the start
                self.cursor = idx;
                self.start = idx;
            } else {
                // move the end
                self.cursor = idx;
                self.end = idx;
            }
        } else {
            // removing any selection
            self.cursor = idx;
            self.start = idx;
            self.end = idx;
        }

        self.order();
    }

    pub fn order(self: *Selection) void {
        if (self.end < self.start) {
            const tmp = self.start;
            self.start = self.end;
            self.end = tmp;
        }
    }
};

// Text selection information for accesskit.
const TextRunSelectionInfo = struct {
    node_id: dvui.Id,
    pos: usize,
};

// Used to record from last frame lines where we need to start with extra
// vertical space, because text later in the line has a larger ascent than
// earlier in the line.
const LineAscent = struct {
    line: usize,
    ascent: f32,
};

/// This is used for word selection - 2 clicks and ctrl+left/right - everything
/// here is not a word, and everything else is.
pub const word_breaks = " \n!\"#$%&()*+,-./:;<=>?@[\\]^_`{|}~";

pub const Region = struct { start: usize, end: usize };

/// Frame-to-frame state under one data key: one lookup per frame and one
/// allocation per widget instead of one per field.
const State = struct {
    prev_scale: f32,
    prev_break_lines: bool,
    prev_width: f32,
    // when this is true and we have focus, show the floating widget with select all, copy, etc.
    touch_editing: bool = false,
    te_first: bool = true,
    te_show_draggables: bool = true,
    te_show_context_menu: bool = true,
    te_focus_on_touchdown: bool = false,
    sel_start_r: Rect = .{},
    sel_end_r: Rect = .{},
    // AccessKit's count of tree updates during the frame the text runs were
    // last recorded in
    textruns_updates: u64 = 0,
    // true if a run kept last frame may link to the wrong run on its line, so
    // all runs are built again
    textruns_rebuild: bool = false,
    // the bytes of the selection put on the primary selection last, until the
    // selection is empty
    primary_region: ?Region = null,
    // true if the next frame puts the selected text it lays out on the
    // primary selection
    primary_due: bool = false,
};

// A text run as AccessKit was given it, so that a run that has not changed in
// the next frame keeps its nodes.
const TextRunKept = struct {
    // byte of the layout's text the run starts at, which its id follows from
    byte: usize,
    // hash of what the run's nodes hold
    key: u64,
    // line, which runs share to be linked
    line: usize,
    // true if the run is linked to the next run on its line
    next_linked: bool = false,
    // true if the run's nodes were kept this frame
    kept: bool = false,
    // true if the run was linked to the next run on its line when it was sent
    sent_next_linked: bool = false,
};

const cache_layout_debug = false;

const CursorUpDown = struct {
    pt: Point, // estimate of where the new cursor will be, useful to know what we have to run
    line: usize, // line we actually want, useful when lines have different fonts
};

wd: WidgetData,
state: *State,
corners: [4]?Rect = @splat(null),
corners_min_size: [4]?Size = @splat(null),
corners_last_seen: ?u8 = null,
insert_pt: Point = Point{},
current_line_height: f32 = 0.0,
current_line_ascent: f32 = 0.0,
current_line_ascent_recorded: f32 = 0.0,
line_ascents_idx: usize = 0,
line_ascents: []LineAscent = &.{}, // from last frame
line_ascents_new: std.ArrayList(LineAscent) = .empty, // creating this frame
prevClip: Rect.Physical = .{},
visual_width: f32 = 0,
kerning: ?bool,
break_lines: bool,
current_line_width: f32 = 0.0, // width of lines if break_lines was false
touch_edit_just_focused: bool,
process_events_in_deinit: bool,

cursor_pt: ?Point = null,
cursor_event: ?dvui.Event.EventTypes = null,
click_pt: ?Point = null,
click_event: ?dvui.Event.EventTypes = null,

line: usize = 0,
bytes_seen: usize = 0,
first_byte_in_line: usize = 0,
/// might point to `selection_store`
selection: *Selection,

/// For simplicity we only handle a single kind of selection change per frame
sel_move: union(enum) {
    none: void,

    // mouse down to move cursor and dragging to select
    mouse: struct {
        down_pt: ?Point = null, // point we got the mouse down (frame 1)
        byte: ?usize = null, // byte index of pt (find on frame 1, keep while captured)
        drag_pt: ?Point = null, // point of current mouse drag
    },

    // second click or touch selects word at pointer
    // third click selects line at pointer
    expand_pt: struct {
        pt: ?Point = null,
        bytes: [2]usize = .{ 0, 0 }, // start and end of original selection while dragging
        select: bool = true, // false - move cursor, true - change selection
        dragging: bool = false,
        done: bool = false, // finished our work this frame?
        which: enum {
            word,
            line,
            home,
            end,
        },
        last: [2]usize = .{ 0, 0 }, // index of last 2 space/newline we've seen
    },

    // moving left/right by characters
    char_left_right: struct {
        count: i8 = 0,
        select: bool = true, // false - move cursor, true - change selection
        buf: [20]u8 = @splat(0), // only used when count < 0
    },

    // moving cursor up/down
    // - this can be pipelined, so we might get more count on the same frame 2
    // we are adjusting for the previous count
    cursor_updown: struct {
        count: i16 = 0, // lines, positive is down (get this on frame 1, set pt/line once we see the cursor)
        updown: ?CursorUpDown = null, // get this on frame 2
        select: bool = true, // false - move cursor, true - change selection
    },

    // moving left/right by words
    word_left_right: struct {
        count: i8 = 0,
        select: bool = true, // false - move cursor, true - change selection
        scratch_kind: enum {
            punc, // space, newline, or ascii puncutation
            word,
        } = .punc,
        // indexes of the last starts of words (only used when count < 0)
        word_start_idx: [5]usize = .{ 0, 0, 0, 0, 0 },
    },
} = .none,

sel_start_r_new: ?Rect = null,
sel_end_r_new: ?Rect = null,
sel_pts: [2]?Point = [2]?Point{ null, null },

cursor_seen: bool = false,
/// SAFETY: Set in `textAddEx`
cursor_rect: Rect = undefined,
scroll_to_cursor: bool = false,
scroll_to_cursor_next_frame: bool = false,

add_text_done: bool = false,

copy_sel: ?Selection = null,
copy_slice: ?[]u8 = null,

primary_selection: PrimarySelection,
// the selection whose text is collected for the primary selection, and what
// was collected of it
primary_sel: ?Selection = null,
primary_slice: ?[]u8 = null,
/// True after `addTextDone` if the layout's `primary_selection` is `.owner`
/// and the selection is to be put on the primary selection.
primary_selection_due: bool = false,

focus_at_start: bool = false,
/// SAFETY: Set in `touchEditing`
te_floating: FloatingWidget = undefined,

cache_layout: bool = false,
cache_layout_last_byte: usize = 0,
cache_layout_region: ?Region = null,
byte_height_ready: ?BytePos = null,
byte_heights: []BytePos = &.{}, // from last frame
byte_heights_new: std.ArrayList(BytePos) = .empty, // creating this frame
byte_height_after_idx: ?usize = null,
byte_height_edit_idx: ?usize = null,
byte_height_width: f32 = 0.0,
edit_start: usize = std.math.maxInt(usize),
edit_end: usize = 0,
edit_added: i64 = 0,

// AccessKit text reading / selection
textrun_parent_prev: ?dvui.Id = null,
textrun_anchor: ?TextRunSelectionInfo = null,
textrun_focus: ?TextRunSelectionInfo = null,
textrun_cursor: ?TextRunSelectionInfo = null,
textrun_last: ?TextRunSelectionInfo = null,
// the point the runs' bounds are measured from, the top left of the content if
// the runs are children of this widget's own node, which moves them by it
textrun_origin: dvui.Point.Physical = .{},
// the runs of last frame, by their bytes
textruns_prev: []const TextRunKept = &.{},
// index into textruns_prev of the first run not before the current one
textruns_prev_idx: usize = 0,
// the runs of this frame
textruns_new: std.ArrayList(TextRunKept) = .empty,
// true if the nodes of last frame's runs are still in AccessKit's tree
textruns_keep: bool = false,
// true if a kept run links to the wrong run on its line
textruns_rebuild: bool = false,
// Did the last textAdd end with a newline?
newline: bool = false,

// bytes of the box added last, until text follows it, for moving the cursor
// left over the box as one character
box_before: ?Region = null,
// true after a block box, so the next text or box starts on a new line
break_after_block: bool = false,
// rects of the boxes, whose mouse events are left to the widgets drawn there
box_rects: []Rect = &.{}, // from last frame
box_rects_new: std.ArrayList(Rect) = .empty, // creating this frame

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *TextLayoutWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    const options = defaults.override(opts);
    const scale_new = dvui.parentGet().screenRectScale(Rect{}).s;

    self.* = .{
        .wd = WidgetData.init(src, .{ .scroll_when_focused = false }, options),
        // SAFETY: set below
        .state = undefined,
        .break_lines = init_opts.break_lines,
        .cache_layout = init_opts.cache_layout,
        .kerning = init_opts.kerning,
        .touch_edit_just_focused = init_opts.touch_edit_just_focused,
        .process_events_in_deinit = init_opts.process_events_in_deinit,
        .primary_selection = init_opts.primary_selection,

        // SAFETY: set below
        .selection = undefined,
    };
    self.state = dvui.dataGetPtrDefault(null, self.wd.id, "__state", State, .{
        .prev_scale = scale_new,
        .prev_break_lines = init_opts.break_lines,
        .prev_width = self.data().rect.w,
    });
    self.selection = if (init_opts.selection) |sel_in| sel_in else dvui.dataGetPtrDefault(null, self.wd.id, "_selection", Selection, .{});
    if (self.state.primary_due) {
        self.state.primary_due = false;
        if (self.primary_selection == .laid_out) self.primary_sel = self.selection.*;
    }

    if (dvui.dataGetSlice(null, self.wd.id, "__byte_pos", []BytePos)) |bh| self.byte_heights = bh;
    if (dvui.dataGetSlice(null, self.wd.id, "__line_ascents", []LineAscent)) |la| self.line_ascents = la;
    if (dvui.dataGetSlice(null, self.wd.id, "__box_rects", []Rect)) |br| self.box_rects = br;

    if (dvui.dataGet(null, self.wd.id, "_scroll_to_cursor", bool) orelse false) {
        dvui.dataRemove(null, self.wd.id, "_scroll_to_cursor");
        self.scroll_to_cursor = true;
    }

    if (self.cache_layout and self.state.prev_scale != scale_new) {
        dvui.log.debug("{x} TextLayoutWidget forcing cache_layout false due to scale change", .{self.data().id});
        self.cache_layout = false;
    }
    self.state.prev_scale = scale_new;

    if (self.cache_layout and self.state.prev_break_lines != self.break_lines) {
        dvui.log.debug("{x} TextLayoutWidget forcing cache_layout false due to break_lines change", .{self.data().id});
        self.cache_layout = false;
    }
    self.state.prev_break_lines = self.break_lines;

    if (self.cache_layout and self.break_lines and self.state.prev_width != self.data().rect.w) {
        dvui.log.debug("{x} TextLayoutWidget forcing cache_layout false due to width change while break_lines", .{self.data().id});
        self.cache_layout = false;
    }
    self.state.prev_width = self.data().rect.w;

    self.focus_at_start = init_opts.focused orelse (self.data().id == dvui.focusedWidgetId());

    self.data().register();
    dvui.parentSet(self.widget());

    if (dvui.captured(self.data().id)) {
        if (dvui.dataGet(null, self.data().id, "_sel_move_mouse_byte", usize)) |p| {
            self.sel_move = .{ .mouse = .{ .byte = p } };
        }

        if (dvui.dataGet(null, self.data().id, "_sel_move_expand_pt_which", @TypeOf(self.sel_move.expand_pt.which))) |w| {
            if (dvui.dataGet(null, self.data().id, "_sel_move_expand_pt_bytes", [2]usize)) |bytes| {
                // set done to true, only matters if we are dragging which sets it back to false
                self.sel_move = .{ .expand_pt = .{ .which = w, .bytes = bytes, .done = true } };
            }
        }
    }

    if (dvui.dataGet(null, self.data().id, "_sel_move_cursor_updown", CursorUpDown)) |cud| {
        self.sel_move = .{ .cursor_updown = .{ .updown = cud } };
        dvui.dataRemove(null, self.data().id, "_sel_move_cursor_updown");
        if (dvui.dataGet(null, self.data().id, "_sel_move_cursor_updown_select", bool)) |cud_sel| {
            self.sel_move.cursor_updown.select = cud_sel;
            dvui.dataRemove(null, self.data().id, "_sel_move_cursor_updown_select");
        }
    }

    const control_opts: Options = .{};

    const rs = self.data().contentRectScale();

    self.data().borderAndBackground(.{});

    // clip to background rect for possible corner widgets, addTextEx clips to content rect
    self.prevClip = dvui.clip(self.data().backgroundRectScale().r);

    // visual_width is for cache_layout, once we've clipped to content rect we
    // get a smaller width if at the very left or right (due to padding)
    self.visual_width = self.data().contentRectScale().rectFromPhysical(dvui.clipGet()).w;
    if (self.visual_width == 0) self.visual_width = 500;

    if (init_opts.show_touch_draggables and self.state.touch_editing and self.state.te_show_draggables and self.focus_at_start and self.data().visible()) {
        const size = 36;
        {

            // calculate visible before FloatingWidget changes clip

            // We only draw if visible (to prevent drawing way outside the
            // textLayout), but we always process the floating window so that
            // we maintain capture.  That way you can drag a draggable off the
            // textLayout (so it's not visible), which causes a scroll, but
            // when the draggable shows back up you are still dragging it.

            // sel_start_r might be just off the right-hand edge, so widen it
            var cursor = self.state.sel_start_r;
            cursor.x -= 1;
            cursor.w += 1;
            const visible = !dvui.clipGet().intersect(rs.rectToPhysical(cursor)).empty();

            var rect = self.state.sel_start_r;
            rect.y += rect.h; // move to below the line
            const srs = self.screenRectScale(rect);
            rect = dvui.windowRectScale().rectFromPhysical(srs.r);
            rect.x -= size;
            rect.w = size;
            rect.h = size;

            var fc: dvui.FloatingWidget = undefined;
            fc.init(@src(), .{}, .{ .rect = rect });

            var offset: Point.Physical = dvui.dataGet(null, fc.data().id, "_offset", Point.Physical) orelse .{};

            const fcrs = fc.data().rectScale();
            const evts = dvui.events();
            for (evts) |*e| {
                if (!dvui.eventMatch(e, .{ .id = fc.data().id, .r = fcrs.r }))
                    continue;

                if (e.evt == .mouse) {
                    const me = e.evt.mouse;
                    if (me.action == .press and me.button.touch()) {
                        dvui.captureMouse(fc.data(), e.num);
                        self.state.te_show_context_menu = false;
                        offset = fcrs.r.topRight().diff(me.p);

                        // give an extra offset of half the cursor height
                        offset.y -= self.state.sel_start_r.h * 0.5 * rs.s;
                    } else if (me.action == .release and me.button.touch() and dvui.captured(fc.data().id)) {
                        dvui.captureMouse(null, e.num);
                        dvui.dragEnd(me.button);
                    } else if (me.action == .motion and dvui.captured(fc.data().id)) {
                        const corner = me.p.plus(offset);
                        self.sel_pts[0] = self.data().contentRectScale().pointFromPhysical(corner);
                        self.sel_pts[1] = self.state.sel_end_r.topLeft().plus(.{ .y = self.state.sel_end_r.h / 2 });

                        self.sel_pts[0].?.y = @min(self.sel_pts[0].?.y, self.sel_pts[1].?.y);

                        // ensure for single-line text entries the draggable can't go above/below line
                        self.sel_pts[0].?.y = std.math.clamp(self.sel_pts[0].?.y, 0, self.data().contentRect().h);

                        dvui.scrollDrag(.{
                            .mouse_pt = corner,
                            .screen_rect = self.data().rectScale().r,
                        });
                    }
                }
            }

            if (visible) {
                var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
                defer path.deinit();

                path.addPoint(.{ .x = fcrs.r.x + fcrs.r.w, .y = fcrs.r.y });
                path.addArc(.{ .x = fcrs.r.x + fcrs.r.w / 2, .y = fcrs.r.y + fcrs.r.h / 2 }, fcrs.r.w / 2, std.math.pi, 0);

                path.build().fillConvex(.{ .color = control_opts.color(.fill) });
                dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1.0 * fcrs.s, .color = self.data().options.color(.border), .closed = true });
            }

            dvui.dataSet(null, fc.data().id, "_offset", offset);
            fc.deinit();
        }

        {
            // calculate visible before FloatingWidget changes clip

            // sel_end_r might be just off the right-hand edge, so widen it
            var cursor = self.state.sel_end_r;
            cursor.x -= 1;
            cursor.w += 1;
            const visible = !dvui.clipGet().intersect(rs.rectToPhysical(cursor)).empty();

            var rect = self.state.sel_end_r;
            rect.y += rect.h; // move to below the line
            const srs = self.screenRectScale(rect);
            rect = dvui.windowRectScale().rectFromPhysical(srs.r);
            rect.w = size;
            rect.h = size;

            var fc: dvui.FloatingWidget = undefined;
            fc.init(@src(), .{}, .{ .rect = rect });

            var offset: Point.Physical = dvui.dataGet(null, fc.data().id, "_offset", Point.Physical) orelse .{};

            const fcrs = fc.data().rectScale();
            const evts = dvui.events();
            for (evts) |*e| {
                if (!dvui.eventMatch(e, .{ .id = fc.data().id, .r = fcrs.r }))
                    continue;

                if (e.evt == .mouse) {
                    const me = e.evt.mouse;
                    if (me.action == .press and me.button.touch()) {
                        dvui.captureMouse(fc.data(), e.num);
                        self.state.te_show_context_menu = false;
                        offset = fcrs.r.topLeft().diff(me.p);

                        // give an extra offset of half the cursor height
                        offset.y -= self.state.sel_start_r.h * 0.5 * rs.s;
                    } else if (me.action == .release and me.button.touch() and dvui.captured(fc.data().id)) {
                        dvui.captureMouse(null, e.num);
                        dvui.dragEnd(me.button);
                    } else if (me.action == .motion and dvui.captured(fc.data().id)) {
                        const corner = me.p.plus(offset);
                        self.sel_pts[0] = self.state.sel_start_r.topLeft().plus(.{ .y = self.state.sel_start_r.h / 2 });
                        self.sel_pts[1] = self.data().contentRectScale().pointFromPhysical(corner);

                        self.sel_pts[1].?.y = @max(self.sel_pts[0].?.y, self.sel_pts[1].?.y);

                        // ensure for single-line text entries the draggable can't go above/below line
                        self.sel_pts[1].?.y = std.math.clamp(self.sel_pts[1].?.y, 0, self.data().contentRect().h);

                        dvui.scrollDrag(.{
                            .mouse_pt = corner,
                            .screen_rect = self.data().rectScale().r,
                        });
                    }
                }
            }

            if (visible) {
                var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
                defer path.deinit();

                path.addPoint(.{ .x = fcrs.r.x, .y = fcrs.r.y });
                path.addArc(.{ .x = fcrs.r.x + fcrs.r.w / 2, .y = fcrs.r.y + fcrs.r.h / 2 }, fcrs.r.w / 2, std.math.pi, 0);

                path.build().fillConvex(.{ .color = control_opts.color(.fill) });
                dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1.0 * fcrs.s, .color = self.data().options.color(.border), .closed = true });
            }

            dvui.dataSet(null, fc.data().id, "_offset", offset);
            fc.deinit();
        }
    }

    if (self.data().accesskit_node()) |ak_node| {
        dvui.AccessKit.nodeSetReadOnly(ak_node);
    }

    if (dvui.accesskit_enabled and options.role.? != .none) {
        var vp = dvui.virtualParent(@src(), .{ .role = .label });
        defer vp.deinit();
        var cw = dvui.currentWindow();
        self.textrun_parent_prev = cw.accesskit.text_run_parent;
        cw.accesskit.text_run_parent = vp.data().id;
        if (vp.data().accesskit_node()) |vp_node| {
            // The runs are placed from the top left of the content, which the
            // node of the text moves them by, so that they keep their bounds
            // while the text scrolls.
            const content = self.data().contentRectScale().r;
            self.textrun_origin = content.topLeft();
            AccessKit.nodeSetTransform(vp_node, .{ ._0 = .{ 1, 0, 0, 1, content.x, content.y } });
            AccessKit.nodeSetBounds(vp_node, .{ .x0 = 0, .y0 = 0, .x1 = content.w, .y1 = content.h });
        }
    }
    if (dvui.accesskit_enabled) {
        if (dvui.dataGetSlice(null, self.wd.id, "__textruns", []TextRunKept)) |runs| self.textruns_prev = runs;
        self.textruns_keep = dvui.currentWindow().accesskit.retainedSince(self.state.textruns_updates) and
            !self.state.textruns_rebuild;
    }
}

pub fn format(self: *TextLayoutWidget, comptime fmt: []const u8, args: anytype, opts: Options) void {
    comptime if (!std.unicode.utf8ValidateSlice(fmt)) @compileError("Format strings must be valid utf-8");
    const cw = dvui.currentWindow();
    const l = std.fmt.allocPrint(cw.lifo(), fmt, args) catch |err| blk: {
        dvui.logError(@src(), err, "Failed to print", .{});
        break :blk fmt;
    };
    defer if (l.ptr != fmt.ptr) cw.lifo().free(l);
    self.addText(l, opts);
}

pub fn addText(self: *TextLayoutWidget, text: []const u8, opts: Options) void {
    _ = self.addTextEx(text, .none, opts);
}

pub fn addTextClick(self: *TextLayoutWidget, text: []const u8, opts: Options) ?dvui.Event.EventTypes {
    return if (self.addTextEx(text, .click, opts)) |m| m.event else null;
}

pub const AddLinkOptions = struct {
    /// url navigated to when clicked
    url: []const u8,

    /// text shown to user - if null, uses url
    text: ?[]const u8 = null,
};

pub fn addLink(self: *TextLayoutWidget, init_opts: AddLinkOptions, opts: Options) void {
    const defs: Options = .{ .color_text = .{ .color = dvui.themeGet().focus }, .font = dvui.Font.theme(.body).withUnderline(.{}) };
    if (self.addTextClick(init_opts.text orelse init_opts.url, defs.override(opts))) |click_event| {
        const new_window = (click_event == .mouse and (click_event.mouse.button == .middle or click_event.mouse.mod.matchBind("ctrl/cmd")));
        _ = dvui.openURL(.{ .url = init_opts.url, .new_window = new_window });
    }
}

/// A hover/click match against a run of text
pub const HoverMatch = struct {
    event: dvui.Event.EventTypes,
    rect: Rect,
};

pub fn addTextHover(self: *TextLayoutWidget, text: []const u8, opts: Options) ?HoverMatch {
    return self.addTextEx(text, .hover, opts);
}

pub fn addTextTooltip(self: *TextLayoutWidget, src: std.builtin.SourceLocation, text: []const u8, tooltip: []const u8, opts: Options) void {
    var tt: dvui.FloatingTooltipWidget = undefined;
    tt.init(src, .{
        .active_rect = .{},
        .position = .sticky,
    }, .{ .id_extra = opts.idExtra() });

    if (self.addTextHover(text, opts)) |_| {
        tt.init_options.active_rect = dvui.windowRectPixels();
    }

    if (tt.shown()) {
        var tl = dvui.textLayout(@src(), .{}, .{ .background = false });
        tl.addText(tooltip, .{});
        tl.deinit();
    }

    tt.deinit();
}

// Helper to addTextEx
// - returns byte position if p is before or within r
// - if box is true, r is a box of addBox, and a point within it finds the
//   nearer of its ends
fn findPoint(self: *TextLayoutWidget, p: Point, r: Rect, bytes_seen: usize, txt: []const u8, options: Options, box: bool) ?struct { byte: usize, affinity: Selection.Affinity = .after } {
    if (p.y < r.y or (p.y < (r.y + r.h) and p.x < r.x)) {
        // found it - p is before this rect
        return .{ .byte = bytes_seen };
    }

    if (p.y < (r.y + r.h) and p.x < (r.x + r.w)) {
        // found it - p is in this rect
        const how_far = p.x - r.x;
        var pt_end: usize = undefined;
        if (box) {
            pt_end = if (how_far < r.w / 2) 0 else txt.len;
        } else {
            _ = options.fontGet().textSizeEx(txt, .{ .kerning = self.kerning, .max_width = how_far, .end_idx = &pt_end, .end_metric = .nearest });
        }
        return .{ .byte = bytes_seen + pt_end, .affinity = if (pt_end == txt.len) .before else .after };
    }

    var newline = false;
    if (txt.len > 0 and (txt[txt.len - 1] == '\n')) {
        newline = true;
    }

    if (newline and p.y < (r.y + r.h)) {
        // found it - p is after this rect on same horizontal line
        return .{ .byte = bytes_seen + txt.len - 1 };
    }

    return null;
}

// Called for each piece of text before searching for the cursor.
// Place for selection movement to track points and move the cursor if needed,
// also to track any state they need before the cursor (like word select).
// If box is true, txt stands for a box of addBox, as findPoint says.
fn selMovePre(self: *TextLayoutWidget, txt: []const u8, end: usize, text_rect: Rect, options: Options, box: bool) void {
    const text_line = txt[0..end];
    switch (self.sel_move) {
        .none => {},
        .mouse => |*m| {
            if (m.down_pt) |p| {
                if (self.findPoint(p, text_rect, self.bytes_seen, text_line, options, box)) |ba| {
                    m.byte = ba.byte;
                    self.selection.moveCursor(ba.byte, false);
                    self.selection.affinity = ba.affinity;
                    m.down_pt = null;
                } else {
                    // haven't found it yet, keep cursor at end to not trigger cursor_seen
                    self.selection.moveCursor(self.bytes_seen + end, false);
                }
            } else if (m.drag_pt) |p| {
                if (self.findPoint(p, text_rect, self.bytes_seen, text_line, options, box)) |ba| {
                    self.selection.cursor = ba.byte;
                    self.selection.start = @min(m.byte.?, ba.byte);
                    self.selection.end = @max(m.byte.?, ba.byte);
                    self.selection.affinity = ba.affinity;
                    m.drag_pt = null;
                } else {
                    // haven't found it yet, keep cursor at end to not trigger cursor_seen
                    self.selection.cursor = self.bytes_seen + end;
                    self.selection.start = @min(m.byte.?, self.selection.cursor);
                    self.selection.end = @max(m.byte.?, self.selection.cursor);
                    self.selection.affinity = .after;
                }
            }
        },
        .expand_pt => |*ep| {
            if (ep.pt) |p| {
                if (self.findPoint(p, text_rect, self.bytes_seen, text_line, options, box)) |ba| {
                    self.selection.moveCursor(ba.byte, false);
                    self.selection.affinity = ba.affinity;
                    ep.pt = null;
                } else {
                    // haven't found it yet, keep cursor at end to not trigger cursor_seen
                    self.selection.moveCursor(self.bytes_seen + end, false);
                }

                if (ep.dragging) {
                    self.selection.start = @min(self.selection.start, ep.bytes[0]);
                    self.selection.end = @max(self.selection.end, ep.bytes[1]);
                }
            }
        },
        .char_left_right => {},
        .cursor_updown => |*cud| {
            if (cud.updown) |ud| {
                var found = false;
                if (ud.line == self.line) {
                    if (self.findPoint(.{ .x = ud.pt.x, .y = text_rect.y }, text_rect, self.bytes_seen, text_line, options, box)) |ba| {
                        found = true;
                        self.selection.moveCursor(ba.byte, cud.select);
                        self.selection.affinity = ba.affinity;
                        cud.updown = null;
                    }
                }

                if (!found) {
                    // haven't found it yet, keep cursor at end to not trigger cursor_seen
                    self.selection.moveCursor(self.bytes_seen + end, cud.select);
                }
            }
        },
        .word_left_right => {},
    }
}

// Called when we transition to a new line without seeing a newline char.
// Place for selection movement that is tracking a point to say that the cursor
// should be at the end of the previous line.
fn lineBreak(self: *TextLayoutWidget) void {
    switch (self.sel_move) {
        .none => {},
        .mouse => |*m| {
            if (m.down_pt) |p| {
                if (p.y < self.insert_pt.y) {
                    // point was right of previous line, no newline
                    m.byte = self.bytes_seen;
                    self.selection.affinity = .before;
                    m.down_pt = null;

                    self.cursorSeen();
                }
            } else if (m.drag_pt) |p| {
                if (p.y < self.insert_pt.y) {
                    // point was right of previous line, no newline
                    self.selection.cursor = self.bytes_seen;
                    self.selection.start = @min(m.byte.?, self.selection.cursor);
                    self.selection.end = @max(m.byte.?, self.selection.cursor);
                    self.selection.affinity = .before;
                    m.drag_pt = null;

                    self.cursorSeen();
                }
            }
        },
        .expand_pt => |*ep| {
            if (ep.pt) |p| {
                if (p.y < self.insert_pt.y) {
                    // point was right of previous line, no newline
                    if (ep.last[0] == self.bytes_seen) {
                        // we are at the end of a line and the ending character
                        // was a space, so ignore it
                        ep.last[0] = ep.last[1];
                        self.selection.moveCursor(self.bytes_seen -| 1, false);
                    } else {
                        self.selection.moveCursor(self.bytes_seen, false);
                        self.selection.affinity = .before;
                    }
                    ep.pt = null;

                    self.cursorSeen();
                }
            }

            // if we are doing something like move to end of line, we'll
            // already have moved the cursor to the end of the text and now we
            // find a line break
            if (!ep.done and self.cursor_seen) {
                if (!ep.select) {
                    self.selection.moveCursor(self.selection.cursor, false);
                }

                self.selection.affinity = .before;

                if (!ep.dragging) {
                    ep.bytes[1] = self.selection.end;
                }

                ep.done = true;
            }
        },
        .cursor_updown => |*cud| {
            if (cud.updown) |ud| {
                if (ud.line == self.line) {
                    // point was right of previous line, no newline
                    self.selection.moveCursor(self.bytes_seen, cud.select);
                    self.selection.affinity = .before;
                    cud.updown = null;

                    self.cursorSeen();
                }
            }
        },
        .char_left_right => {},
        .word_left_right => {},
    }
}

// Called for each text processed (maybe empty), text will not straddle cursor.
// Place for selection movement (like word select) to adjust around cursor.
fn selMoveText(self: *TextLayoutWidget, txt: []const u8, start_idx: usize) void {
    if (txt.len == 0) {
        return;
    }

    switch (self.sel_move) {
        .none => {},
        .mouse => {},
        .expand_pt => |*ep| {
            if (!ep.done) {
                const search = if (ep.which == .word) word_breaks else "\n";
                if (!self.cursor_seen) {
                    // maintain index of last punc we saw
                    if (std.mem.findLastAny(u8, txt, search)) |space| {
                        ep.last[1] = ep.last[0];
                        ep.last[0] = start_idx + space + 1;
                        if (std.mem.findLastAny(u8, txt[0..space], search)) |space2| {
                            ep.last[1] = start_idx + space2 + 1;
                        }
                    }
                } else {
                    // searching for next punc
                    if (std.mem.findAny(u8, txt, search)) |space| {
                        // found within our current text
                        self.selection.moveCursor(start_idx + space, ep.select);
                        ep.done = true;
                    } else {
                        // push the cursor to the end, we might see it in lineBreak
                        self.selection.moveCursor(start_idx + txt.len, ep.select);
                    }

                    if (ep.which == .end) {
                        self.scroll_to_cursor_next_frame = true;
                    }

                    if (!ep.dragging) {
                        ep.bytes[1] = self.selection.end;
                    }

                    if (ep.dragging) {
                        self.selection.start = @min(self.selection.start, ep.bytes[0]);
                        self.selection.end = @max(self.selection.end, ep.bytes[1]);
                    }
                }
            }
        },
        .char_left_right => |*clr| {
            if (!self.cursor_seen and clr.count < 0) {
                // save a small lookback buffer

                for (clr.buf, 0..) |_, i| {
                    if (i + txt.len >= clr.buf.len) {
                        clr.buf[i] = txt[txt.len + i - clr.buf.len];
                    } else {
                        clr.buf[i] = clr.buf[i + txt.len];
                    }
                }
            }

            while (self.cursor_seen and clr.count > 0) {
                var cur = self.selection.cursor;

                if (cur == self.first_byte_in_line and self.selection.affinity == .before and !clr.select) {
                    self.selection.affinity = .after;
                } else if (cur < start_idx + txt.len) {
                    const newline = txt[cur - start_idx] == '\n';

                    // move cursor one utf8 char right
                    cur += std.unicode.utf8ByteSequenceLength(txt[cur - start_idx]) catch 1;

                    self.selection.moveCursor(cur, clr.select);
                    if (cur == start_idx + txt.len and !newline) {
                        self.selection.affinity = .before;
                    }
                } else {
                    // nothing we can do on this iteration
                    break;
                }

                clr.count -= 1;

                self.scroll_to_cursor_next_frame = true;
                dvui.refresh(null, @src(), self.data().id);
            }
        },
        .cursor_updown => {},
        .word_left_right => |*wlr| {
            if (wlr.count < 0) {
                // maintain our list of previous starts of words, looking backwards
                var idx = txt.len -| 1;
                var last_kind: enum { punc, word } = if (std.mem.findAnyPos(u8, txt, idx, word_breaks) != null) .punc else .word;

                var word_start_count: usize = 0;

                loop: while (word_start_count < wlr.word_start_idx.len) {
                    switch (last_kind) {
                        .punc => {
                            if (std.mem.findLastNone(u8, txt[0..idx], word_breaks)) |word_end| {
                                last_kind = .word;
                                idx = word_end;
                            } else {
                                // all punc
                                break :loop;
                            }
                        },
                        .word => {
                            var new_word_start: ?usize = null;
                            if (std.mem.findLastAny(u8, txt[0..idx], word_breaks)) |punc| {
                                last_kind = .punc;
                                idx = punc;
                                new_word_start = idx + 1;
                            } else {
                                // all word
                                idx = 0;
                                if (wlr.scratch_kind == .punc) {
                                    // last char from previous iteration was punc and we started with word
                                    new_word_start = idx;
                                }
                            }

                            if (new_word_start) |ws| {
                                var i = wlr.word_start_idx.len - 1;
                                while (i > word_start_count) : (i -= 1) {
                                    wlr.word_start_idx[i] = wlr.word_start_idx[i - 1];
                                }
                                wlr.word_start_idx[word_start_count] = start_idx + ws;
                                word_start_count += 1;
                            }

                            if (idx == 0) {
                                break :loop;
                            }
                        },
                    }
                }

                // record last character kind for next iteration
                if (std.mem.findAnyPos(u8, txt, txt.len -| 1, word_breaks) != null) {
                    wlr.scratch_kind = .punc;
                } else {
                    wlr.scratch_kind = .word;
                }
            }

            while (self.cursor_seen and wlr.count > 0) {
                // do this first, so if we break out of the loop but never see
                // more text we still scroll to cursor
                self.scroll_to_cursor_next_frame = true;
                dvui.refresh(null, @src(), self.data().id);

                switch (wlr.scratch_kind) {
                    .punc => {
                        // skipping over punc
                        if (std.mem.findNonePos(u8, txt, self.selection.cursor -| start_idx, word_breaks)) |non_blank| {
                            self.selection.moveCursor(start_idx + non_blank, wlr.select);
                            wlr.scratch_kind = .word; // now want to skip over word chars
                        } else {
                            // rest was punc
                            self.selection.moveCursor(start_idx + txt.len, wlr.select);
                            break;
                        }
                    },
                    .word => {
                        // skipping over word chars
                        if (std.mem.findAnyPos(u8, txt, self.selection.cursor -| start_idx, word_breaks)) |punc| {
                            self.selection.moveCursor(start_idx + punc, wlr.select);
                            // done with this one
                            wlr.scratch_kind = .punc; // now want to skip over punc
                            wlr.count -= 1;
                        } else {
                            // rest was word
                            self.selection.moveCursor(start_idx + txt.len, wlr.select);
                            break;
                        }
                    },
                }
            }
        },
    }
}

fn cursorSeen(self: *TextLayoutWidget) void {
    self.cursor_seen = true;
    const cr = self.cursor_rect;

    switch (self.sel_move) {
        .none => {},
        .mouse => {},
        .expand_pt => |*ep| {
            if (!ep.done) {
                switch (ep.which) {
                    .word => {
                        self.selection.start = @max(ep.last[0], self.first_byte_in_line);
                        self.selection.cursor = self.selection.end; // put cursor at end so later expansion works
                    },
                    .line => {
                        self.selection.start = self.first_byte_in_line;
                        self.selection.cursor = self.selection.end; // put cursor at end so later expansion works
                    },
                    .home => {
                        self.selection.moveCursor(self.first_byte_in_line, ep.select);
                        ep.done = true;
                        self.scroll_to_cursor_next_frame = true;
                    },
                    .end => {
                        self.scroll_to_cursor_next_frame = true;
                    },
                }

                if (!ep.dragging) {
                    ep.bytes[0] = self.selection.start;
                    ep.bytes[1] = self.selection.end;
                }

                if (ep.dragging) {
                    self.selection.start = @min(self.selection.start, ep.bytes[0]);
                    self.selection.end = @max(self.selection.end, ep.bytes[1]);
                }

                dvui.refresh(null, @src(), self.data().id);
            }
        },
        .char_left_right => |*clr| {
            const sel = self.selection;
            const at_line_start = sel.cursor == self.first_byte_in_line and sel.affinity == .after and !clr.select;
            if (clr.count < 0 and !at_line_start and self.box_before != null and self.box_before.?.end == sel.cursor) {
                // a box just before the cursor is one character, and moving
                // over it stops this frame's moves
                self.selection.moveCursor(self.box_before.?.start, clr.select);
                clr.count = 0;
                self.scroll_to_cursor_next_frame = true;
                dvui.refresh(null, @src(), self.data().id);
            } else if (clr.count < 0) {
                const oldcur = self.selection.cursor;
                var cur = self.selection.cursor;
                while (clr.count < 0 and cur > 0 and (oldcur - cur + 1) <= clr.buf.len) {
                    if (cur == self.first_byte_in_line and self.selection.affinity == .after and !clr.select) {
                        if (clr.buf[clr.buf.len + cur - oldcur - 1] == '\n') {
                            cur -= 1;
                            self.selection.moveCursor(cur, clr.select);
                        } else {
                            self.selection.affinity = .before;
                        }
                    } else {
                        // move cursor one utf8 char left
                        cur -|= 1;
                        while (cur > 0 and oldcur - cur <= clr.buf.len and clr.buf[clr.buf.len + cur - oldcur] & 0xc0 == 0x80) {
                            // in the middle of a multibyte char
                            cur -|= 1;
                        }

                        var bail = false;
                        while ((oldcur - cur) > clr.buf.len or (cur <= oldcur and clr.buf[clr.buf.len + cur - oldcur] & 0xc0 == 0x80)) {
                            // couldn't get to a good place, so reverse
                            cur += 1;
                            bail = true;
                        }

                        if (bail) break;

                        self.selection.moveCursor(cur, clr.select);
                    }

                    clr.count += 1;
                }

                clr.count = 0;

                self.scroll_to_cursor_next_frame = true;
                dvui.refresh(null, @src(), self.data().id);
            }
        },
        .cursor_updown => |*cud| {
            if (cud.count != 0) {
                // If we had cud.updown from last frame, we don't get
                // cursor_seen until we've moved the cursor to that point

                // We only need pt.x, but pt.y is used when cache_layout is
                // true to determine what text needs to be run, so push it far
                // enough that we can be reasonably sure we'll run the text
                // where the cursor will end up.
                const updown: CursorUpDown = .{
                    .pt = .{ .x = cr.x + cr.w / 2, .y = cr.y + @as(f32, @floatFromInt(cud.count)) * cr.h * 3 },
                    .line = if (cud.count > 0) self.line + @as(usize, @intCast(cud.count)) else self.line -| @as(usize, @intCast(-cud.count)),
                };
                cud.count = 0;

                // forward the pixel position and line we want the cursor to be in to
                // the next frame
                dvui.dataSet(null, self.data().id, "_sel_move_cursor_updown", updown);
                dvui.dataSet(null, self.data().id, "_sel_move_cursor_updown_select", cud.select);
                dvui.refresh(null, @src(), self.data().id);

                // even though we scrolled to where we thought the cursor would
                // be, we might have moved up from a long line to a short one
                // and need to scroll horizontally
                self.scroll_to_cursor_next_frame = true;
            }
        },
        .word_left_right => |*wlr| {
            if (wlr.count < 0) {
                const idx2 = @min(-wlr.count - 1, wlr.word_start_idx.len - 1);
                self.selection.moveCursor(wlr.word_start_idx[@intCast(idx2)], wlr.select);
                wlr.count = 0;

                self.scroll_to_cursor_next_frame = true;
                dvui.refresh(null, @src(), self.data().id);
            }
        },
    }

    if (self.scroll_to_cursor) {
        dvui.scrollTo(.{
            .screen_rect = self.screenRectScale(cr.outset(self.data().options.paddingGet())).r,
            // cursor might just have transitioned to a new line, so scroll area has not expanded yet
            .over_scroll = true,
        });
    }
}

/// These cached markers are how we deal with very long documents.  We want to
/// process only the portion that will appear on screen (in the clip region),
/// plus the selection/cursor if needed.
///
/// We record the byte offset at the start of lines at vertical checkpoints.
/// This allows selecting a vertical subset.  We always have one at the very end.
///
/// For long lines (when !break_lines) we record the byte offset at horizontal
/// checkpoints.  This allows skipping internal portions of very long lines
/// (but not the start or end).
pub const BytePos = struct {
    /// Record BytePos (+dist) after a newline if we've gone this many logical pixels vertically.
    pub const y_sep: f32 = 200.0;

    /// byte just after a newline (or after the last byte)
    byte: usize,

    /// positive: y from top of text layout content rect
    /// negative: -x from left
    dist: f32,

    /// width of all text from previous BytePos to this one
    width: f32,

    /// used to integrate with line_ascents
    line: usize,
};

fn addEdits(self: *TextLayoutWidget, bytes: usize) usize {
    if (bytes >= self.edit_end) {
        if (self.edit_added >= 0) {
            return bytes + @as(usize, @intCast(self.edit_added));
        } else {
            return bytes - @as(usize, @intCast(-self.edit_added));
        }
    }

    return bytes;
}

const CacheLayoutNeed = struct {
    vr: Rect, // w/h already have x/y added in
    start: usize,
    end: usize,
};

// Return first of consecutive pair of BytePos we can skip over:
// * both horizontal (dist < 0) on same line
// * both on same side of vr (visible logical Rect but w/h are maxes, already added)
// * both on same side of cursor/selection/edit range
fn cacheLayoutPair(bps: []BytePos, need: CacheLayoutNeed) ?usize {
    for (bps, 0..) |a, k| {
        if (a.dist >= 0) continue;
        if (k + 1 == bps.len) continue;
        const b = bps[k + 1];
        if (b.dist >= 0) continue;
        if (a.line != b.line) continue;

        if (!((a.byte < need.start and b.byte < need.start) or (a.byte > need.end and b.byte > need.end))) continue;

        // FIXME: need an appropriate curtain for cursor movement (what is the curtain we use vertically?)
        if ((-a.dist < need.vr.x and -b.dist < need.vr.x) or
            (need.vr.w < -a.dist and need.vr.w < -b.dist))
        {
            return k;
        }
    }

    return null;
}

// Return the Rect and byte range we need to run
fn cacheLayoutNeeded(self: *TextLayoutWidget) CacheLayoutNeed {
    // intersect our content rect with the clipping rect
    const rs = self.data().contentRectScale();
    const clip_logical = rs.rectFromPhysical(dvui.clipGet());
    var vr = self.data().contentRect().justSize().intersect(clip_logical);

    // convert to min/max
    vr.w = vr.x + vr.w;
    vr.h = vr.y + vr.h;

    // expand to include mouse pointer (like click-dragging where the mouse
    // pointer might be outside our content rect)
    const mouse = switch (self.sel_move) {
        .mouse => |m| m.down_pt orelse m.drag_pt,
        .expand_pt => |ep| ep.pt,
        else => null,
    };

    if (mouse) |m| {
        vr.x = @min(vr.x, m.x);
        vr.y = @min(vr.y, m.y);

        vr.w = @max(vr.w, m.x);
        vr.h = @max(vr.h, m.y);
    }

    if (self.sel_move == .expand_pt and self.sel_move.expand_pt.which == .word) {
        // we are locating the cursor and expanding selection from there to
        // include a word, so we need vr to include the cursor and (hopefully)
        // whole word
        vr.x -= 200;
        vr.w += 200;
    }

    var force_start: usize = self.edit_start;
    var force_end: usize = self.edit_end;

    for ([_]?Selection{ self.copy_sel, self.primary_sel }) |copying| if (copying) |sel| {
        force_start = @min(force_start, sel.start);
        force_end = @max(force_end, sel.end);
    };

    // CURSOR_NOTE: This whole cursor thing is because in cases where we are looking
    // for the cursor, or the cursor is moving further into the document,
    // addText keeps pushing the cursor to the end of the processed text until
    // it finds where it should go.
    //
    // But that interferes with finding how many BytePos we can skip (search
    // for CURSOR_NOTE), because the assumption is that the end of the region
    // is > cursor, but if addText moves the cursor (positively), then
    // force_end can be >= the region end.
    //
    // Example is expand_pt .end - we must run the bytes including the cursor,
    // but once we find it addText will keep moving the cursor to the end of
    // the processed bytes until we get to the end of the line.
    //
    // So if the cursor might be moved positively during addText, we want to
    // stop including it once we've seen it.
    var exclude_cursor = false;

    // if we are moving the cursor, need to process the text around where we are moving it
    switch (self.sel_move) {
        .none => {},
        .mouse => exclude_cursor = true,
        .expand_pt => |*ep| {
            switch (ep.which) {
                .word, .line => {
                    // we are searching for the cursor this frame, it will be in vr
                    exclude_cursor = true;
                    // .word - after cursor found, selection expanded on both
                    // sides, that's why vr is expanded above, so it
                    // (hopefully) includes the entire word
                    //
                    // .line - we always run the start and end of each line, so
                    // this works even if we skip parts in the middle
                },
                .home, .end => {
                    if (self.selection.cursor > self.bytes_seen) {
                        force_start = @min(force_start, self.selection.cursor);
                        force_end = @max(force_end, self.selection.cursor);
                    }
                },
            }
        },
        .char_left_right => |*clr| {
            if (clr.count < 0) {
                force_start = @min(force_start, self.selection.cursor -| clr.buf.len);
                force_end = @max(force_end, self.selection.cursor);
            } else if (clr.count > 0 and self.selection.cursor > self.bytes_seen) {
                force_start = @min(force_start, self.selection.cursor);
                force_end = @max(force_end, self.selection.cursor +| clr.buf.len);
            }
        },
        .cursor_updown => |*cud| {
            if (cud.updown) |ud| {
                // found cursor last frame, need to include pt this frame
                vr.y = @min(vr.y, ud.pt.y);
                vr.h = @max(vr.h, ud.pt.y);
                vr.x = @min(vr.x, ud.pt.x);
                vr.w = @max(vr.w, ud.pt.x);
                exclude_cursor = true;
            } else {
                // we are looking for the cursor to move from
                force_start = @min(force_start, self.selection.cursor);
                force_end = @max(force_end, self.selection.cursor);
            }
        },
        .word_left_right => |*wlr| {
            if (wlr.count < 0) {
                force_start = @min(force_start, self.selection.cursor -| 200);
                force_end = @max(force_end, self.selection.cursor);
            } else if (wlr.count > 0 and self.selection.cursor > self.bytes_seen) {
                force_start = @min(force_start, self.selection.cursor);
                force_end = @max(force_end, self.selection.cursor +| 200);
            }
        },
    }

    if (self.scroll_to_cursor and !exclude_cursor) {
        force_start = @min(force_start, self.selection.cursor);
        force_end = @max(force_end, self.selection.cursor);
    }

    return .{ .vr = vr, .start = force_start, .end = force_end };
}

/// Return start/end bytes for the current visible region.
///
/// Bytes to `addText` before the current region are counted and dropped.
///
/// The current region will be returned until bytes received >= region end.
/// The next call to this function will advance to the next visible region.
///
/// Note that if bytes past the current region are given to `addText`, it will
/// internally call this to advance the region.
///
/// After the last visible region, returns maxInt(usize) as both start and end.
///
/// When cache_layout is false or can't be used in a frame, returns 0,maxInt(usize).
pub fn cacheLayoutNext(self: *TextLayoutWidget) Region {
    if (!self.cache_layout or self.byte_heights.len == 0) {
        return .{ .start = 0, .end = std.math.maxInt(usize) };
    }

    if (self.cache_layout_region) |clr| {
        if (clr.start == std.math.maxInt(usize)) return clr; // we are past the last region

        if (self.bytes_seen == clr.end) {
            if (self.bytes_seen == self.cache_layout_last_byte) {
                // this was the last region
                self.cache_layout_region = .{ .start = std.math.maxInt(usize), .end = std.math.maxInt(usize) };
                return self.cache_layout_region.?;
            }

            // advance to next region, first find ourselves, we ended on a horizontal BytePos
            var i: usize = 0;
            for (self.byte_heights, 0..) |bh, k| {
                if (self.bytes_seen == self.addEdits(bh.byte)) {
                    i = k;
                    std.debug.assert(bh.dist < 0);
                    break;
                }
            }

            const need = self.cacheLayoutNeeded();
            if (cache_layout_debug) std.debug.print("need {any}\n", .{need});

            // find start of next region (see CURSOR_NOTE above)
            const bhi = self.byte_heights[i];
            var start: usize = 0;
            for (self.byte_heights[i + 1 ..], 0..) |bh, k| {
                if (bh.dist < 0 and bh.line == bhi.line) {
                    if ((-bhi.dist > need.vr.w or (-bhi.dist < need.vr.x and -bh.dist < need.vr.x)) and
                        (bhi.byte > need.end or (bhi.byte < need.start and bh.byte < need.start)))
                    {
                        start = i + 1 + k;
                    }
                } else {
                    break;
                }
            }

            // we should have found one, because a region only ends if there is a pair at the end
            std.debug.assert(i < start);

            // copy skipped BytePos
            const extra_dist = -self.byte_heights[i].dist - self.insert_pt.x;
            // adjust for edits
            for (self.byte_heights[i .. start + 1]) |*bhh| {
                bhh.byte = self.addEdits(bhh.byte);
                bhh.dist += extra_dist;
                bhh.line = self.line; // we only skip on the current line, editing might have moved this line
            }
            self.byte_heights_new.appendSlice(dvui.currentWindow().arena(), self.byte_heights[i..start]) catch {};

            // look for negative space we can skip, need two consecutive same line non-visible BytePos
            const last = self.byte_height_after_idx orelse self.byte_heights.len - 1;
            var end: ?usize = null;
            if (start + 1 < last) {
                if (cacheLayoutPair(self.byte_heights[start + 1 .. last], need)) |k| {
                    end = start + 1 + k;
                }
            }

            self.cache_layout_region = .{
                .start = self.byte_heights[start].byte, // addEdits already done
                .end = self.addEdits(self.byte_heights[end orelse last].byte),
            };

            self.insert_pt.x = -self.byte_heights[start].dist;
            self.current_line_width += -self.byte_heights[start].dist - -self.byte_heights[i].dist;

            // all on a single line, no need to check affinity
            if (!self.cursor_seen and self.bytes_seen < self.selection.cursor and self.selection.cursor < self.cache_layout_region.?.start) {
                //std.debug.print("  cursor seen at {d}\n", .{self.insert_pt.x});
                self.cursor_rect = Rect{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = 10 };
                self.cursorSeen();
            }

            return self.cache_layout_region.?;
        }

        // still in curent region
        return clr;
    }

    const need = self.cacheLayoutNeeded();
    if (cache_layout_debug) std.debug.print("need initial {any}\n", .{need});

    var start_byte: usize = 0;
    var end_byte: usize = self.byte_heights[self.byte_heights.len - 1].byte;

    // linear search for the start, because we have to use width
    var start: usize = 0; // zero means start at the top, otherwise start-1 is index into byte_heights
    for (self.byte_heights, 0..) |bh, i| {
        if (bh.dist < 0) continue;

        if (bh.dist <= need.vr.y and bh.byte < need.start) {
            self.data().min_size.w = @max(self.data().min_size.w, bh.width);
            start = i + 1;
        } else {
            break;
        }
    }

    if (start == self.byte_heights.len) {
        // can't start at the final
        start -|= 1;
    }

    if (start > 0) {
        // starting not at the top, skipping some
        const startBH = self.byte_heights[start - 1];
        start_byte = startBH.byte;

        self.insert_pt.y = startBH.dist;
        self.line = startBH.line;

        if (self.selection.cursor < start_byte) {
            std.debug.assert(self.cursor_seen == false);
            self.cursor_rect = Rect{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = 10 };
            self.cursorSeen();
        }

        switch (self.sel_move) {
            .word_left_right => |*wlr| {
                if (wlr.count < 0) {
                    // update default so that if someone does tons of word left in
                    // the same frame (so they move to before we started processing
                    // text, they will only go back to this index (instead of 0)
                    for (&wlr.word_start_idx) |*i| {
                        i.* = start_byte;
                    }
                }
            },
            else => {},
        }

        //std.debug.print("setting min height to {d}\n", .{self.insert_pt.y});

        // set min height just to make sure it happens
        const start_size = self.data().options.padSize(.{ .h = self.insert_pt.y });
        self.data().min_size.h = @max(self.data().min_size.h, start_size.h);

        // copy all the BytePos we skipped
        self.byte_heights_new.appendSlice(dvui.currentWindow().arena(), self.byte_heights[0..start]) catch {};

        // copy all the LineAscents we skipped
        var i: usize = 0;
        while (i < self.line_ascents.len and self.line_ascents[i].line < startBH.line) i += 1;
        self.line_ascents_new.appendSlice(dvui.currentWindow().arena(), self.line_ascents[0..i]) catch {};
        self.line_ascents_idx = i;
    }

    // linear scan for the end (but not the final)
    for (self.byte_heights[start .. self.byte_heights.len - 1], start..) |bh, i| {
        if (bh.dist < 0) continue;
        if (bh.dist >= need.vr.h and bh.byte > need.end) {
            //std.debug.print("found end {d} {d} bh height {d} vr {d} {d} {d}\n", .{ i, self.byte_heights.len, bh.height, vr.y, vr.h, vr.y + vr.h });
            end_byte = bh.byte;

            self.byte_height_after_idx = i;
            break;
        }
    }

    // adjust end_byte for any edits
    if (self.edit_added >= 0) {
        end_byte += @intCast(self.edit_added);
    } else {
        end_byte -= @intCast(-self.edit_added);
    }

    self.cache_layout_last_byte = end_byte;
    //std.debug.print("bytesNeeded end {d} {d} {d}\n", .{ start_byte, end_byte, edit_added });

    // look for negative space we can skip, need two consecutive same line
    // non-visible BytePos (must be on same side of visible rect)
    const last = self.byte_height_after_idx orelse self.byte_heights.len - 1;
    if (start < last) {
        if (cacheLayoutPair(self.byte_heights[start..last], need)) |k| {
            end_byte = self.addEdits(self.byte_heights[start + k].byte);
        }
    }

    self.cache_layout_region = .{ .start = start_byte, .end = end_byte };
    return self.cache_layout_region.?;
}

/// Set edit start, end (in previous frame bytes), and added bytes for this
/// frame.  Used when cache_layout is true.  Call before `cacheLayoutNext()`.
pub fn cacheLayoutEdit(self: *TextLayoutWidget, edit_start: usize, edit_end: usize, edit_added: i64) void {
    self.edit_start = edit_start;
    self.edit_end = edit_end;
    self.edit_added = edit_added;
}

fn checkAscent(self: *TextLayoutWidget) void {
    if (self.line_ascents_new.items.len > 0 and
        self.line_ascents_new.items[self.line_ascents_new.items.len - 1].line == self.line)
    {
        if (self.current_line_ascent_recorded != self.line_ascents_new.items[self.line_ascents_new.items.len - 1].ascent) {
            // ascent we are recording this frame is different from last frame
            dvui.refresh(null, @src(), self.data().id);
        }
    }
}

const AddTextExAction = enum {
    none,
    click,
    hover,
};

fn addTextEx(self: *TextLayoutWidget, text_in: []const u8, action: AddTextExAction, opts: Options) ?HoverMatch {
    var chunk = text_in;
    var ret: ?HoverMatch = null;
    while (true) {
        const cln = self.cacheLayoutNext();
        const start = @min(chunk.len, cln.start -| self.bytes_seen);
        const end = @min(chunk.len, cln.end -| self.bytes_seen);

        if (cache_layout_debug) std.debug.print("addTextEx {d} {d} cln {d} {d} start {d} end {d}\n", .{ self.bytes_seen, chunk.len, cln.start, cln.end, start, end });

        if (end > start) {
            // throw away up to start
            self.textRunsUnlaid(chunk[0..start]);
            self.bytes_seen += start;

            // run start-end
            const r = self.addTextExInner(chunk[start..end], action, opts);
            ret = ret orelse r;

            if (end == chunk.len) return ret;

            chunk = chunk[end..];
        } else {
            // don't need anything or chunk is empty
            self.textRunsUnlaid(chunk);
            self.bytes_seen += chunk.len;
            return ret;
        }
    }
}

fn addTextExInner(self: *TextLayoutWidget, text_in: []const u8, action: AddTextExAction, opts: Options) ?HoverMatch {
    var ret: ?HoverMatch = null;
    const cw = dvui.currentWindow();

    // clip to content rect for all text
    _ = dvui.clip(self.data().contentRectScale().r);
    self.newline = false;

    const txt_utf8 = dvui.toUtf8(cw.lifo(), text_in) catch |err| blk: {
        dvui.logError(@src(), err, "Failed to convert to utf8", .{});
        break :blk text_in;
    };
    defer if (txt_utf8.ptr != text_in.ptr) cw.lifo().free(txt_utf8);

    var txt = txt_utf8; // this is modified as we move through it

    const options = self.data().options.override(opts);
    const font = options.fontGet();
    const msize = font.sizeM(1, 1);
    var line_height = font.lineHeight();
    if (dvui.snapToPixels()) {
        // keep the selection fill from overlapping between lines
        const rs = self.data().contentRectScale();
        line_height = @round(line_height * rs.s) / rs.s;
    }

    const container_width = self.containerWidth();

    text_loop: while (txt.len > 0) {
        if (self.break_after_block) self.nextLine();

        self.recordBytePos();

        self.current_line_height = @max(self.current_line_height, line_height);

        const room = self.lineRoom(container_width, msize.h);
        const linestart = room.linestart;
        const linewidth = room.linewidth;
        const width = room.width;
        const width_after = room.width_after;

        var end: usize = undefined;

        var kern_buf: [10]u32 = @splat(0);

        // get slice of text that fits within width or ends with newline, or is enough we need a BytePos
        var ascent: f32 = undefined;
        var s = font.textSizeEx(txt, .{
            .kerning = self.kerning,
            .max_width = if (self.break_lines) width else if (self.cache_layout) self.visual_width + 10 else null,
            .end_idx = &end,
            .kern_out = &kern_buf,
            .ascent_out = &ascent,
        }).size;

        // ensure we always get at least 1 codepoint so we make progress
        if (end == 0) {
            end = std.unicode.utf8ByteSequenceLength(txt[0]) catch 1;
            s = font.textSizeEx(txt[0..end], .{ .kerning = self.kerning }).size;
        }

        self.newline = (txt[end - 1] == '\n');

        //std.debug.print("{d} 1 txt to {d} \"{s}\"\n", .{ container_width, end, txt[0..end] });

        if (self.break_lines) blk: {

            // try to break on space if:
            // - slice ended due to width (not newline)
            // - linewidth is long enough (otherwise too narrow to break on space)
            if (end < txt.len and !self.newline and linewidth > (10 * msize.w)) {
                // now we are under the length limit but might be in the middle of a word
                // look one char further because we might be right at the end of a word
                const spaceIdx = std.mem.findLastLinear(u8, txt[0 .. end + 1], " ");
                if (spaceIdx) |si| {
                    end = si + 1;
                    s = font.textSizeEx(txt[0..end], .{ .kerning = self.kerning, .kern_in = &kern_buf }).size;
                    break :blk; // this part will fit
                }

                // couldn't break on space, fall through
            }

            // drop to next line without doing anything if:
            // - we are boxed in too much by corner widgets
            // - we aren't starting at the left edge
            // both mean dropping to next line will give us more space
            if (s.w > width and (linewidth < container_width or self.insert_pt.x > linestart)) {
                self.nextLine();
                continue :text_loop;
            }
        }

        // now we know the line of text we are about to render

        self.lineAscent(ascent);

        // vrect is the visible height of this text, even if other text on the line is larger, see trect below
        const max_ascent = @max(self.current_line_ascent, self.current_line_ascent_recorded);
        const ty = self.insert_pt.y + (max_ascent - ascent);
        const vrect: Rect = .{
            .x = self.insert_pt.x,
            .y = ty,
            .w = s.w,
            .h = s.h,
        };

        // see if selection needs to be updated

        // if the text changed our selection might be in the middle of utf8 chars, so fix it up
        while (self.selection.start >= self.bytes_seen and self.selection.start < self.bytes_seen + end and txt[self.selection.start - self.bytes_seen] & 0xc0 == 0x80) {
            self.selection.start += 1;
        }

        while (self.selection.cursor >= self.bytes_seen and self.selection.cursor < self.bytes_seen + end and txt[self.selection.cursor - self.bytes_seen] & 0xc0 == 0x80) {
            self.selection.cursor += 1;
        }

        while (self.selection.end >= self.bytes_seen and self.selection.end < self.bytes_seen + end and txt[self.selection.end - self.bytes_seen] & 0xc0 == 0x80) {
            self.selection.end += 1;
        }

        if (action != .none) {
            // For clicks/hover, we only want the visible text, not area above/below (if different ascents)
            if (self.cursor_pt) |p| {
                if (p.x > vrect.x and p.x < (vrect.x + vrect.w) and p.y > vrect.y and p.y < (vrect.y + vrect.h)) {
                    // point is in this text
                    if (action == .click) {
                        dvui.cursorSet(.hand);
                    } else if (action == .hover) {
                        ret = .{ .event = self.cursor_event.?, .rect = vrect };
                    }
                }
            }

            if (self.click_pt) |p| {
                if (p.x > vrect.x and p.x < (vrect.x + vrect.w) and p.y > vrect.y and p.y < (vrect.y + vrect.h)) {
                    if (action == .click) {
                        ret = .{ .event = self.click_event.?, .rect = vrect };
                    }
                }
            }
        }

        // handle selection movement
        // ceil line height to ensure no gap between lines
        // trect is the full height, even if this text is smaller, see vrect above
        const trect = Rect{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = s.w, .h = @ceil(self.current_line_height) };
        self.selMovePre(txt, end, trect, options, false);

        if (self.sel_pts[0] != null or self.sel_pts[1] != null) {
            var sel_bytes = [2]?usize{ null, null };
            for (self.sel_pts, 0..) |maybe_pt, i| {
                if (maybe_pt) |p| {
                    if (p.y < trect.y or (p.y < (trect.y + trect.h) and p.x < trect.x)) {
                        // point is before this text
                        sel_bytes[i] = self.bytes_seen;
                        self.sel_pts[i] = null;
                    } else if (p.y < (trect.y + trect.h) and p.x < (trect.x + trect.w)) {
                        // point is in this text
                        const how_far = p.x - trect.x;
                        var pt_end: usize = undefined;
                        _ = font.textSizeEx(txt, .{ .kerning = self.kerning, .max_width = how_far, .end_idx = &pt_end, .end_metric = .nearest });
                        sel_bytes[i] = self.bytes_seen + pt_end;
                        self.sel_pts[i] = null;
                    } else {
                        if (self.newline and p.y < (trect.y + trect.h)) {
                            // point is after this text on this same horizontal line
                            sel_bytes[i] = self.bytes_seen + end - 1;
                            self.sel_pts[i] = null;
                        } else {
                            // point is after this text, but we might not get anymore
                            sel_bytes[i] = self.bytes_seen + end;
                        }
                    }
                }
            }

            //std.debug.print("sel_bytes {?d} {?d}\n", .{ sel_bytes[0], sel_bytes[1] });

            // start off getting both, then maybe getting one
            if (sel_bytes[0] != null and sel_bytes[1] != null) {
                self.selection.cursor = @min(sel_bytes[0].?, sel_bytes[1].?);
                self.selection.start = @min(sel_bytes[0].?, sel_bytes[1].?);
                self.selection.end = @max(sel_bytes[0].?, sel_bytes[1].?);

                // changing touch selection, need to refresh to move draggables
                dvui.refresh(null, @src(), self.data().id);
            } else if (sel_bytes[0] != null or sel_bytes[1] != null) {
                self.selection.end = sel_bytes[0] orelse sel_bytes[1].?;
            }
        }

        // record screen position of selection for touch editing (use s for
        // height in case we are calling textSize with an empty slice)
        if (self.selection.start >= self.bytes_seen and self.selection.start <= self.bytes_seen + end) {
            const start_off = font.textSize(txt[0..self.selection.start -| self.bytes_seen]).size;
            self.sel_start_r_new = .{ .x = self.insert_pt.x + start_off.w, .y = self.insert_pt.y, .w = 1, .h = self.current_line_height };
        }

        if (self.selection.end >= self.bytes_seen and self.selection.end <= self.bytes_seen + end) {
            const end_off = font.textSize(txt[0..self.selection.end -| self.bytes_seen]).size;
            self.sel_end_r_new = .{ .x = self.insert_pt.x + end_off.w, .y = self.insert_pt.y, .w = 1, .h = self.current_line_height };
        }

        if (!self.cursor_seen and (self.selection.cursor < self.bytes_seen + end or (self.selection.cursor == self.bytes_seen + end and self.selection.affinity == .before))) {
            std.debug.assert(self.selection.cursor >= self.bytes_seen);
            const cursor_offset = self.selection.cursor - self.bytes_seen;
            const text_to_cursor = txt[0..cursor_offset];
            const size = font.textSize(text_to_cursor).size;
            self.cursor_rect = Rect{ .x = self.insert_pt.x + size.w, .y = vrect.y, .w = 1, .h = vrect.h };

            self.selMoveText(text_to_cursor, self.bytes_seen);
            self.cursorSeen(); // might alter selection
            self.selMoveText(txt[cursor_offset..end], self.bytes_seen + cursor_offset);
        } else {
            self.selMoveText(txt[0..end], self.bytes_seen);
        }

        { // Scope here is for deallocating rtxt before handling copying to clipboard on the arena
            var vrect_visible = vrect;
            vrect_visible.h = @min(vrect.h, self.data().contentRect().h - vrect.y);
            const rs = self.screenRectScale(vrect_visible);
            //std.debug.print("renderText: {} {s}\n", .{ rs.r, txt[0..end] });
            const rtxt = txt[0..end];

            const textrun_info: ?AccessKit.TextRunOptions = info: {
                if (dvui.accesskit_enabled and cw.accesskit.text_run_parent != null) {
                    if (cw.accesskit.nodes.get(cw.accesskit.text_run_parent.?)) |_| {
                        const bounds = rs.r.offsetNegPoint(self.textrun_origin);
                        const key = textRunKey(.laid, rtxt, self.line, bounds, font);
                        const kept = self.textRunKept(self.bytes_seen, key, self.line);
                        // A run whose nodes are kept gets no node of its own,
                        // only the id that names them.
                        var text_run_widget = dvui.overlay(textRunSrc(), .{
                            .name = "Text Run",
                            .role = if (kept) .none else .text_run,
                            .id_extra = self.bytes_seen,
                            .rect = vrect_visible,
                        });
                        defer text_run_widget.deinit();
                        self.textRunSelection(text_run_widget.data().id, self.bytes_seen, rtxt);
                        const run: AccessKit.TextRunOptions = .{
                            .node_id = text_run_widget.data().id,
                            .node_parent_id = cw.accesskit.text_run_parent.?,
                            .controlling_widget_id = self.textRunControllingId(),
                            .line = self.line,
                            .byte_offset = self.bytes_seen,
                            .origin = self.textrun_origin,
                        };
                        if (kept) {
                            var retained = run;
                            retained.text = rtxt;
                            cw.accesskit.textRunRetain(retained);
                            break :info null;
                        }
                        break :info run;
                    }
                }
                break :info null;
            };

            // Sampled against this run's own `rs.r`, so a gradient resets at
            // each line/style-run boundary; set `gradient.anchor` to a
            // shared rect (e.g. the whole TextLayoutWidget) for a continuous
            // sweep across multiple lines/runs.
            const text_col = options.color(.text).split();
            // a text in a window without the system's focus has no focus either
            const focused = self.focus_at_start and dvui.currentWindow().hasSystemFocus();
            const sel_col = dvui.themeGet().selectionColors(focused);
            dvui.renderText(.{
                .font = font,
                .text = rtxt,
                .rs = rs,
                .color = text_col.color,
                .gradient = text_col.gradient,
                // TODO: Should this take `options.background` into account?
                .background_color = if (options.color_fill) |cog| cog.toColor() else null,
                .sel_start = self.selection.start -| self.bytes_seen,
                .sel_end = self.selection.end -| self.bytes_seen,
                .sel_color = sel_col.fill,
                .sel_text_color = sel_col.text,
                .kerning = self.kerning,
                .kern_in = &kern_buf,
                .ak_opts = textrun_info,
            }) catch |err| {
                dvui.logError(@src(), err, "Failed to render text: {s}", .{rtxt});
            };
        }

        // Even if we don't actually render (might be outside clipping region),
        // need to update insert_pt and minSize like we did because our parent
        // might size based on that (might be in a scroll area)
        self.insert_pt.x += s.w;
        self.current_line_width += s.w;
        const size = self.data().options.padSize(.{ .w = self.current_line_width, .h = self.insert_pt.y + s.h });
        self.byte_height_width = @max(self.byte_height_width, size.w + width_after);
        self.data().min_size.w = @max(self.data().min_size.w, size.w + width_after);
        self.data().min_size.h = @max(self.data().min_size.h, size.h);

        self.copyPart(txt[0..end]);
        self.box_before = null;

        // discard bytes we've dealt with
        txt = txt[end..];
        self.bytes_seen += end;

        if (!self.cursor_seen) {
            // until we see the cursor, record the last position it could be
            // in, could be moving to a new line next iteration
            self.cursor_rect = Rect{ .x = self.insert_pt.x, .y = vrect.y, .w = 1, .h = vrect.h };
        }

        // move insert_pt to next line if we have more text
        if (self.newline or (self.break_lines and txt.len > 0)) {
            self.checkAscent();
            self.insert_pt.y += self.current_line_height;
            self.insert_pt.x = 0;
            self.current_line_height = 0;
            self.current_line_ascent = 0;
            self.current_line_ascent_recorded = 0;

            if (self.newline) {
                const newline_size = self.data().options.padSize(.{ .w = self.current_line_width, .h = self.insert_pt.y + s.h });
                self.byte_height_width = @max(self.byte_height_width, newline_size.w);
                self.data().min_size.w = @max(self.data().min_size.w, newline_size.w);
                self.data().min_size.h = @max(self.data().min_size.h, newline_size.h);
                self.current_line_width = 0.0;

                var last_bh_height: f32 = 0;
                var i = self.byte_heights_new.items.len;
                while (i > 0) : (i -= 1) {
                    const bp = self.byte_heights_new.items[i - 1];
                    if (bp.dist > 0) {
                        last_bh_height = bp.dist;
                        break;
                    }
                }

                if (self.insert_pt.y > last_bh_height + BytePos.y_sep) {
                    self.byte_height_ready = .{ .byte = self.bytes_seen, .dist = self.insert_pt.y, .line = self.line + 1, .width = self.byte_height_width };
                }
            } else if (txt.len > 0) {
                self.lineBreak();
            }
            self.line += 1;

            self.first_byte_in_line = self.bytes_seen;
        }

        if (self.newline and (self.selection.start == self.bytes_seen)) {
            self.sel_start_r_new = .{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = s.h };
        }

        if (self.newline and (self.selection.end == self.bytes_seen)) {
            self.sel_end_r_new = .{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = s.h };
        }

        if (self.data().options.rect != null) {
            // we were given a rect, so don't need to calculate our min height,
            // so stop as soon as we run off the end of the clipping region
            // this helps for performance
            const nextrs = self.screenRectScale(Rect{ .x = self.insert_pt.x, .y = self.insert_pt.y });
            if (nextrs.r.y > (dvui.clipGet().y + dvui.clipGet().h)) {
                //std.debug.print("stopping after: {s}\n", .{rtxt});
                break :text_loop;
            }
        }
    }

    if (action == .click and (ret != null)) {
        // we can only click when not in touch editing, so that click must have
        // transitioned us into touch editing, but we don't want to transition
        // if the click happened on clickable text
        self.state.touch_editing = false;
    }

    return ret;
}

// Returns the width of the content rect that lines are broken at.
fn containerWidth(self: *TextLayoutWidget) f32 {
    const container_width = self.data().contentRect().w;
    if (dvui.firstFrame(self.data().id) or container_width == 0) {
        // If first frame or we are not being shown at all, assume we'll get a
        // large width.  This only matters when break_lines is true.
        //
        // It prevents the following sequence:
        // * first frame we get a narrow or zero width
        //   * break lines tons and report a large height (but correct width)
        //
        // * second frame we get a correct width but large height
        //   * render text, it doesn't take up all the height so large empty space below
        //   * report correct width and height
        //
        // * third frame correct
        //
        // This sequence visually is show too tall (empty) height and correct
        // smaller, which reads as a glitch.
        //
        // The tradeoff is the opposite (where we end up narrow):
        // * first frame we assume we'll get a large width
        //   * break few lines and report small height (but correct width)
        //
        // * second frame we get a correct narrow width
        //   * we only have vertical space for some of the text
        //   * report correct width and height
        //
        // * third frame correct
        //
        // This sequence visually is show too short (full) height and correct
        // larger, which reads as content loading.

        return 1000;
    }

    return container_width;
}

// Records the BytePos that is ready, and when break_lines is false, one at
// bytes_seen if the line went far enough since the last.
fn recordBytePos(self: *TextLayoutWidget) void {
    const cw = dvui.currentWindow();
    if (self.byte_height_ready) |bhr| {
        //std.debug.print("byte_height_new append {d} {d} {d} {d}\n", .{ bhr.byte, bhr.height, bhr.line, bhr.width });
        self.byte_heights_new.append(cw.arena(), bhr) catch {};
        self.byte_height_ready = null;
        self.byte_height_width = 0.0;
    }

    if (!self.break_lines) {
        var last_bp_x: f32 = 0;
        if (self.byte_heights_new.items.len > 0) {
            const bp = self.byte_heights_new.items[self.byte_heights_new.items.len - 1];
            if (bp.dist < 0 and self.line == bp.line) last_bp_x = -bp.dist;
        }

        if (self.insert_pt.x > last_bp_x + self.visual_width) {
            self.byte_heights_new.append(cw.arena(), .{
                .byte = self.bytes_seen,
                .dist = -self.insert_pt.x,
                .line = self.line,
                .width = self.insert_pt.y,
            }) catch {};
        }
    }
}

const LineRoom = struct {
    // where a line starts, right of a corner widget on the left
    linestart: f32,
    // width of the line, without the corner widgets beside it
    linewidth: f32,
    // width left on the line from insert_pt
    width: f32,
    // width of a corner widget on the right, which min_size adds
    width_after: f32,
};

// Returns the room on the current line beside the corner widgets, for content
// of height h, and moves insert_pt past a corner widget on the left.
fn lineRoom(self: *TextLayoutWidget, container_width: f32, h: f32) LineRoom {
    var linestart: f32 = 0;

    // Often we measure text for a size, then try to render text into that
    // size.  Sometimes due to floating point this width will be very
    // slightly less than the width of the text that textSizeEx below sees,
    // causing a line break.  So give ourselves a tiny bit of extra room.
    var linewidth = container_width + 0.001;
    var width = linewidth - self.insert_pt.x;
    var width_after: f32 = 0;
    for (self.corners, 0..) |corner, i| {
        if (corner) |cor| {
            if (@max(cor.y, self.insert_pt.y) < @min(cor.y + cor.h, self.insert_pt.y + h)) {
                linewidth -= cor.w;
                if (linestart == cor.x) {
                    // used below - if we moved over for a widget, we
                    // can drop to the next line expecting more room
                    // later
                    linestart = (cor.x + cor.w);
                }

                if (self.insert_pt.x <= (cor.x + cor.w)) {
                    width -= cor.w;
                    if (self.insert_pt.x >= cor.x) {
                        // widget on left side, skip over it
                        self.insert_pt.x = (cor.x + cor.w);
                    } else {
                        // widget on right side, need to add width to min_size below
                        width_after = self.corners_min_size[i].?.w;
                    }
                }
            }
        }
    }

    return .{ .linestart = linestart, .linewidth = linewidth, .width = width, .width_after = width_after };
}

// Moves insert_pt to the start of the next line, where the line breaks
// without a newline.
fn nextLine(self: *TextLayoutWidget) void {
    self.break_after_block = false;
    self.checkAscent();
    self.insert_pt.y += self.current_line_height;
    self.insert_pt.x = 0;
    self.current_line_height = 0;
    self.current_line_ascent = 0;
    self.current_line_ascent_recorded = 0;

    self.lineBreak();
    self.line += 1;

    self.first_byte_in_line = self.bytes_seen;
}

// Takes the ascent of the text or box laid out next on the current line.
fn lineAscent(self: *TextLayoutWidget, ascent: f32) void {
    if (self.current_line_ascent == 0.0) {
        // this is the first text
        self.current_line_ascent = ascent;

        while (self.line_ascents.len > self.line_ascents_idx + 1 and
            self.line_ascents[self.line_ascents_idx].line < self.line)
        {
            self.line_ascents_idx += 1;
        }
        const idx = self.line_ascents_idx;
        if (idx < self.line_ascents.len and self.line_ascents[idx].line == self.line) {
            self.current_line_ascent_recorded = self.line_ascents[idx].ascent;
        }
    } else if (ascent > self.current_line_ascent) {
        // we only care if the ascent got bigger, meaning we already laid
        // out some text badly, so need this info for next frame
        const items = self.line_ascents_new.items;
        if (items.len > 0 and items[items.len - 1].line == self.line) {
            items[items.len - 1].ascent = ascent;
        } else {
            const arena = dvui.currentWindow().arena();
            self.line_ascents_new.append(arena, .{ .line = self.line, .ascent = ascent }) catch {};
        }

        self.current_line_ascent = ascent;
    }
}

// Copies what the selection being copied holds of part, the text that starts
// at bytes_seen, and gives the clipboard what was copied once the selection
// ends in part. Does the same for the selection whose text goes on the
// primary selection.
fn copyPart(self: *TextLayoutWidget, part: []const u8) void {
    if (self.copy_sel) |sel| {
        if (self.collectPart(sel, &self.copy_slice, part)) {
            dvui.clipboardTextSet(self.copy_slice orelse "");
            self.copy_sel = null;
            self.copyFree(&self.copy_slice);
        }
    }
    if (self.primary_sel) |sel| {
        if (self.collectPart(sel, &self.primary_slice, part)) {
            dvui.primarySelectionSet(self.primary_slice orelse "");
            self.primary_sel = null;
            self.copyFree(&self.primary_slice);
        }
    }
}

// Appends to slice what sel holds of part, the text that starts at
// bytes_seen. Returns true if sel ends in part.
fn collectPart(self: *TextLayoutWidget, sel: Selection, slice: *?[]u8, part: []const u8) bool {
    const cw = dvui.currentWindow();
    const end = part.len;
    if (sel.start >= self.bytes_seen + end) return false;

    const cstart = if (sel.start < self.bytes_seen) 0 else (sel.start - self.bytes_seen);
    const cend = if (sel.end < self.bytes_seen + end) (sel.end - self.bytes_seen) else end;

    // initialize or realloc
    if (slice.*) |s| {
        const old_len = s.len;
        slice.* = cw.arena().realloc(s, s.len + (cend - cstart)) catch s;
        if (slice.*.?.len == old_len) {
            dvui.log.debug("copy_slice realloc failed, copying will be incomplete", .{});
        } else {
            @memcpy(slice.*.?[old_len..], part[cstart..cend]);
        }
    } else {
        slice.* = cw.arena().dupe(u8, part[cstart..cend]) catch |err| blk: {
            dvui.logError(@src(), err, "Could not allocate copy slice for text: {s}", .{part[cstart..cend]});
            break :blk null;
        };
    }

    return sel.end <= self.bytes_seen + end;
}

// Puts the selection on the primary selection, as `primary_selection` says,
// if it holds text and differs from the one put there last. While the mouse
// drags it, it waits for the button's release.
fn primaryCheck(self: *TextLayoutWidget) void {
    if (self.primary_selection == .none) return;
    if (dvui.captured(self.data().id)) return;
    const sel = self.selection;
    if (sel.empty()) {
        self.state.primary_region = null;
        return;
    }
    if (self.state.primary_region) |r| {
        if (r.start == sel.start and r.end == sel.end) return;
    }
    if (!dvui.primarySelectionHas()) return;
    self.state.primary_region = .{ .start = sel.start, .end = sel.end };
    switch (self.primary_selection) {
        .laid_out => {
            // the text was laid out before the selection was known, so it is
            // collected in the next frame
            self.state.primary_due = true;
            dvui.refresh(null, @src(), self.data().id);
        },
        .owner => self.primary_selection_due = true,
        .none => unreachable,
    }
}

fn copyFree(_: *TextLayoutWidget, slice: *?[]u8) void {
    if (slice.*) |s| dvui.currentWindow().arena().free(s);
    slice.* = null;
}

pub const AddBoxOptions = struct {
    /// The text the box stands for.  Its bytes are the box's place in the
    /// text, so the selection counts them and never ends within them, and a
    /// copy of a selection that holds the box copies them.  Must not be empty.
    text: []const u8,

    /// The size of the box.  A box within a line is centered on a line of the
    /// layout's font.
    size: Size,

    /// If true, the box is a block: it starts a line of its own, is as wide
    /// as the line or `size.w` if that is wider, and the text after it starts
    /// on the next line.  If false, the box flows with the words and goes to
    /// the next line when the rest of the line is too narrow for it.
    block: bool = false,

    /// Who takes the mouse over the box.
    mouse: Mouse = .widget,

    pub const Mouse = enum {
        /// The widget drawn in the box, as a button takes its click.
        widget,
        /// The layout, as over text: a click puts the cursor at the box's
        /// nearer end, and a drag selects the box with the text.  A widget
        /// drawn in the box then only draws.
        text,
    };
};

/// Where `addBox` laid out a box.
pub const Box = struct {
    /// The box's rect, which is passed as the `rect` option of the widget
    /// that draws the box, created while this layout is the parent.
    rect: Rect,

    /// True if the selection holds the box.
    selected: bool,
};

/// Adds a box to the text as one character, and returns where it was laid
/// out, for the caller to draw a widget there.  With `mouse` `.widget` the
/// widget takes the mouse and the focus as any widget does: the layout leaves
/// the mouse over the box, as it was laid out the frame before, to it, except
/// while the layout holds the mouse for a selection, which then goes on over
/// the box.
///
/// The selection and the cursor move over the box as over one character, and
/// the box is filled with the selection's color when the selection holds it.
///
/// Returns null if the box was not laid out this frame, as happens with
/// `cache_layout` to a box outside the text that is shown.
pub fn addBox(self: *TextLayoutWidget, init_opts: AddBoxOptions) ?Box {
    std.debug.assert(init_opts.text.len > 0);
    const cw = dvui.currentWindow();
    const len = init_opts.text.len;
    const size = init_opts.size;

    if (self.cacheLayoutNext().start > self.bytes_seen) {
        // a region never starts within a box, because a BytePos is only
        // recorded before text
        self.bytes_seen += len;
        return null;
    }

    // clip to content rect, as for text
    _ = dvui.clip(self.data().contentRectScale().r);
    self.newline = false;

    if (self.break_after_block) self.nextLine();

    self.recordBytePos();

    const container_width = self.containerWidth();
    var room = self.lineRoom(container_width, size.h);
    if (init_opts.block) {
        if (self.insert_pt.x > room.linestart) {
            self.nextLine();
            room = self.lineRoom(container_width, size.h);
        }
    } else if (self.break_lines) {
        // drop to the next line when the box doesn't fit here and it gives
        // more room, as text does
        while (size.w > room.width and
            (self.insert_pt.x > room.linestart or (room.linewidth < container_width and size.h > 0)))
        {
            // a line left empty, beside corner widgets, takes the box's height
            if (self.current_line_height == 0) self.current_line_height = size.h;
            self.nextLine();
            room = self.lineRoom(container_width, size.h);
        }
    }

    const w = if (init_opts.block) @max(size.w, room.width - 0.001) else size.w;
    self.current_line_height = @max(self.current_line_height, size.h);

    // a box within a line is centered on the font's line, and a block has the
    // line to itself
    const font = self.data().options.fontGet();
    var font_ascent: f32 = undefined;
    const font_size = font.textSizeEx("M", .{ .ascent_out = &font_ascent });
    const ascent = if (init_opts.block) size.h else font_ascent + (size.h - font_size.h) / 2;
    self.lineAscent(ascent);

    const max_ascent = @max(self.current_line_ascent, self.current_line_ascent_recorded);
    const rect: Rect = .{ .x = self.insert_pt.x, .y = self.insert_pt.y + (max_ascent - ascent), .w = w, .h = size.h };
    const line_rect: Rect = .{ .x = rect.x, .y = self.insert_pt.y, .w = w, .h = @ceil(self.current_line_height) };

    const start = self.bytes_seen;
    const end = start + len;
    const sel = self.selection;

    // a selection or a cursor within the box moves to its ends
    if (sel.cursor > start and sel.cursor < end) {
        if (sel.empty()) {
            sel.moveCursor(end, false);
        } else {
            sel.cursor = if (sel.cursor == sel.start) start else end;
        }
    }
    if (sel.start > start and sel.start < end) sel.start = start;
    if (sel.end > start and sel.end < end) sel.end = end;

    // the selection moves over the box as over a word of letters, which a
    // text of its length stands for
    const letters: ?[]u8 = cw.lifo().alloc(u8, len) catch null;
    defer if (letters) |l| cw.lifo().free(l);
    if (letters) |l| @memset(l, 'x');
    const word = letters orelse init_opts.text;

    self.selMovePre(word, len, line_rect, self.data().options, true);

    // the points of touch selection find the ends of the box, as in text
    if (self.sel_pts[0] != null or self.sel_pts[1] != null) {
        var sel_bytes = [2]?usize{ null, null };
        for (self.sel_pts, 0..) |maybe_pt, i| {
            if (maybe_pt) |p| {
                if (self.findPoint(p, line_rect, start, word, self.data().options, true)) |found| {
                    sel_bytes[i] = found.byte;
                    self.sel_pts[i] = null;
                } else {
                    // point is after the box, but we might not get anymore
                    sel_bytes[i] = end;
                }
            }
        }

        if (sel_bytes[0] != null and sel_bytes[1] != null) {
            sel.cursor = @min(sel_bytes[0].?, sel_bytes[1].?);
            sel.start = @min(sel_bytes[0].?, sel_bytes[1].?);
            sel.end = @max(sel_bytes[0].?, sel_bytes[1].?);
            dvui.refresh(null, @src(), self.data().id);
        } else {
            sel.end = sel_bytes[0] orelse sel_bytes[1].?;
        }
    }

    // record screen position of selection for touch editing
    if (sel.start == start) self.sel_start_r_new = .{ .x = rect.x, .y = line_rect.y, .w = 1, .h = line_rect.h };
    if (sel.start == end) self.sel_start_r_new = .{ .x = rect.x + w, .y = line_rect.y, .w = 1, .h = line_rect.h };
    if (sel.end == start) self.sel_end_r_new = .{ .x = rect.x, .y = line_rect.y, .w = 1, .h = line_rect.h };
    if (sel.end == end) self.sel_end_r_new = .{ .x = rect.x + w, .y = line_rect.y, .w = 1, .h = line_rect.h };

    if (!self.cursor_seen and sel.cursor == start) {
        self.cursor_rect = .{ .x = rect.x, .y = rect.y, .w = 1, .h = rect.h };
        self.cursorSeen();
        if (self.sel_move == .char_left_right and self.sel_move.char_left_right.count > 0) {
            // moving right over the box is one character
            const clr = &self.sel_move.char_left_right;
            sel.moveCursor(end, clr.select);
            clr.count -= 1;
            self.scroll_to_cursor_next_frame = true;
            dvui.refresh(null, @src(), self.data().id);
        }
        self.selMoveText(word, start);
    } else if (!self.cursor_seen and sel.cursor == end and sel.affinity == .before) {
        self.selMoveText(word, start);
        self.cursor_rect = .{ .x = rect.x + w, .y = rect.y, .w = 1, .h = rect.h };
        self.box_before = .{ .start = start, .end = end };
        self.cursorSeen();
    } else {
        self.selMoveText(word, start);
    }

    const selected = !sel.empty() and sel.start <= start and sel.end >= end;
    if (selected) {
        const focused = self.focus_at_start and cw.hasSystemFocus();
        const sel_col = dvui.themeGet().selectionColors(focused);
        self.screenRectScale(line_rect).r.fill(.{}, .{ .color = .{ .color = sel_col.fill } });
    }

    // update insert_pt and min_size even if the box is not drawn
    self.insert_pt.x += w;
    self.current_line_width += size.w;
    const min = self.data().options.padSize(.{ .w = self.current_line_width, .h = rect.y + rect.h });
    self.byte_height_width = @max(self.byte_height_width, min.w + room.width_after);
    self.data().min_size.w = @max(self.data().min_size.w, min.w + room.width_after);
    self.data().min_size.h = @max(self.data().min_size.h, min.h);

    for ([_]*?Selection{ &self.copy_sel, &self.primary_sel }) |collecting| if (collecting.*) |*copying| {
        // a copy holds the whole box, as the selection does
        if (copying.start > start and copying.start < end) copying.start = start;
        if (copying.end > start and copying.end < end) copying.end = end;
    };
    self.copyPart(init_opts.text);

    if (init_opts.mouse == .widget) self.box_rects_new.append(cw.arena(), rect) catch {};

    self.bytes_seen = end;
    self.box_before = .{ .start = start, .end = end };
    if (init_opts.block) self.break_after_block = true;

    if (!self.cursor_seen) {
        // until we see the cursor, record the last position it could be in
        self.cursor_rect = .{ .x = self.insert_pt.x, .y = rect.y, .w = 1, .h = rect.h };
    }

    return .{ .rect = rect, .selected = selected };
}

pub fn addTextDone(self: *TextLayoutWidget, opts: Options) void {
    if (self.add_text_done) {
        dvui.log.debug("TextLayoutWidget {x} addTextDone() called multiple times", .{self.data().id});
    }

    self.add_text_done = true;

    self.checkAscent();

    if (self.cache_layout and self.byte_heights.len > 0) {
        var bytes_expected = self.byte_heights[self.byte_heights.len - 1].byte;
        if (self.edit_added > 0) {
            bytes_expected += @intCast(self.edit_added);
        } else {
            bytes_expected -= @intCast(-self.edit_added);
        }
        std.debug.assert(bytes_expected == self.bytes_seen);

        var edit_height: f32 = undefined;
        if (self.byte_height_after_idx) |i| {
            // this is not the final one, always +dist
            const bh = &self.byte_heights[i];

            // we expected to end at bh.height without edits, this is the extra
            // height the edits gave (might be negative)
            edit_height = self.insert_pt.y - bh.dist;
            const edit_lines: i64 = @as(i64, @intCast(self.line)) - @as(i64, @intCast(bh.line));

            self.line += self.byte_heights[self.byte_heights.len - 1].line - bh.line;

            // this is the height we are skipping, last is always +dist
            const extra_height = self.byte_heights[self.byte_heights.len - 1].dist - bh.dist;

            // set min height
            const end_size = self.data().options.padSize(.{ .h = self.insert_pt.y + extra_height });
            self.data().min_size.h = @max(self.data().min_size.h, end_size.h);

            // fixup min width for section that was run
            bh.width = self.byte_height_width;

            // adjust for edits
            for (self.byte_heights[i..self.byte_heights.len]) |*bhh| {
                bhh.byte = self.addEdits(bhh.byte);

                if (edit_lines >= 0) {
                    bhh.line += @intCast(edit_lines);
                } else {
                    bhh.line -= @intCast(-edit_lines);
                }

                if (bhh.dist < 0) continue;

                bhh.dist += edit_height;
            }

            // copy all the BytePos we skipped, but not the final one
            self.byte_heights_new.appendSlice(dvui.currentWindow().arena(), self.byte_heights[i .. self.byte_heights.len - 1]) catch {};

            // update min width for skipped ones
            for (self.byte_heights[i..self.byte_heights.len]) |skipped| {
                if (skipped.dist < 0) continue;
                self.data().min_size.w = @max(self.data().min_size.w, skipped.width);
            }
            self.byte_height_width = self.byte_heights[self.byte_heights.len - 1].width; // for the new one we do below

            var k: usize = self.line_ascents_idx;
            while (k < self.line_ascents.len and self.line_ascents[k].line < self.line) k += 1;
            for (self.line_ascents[k..self.line_ascents.len]) |*la| {
                if (edit_lines >= 0) {
                    la.line += @intCast(edit_lines);
                } else {
                    la.line -= @intCast(-edit_lines);
                }
            }
            self.line_ascents_new.appendSlice(dvui.currentWindow().arena(), self.line_ascents[k..self.line_ascents.len]) catch {};
        } else {
            // use the final one, always +dist
            var bh = &self.byte_heights[self.byte_heights.len - 1];

            // we expected to end at bh.height without edits, this is the extra
            // height the edits gave (might be negative)
            const os = self.data().options;
            const contentMinSize = self.data().min_size.padNeg(os.paddingGet()).padNeg(os.borderGet()).padNeg(os.marginGet());
            edit_height = contentMinSize.h - bh.dist;

            // adjust previous height for sanity check below
            bh.dist += edit_height;
        }
        //std.debug.print("edit_height {d}\n", .{edit_height});
    }

    const os = self.data().options;
    const contentMinSize = self.data().min_size.padNeg(os.paddingGet()).padNeg(os.borderGet()).padNeg(os.marginGet());
    self.byte_heights_new.append(dvui.currentWindow().arena(), .{ .byte = self.bytes_seen, .dist = contentMinSize.h, .line = self.line, .width = self.byte_height_width }) catch {};

    if (self.cache_layout and self.byte_heights.len > 0) {
        // sanity check
        const old = self.byte_heights[self.byte_heights.len - 1].dist;
        const new = self.byte_heights_new.items[self.byte_heights_new.items.len - 1].dist;
        if (new < (old - 1.0) or new > (old + 1.0)) {
            dvui.logError(@src(), error.CacheLayoutError, "the height of the processed text changed by {d}, cache_layout should have been false this frame", .{new - old});
            self.byte_heights_new.clearAndFree(dvui.currentWindow().arena());
        }
    }
    //std.debug.print("final height: {d} at {d}\n", .{ contentMinSize.h, self.bytes_seen });

    if (cache_layout_debug) {
        const clip = dvui.clipGet();
        dvui.clipSet(dvui.windowRectPixels());
        defer dvui.clipSet(clip);
        const crs = self.data().contentRectScale();
        var last_y: f32 = 0;
        for (self.byte_heights_new.items) |bhn| {
            std.debug.print("bh: {d} - {d} {d} width {d}\n", .{ bhn.byte, bhn.line, bhn.dist, bhn.width });
            if (bhn.dist < 0) {
                var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
                defer path.deinit();
                path.addPoint(crs.pointToPhysical(.{ .x = -bhn.dist, .y = bhn.width - 10 }));
                path.addPoint(crs.pointToPhysical(.{ .x = -bhn.dist, .y = bhn.width + 20 }));
                dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1, .color = .red });
            } else {
                last_y = bhn.dist;
                var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
                defer path.deinit();
                path.addPoint(crs.pointToPhysical(.{ .x = 0, .y = bhn.dist }));
                path.addPoint(crs.pointToPhysical(.{ .x = 100, .y = bhn.dist }));
                dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1, .color = .red });
            }
        }
    }

    self.selection.cursor = @min(self.selection.cursor, self.bytes_seen);
    self.selection.start = @min(self.selection.start, self.bytes_seen);
    self.selection.end = @min(self.selection.end, self.bytes_seen);

    const options = self.data().options.override(opts);
    const text_height = options.fontGet().textHeight();

    if (!self.cursor_seen) {
        self.cursor_rect = Rect{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = text_height };
        self.cursorSeen();
    }

    if (self.copy_sel) |_| {
        // we are copying to clipboard and never stopped
        dvui.clipboardTextSet(self.copy_slice orelse "");
        self.copy_sel = null;
        self.copyFree(&self.copy_slice);
    }
    if (self.primary_sel) |_| {
        // the selection ends past the text
        dvui.primarySelectionSet(self.primary_slice orelse "");
        self.primary_sel = null;
        self.copyFree(&self.primary_slice);
    }

    // handle selection movement
    // - this logic must work even if addText() is never called
    switch (self.sel_move) {
        .none => {},
        .mouse => |*m| {
            if (m.down_pt) |_| {
                m.byte = self.bytes_seen;
                self.selection.moveCursor(self.bytes_seen, false);
                m.down_pt = null;
            }

            if (m.drag_pt) |_| {
                self.selection.cursor = self.bytes_seen;
                self.selection.start = @min(m.byte.?, self.bytes_seen);
                self.selection.end = @max(m.byte.?, self.bytes_seen);
                m.drag_pt = null;
            }
        },
        .expand_pt => |*ep| {
            if (!ep.done and !ep.select) {
                self.selection.moveCursor(self.selection.cursor, false);
            }
        },
        .char_left_right => {},
        .cursor_updown => |*cud| {
            if (cud.updown) |_| {
                self.selection.moveCursor(self.bytes_seen, cud.select);
                cud.updown = null;
            }
        },
        .word_left_right => {},
    }

    self.primaryCheck();

    if (self.sel_start_r_new) |start_r| {
        if (!self.state.sel_start_r.equals(start_r)) {
            dvui.refresh(null, @src(), self.data().id);
        }
        self.state.sel_start_r = start_r;
    }

    if (self.selection.start > self.bytes_seen or self.bytes_seen == 0) {
        self.state.sel_start_r = .{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = text_height };
        if (self.selection.start > self.bytes_seen) {
            dvui.refresh(null, @src(), self.data().id);
        }
    }

    if (self.sel_end_r_new) |end_r| {
        if (!self.state.sel_end_r.equals(end_r)) {
            dvui.refresh(null, @src(), self.data().id);
        }
        self.state.sel_end_r = end_r;
    }

    if (self.selection.end > self.bytes_seen or self.bytes_seen == 0) {
        self.state.sel_end_r = .{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = text_height };
        if (self.selection.end > self.bytes_seen) {
            dvui.refresh(null, @src(), self.data().id);
        }
    }

    const cw = dvui.currentWindow();
    if (dvui.accesskit_enabled) if (cw.accesskit.text_run_parent) |text_run_parent| {
        if (cw.accesskit.nodes.get(text_run_parent)) |parent_node| {
            if (self.bytes_seen == 0 or self.newline) {
                // No empty text run was created as no text was rendered. Create one here.
                self.textRunCreateEmpty(self.textRunControllingId(), self.bytes_seen == 0);
            } else if (self.textruns_new.items.len > 0) {
                self.textRunLinkLast(false);
            }

            if (!self.selection.empty()) {
                self.textrun_anchor = self.textrun_anchor orelse self.textrun_last;
                self.textrun_focus = self.textrun_focus orelse self.textrun_last;

                if (self.textrun_anchor) |anchor| {
                    if (self.textrun_focus) |focus| {
                        AccessKit.nodeSetTextSelection(parent_node, .{
                            .anchor = .{ .node = anchor.node_id.asU64(), .character_index = anchor.pos },
                            .focus = .{ .node = focus.node_id.asU64(), .character_index = focus.pos },
                        });
                    }
                }
            } else {
                // if we didn't find the cursor, it must be at the end
                if (self.textrun_cursor orelse self.textrun_last) |cursor| {
                    AccessKit.nodeSetTextSelection(parent_node, .{
                        .anchor = .{ .node = cursor.node_id.asU64(), .character_index = cursor.pos },
                        .focus = .{ .node = cursor.node_id.asU64(), .character_index = cursor.pos },
                    });
                }
            }
        }
    };
}

/// Creates an empty text run
/// make sure to set accesskit.text_run_parent before calling.
pub fn textRunCreateEmpty(self: *TextLayoutWidget, controlling_widget: dvui.Id, first_line: bool) void {
    const text_height = self.data().options.fontGet().textHeight();

    const crect = self.data().contentRect();
    const empty_space: Rect = .{ .x = self.insert_pt.x, .y = self.insert_pt.y, .w = 1, .h = @max(0, @min(text_height, crect.h - self.insert_pt.y)) };
    var vp = dvui.overlay(if (first_line) textRunSrc() else @src(), .{ .name = "Text Run", .role = .text_run, .rect = empty_space });
    defer vp.deinit();
    self.textrun_last = .{ .node_id = vp.data().id, .pos = 0 };
    // The empty run is always built, and goes among the runs only for the
    // links of the run before it.
    if (self.textruns_new.items.len > 0) self.textRunLinkLast(self.textruns_new.getLast().line == self.line);
    dvui.currentWindow().accesskit.textRunCreateEmpty(
        vp.data().id,
        controlling_widget,
        self.line,
        self.data().contentRectScale().rectToPhysical(empty_space),
        self.textrun_origin,
    );
}

/// Returns the id of the widget that takes the events of AccessKit's actions
/// on the text runs: the widget whose node holds them if this widget has no
/// role, otherwise this widget.
fn textRunControllingId(self: *TextLayoutWidget) dvui.Id {
    const cw = dvui.currentWindow();
    return if (self.data().options.role.? == .none) cw.accesskit.text_run_parent.? else self.data().id;
}

const TextRunKind = enum { laid, unlaid };

/// Returns a hash of what the nodes of a text run hold: its `text`, `line`
/// and `bounds`, and the `font` its characters are measured in.
fn textRunKey(kind: TextRunKind, text: []const u8, line: usize, bounds: Rect.Physical, font: dvui.Font) u64 {
    var h: std.hash.Wyhash = .init(@backingInt(kind));
    h.update(text);
    h.update(std.mem.asBytes(&line));
    for ([_]f32{ bounds.x, bounds.y, bounds.w, bounds.h, font.size }) |f| h.update(std.mem.asBytes(&f));
    h.update(std.mem.sliceTo(&font.family, 0));
    return h.final();
}

/// Returns true if the text run that starts at byte `byte` of the text, with
/// key `key`, was sent in an earlier frame as it is now and its nodes are
/// still in AccessKit's tree, so that they are kept.  Records the run for the
/// next frame, and that it links to the run before it if both are on `line`.
fn textRunKept(self: *TextLayoutWidget, byte: usize, key: u64, line: usize) bool {
    const prev = self.textruns_prev;
    while (self.textruns_prev_idx < prev.len and prev[self.textruns_prev_idx].byte < byte) self.textruns_prev_idx += 1;
    var run: TextRunKept = .{ .byte = byte, .key = key, .line = line };
    if (self.textruns_keep and self.textruns_prev_idx < prev.len) {
        const sent = prev[self.textruns_prev_idx];
        if (sent.byte == byte and sent.key == key) {
            run.kept = true;
            run.sent_next_linked = sent.next_linked;
        }
    }
    if (self.textruns_new.items.len > 0) self.textRunLinkLast(self.textruns_new.getLast().line == line);
    self.textruns_new.append(dvui.currentWindow().arena(), run) catch return false;
    return run.kept;
}

/// Records whether the last run recorded links to the one after it.  If the
/// last run's nodes were kept with another link, all runs are built again next
/// frame.
fn textRunLinkLast(self: *TextLayoutWidget, linked: bool) void {
    const last = &self.textruns_new.items[self.textruns_new.items.len - 1];
    last.next_linked = linked;
    if (last.kept and last.sent_next_linked != linked) {
        self.textruns_rebuild = true;
        dvui.refresh(null, @src(), self.data().id);
    }
}

/// Records where the selection is if it is within the text run with id
/// `node_id`, which holds `text` from byte `start` of the layout's text.
fn textRunSelection(self: *TextLayoutWidget, node_id: dvui.Id, start: usize, text: []const u8) void {
    const at = struct {
        fn at(id: dvui.Id, run_text: []const u8, byte: usize) TextRunSelectionInfo {
            const p = AccessKit.piecePosition(run_text, byte);
            return .{ .node_id = AccessKit.pieceId(id, p.piece), .pos = p.character };
        }
    }.at;
    const end = start + text.len;
    const cursor = self.selection.cursor;
    self.textrun_last = at(node_id, text, text.len);
    if (!self.selection.empty()) {
        if (self.textrun_focus == null and cursor >= start and cursor < end) {
            self.textrun_focus = at(node_id, text, cursor - start);
        }
        if (self.textrun_anchor == null) {
            const anchor = if (cursor == self.selection.start) self.selection.end else self.selection.start;
            if (anchor >= start and anchor < end) {
                self.textrun_anchor = at(node_id, text, anchor - start);
            }
        }
    }
    if (self.textrun_cursor == null and cursor >= start and cursor < end) {
        self.textrun_cursor = at(node_id, text, cursor - start);
    }
}

/// Adds a text run for each line of `text`, which starts at `bytes_seen` and
/// is not laid out, as the lines out of view of a text that is long, so that a
/// screen reader reads on past what is drawn.
fn textRunsUnlaid(self: *TextLayoutWidget, text: []const u8) void {
    if (!dvui.accesskit_enabled or text.len == 0) return;
    const cw = dvui.currentWindow();
    const parent = cw.accesskit.text_run_parent orelse return;
    if (!cw.accesskit.nodes.contains(parent)) return;

    var start: usize = 0;
    var line_start = self.bytes_seen;
    while (start < text.len) {
        const len = AccessKit.runLength(text[start..]);
        const run_text = text[start..][0..len];
        const byte = self.bytes_seen + start;
        // A line out of view is no line of the layout, so it takes a number
        // of its own from the byte it starts at, which the pieces of a line
        // that is longer than a run share.
        const line = std.math.maxInt(usize) - line_start;
        const key = textRunKey(.unlaid, run_text, line, .{}, .{});
        const kept = self.textRunKept(byte, key, line);
        const id = self.data().id.update("unlaid text run").update(std.mem.asBytes(&byte));
        self.textRunSelection(id, byte, run_text);
        const run: AccessKit.TextRunOptions = .{
            .node_id = id,
            .node_parent_id = parent,
            .controlling_widget_id = self.textRunControllingId(),
            .line = line,
            .byte_offset = byte,
            .text = run_text,
        };
        if (kept) cw.accesskit.textRunRetain(run) else cw.accesskit.textRunAddUnlaid(run);
        start += len;
        if (run_text[len - 1] == '\n') line_start = self.bytes_seen + start;
    }
}

pub fn touchEditing(self: *TextLayoutWidget) ?*FloatingWidget {
    if (self.state.touch_editing and self.state.te_show_context_menu and self.focus_at_start and self.data().visible()) {
        self.te_floating.init(@src(), .{
            .from = self.data().rectScale().r.intersect(dvui.clipGet()).topRight(),
            .from_gravity_x = 0,
            .from_gravity_y = 0,
        }, .{});
        return &self.te_floating;
    }

    return null;
}

pub fn touchEditingMenu(self: *TextLayoutWidget) void {
    var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .corners = dvui.ButtonWidget.defaults.cornersGet(),
        .background = true,
        .border = dvui.Rect.all(1),
    });
    defer hbox.deinit();

    if (dvui.buttonIcon(
        @src(),
        "select all",
        dvui.entypo.swap,
        .{},
        .{},
        .{ .min_size_content = .{ .h = 20 }, .margin = Rect.all(2) },
    )) {
        self.selection.selectAll();
    }

    if (dvui.buttonIcon(
        @src(),
        "copy",
        dvui.entypo.copy,
        .{},
        .{},
        .{ .min_size_content = .{ .h = 20 }, .margin = Rect.all(2) },
    )) {
        self.copy();
    }
}

pub fn widget(self: *TextLayoutWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *TextLayoutWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *TextLayoutWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    _ = id;

    // For corner widgets, they might want to be closer to the border than the
    // text, so fit them without padding, but then need to adjust origin
    // because screenRectScale assumes we placed in the contentRect
    var ret = dvui.placeIn(self.data().backgroundRect().justSize(), min_size, e, g);
    ret.x -= self.data().options.paddingGet().x;
    ret.y -= self.data().options.paddingGet().y;

    const i: usize = if (g.y < 0.5) if (g.x < 0.5)
        0 // upleft
    else
        1 // upright
    else if (g.x < 0.5)
        2 // downleft
    else
        3; // downright

    self.corners[i] = ret;
    self.corners_last_seen = @intCast(i);
    return ret;
}

pub fn screenRectScale(self: *TextLayoutWidget, rect: Rect) RectScale {
    return self.data().contentRectScale().rectToRectScale(rect);
}

pub fn minSizeForChild(self: *TextLayoutWidget, s: Size) void {
    if (self.corners_last_seen) |ls| {
        self.corners_min_size[ls] = s;
    }
    // we calculate our min size in deinit() after we have seen our text
}

// Using this function helps prevent accidentally using the selection when the
// end is way too large, because the way we do select all is to set end to
// maxInt(usize) and fix it up the next frame.
//
// Either the caller knows the max (like TextEntryWidget), or they can pass
// maxInt(usize) and be clued into what might happen.
pub fn selectionGet(self: *TextLayoutWidget, max: usize) *Selection {
    self.selection.start = @min(self.selection.start, max);
    self.selection.cursor = @min(self.selection.cursor, max);
    self.selection.end = @min(self.selection.end, max);
    return self.selection;
}

pub fn matchEvent(self: *TextLayoutWidget, e: *Event) bool {
    if (self.state.touch_editing and e.evt == .mouse and e.evt.mouse.action == .release and e.evt.mouse.button.touch()) {
        self.state.te_show_draggables = true;
        self.state.te_show_context_menu = true;
        dvui.refresh(null, @src(), self.data().id);
    }

    // The layout takes its events before the widgets drawn on its boxes are
    // made, so it leaves a mouse event over a box to them, unless it holds the
    // mouse for a selection.
    if (e.evt == .mouse and !dvui.captured(self.data().id)) {
        for (self.box_rects) |r| {
            if (self.screenRectScale(r).r.contains(e.evt.mouse.p)) return false;
        }
    }

    return dvui.eventMatchSimple(e, self.data());
}

pub fn processEvents(self: *TextLayoutWidget) void {
    const evts = dvui.events();
    for (evts) |*e| {
        if (!self.matchEvent(e))
            continue;

        self.processEvent(e);
    }
}

pub fn processEvent(self: *TextLayoutWidget, e: *Event) void {
    switch (e.evt) {
        .mouse => |me| {
            if (me.action == .focus) {
                e.handle(@src(), self.data());
                // focus so that we can receive keyboard input
                dvui.focusWidget(self.data().id, null, e.num);
            } else if (me.action == .press and (me.button.pointer() or me.button == .middle)) {
                e.handle(@src(), self.data());
                // capture and start drag
                dvui.captureMouse(self.data(), e.num);
                dvui.dragPreStart(me.button, me.p, .{ .cursor = .ibeam });

                if (me.button.touch()) {
                    self.state.te_focus_on_touchdown = self.focus_at_start;
                    if (self.state.touch_editing) {
                        self.state.te_show_context_menu = false;

                        // need to refresh draggables
                        dvui.refresh(null, @src(), self.data().id);
                    }
                } else if (me.button.pointer()) {
                    // a click always sets sel_move - has the highest priority
                    const p = self.data().contentRectScale().pointFromPhysical(me.p);
                    self.sel_move = .{ .mouse = .{ .down_pt = p } };
                    self.scroll_to_cursor = true;
                    // the selection this starts goes on the primary selection
                    // even if it is the one put there last, which another
                    // program may have replaced since
                    self.state.primary_region = null;

                    // a double click selects the word, a triple the line,
                    // and the next click of the run starts again
                    switch ((me.clicks -| 1) % 3) {
                        1 => self.sel_move = .{ .expand_pt = .{ .which = .word, .pt = p } },
                        2 => self.sel_move = .{ .expand_pt = .{ .which = .line, .pt = p } },
                        else => {},
                    }
                }
            } else if (me.action == .release and (me.button.pointer() or me.button == .middle) and dvui.captured(self.data().id)) {
                e.handle(@src(), self.data());

                if (!self.state.touch_editing and dvui.dragging(me, null) == null) {
                    // click without drag
                    self.click_pt = self.data().contentRectScale().pointFromPhysical(me.p);
                    self.click_event = e.evt;
                }

                if (me.button.touch()) {
                    // this was a touch-release without drag, which transitions
                    // us between touch editing
                    const p = self.data().contentRectScale().pointFromPhysical(me.p);

                    if (self.state.te_focus_on_touchdown) {
                        self.state.touch_editing = !self.state.touch_editing;
                        // move cursor to point
                        self.sel_move = .{ .mouse = .{ .down_pt = p } };
                        if (self.state.touch_editing) {
                            // select word we touched
                            self.sel_move = .{ .expand_pt = .{ .which = .word, .pt = p } };
                        }
                    } else {
                        if (self.touch_edit_just_focused) {
                            self.state.touch_editing = true;
                        }
                        if (self.state.te_first) {
                            // This is the very first time we are entering
                            // touch editing from not having focus, we want to
                            // position the cursor.
                            self.state.te_first = false;

                            // select word we touched
                            self.sel_move = .{ .expand_pt = .{ .which = .word, .pt = p } };
                        }
                    }
                    dvui.refresh(null, @src(), self.data().id);
                }

                dvui.captureMouse(null, e.num);
                dvui.dragEnd(me.button);
            } else if (me.action == .motion and dvui.captured(self.data().id)) {
                if (dvui.dragging(me, null)) |_| {
                    if (!me.button.touch()) {
                        e.handle(@src(), self.data());
                        if (self.sel_move == .mouse) {
                            self.sel_move.mouse.drag_pt = self.data().contentRectScale().pointFromPhysical(me.p);
                        } else if (self.sel_move == .expand_pt) {
                            self.sel_move.expand_pt.pt = self.data().contentRectScale().pointFromPhysical(me.p);
                            self.sel_move.expand_pt.done = false;
                            self.sel_move.expand_pt.dragging = true;
                        }
                        dvui.scrollDrag(.{
                            .mouse_pt = me.p,
                            .screen_rect = self.data().rectScale().r,
                        });
                    } else {
                        // user intended to scroll with a finger swipe
                        // release our capture including this event so a
                        // containing scroll container can get it
                        dvui.captureMouse(null, e.num - 1); // stop possible drag and capture
                        dvui.dragEnd(me.button);
                    }
                }
            } else if (me.action == .position) {
                self.cursor_pt = self.data().contentRectScale().pointFromPhysical(me.p);
                self.cursor_event = e.evt;
            }
        },
        .key => |ke| blk: {
            if (ke.action == .down and ke.matchBind("text_start_select")) {
                e.handle(@src(), self.data());
                self.selection.moveCursor(0, true);
                self.scroll_to_cursor = true;
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("text_end_select")) {
                e.handle(@src(), self.data());
                self.selection.moveCursor(std.math.maxInt(usize), true);
                self.scroll_to_cursor = true;
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("line_start_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .expand_pt = .{ .which = .home } };
                }
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("line_end_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .expand_pt = .{ .which = .end } };
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("word_left_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .word_left_right = .{} };
                }
                if (self.sel_move == .word_left_right) {
                    self.sel_move.word_left_right.count -= 1;
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("word_right_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .word_left_right = .{} };
                }
                if (self.sel_move == .word_left_right) {
                    self.sel_move.word_left_right.count += 1;
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("char_left_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .char_left_right = .{} };
                }
                if (self.sel_move == .char_left_right) {
                    self.sel_move.char_left_right.count -= 1;
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("char_right_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .char_left_right = .{} };
                }
                if (self.sel_move == .char_left_right) {
                    self.sel_move.char_left_right.count += 1;
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("char_up_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .cursor_updown = .{} };
                }
                if (self.sel_move == .cursor_updown) {
                    self.sel_move.cursor_updown.count -= 1;
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("char_down_select")) {
                e.handle(@src(), self.data());
                if (self.sel_move == .none) {
                    self.sel_move = .{ .cursor_updown = .{} };
                }
                if (self.sel_move == .cursor_updown) {
                    self.sel_move.cursor_updown.count += 1;
                }
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("copy")) {
                e.handle(@src(), self.data());
                self.copy();
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("select_all")) {
                e.handle(@src(), self.data());
                self.selection.selectAll();
                break :blk;
            }
        },
        .text => |te| {
            switch (te.action) {
                .selection => |sel| {
                    self.selection.moveCursor(sel.start, false);
                    self.selection.moveCursor(sel.end, true);
                    self.scroll_to_cursor = true;
                },
                else => {},
            }
        },
        else => {},
    }
}

// must be called before addText()
pub fn copy(self: *TextLayoutWidget) void {
    self.copy_sel = self.selection.*;
}

pub fn deinit(self: *TextLayoutWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (!self.add_text_done) {
        self.addTextDone(.{});
    }

    if (self.process_events_in_deinit) {
        // handle mouse cursor here after all addText because some might set the cursor
        const evts = dvui.events();
        for (evts) |*e| {
            if (!self.matchEvent(e))
                continue;

            if (e.evt == .mouse and e.evt.mouse.action == .position) {
                dvui.cursorSet(.ibeam);
            }
        }
    }

    if (dvui.accesskit_enabled) {
        const cw = dvui.currentWindow();
        cw.accesskit.text_run_parent = self.textrun_parent_prev;
        self.state.textruns_updates = cw.accesskit.updates;
        self.state.textruns_rebuild = self.textruns_rebuild;
        if (self.textruns_new.items.len > 0) {
            dvui.dataSetSlice(null, self.data().id, "__textruns", self.textruns_new.items);
        } else if (self.textruns_prev.len > 0) {
            dvui.dataRemove(null, self.data().id, "__textruns");
        }
    }

    dvui.dataSet(null, self.data().id, "_selection", self.selection.*);
    dvui.dataSetSlice(null, self.data().id, "__byte_pos", self.byte_heights_new.items);
    dvui.dataSetSlice(null, self.data().id, "__line_ascents", self.line_ascents_new.items);
    if (self.box_rects_new.items.len > 0) {
        dvui.dataSetSlice(null, self.data().id, "__box_rects", self.box_rects_new.items);
    } else if (self.box_rects.len > 0) {
        dvui.dataRemove(null, self.data().id, "__box_rects");
    }

    if (self.scroll_to_cursor_next_frame) {
        dvui.dataSet(null, self.data().id, "_scroll_to_cursor", true);
    }

    if (dvui.captured(self.data().id)) {
        if (self.sel_move == .mouse) {
            // once we figure out where the mousedown was, we need to save it
            // as long as we are dragging
            dvui.dataSet(null, self.data().id, "_sel_move_mouse_byte", self.sel_move.mouse.byte.?);
        } else if (self.sel_move == .expand_pt and (self.sel_move.expand_pt.which == .word or self.sel_move.expand_pt.which == .line)) {
            dvui.dataSet(null, self.data().id, "_sel_move_expand_pt_which", self.sel_move.expand_pt.which);
            dvui.dataSet(null, self.data().id, "_sel_move_expand_pt_bytes", self.sel_move.expand_pt.bytes);
        }
    }
    dvui.clipSet(self.prevClip);

    // check if the widgets are taller than the text
    const left_height = (self.corners_min_size[0] orelse Size{}).h + (self.corners_min_size[2] orelse Size{}).h;
    const right_height = (self.corners_min_size[1] orelse Size{}).h + (self.corners_min_size[3] orelse Size{}).h;
    // adjust for corner widgets not being inside textLayout's padding
    const padded = self.data().options.padSize(.{ .h = @max(left_height, right_height) }).padNeg(self.data().options.paddingGet());
    self.data().min_size.h = @max(self.data().min_size.h, padded.h);

    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
    dvui.parentReset(self.data().id, self.data().parent);
}

// used to make sure the text run's id doesn't change between empty, non-empty and placeholder.
fn textRunSrc() std.builtin.SourceLocation {
    return @src();
}

test {
    @import("std").testing.refAllDecls(@This());
}

test "a selection made in a text layout is put on the primary selection once it is made" {
    // the testing backend holds a primary selection of its own; another
    // backend's is the person's, which a test never touches
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 400, .h = 200 } });
    defer t.deinit();

    const fns = struct {
        var primary: []const u8 = "";
        var buf: [64]u8 = undefined;

        fn frame() !dvui.App.Result {
            var tl = dvui.textLayout(@src(), .{}, .{ .tag = "primary-text" });
            tl.addText("abcdefgh ijk", .{});
            tl.deinit();
            const text = dvui.primarySelectionText();
            @memcpy(buf[0..text.len], text);
            primary = buf[0..text.len];
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    const cw = dvui.currentWindow();
    const r = (try dvui.testing.tagGet("primary-text")).rect;

    // a drag puts the selection there once the button is released
    _ = try cw.addEventMouseMotion(.{ .pt = .{ .x = r.x + 2, .y = r.y + r.h / 2 } });
    _ = try cw.addEventMouseButton(.left, .press);
    try dvui.testing.settle(fns.frame);
    _ = try cw.addEventMouseMotion(.{ .pt = r.center() });
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqualStrings("", fns.primary);
    _ = try cw.addEventMouseButton(.left, .release);
    try dvui.testing.settle(fns.frame);
    try std.testing.expect(fns.primary.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, "abcdefgh ijk", fns.primary));
    try std.testing.expect(fns.primary.len < "abcdefgh ijk".len);

    // and a selection by the keyboard at once
    try dvui.testing.pressKey(.a, .lcontrol);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqualStrings("abcdefgh ijk", fns.primary);
}

test "a double click selects the word and a triple click the line" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 400, .h = 200 } });
    defer t.deinit();

    const fns = struct {
        var selection: Selection = .{};

        fn frame() !dvui.App.Result {
            var tl = dvui.textLayout(@src(), .{}, .{ .tag = "click-text" });
            tl.addText("abcdefgh ijk", .{});
            selection = tl.selection.*;
            tl.deinit();
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    try dvui.testing.moveTo("click-text");

    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(fns.selection.start, fns.selection.end);

    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(0, fns.selection.start);
    try std.testing.expectEqual(8, fns.selection.end);

    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(0, fns.selection.start);
    try std.testing.expectEqual(12, fns.selection.end);

    // the fourth click of the run starts again
    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(fns.selection.start, fns.selection.end);
}

test "selected text is drawn in the theme's selection colors, which differ without the focus" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 400, .h = 200 } });
    defer t.deinit();
    const Color = dvui.Color;

    var theme = dvui.themeGet();
    theme.selection = .{
        .fill = Color.blue,
        .text = Color.white,
        .fill_unfocused = Color.gray,
        .text_unfocused = Color.black,
    };
    dvui.themeSet(theme);

    const fns = struct {
        var focus = false;
        var sel_color: ?Color = null;
        var sel_text_color: ?Color = null;

        fn frame() !dvui.App.Result {
            // keep what is drawn as render commands, to read them
            const cw = dvui.currentWindow();
            var drawn: std.ArrayList(dvui.RenderCommand) = .empty;
            const rendering = dvui.renderingSet(false);
            const deferred = cw.defer_render_cmds;
            cw.defer_render_cmds = &drawn;
            {
                var tl = dvui.textLayout(@src(), .{}, .{});
                if (focus) dvui.focusWidget(tl.data().id, null, null);
                tl.selection.* = .{ .start = 0, .end = 3, .cursor = 3 };
                tl.addText("abcdef", .{});
                tl.deinit();
            }
            cw.defer_render_cmds = deferred;
            _ = dvui.renderingSet(rendering);

            for (drawn.items) |cmd| switch (cmd.cmd) {
                .text => |text| if ((text.sel_start orelse 0) < (text.sel_end orelse 0)) {
                    sel_color = text.sel_color;
                    sel_text_color = text.sel_text_color;
                },
                else => {},
            };
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Color.gray, fns.sel_color);
    try std.testing.expectEqual(Color.black, fns.sel_text_color);

    fns.focus = true;
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Color.blue, fns.sel_color);
    try std.testing.expectEqual(Color.white, fns.sel_text_color);

    // in a window that lost the system's focus the text has none either
    t.window.systemFocusChanged(false);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Color.gray, fns.sel_color);
    try std.testing.expectEqual(Color.black, fns.sel_text_color);

    // a program that says the window has it draws it with the focus
    t.window.system_focus_override = true;
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Color.blue, fns.sel_color);

    t.window.system_focus_override = null;
    t.window.systemFocusChanged(true);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Color.blue, fns.sel_color);
    try std.testing.expectEqual(Color.white, fns.sel_text_color);
}

test "State left at deinit comes back next frame" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 400, .h = 200 } });
    defer t.deinit();

    const fns = struct {
        var seen: State = undefined;

        fn frame() !dvui.App.Result {
            {
                var tl = dvui.textLayout(@src(), .{}, .{});
                seen = tl.state.*;
                tl.addText("a", .{});
                tl.state.te_show_context_menu = false;
                tl.state.te_focus_on_touchdown = true;
                tl.state.te_first = false;
                tl.deinit();
            }
            return .ok;
        }
    };

    _ = try dvui.testing.step(fns.frame);
    try std.testing.expectEqual(true, fns.seen.te_first);
    try std.testing.expectEqual(true, fns.seen.te_show_context_menu);
    try std.testing.expectEqual(false, fns.seen.te_focus_on_touchdown);

    _ = try dvui.testing.step(fns.frame);
    try std.testing.expectEqual(false, fns.seen.te_first);
    try std.testing.expectEqual(false, fns.seen.te_show_context_menu);
    try std.testing.expectEqual(true, fns.seen.te_focus_on_touchdown);
}

test "a box within a line flows with the words, is selected and copied whole, and takes a click" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 300, .h = 200 } });
    defer t.deinit();
    var clipboard = dvui.Clipboard.init(std.testing.allocator);
    defer clipboard.deinit();
    t.window.clipboard = &clipboard;

    const fns = struct {
        // the box is as wide as the room left after the text before it, and
        // one pixel more, so it goes to the next line
        var overflow = false;
        var focus = false;
        var set_selection: ?Selection = null;
        var copying = false;
        var box: ?Box = null;
        var selection: Selection = .{};
        var line_height: f32 = 0;
        var clicked = false;

        fn frame() !dvui.App.Result {
            var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal });
            if (focus) dvui.focusWidget(tl.data().id, null, null);
            if (set_selection) |s| tl.selection.* = s;
            set_selection = null;
            if (copying) tl.copy();
            copying = false;

            const font = tl.data().options.fontGet();
            line_height = font.lineHeight();
            tl.addText("ab ", .{});
            const w = if (overflow) tl.data().contentRect().w - font.textSize("ab ").w + 1 else 40;
            box = tl.addBox(.{ .text = "#12", .size = .{ .w = w, .h = 10 } });
            if (box) |b| {
                if (dvui.button(@src(), "", .{}, .{ .rect = b.rect, .tag = "chip" })) clicked = true;
            }
            tl.addText(" cd", .{});
            selection = tl.selection.*;
            tl.deinit();
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    const within = fns.box.?.rect;
    try std.testing.expect(within.x > 0);
    try std.testing.expect(within.y < fns.line_height);
    try std.testing.expectEqual(40, within.w);
    // centered on the line of the font
    try std.testing.expect(within.y > 0);

    // a box that doesn't fit after the words goes to the next line
    fns.overflow = true;
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(0, fns.box.?.rect.x);
    try std.testing.expect(fns.box.?.rect.y >= fns.line_height);
    fns.overflow = false;
    try dvui.testing.settle(fns.frame);

    // a selection that ends within the box holds all of it
    fns.set_selection = .{ .start = 1, .end = 4, .cursor = 4 };
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(1, fns.selection.start);
    try std.testing.expectEqual(6, fns.selection.end);
    try std.testing.expectEqual(6, fns.selection.cursor);
    try std.testing.expect(fns.box.?.selected);

    fns.set_selection = .{ .start = 5, .end = 8, .cursor = 5 };
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(3, fns.selection.start);
    try std.testing.expectEqual(8, fns.selection.end);
    try std.testing.expectEqual(3, fns.selection.cursor);

    // a cursor within it moves after it
    fns.set_selection = .{ .start = 4, .end = 4, .cursor = 4 };
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Selection{ .start = 6, .end = 6, .cursor = 6 }, fns.selection);
    try std.testing.expect(!fns.box.?.selected);

    // a copy copies the text the box stands for
    fns.set_selection = .{ .start = 0, .end = 9, .cursor = 9 };
    fns.copying = true;
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqualStrings("ab #12 cd", clipboard.text.items);

    fns.set_selection = .{ .start = 4, .end = 5, .cursor = 5 };
    fns.copying = true;
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqualStrings("#12", clipboard.text.items);

    // the selection moves over the box as over one character
    fns.focus = true;
    fns.set_selection = .{ .start = 3, .end = 3, .cursor = 3 };
    try dvui.testing.settle(fns.frame);
    fns.focus = false;
    try dvui.testing.pressKey(.right, .lshift);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(3, fns.selection.start);
    try std.testing.expectEqual(6, fns.selection.end);
    try std.testing.expectEqual(6, fns.selection.cursor);
    try dvui.testing.pressKey(.left, .lshift);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Selection{ .start = 3, .end = 3, .cursor = 3 }, fns.selection);

    // the widget that draws the box takes the click and the focus
    try dvui.testing.moveTo("chip");
    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expect(fns.clicked);
    try dvui.testing.expectFocused("chip");
}

test "a block box has a line of its own as wide as the line, and is selected, copied and clicked whole" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 300, .h = 200 } });
    defer t.deinit();
    var clipboard = dvui.Clipboard.init(std.testing.allocator);
    defer clipboard.deinit();
    t.window.clipboard = &clipboard;

    const fns = struct {
        var set_selection: ?Selection = null;
        var copying = false;
        var box: ?Box = null;
        var selection: Selection = .{};
        var line_height: f32 = 0;
        var line_width: f32 = 0;
        var after_y: f32 = 0;
        var clicked = false;

        fn frame() !dvui.App.Result {
            var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal });
            if (set_selection) |s| tl.selection.* = s;
            set_selection = null;
            if (copying) tl.copy();
            copying = false;

            line_height = tl.data().options.fontGet().lineHeight();
            line_width = tl.data().contentRect().w;
            tl.addText("ab ", .{});
            box = tl.addBox(.{ .text = "[t]\n", .size = .{ .w = 20, .h = 30 }, .block = true });
            if (box) |b| {
                if (dvui.button(@src(), "", .{}, .{ .rect = b.rect, .tag = "block" })) clicked = true;
            }
            tl.addText("cd", .{});
            after_y = tl.insert_pt.y;
            selection = tl.selection.*;
            tl.deinit();
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    const block = fns.box.?.rect;
    try std.testing.expectEqual(0, block.x);
    try std.testing.expect(block.y >= fns.line_height);
    // the line before it keeps the height of its text
    try std.testing.expect(block.y < block.h);
    try std.testing.expectApproxEqAbs(fns.line_width, block.w, 0.01);
    try std.testing.expectEqual(30, block.h);
    // the text after it starts on the next line
    try std.testing.expect(fns.after_y >= block.y + block.h);

    fns.set_selection = .{ .start = 4, .end = 5, .cursor = 5 };
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(3, fns.selection.start);
    try std.testing.expectEqual(7, fns.selection.end);
    try std.testing.expect(fns.box.?.selected);

    fns.set_selection = .{ .start = 0, .end = 9, .cursor = 9 };
    fns.copying = true;
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqualStrings("ab [t]\ncd", clipboard.text.items);

    try dvui.testing.moveTo("block");
    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expect(fns.clicked);
    try dvui.testing.expectFocused("block");
}

test "a click on a box that leaves the mouse to the text puts the cursor at its nearer end" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 300, .h = 200 } });
    defer t.deinit();

    const fns = struct {
        var selection: Selection = .{};

        fn frame() !dvui.App.Result {
            var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal });
            tl.addText("ab ", .{});
            if (tl.addBox(.{ .text = "#12", .size = .{ .w = 40, .h = 10 }, .mouse = .text })) |b| {
                // the box's right half
                const right = b.rect.plus(.{ .x = b.rect.w / 2 + 4, .w = -b.rect.w / 2 - 4 });
                var pill = dvui.box(@src(), .{}, .{ .rect = right, .tag = "pill end" });
                pill.deinit();
            }
            tl.addText(" cd", .{});
            selection = tl.selection.*;
            tl.deinit();
            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);
    try dvui.testing.moveTo("pill end");
    try dvui.testing.click(.left);
    try dvui.testing.settle(fns.frame);
    try std.testing.expectEqual(Selection{ .start = 6, .end = 6, .cursor = 6, .affinity = .before }, fns.selection);
}
