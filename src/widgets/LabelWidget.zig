const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Rect = dvui.Rect;
const Size = dvui.Size;
const WidgetData = dvui.WidgetData;

const LabelWidget = @This();

pub var defaults: Options = .{
    .name = "Label",
    .role = .label,
    .padding = Rect.all(6),
};

pub const InitOptions = struct {
    align_x: f32 = 0,
    align_y: f32 = 0,

    /// Replace part of a line with `ellipsis` if it would be truncated: the
    /// part `ellipsize_at` names.  Ignored if text is rotated (for now).
    ellipsize: bool = true,

    /// Which part of a line too wide is replaced by `ellipsis`.
    ellipsize_at: EllipsizeAt = .end,

    /// The mark drawn in place of the part of a line that is cut, as "…".
    ellipsis: []const u8 = "...",

    /// Whether the min width of the label is that of `ellipsis` alone, where
    /// its text is wider, so a layout may give it less than its text and it
    /// is cut.  Give it `expand` to have it take the space there is.  Only
    /// where `ellipsize` and the text is not rotated.
    shrink: bool = false,

    /// Set by `draw` to whether a line of the label was cut, so the program
    /// can show the whole text another way, as in a tooltip.
    ellipsized_out: ?*bool = null,

    sel_start: ?usize = null,
    sel_end: ?usize = null,
    sel_color: ?dvui.Color = null,

    /// A part of the text underlined, by its byte offsets, as the access key
    /// of a menu item.  See `dvui.labelAccessKey`.
    underline_start: ?usize = null,
    underline_end: ?usize = null,

    pub fn gravityGet(self: InitOptions) Options.Gravity {
        return .{ .x = self.align_x, .y = self.align_y };
    }
};

wd: WidgetData,
label_str: []const u8,
label_size: dvui.Font.TextSize,
/// An allocator to free `label_str` on `deinit`
allocator: ?std.mem.Allocator,
init_options: InitOptions,
ellipsized: bool,

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *LabelWidget, src: std.builtin.SourceLocation, comptime fmt: []const u8, args: anytype, init_opts: InitOptions, opts: Options) void {
    comptime if (!std.unicode.utf8ValidateSlice(fmt)) @compileError("Format strings must be valid utf-8");

    const cw = dvui.currentWindow();
    // Validate utf8 formatting
    const str, const alloc = blk: {
        const str = std.fmt.allocPrint(cw.lifo(), fmt, args) catch |err| {
            const newid = dvui.parentGet().extendId(src, opts.idExtra());
            dvui.logError(@src(), err, "Label {x} could not print its content", .{newid});
            break :blk .{ fmt, null };
        };
        // We need to use `long_term_arena` because otherwise we
        // will not be able to free the memory of the allocPrint
        const utf8 = dvui.toUtf8(cw.arena(), str) catch |err| {
            const newid = dvui.parentGet().extendId(src, opts.idExtra());
            dvui.logError(@src(), err, "Label {x} could not allocate valid utf8 slice", .{newid});
            // We contained invalid utf8, so textSize will fail later
            break :blk .{ str, cw.lifo() };
        };
        if (str.ptr == utf8.ptr) break :blk .{ str, cw.lifo() };
        cw.lifo().free(str);
        dvui.log.debug("LabelWidget format output was invalid utf8 for {s} with '{any}'.", .{ fmt, args });
        break :blk .{ utf8, null };
    };
    return self.initNoFmtAllocator(src, str, alloc, init_opts, opts);
}

/// It's expected to call this when `self` is `undefined`
pub fn initNoFmt(self: *LabelWidget, src: std.builtin.SourceLocation, label_str: []const u8, init_opts: InitOptions, opts: Options) void {
    const arena = dvui.currentWindow().lifo();
    // If the allocation fails, the textSize will be incorrect
    // later because of invalid utf8
    const str = dvui.toUtf8(arena, label_str) catch |err| blk: {
        const newid = dvui.parentGet().extendId(src, opts.idExtra());
        dvui.logError(@src(), err, "Label {x} could not allocate valid utf8 slice", .{newid});
        break :blk label_str;
    };
    return self.initNoFmtAllocator(src, str, if (str.ptr != label_str.ptr) arena else null, init_opts, opts);
}

/// The `allocator` argument will be used to deallocator `label_str` on
/// when `deinit` is called.
///
/// Assumes the label_str is valid utf8
///
/// It's expected to call this when `self` is `undefined`
pub fn initNoFmtAllocator(self: *LabelWidget, src: std.builtin.SourceLocation, label_str: []const u8, allocator: ?std.mem.Allocator, init_opts: InitOptions, opts: Options) void {
    const options = defaults.override(opts);
    const lsize = options.fontGet().textSize(label_str);

    // don't include space for glyphs going outside normal bounds (we'll still render them)
    var size = lsize.size;
    if (opts.rotationGet() != 0.0) {
        var t: dvui.Triangles = .{ .vertexes = &.{}, .indices = &.{}, .bounds = .{ .w = size.w, .h = size.h } };

        t.rotate(.{}, opts.rotationGet());
        size.w = t.bounds.w;
        size.h = t.bounds.h;
    } else if (init_opts.shrink and init_opts.ellipsize) {
        size.w = @min(size.w, options.fontGet().textSizeEx(init_opts.ellipsis, .{}).size.w);
    }
    size = Size.max(size, options.min_size_contentGet());
    self.* = .{
        .wd = .init(src, .{}, options.override(.{ .min_size_content = size })),
        .init_options = init_opts,
        .label_str = label_str,
        .label_size = lsize,
        .allocator = allocator,
        .ellipsized = false,
    };
    if (init_opts.ellipsized_out) |out| out.* = false;

    self.data().register();
    self.data().borderAndBackground(.{});

    if (self.data().accesskit_node()) |ak_node| {
        dvui.AccessKit.nodeSetValueWithLength(ak_node, self.label_str.ptr, self.label_str.len);
        if (self.data().options.label == null) {
            dvui.AccessKit.nodeSetLabelWithLength(ak_node, self.label_str.ptr, self.label_str.len);
        }
    }
}

pub fn data(self: *LabelWidget) *WidgetData {
    return self.wd.validate();
}

pub fn draw(self: *LabelWidget) void {
    const rot = self.data().options.rotationGet();
    const label_gravity = self.init_options.gravityGet();
    var place_size = self.data().options.min_size_contentGet();
    // a label that may shrink keeps the width of its text where there is room
    if (rot == 0.0 and self.init_options.shrink) place_size = Size.max(place_size, self.label_size.size);
    const rect = dvui.placeIn(self.data().contentRect(), place_size, .none, label_gravity);
    const rs = self.data().parent.screenRectScale(rect);
    const sel_start = self.init_options.sel_start;
    const sel_end = self.init_options.sel_end;
    const sel_color = self.init_options.sel_color;
    const ul_start = self.init_options.underline_start;
    const ul_end = self.init_options.underline_end;

    // enlarge clipping for glyphs drawing outside bounds
    const clip_rect = rect.outset(self.label_size.bleed);
    const oldclip = if (rot == 0.0) dvui.clip(self.data().parent.screenRectScale(clip_rect).r) else dvui.clipGet();

    var iter = std.mem.splitScalar(u8, self.label_str, '\n');
    var line_height_adj: ?f32 = null;
    var first: bool = true;
    var r = rs.r;
    var line_start: usize = 0;
    while (iter.next()) |line_slice| {
        r.x = rs.r.x;
        if (first) {
            first = false;
        } else {
            if (line_height_adj == null) {
                line_height_adj = self.data().options.fontGet().textHeight() * (self.data().options.fontGet().line_height_factor - 1.0);
            }
            r.y += rs.s * line_height_adj.?;
        }

        const font = self.data().options.fontGet();
        var line = line_slice;
        const line_size = if (line.len == self.label_str.len) self.label_size else font.textSize(line);

        // ignore glyphs outside normal bounds
        var tsize = line_size.size;

        // this is only about horizontal direction
        var lineRect = dvui.placeIn(self.data().contentRect(), tsize, .none, label_gravity);

        // the line as cut, where it is too wide
        var cut: ?Ellipsized = null;
        // give ourselves a fraction of a pixel extra for floating point innacurracies:
        // - a lot of times the content Rect is sized based on the text width
        if (rot == 0.0 and self.init_options.ellipsize and tsize.w > (self.data().contentRect().w + 0.001)) {
            self.ellipsized = true;
            const io = self.init_options;
            const c = ellipsizeLine(font, line, self.data().contentRect().w, io.ellipsis, io.ellipsize_at);
            cut = c;
            line = c.head;
            tsize.w = c.head_w;
            lineRect = dvui.placeIn(self.data().contentRect(), tsize, .none, .{ .x = 0, .y = 0 });
        }

        const liners = self.data().parent.screenRectScale(lineRect);
        r.x = liners.r.x;

        var render_p = r.topLeft();
        if (rot != 0.0) {
            const cos = @cos(rot);
            const sin = @sin(rot);

            // place label size in center and rotate
            const origin = self.data().parent.screenRectScale(rect).r.center();
            //origin.stroke(.{ .after = true, .thickness = 3.0, .color = .blue });

            //const label_size_rect: Rect.Physical = .{ .x = origin.x, .y = origin.y, .w = self.label_size.w * rs.s, .h = self.label_size.h * rs.s };
            //label_size_rect.stroke(.all(0), .{ .after = true, .thickness = 1.0, .color = .green });

            const lw = self.label_size.size.w;
            const lh = self.label_size.size.h;
            var d = (dvui.Point{ .x = -lw / 2, .y = -lh / 2 }).scale(rs.s, dvui.Point);
            d.x += (lw - tsize.w) * label_gravity.x * rs.s;
            d.y += r.y - rs.r.y;

            // rotate vector
            const rotated: dvui.Point.Physical = .{
                .x = d.x * cos - d.y * sin,
                .y = d.x * sin + d.y * cos,
            };

            const xy = origin.plus(rotated);
            render_p.x = xy.x;
            render_p.y = xy.y;

            //r.stroke(.all(0), .{ .after = true, .thickness = 1.0, .color = .red });
        }

        const text_col = self.data().options.color(.text).split();
        dvui.renderText(.{
            .font = self.data().options.fontGet(),
            .text = line,
            .p = render_p,
            .rs = rs,
            .color = text_col.color,
            .gradient = text_col.gradient,
            .rotation = rot,
            .sel_start = if (sel_start) |ss| ss -| line_start else null,
            .sel_end = if (sel_end) |se| se -| line_start else null,
            .sel_color = sel_color,
            .underline_start = if (ul_start) |us| us -| line_start else null,
            .underline_end = if (ul_end) |ue| ue -| line_start else null,
        }) catch |err| {
            dvui.logError(@src(), err, "Failed to render text: {s}", .{line});
        };

        if (cut) |c| {
            r.x += rs.s * c.head_w;
            dvui.renderText(.{
                .font = font,
                .text = self.init_options.ellipsis,
                .rs = .{ .r = r, .s = rs.s },
                .color = text_col.color,
                .gradient = text_col.gradient,
            }) catch |err| {
                dvui.logError(@src(), err, "Failed to render ellipses after text: {s}", .{line});
            };

            if (c.tail.len > 0) {
                r.x += rs.s * c.ellipsis_w;
                const tail_start = line_start + (line_slice.len - c.tail.len);
                dvui.renderText(.{
                    .font = font,
                    .text = c.tail,
                    .rs = .{ .r = r, .s = rs.s },
                    .color = text_col.color,
                    .gradient = text_col.gradient,
                    .sel_start = if (sel_start) |ss| ss -| tail_start else null,
                    .sel_end = if (sel_end) |se| se -| tail_start else null,
                    .sel_color = sel_color,
                    .underline_start = if (ul_start) |us| us -| tail_start else null,
                    .underline_end = if (ul_end) |ue| ue -| tail_start else null,
                }) catch |err| {
                    dvui.logError(@src(), err, "Failed to render text after ellipses: {s}", .{c.tail});
                };
            }
        }

        r.y += rs.s * tsize.h;
        line_start += line_slice.len + 1; // account for newline
    }
    dvui.clipSet(oldclip);
    if (self.init_options.ellipsized_out) |out| out.* = self.ellipsized;
}

/// The part of a line `ellipsis` replaces.
pub const EllipsizeAt = enum {
    /// The end, for most text: "A long ti…"
    end,
    /// The middle, for a name whose end tells as much as its start: "A lon…itle"
    middle,
    /// The start, for a path whose end matters most: "…long title"
    start,
};

/// A line cut by `ellipsizeLine`: it is drawn as `head`, the mark, then `tail`.
pub const Ellipsized = struct {
    /// What of the line is before the mark, a prefix of it.
    head: []const u8,
    /// What of the line is after the mark, a suffix of it.
    tail: []const u8,
    head_w: f32,
    ellipsis_w: f32,
    tail_w: f32,

    /// The width of the line as cut, the mark included.
    pub fn width(self: Ellipsized) f32 {
        return self.head_w + self.ellipsis_w + self.tail_w;
    }
};

/// Cuts `line`, one line of text, to `max_width` with `ellipsis` in place of
/// the part `at` names: the most of `line` there is room for, measured by
/// `font`.  A line that fits is returned whole as `head`, with no mark.  The
/// cut is on a boundary of a character, and not inside a sequence of
/// characters drawn as one, as far as a combining mark, a variation selector
/// and a zero width joiner tell.  Where `max_width` is less than the mark's,
/// the mark is all there is.  Allocates nothing.
///
/// Only valid between `Window.begin`and `Window.end`.
pub fn ellipsizeLine(
    font: dvui.Font,
    line: []const u8,
    max_width: f32,
    ellipsis: []const u8,
    at: EllipsizeAt,
) Ellipsized {
    const whole_w = font.textSizeEx(line, .{}).size.w;
    if (whole_w <= max_width + 0.001) {
        return .{ .head = line, .tail = "", .head_w = whole_w, .ellipsis_w = 0, .tail_w = 0 };
    }

    const ellipsis_w = font.textSizeEx(ellipsis, .{}).size.w;
    const room = max_width - ellipsis_w;
    var ret: Ellipsized = .{ .head = "", .tail = "", .head_w = 0, .ellipsis_w = ellipsis_w, .tail_w = 0 };
    if (room <= 0) return ret;

    const head_room = switch (at) {
        .end => room,
        .middle => room / 2,
        .start => 0,
    };
    if (head_room > 0) {
        var end: usize = 0;
        _ = font.textSizeEx(line, .{ .max_width = head_room, .end_idx = &end });
        end = boundaryBefore(line, end, 0);
        ret.head_w = font.textSizeEx(line[0..end], .{}).size.w;
        // a glyph may reach past its advance, or a boundary keep a mark of no advance
        while (end > 0 and ret.head_w > head_room) {
            end = boundaryBefore(line, end - 1, 0);
            ret.head_w = font.textSizeEx(line[0..end], .{}).size.w;
        }
        ret.head = line[0..end];
    }

    if (at != .end) {
        // the shortest start of a tail that fits what room the head left
        const tail_room = room - ret.head_w;
        var lo = ret.head.len;
        var hi = line.len;
        while (lo < hi) {
            const mid = boundaryBefore(line, lo + (hi - lo) / 2, lo);
            if (font.textSizeEx(line[mid..], .{}).size.w <= tail_room) {
                hi = mid;
            } else {
                lo = boundaryAfter(line, mid + 1);
            }
        }
        ret.tail = line[hi..];
        ret.tail_w = if (ret.tail.len == 0) 0 else font.textSizeEx(ret.tail, .{}).size.w;
    }

    return ret;
}

/// Whether a line may be cut before `line[i]`.
fn isBoundary(line: []const u8, i: usize) bool {
    if (i == 0 or i >= line.len) return true;
    // inside the bytes of one character
    if (line[i] & 0xC0 == 0x80) return false;
    const len = std.unicode.utf8ByteSequenceLength(line[i]) catch return true;
    if (i + len > line.len) return true;
    const cp = std.unicode.utf8Decode(line[i..][0..len]) catch return true;
    if (extendsBefore(cp)) return false;
    // after a zero width joiner, which joins what follows to what it follows
    return !std.mem.endsWith(u8, line[0..i], "\u{200D}");
}

/// The last boundary at `i` or before it, and not before `floor`, a boundary.
fn boundaryBefore(line: []const u8, i: usize, floor: usize) usize {
    var j = @min(i, line.len);
    while (j > floor and !isBoundary(line, j)) j -= 1;
    return j;
}

/// The first boundary at `i` or after it.
fn boundaryAfter(line: []const u8, i: usize) usize {
    var j = @min(i, line.len);
    while (j < line.len and !isBoundary(line, j)) j += 1;
    return j;
}

/// Whether `cp` belongs to the character before it: a combining mark, a
/// variation selector, a joiner, a modifier of skin tone, a tag.
fn extendsBefore(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, // combining diacritical marks
        0x0483...0x0489,
        0x0591...0x05BD,
        0x0610...0x061A,
        0x064B...0x065F,
        0x0E31,
        0x0E34...0x0E3A,
        0x0E47...0x0E4E,
        0x1AB0...0x1AFF,
        0x1DC0...0x1DFF,
        0x200C...0x200D, // zero width non-joiner and joiner
        0x20D0...0x20FF, // combining marks for symbols
        0x302A...0x302F,
        0x3099...0x309A,
        0xFE00...0xFE0F, // variation selectors
        0xFE20...0xFE2F, // combining half marks
        0x1F3FB...0x1F3FF, // skin tones
        0xE0020...0xE007F, // tags
        0xE0100...0xE01EF, // variation selectors supplement
        => true,
        else => false,
    };
}

pub fn matchEvent(self: *LabelWidget, e: *Event) bool {
    return dvui.eventMatchSimple(e, self.data());
}

pub fn deinit(self: *LabelWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (self.allocator) |alloc| alloc.free(self.label_str);
    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
}

test {
    @import("std").testing.refAllDecls(@This());
}

/// Checks what `ellipsizeLine` gives for each place of the cut: it fits
/// `max_width`, keeps a prefix and a suffix of `line` on boundaries, and
/// keeps as much as fits, so a character more where it cut would not fit.
fn expectEllipsized(font: dvui.Font, line: []const u8, max_width: f32, mark: []const u8) !void {
    const mark_w = font.textSizeEx(mark, .{}).size.w;
    for ([_]EllipsizeAt{ .end, .middle, .start }) |at| {
        const c = ellipsizeLine(font, line, max_width, mark, at);
        // where there is no room for the mark, the mark is all there is
        try std.testing.expect(c.width() <= @max(max_width, mark_w) + 0.001);
        try std.testing.expectEqual(mark_w, c.ellipsis_w);
        try std.testing.expect(std.mem.startsWith(u8, line, c.head));
        try std.testing.expect(std.mem.endsWith(u8, line, c.tail));
        try std.testing.expect(c.head.len + c.tail.len < line.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(c.head));
        try std.testing.expect(std.unicode.utf8ValidateSlice(c.tail));
        try std.testing.expect(isBoundary(line, c.head.len));
        try std.testing.expect(isBoundary(line, line.len - c.tail.len));
        switch (at) {
            .end => try std.testing.expectEqualStrings("", c.tail),
            .start => try std.testing.expectEqualStrings("", c.head),
            .middle => {},
        }
        if (at != .start) {
            // the head takes the next character where it is the head's to take
            const next = boundaryAfter(line, c.head.len + 1);
            const room = if (at == .end) max_width - mark_w else (max_width - mark_w) / 2;
            if (mark_w < max_width and next < line.len - c.tail.len) {
                try std.testing.expect(font.textSizeEx(line[0..next], .{}).size.w > room);
            }
        }
        if (at != .end) {
            const start = line.len - c.tail.len;
            const prev = boundaryBefore(line, start -| 1, c.head.len);
            if (mark_w < max_width and prev < start) {
                try std.testing.expect(font.textSizeEx(line[prev..], .{}).size.w > max_width - mark_w - c.head_w);
            }
        }
    }
}

test "a line too wide is cut at its end, its middle or its start, and a line that fits is whole" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const font = defaults.fontGet();
    const line = "The quick brown fox jumps over the lazy dog";
    const whole_w = font.textSizeEx(line, .{}).size.w;

    for ([_]EllipsizeAt{ .end, .middle, .start }) |at| {
        const fits = ellipsizeLine(font, line, whole_w, "…", at);
        try std.testing.expectEqualStrings(line, fits.head);
        try std.testing.expectEqualStrings("", fits.tail);
        try std.testing.expectEqual(@as(f32, 0), fits.ellipsis_w);
    }

    try expectEllipsized(font, line, whole_w / 2, "…");
    try expectEllipsized(font, line, whole_w / 3, "...");
    try expectEllipsized(font, line, whole_w - 1, "…");

    const end = ellipsizeLine(font, line, whole_w / 2, "…", .end);
    const middle = ellipsizeLine(font, line, whole_w / 2, "…", .middle);
    const start = ellipsizeLine(font, line, whole_w / 2, "…", .start);
    try std.testing.expect(end.head.len > 0);
    try std.testing.expect(middle.head.len > 0 and middle.tail.len > 0);
    try std.testing.expect(start.tail.len > 0);
}

test "a width too small for one character leaves the mark alone" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const font = defaults.fontGet();
    const line = "WWWW";
    const mark_w = font.textSizeEx("…", .{}).size.w;
    const w_w = font.textSizeEx("W", .{}).size.w;
    for ([_]f32{ mark_w + w_w / 2, mark_w, mark_w / 2, 0 }) |max_width| {
        for ([_]EllipsizeAt{ .end, .middle, .start }) |at| {
            const c = ellipsizeLine(font, line, max_width, "…", at);
            try std.testing.expectEqualStrings("", c.head);
            try std.testing.expectEqualStrings("", c.tail);
            try std.testing.expectEqual(mark_w, c.width());
        }
    }
}

test "a line of characters of several bytes is cut between characters and not inside one drawn as one" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const font = defaults.fontGet();
    const lines = [_][]const u8{
        "Grüße aus Köln, Zürich und Århus: ½ € — “quoted” ∑",
        "日本語のテキストを省略します。中文也一样。",
        // e and a combining acute accent, which is no place to cut
        "e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}",
        // a family of a joiner, and a flag of tags
        "a\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}b\u{1F3F4}\u{E0067}\u{E0062}\u{E007F}c\u{263A}\u{FE0F}d",
    };
    for (lines) |line| {
        const whole_w = font.textSizeEx(line, .{}).size.w;
        var i: f32 = 1;
        while (i < 10) : (i += 1) {
            try expectEllipsized(font, line, whole_w * i / 10, "…");
        }
    }

    // no cut leaves a mark without the character it belongs to
    const accents = lines[2];
    var w: f32 = 0;
    const whole_w = font.textSizeEx(accents, .{}).size.w;
    while (w < whole_w) : (w += 1) {
        for ([_]EllipsizeAt{ .end, .middle, .start }) |at| {
            const c = ellipsizeLine(font, accents, w, "…", at);
            try std.testing.expect(!std.mem.startsWith(u8, c.tail, "\u{301}"));
            try std.testing.expect(c.head.len == 0 or std.mem.endsWith(u8, c.head, "\u{301}"));
        }
    }
}

test "a label says it was cut, and one that may shrink leaves room for what follows it" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Temp = struct {
        var shrink = false;
        var at: EllipsizeAt = .end;
        var cut = false;
        var width: f32 = 120;
        const text = "A title much too long for the room the row gives it";
        fn frame() !dvui.App.Result {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .tag = "row",
                .min_size_content = .width(width),
                .max_size_content = .width(width),
            });
            defer row.deinit();
            dvui.labelNoFmt(@src(), text, .{
                .shrink = shrink,
                .ellipsize_at = at,
                .ellipsis = "…",
                .ellipsized_out = &cut,
            }, .{ .tag = "title", .expand = .horizontal });
            dvui.labelNoFmt(@src(), "after", .{}, .{ .tag = "after" });
            return .ok;
        }
        /// A box placed by the min size of the frame before follows a smaller
        /// one a frame later, which asks for no refresh, so a frame is run first.
        fn layOut() !void {
            _ = try dvui.testing.step(frame);
            try dvui.testing.settle(frame);
        }
    };

    for ([_]EllipsizeAt{ .end, .middle, .start }) |at| {
        Temp.at = at;

        // a text that fits is not cut
        Temp.shrink = true;
        Temp.width = 1000;
        try Temp.layOut();
        try std.testing.expect(!Temp.cut);

        // the row gives the label less than its text, and it is cut
        Temp.width = 120;
        try Temp.layOut();
        try std.testing.expect(Temp.cut);
        const row = (try dvui.testing.tagGet("row")).rect;
        const after = (try dvui.testing.tagGet("after")).rect;
        const title = (try dvui.testing.tagGet("title")).rect;
        try std.testing.expect(after.x + after.w <= row.x + row.w + 0.01);
        try std.testing.expect(title.x + title.w <= after.x + 0.01);
        try std.testing.expect(title.w > 0);

        // without shrink the label keeps the width of its text and pushes what follows out
        Temp.shrink = false;
        try Temp.layOut();
        try std.testing.expect(Temp.cut);
        const pushed = (try dvui.testing.tagGet("after")).rect;
        try std.testing.expect(pushed.x >= row.x + row.w - 0.01);
    }
}
