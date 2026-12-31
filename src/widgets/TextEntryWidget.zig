const builtin = @import("builtin");
const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Rect = dvui.Rect;
const RectScale = dvui.RectScale;
const ScrollInfo = dvui.ScrollInfo;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;
const ScrollAreaWidget = dvui.ScrollAreaWidget;
const TextLayoutWidget = dvui.TextLayoutWidget;
const AccessKit = dvui.AccessKit;

const TextEntryWidget = @This();

/// If min_size_content is not given, use Font.sizeM(defaultMWidth, 1).
/// If multiline is false and max_size_content is not given, use min_size_content.
pub var defaultMWidth: f32 = 14;

pub var defaults: Options = .{
    .name = "TextEntry",
    .role = .text_input, // can change to multiline in init
    .margin = Rect.all(4),
    .corners = .default,
    .border = Rect.all(1),
    .padding = Rect.all(6),
    .background = true,
    .style = .content,
    // min_size_content calculated in init()
};

const realloc_bin_size = 100;

pub const SyntaxHighlight = dvui.SyntaxHighlight;

pub const InitOptions = struct {
    pub const TextOption = union(enum) {
        /// Use this slice of bytes, cannot add more.
        buffer: []u8,

        /// Use and grow with realloc and shrink with resize as needed.
        buffer_dynamic: struct {
            backing: *[]u8,
            allocator: std.mem.Allocator,
            limit: usize = 10_000,
        },

        /// Use std.ArrayList(u8).  The limit is content bytes, the
        /// arraylist might allocate more capacity.
        array_list: struct {
            backing: *std.ArrayList(u8),
            allocator: std.mem.Allocator,
            limit: usize = 10_000,
        },

        /// Use internal buffer up to limit.
        /// - use getText() to get contents.
        internal: struct {
            limit: usize = 10_000,
        },
    };

    /// Where to store the text.  Use `textGet` to get the contents.
    text: TextOption = .{ .internal = .{} },

    /// Set the text on the first frame to this.  Cursor is kept at the start.
    text_initial: ?[]const u8 = null,
    tree_sitter: ?dvui.TreeSitter = null,
    /// Faded text shown when the textEntry is empty
    placeholder: ?[]const u8 = null,

    /// If true, assume text (and text height) is the same (excepting edits we
    /// do internally) as we saw last frame and only process what is needed for
    /// visibility (and copy).
    cache_layout: bool = false,

    break_lines: bool = false,
    kerning: ?bool = null,
    scroll_vertical: ?bool = null, // default is value of multiline
    scroll_vertical_bar: ?ScrollInfo.ScrollBarMode = null, // default .auto
    scroll_horizontal: ?bool = null, // default false if break_lines, true otherwise
    scroll_horizontal_bar: ?ScrollInfo.ScrollBarMode = null, // default .auto if multiline, .hide if not

    // must be a single utf8 character
    password_char: ?[]const u8 = null,
    multiline: bool = false,

    /// If true and not `multiline`, a press of Enter sets `enter_pressed` and
    /// is left unhandled, so that what holds the entry acts on it too, as a
    /// dialog presses its default button (see `FloatingWindowWidget.keyUnhandled`).
    pass_enter: bool = false,

    /// Keys the entry leaves unhandled, in each action, with any modifier,
    /// for what holds it to act on, as a list of completions under the caret
    /// takes Up, Down, Enter and Tab while it is shown.  The entry neither
    /// moves the cursor, scrolls nor types for them.  A key that types text
    /// still sends its text event, which the entry takes.
    pass_keys: []const dvui.enums.Key = &.{},

    /// Ranges of the text drawn with a style of their own or as a box, which
    /// the program owns and the entry keeps in step with the text: each edit
    /// moves the ranges after it, and one within a range of style grows or
    /// shrinks it.  Text typed at either end of a range is outside it.  A
    /// range whose text is deleted whole is left empty, at the place of the
    /// edit, and an undo that brings the text back leaves it empty.  The
    /// ranges are sorted by `start` and don't overlap.  They are drawn by
    /// `draw` and `drawText`, unless the entry has a `password_char` or a
    /// `tree_sitter`.  Marks given with `text_initial` are of that text.  See
    /// `Mark`.
    marks: []Mark = &.{},

    /// Where the changes made in the entry are kept, to be undone and redone
    /// by the keybinds "undo" and "redo" and by `undo` and `redo`.
    undo: Undo = .{ .internal = .{} },

    /// Whether the text can't be changed now: drawn grayed, as a grayed
    /// button is, its fill the button's and its text blended into it, it
    /// takes no event, so neither a key, a click, a selection nor the focus by
    /// Tab, gives up the focus it had, draws no caret and no selection, so
    /// copies nothing, does no `undo`, `redo` or `paste`, and is told to
    /// AccessKit as disabled.  The program still sets its text.  A
    /// `suggestion` of it opens no list, and its button is grayed too.
    disabled: bool = false,

    pub const Undo = union(enum) {
        /// Keep no history: the keybinds "undo" and "redo" are left
        /// unhandled, for what holds the entry.
        none,
        /// A history the entry keeps for as long as it is shown.
        internal: TextEditHistory.Options,
        /// A history the program keeps, as for an entry that shows one text
        /// and then another and keeps the history of each.
        history: *TextEditHistory,
    };
};

pub const TextEditHistory = dvui.TextEditHistory;

/// A range of the entry's text, `text[start..end]`, drawn with a style of its
/// own or as a box.  See `InitOptions.marks`.
pub const Mark = struct {
    start: usize,
    end: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        /// The text of the range drawn with these options over the entry's,
        /// as a color of its own or a font with an underline.
        style: Options,

        /// The text of the range drawn as one box of the layout, which the
        /// cursor passes whole and an edit changes whole: a key that deletes
        /// next to it deletes all of it, text typed with the cursor within it
        /// goes after it, and a selection that ends within it holds all of
        /// it.  An edit that changes a part of it all the same, as a filter
        /// may, leaves the range empty and its text plain.  `drawText`
        /// returns the box, for the program to draw a widget in it.  See
        /// `TextLayoutWidget.addBox`.
        box: Box,
    };

    pub const Box = struct {
        size: Size,
        block: bool = false,
        mouse: TextLayoutWidget.AddBoxOptions.Mouse = .widget,
    };

    /// True if the range holds no text.
    pub fn empty(self: Mark) bool {
        return self.start >= self.end;
    }

    /// Moves the range for an edit that replaced `start..end` of the text
    /// with `added` bytes.
    fn edit(self: *Mark, start: usize, end: usize, added: usize) void {
        self.* = self.moved(start, end, added);
    }

    /// The range as an edit that replaced `start..end` of the text with
    /// `added` bytes leaves it.
    fn moved(self: Mark, start: usize, end: usize, added: usize) Mark {
        var m = self;
        // an edit after the range, or at its end, leaves it
        if (start >= m.end) return m;
        // an edit before the range, or at its start, moves it
        if (end <= m.start) {
            m.start = m.start - (end - start) + added;
            m.end = m.end - (end - start) + added;
            return m;
        }
        // a box edited in part, and any range edited whole, is left empty
        const whole = start <= m.start and end >= m.end;
        if (whole or m.kind == .box) {
            m.start = @min(m.start, start);
            m.end = m.start;
            return m;
        }
        const new_start = if (m.start <= start) m.start else start + added;
        const new_end = if (m.end >= end) m.end - (end - start) + added else start + added;
        m.start = new_start;
        m.end = @max(new_start, new_end);
        return m;
    }
};

/// A box of `InitOptions.marks` that `drawText` laid out.
pub const MarkBox = struct {
    /// The index of the mark in `InitOptions.marks`, as an `id_extra` for
    /// the widget drawn in the box.
    index: usize,
    box: TextLayoutWidget.Box,
};

/// The text an input method composes, `start..end` of the entry's text, if
/// `active`.
const Composition = struct {
    active: bool = false,
    start: usize = 0,
    end: usize = 0,

    /// Moves the text composed as `Mark.moved` moves a range of style.
    fn edit(self: *Composition, start: usize, end: usize, added: usize) void {
        if (!self.active) return;
        const m: Mark = .{ .start = self.start, .end = self.end, .kind = .{ .style = .{} } };
        const moved = m.moved(start, end, added);
        self.start = moved.start;
        self.end = moved.end;
    }
};

wd: WidgetData,
prevClip: Rect.Physical = undefined,
scroll: ScrollAreaWidget = undefined,
scrollClip: Rect.Physical = undefined,
textLayout: TextLayoutWidget = undefined,
textClip: Rect.Physical = undefined,
padding: Rect,

init_opts: InitOptions,
text: []u8,
len: usize,
enter_pressed: bool = false, // not valid if multiline
/// Whether `drawCursor` drew the caret this frame.
caret_shown: bool = false,
text_changed: bool = false,

// see textChanged()
text_changed_start: usize = std.math.maxInt(usize),
text_changed_end: usize = 0, // index of bytes before edits (so matches previous frame)
text_changed_added: i64 = 0, // bytes added
edited_outside_last_frame: *bool = undefined,

/// The history of the changes, null for `InitOptions.Undo.none`.
history: ?*TextEditHistory = null,
/// While true, changes are not told to `history`, as when it is itself undone.
history_paused: bool = false,
/// The selection before the change told next, where it isn't the selection
/// as it stands, as `textReplace` selects all first.
history_sel_before: ?TextEditHistory.Selection = null,
/// Set by `paste` until the text pasted arrives, which is a step of its own.
paste_pending: *bool = undefined,
// true if the primary selection is pasted in the next frame, once a middle
// click moved the cursor to its place
primary_paste_pending: *bool = undefined,
/// The text an input method composes, from frame to frame.
composition: *Composition = undefined,

/// Where `drawText` is in the text: whether it started, the byte it fed the
/// layout up to, the first mark it has not passed, and whether it is done.
draw_started: bool = false,
draw_pos: usize = 0,
draw_mark: usize = 0,
draw_done: bool = false,

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *TextEntryWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    var scroll_init_opts = ScrollAreaWidget.InitOpts{
        .vertical = if (init_opts.scroll_vertical orelse init_opts.multiline) .auto else .none,
        .vertical_bar = init_opts.scroll_vertical_bar orelse .auto,
        .horizontal = if (init_opts.scroll_horizontal orelse !init_opts.break_lines) .auto else .none,
        .horizontal_bar = init_opts.scroll_horizontal_bar orelse (if (init_opts.multiline) .auto else .hide),
    };

    var options = defaults.min_sizeM(defaultMWidth, 1);

    if (init_opts.password_char != null) {
        options.role = .password_input;
    } else if (init_opts.multiline) {
        options.role = .multiline_text_input;
    }

    options = options.override(opts);
    if (init_opts.disabled) options = grayed(options);

    // padding is interpreted as the padding for the TextLayoutWidget, but
    // we also need to add it to content size because TextLayoutWidget is
    // inside the scroll area
    const padding = options.paddingGet();
    options.padding = null;
    options.min_size_content.?.w += padding.x + padding.w;
    options.min_size_content.?.h += padding.y + padding.h;
    if (options.max_size_content != null) {
        options.max_size_content.?.w += padding.x + padding.w;
        options.max_size_content.?.h += padding.y + padding.h;
    }

    const wd = WidgetData.init(src, .{}, options);
    scroll_init_opts.focus_id = wd.id;

    var text: []u8 = undefined;
    var find_zero = true;
    var len_utf8_boundary: usize = undefined;
    switch (init_opts.text) {
        .buffer => |b| text = b,
        .buffer_dynamic => |b| text = b.backing.*,
        .internal => text = dvui.dataGetSliceDefault(null, wd.id, "_buffer", []u8, &.{}),
        .array_list => |al| {
            find_zero = false;
            text = al.backing.items.ptr[0..@min(al.limit, al.backing.capacity)];
            len_utf8_boundary = dvui.findUtf8Start(text, al.backing.items.len);
        },
    }

    if (find_zero) {
        const len_byte = std.mem.findScalar(u8, text, 0) orelse text.len;
        len_utf8_boundary = dvui.findUtf8Start(text[0..len_byte], len_byte);
    }

    self.* = .{
        .wd = wd,
        .padding = padding,
        .init_opts = init_opts,
        .text = text,
        .len = len_utf8_boundary,

        // SAFETY: The following fields are set bellow
        .prevClip = undefined,
        .scroll = undefined,
        .scrollClip = undefined,
        .textLayout = undefined,
        .textClip = undefined,
    };

    self.data().register();

    self.paste_pending = dvui.dataGetPtrDefault(null, self.data().id, "_paste_pending", bool, false);
    self.primary_paste_pending = dvui.dataGetPtrDefault(null, self.data().id, "_primary_paste_pending", bool, false);
    self.composition = dvui.dataGetPtrDefault(null, self.data().id, "_composition", Composition, .{});
    // a text the program changed or shortened ends the composition
    if (self.composition.end > self.len) self.composition.* = .{};
    self.history = switch (init_opts.undo) {
        .none => null,
        .history => |h| h,
        .internal => |o| internalHistory(self.data().id, o),
    };
    // a text the program changed since the last frame leaves no history to undo
    if (self.history) |h| h.check(self.text[0..self.len]);

    if (init_opts.disabled) {
        if (self.data().id == dvui.focusedWidgetId()) dvui.focusWidget(null, null, null);
    } else {
        dvui.tabIndexSet(self.data().id, self.data().options.tab_index, self.data().rectScale().r);
    }

    dvui.parentSet(self.widget());

    self.data().borderAndBackground(.{});

    self.prevClip = dvui.clip(self.data().borderRectScale().r);
    const borderClip = dvui.clipGet();

    // We do this dance with last_focused_id_this_frame so scroll will process
    // key events we skip (like page up/down). Normally it would not (text
    // entry is not a child of scroll). So with this we make scroll think that
    // text entry ran as a child.
    const focused = (self.data().id == dvui.lastFocusedIdInFrame());
    if (focused) dvui.currentWindow().last_focused_id_this_frame = .zero;

    // scrollbars process mouse events here
    self.scroll.init(@src(), scroll_init_opts, self.data().options.strip().override(.{ .role = .none, .expand = .both }));

    if (focused) dvui.currentWindow().last_focused_id_this_frame = self.data().id;

    self.scrollClip = dvui.clipGet();

    self.edited_outside_last_frame = dvui.dataGetPtrDefault(null, self.data().id, "_edited_outside", bool, false);
    if (self.init_opts.cache_layout and self.edited_outside_last_frame.*) {
        dvui.log.debug("TextEntryWidget forcing cache_layout false due to text being edited after drawing last frame", .{});
        self.init_opts.cache_layout = false;
        self.edited_outside_last_frame.* = false;
        self.text_changed = true; // trigger tree_sitter full reparse
    }

    self.textLayout.init(@src(), .{
        .break_lines = self.init_opts.break_lines,
        .kerning = self.init_opts.kerning,
        .touch_edit_just_focused = false,
        .cache_layout = self.init_opts.cache_layout,
        .focused = self.data().id == dvui.focusedWidgetId(),
        .show_touch_draggables = (self.len > 0),
        // the layout of a password holds the password characters, and the
        // password is never put on the primary selection
        .primary_selection = if (self.init_opts.password_char == null) .owner else .none,
    }, self.data().options.strip().override(.{
        .role = .none,
        .expand = .both,
        .padding = self.padding,
    }));

    // if textLayout forced cache_layout to false, we need to honor that
    self.init_opts.cache_layout = self.textLayout.cache_layout;

    self.textClip = dvui.clipGet();

    if (self.textLayout.touchEditing()) |floating_widget| {
        defer floating_widget.deinit();

        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .corners = dvui.ButtonWidget.defaults.cornersGet(),
            .background = true,
            .border = dvui.Rect.all(1),
        });
        defer hbox.deinit();

        if (dvui.buttonIcon(@src(), "paste", dvui.entypo.clipboard, .{}, .{}, .{
            .min_size_content = .{ .h = 20 },
            .margin = Rect.all(2),
        })) {
            self.paste();
        }

        if (dvui.buttonIcon(@src(), "select all", dvui.entypo.swap, .{}, .{}, .{
            .min_size_content = .{ .h = 20 },
            .margin = Rect.all(2),
        })) {
            self.textLayout.selection.selectAll();
        }

        if (dvui.buttonIcon(@src(), "cut", dvui.entypo.scissors, .{}, .{}, .{
            .min_size_content = .{ .h = 20 },
            .margin = Rect.all(2),
        })) {
            self.cut();
        }

        if (dvui.buttonIcon(@src(), "copy", dvui.entypo.copy, .{}, .{}, .{
            .min_size_content = .{ .h = 20 },
            .margin = Rect.all(2),
        })) {
            self.copy();
        }
    }

    // don't call textLayout.processEvents here, we forward events inside our own processEvents

    if (dvui.firstFrame(self.data().id)) {
        if (init_opts.text_initial) |ti| {
            // the marks are of the text set
            self.init_opts.marks = &.{};
            defer self.init_opts.marks = init_opts.marks;
            self.textSet(ti, false);
            self.textLayout.selection.moveCursor(0, false); // keep from scrolling to the bottom
        }
    }

    // textLayout is maintaining the selection for us, but if the text
    // changed, we need to update the selection to be valid before we
    // process any events
    var sel = self.textLayout.selection;
    sel.start = dvui.findUtf8Start(self.text[0..self.len], sel.start);
    sel.cursor = dvui.findUtf8Start(self.text[0..self.len], sel.cursor);
    sel.end = dvui.findUtf8Start(self.text[0..self.len], sel.end);
    // a disabled entry shows no selection
    if (init_opts.disabled) sel.moveCursor(sel.cursor, false);

    // textLayout clips to its content, but we need to get events out to our border
    dvui.clipSet(borderClip);
    if (self.data().accesskit_node()) |ak_node| {
        if (init_opts.disabled) {
            AccessKit.nodeSetDisabled(ak_node);
        } else {
            AccessKit.nodeAddAction(ak_node, AccessKit.Action.focus);
            AccessKit.nodeAddAction(ak_node, AccessKit.Action.set_value);
            AccessKit.nodeAddAction(ak_node, AccessKit.Action.set_text_selection);
            AccessKit.nodeAddAction(ak_node, AccessKit.Action.replace_selected_text);
            AccessKit.nodeAddAction(ak_node, AccessKit.Action.scroll_into_view); // AK TODO - not yet implemented
        }
        AccessKit.nodeSetClipsChildren(ak_node); // AK TODO: Check this is correct?

        if (self.data().options.role != .password_input) {
            const str = self.text[0..self.len];
            AccessKit.nodeSetValueWithLength(ak_node, str.ptr, str.len);
        }
    }
}

pub fn matchEvent(self: *TextEntryWidget, e: *Event) bool {
    // textLayout could be passively listening to events in matchEvent, so
    // don't short circuit
    const match1 = dvui.eventMatchSimple(e, self.data());
    const match2 = self.scroll.scroll.?.matchEvent(e);
    const match3 = self.textLayout.matchEvent(e);
    return match1 or match2 or match3;
}

/// `opts` drawn as a grayed button is: its fill the button's, and its text
/// blended into that fill.
fn grayed(opts: Options) Options {
    var gray = opts;
    gray.color_fill = (Options{ .style = .control, .theme = opts.theme }).color(.fill);
    gray.color_text = .{ .color = dvui.Color.average(opts.color(.text).toColor(), gray.color(.fill).toColor()) };
    return gray;
}

pub fn processEvents(self: *TextEntryWidget) void {
    if (self.init_opts.disabled) return;
    if (self.primary_paste_pending.*) {
        self.primary_paste_pending.* = false;
        self.pastePrimary();
    }
    const evts = dvui.events();
    for (evts) |*e| {
        if (!self.matchEvent(e))
            continue;

        self.processEvent(e);
    }
}

/// Draws the text, with each box of `InitOptions.marks` empty but for the
/// selection's fill.  To draw a widget in each box, call `drawBeforeText`,
/// `drawText` until it returns null, and `drawAfterText` instead.
pub fn draw(self: *TextEntryWidget) void {
    self.drawBeforeText();
    while (self.drawText()) |_| {}
    self.drawAfterText();
}

/// Feeds the text to the layout up to the next box of `InitOptions.marks`,
/// lays the box out, and returns it, for the program to draw a widget in it
/// before it calls `drawText` again; the layout is the parent and the clip is
/// the layout's.  Returns null once all the text is laid out, after which
/// `drawAfterText` is called.  A box the layout skips, as `cache_layout` does
/// to one outside the text shown, is not returned.
pub fn drawText(self: *TextEntryWidget) ?MarkBox {
    if (self.draw_done) return null;
    if (!self.draw_started) {
        self.draw_started = true;
        if (self.drawTextWhole()) {
            self.draw_done = true;
            return null;
        }
    }

    const base = self.data().options.strip();
    const marks = self.init_opts.marks;
    const comp = self.composition.*;
    while (self.draw_pos < self.len) {
        const pos = self.draw_pos;
        // the first mark that holds text at or after pos
        while (self.draw_mark < marks.len) : (self.draw_mark += 1) {
            const m = marks[self.draw_mark];
            if (!m.empty() and m.end > pos) break;
        }
        var piece_end = self.len;
        var opts = base;
        if (self.draw_mark < marks.len) {
            const m = marks[self.draw_mark];
            if (m.start <= pos) {
                switch (m.kind) {
                    .box => |b| if (m.start == pos and m.end <= self.len) {
                        self.draw_pos = m.end;
                        const index = self.draw_mark;
                        self.draw_mark += 1;
                        const laid = self.textLayout.addBox(.{
                            .text = self.text[m.start..m.end],
                            .size = b.size,
                            .block = b.block,
                            .mouse = b.mouse,
                        });
                        if (laid) |box| return .{ .index = index, .box = box };
                        continue;
                    },
                    .style => |s| opts = base.override(s),
                }
                piece_end = @min(piece_end, m.end);
            } else {
                piece_end = @min(piece_end, m.start);
            }
        }
        if (comp.active and comp.start < comp.end) {
            if (comp.start <= pos and pos < comp.end) {
                opts.font = opts.fontGet().withUnderline(.{});
                piece_end = @min(piece_end, comp.end);
            } else if (comp.start > pos) {
                piece_end = @min(piece_end, comp.start);
            }
        }
        self.textLayout.addText(self.text[pos..piece_end], opts);
        self.draw_pos = piece_end;
    }

    self.textLayout.addTextDone(base);
    self.draw_done = true;
    return null;
}

/// Feeds the text to the layout whole where it has no marks of its own to
/// draw: an empty entry's placeholder, a password and a text that is
/// highlighted by `tree_sitter`.  Returns true if it fed all of it and called
/// `addTextDone`.
fn drawTextWhole(self: *TextEntryWidget) bool {
    if (self.len == 0) {
        if (self.init_opts.placeholder) |placeholder| {
            if (self.data().accesskit_node()) |ak_node| {
                AccessKit.nodeSetPlaceholderWithLength(ak_node, placeholder.ptr, placeholder.len);

                // Create an empty text run for the empty text entry.
                dvui.currentWindow().accesskit.text_run_parent = self.data().id;
                self.textLayout.textRunCreateEmpty(self.data().id, true);
                // prevent textLayout from making a text run for the placeholder text
                dvui.currentWindow().accesskit.text_run_parent = null;
            }
            self.textLayout.addText(placeholder, .{ .color_text = self.textLayout.data().options.color(.text).opacity(0.65) });
        }
    }

    if (dvui.accesskit_enabled) {
        // parent text runs to us
        dvui.currentWindow().accesskit.text_run_parent = self.data().id;
    }

    if (self.init_opts.password_char) |pc| {
        {
            // adjust selection for obfuscation
            var count: usize = 0;
            var bytes: usize = 0;
            var sel = self.textLayout.selection;
            var sstart: ?usize = null;
            var scursor: ?usize = null;
            var send: ?usize = null;
            var utf8it = (std.unicode.Utf8View.initUnchecked(self.text[0..self.len])).iterator();
            while (utf8it.nextCodepoint()) |codepoint| {
                if (sstart == null and sel.start == bytes) sstart = count * pc.len;
                if (scursor == null and sel.cursor == bytes) scursor = count * pc.len;
                if (send == null and sel.end == bytes) send = count * pc.len;
                count += 1;
                bytes += std.unicode.utf8CodepointSequenceLength(codepoint) catch unreachable;
            } else {
                if (sstart == null and sel.start >= bytes) sstart = count * pc.len;
                if (scursor == null and sel.cursor >= bytes) scursor = count * pc.len;
                if (send == null and sel.end >= bytes) send = count * pc.len;
            }
            sel.start = sstart.?;
            sel.cursor = scursor.?;
            sel.end = send.?;
            const password_str: ?[]u8 = dvui.currentWindow().lifo().alloc(u8, count * pc.len) catch null;
            if (password_str) |pstr| {
                defer dvui.currentWindow().lifo().free(pstr);
                for (0..count) |i| {
                    for (0..pc.len) |pci| {
                        pstr[i * pc.len + pci] = pc[pci];
                    }
                }
                self.textLayout.addText(pstr, self.data().options.strip());
            } else {
                dvui.log.warn("Could not allocate password_str, falling back to one single password_str", .{});
                self.textLayout.addText(pc, self.data().options.strip());
            }
        }

        self.textLayout.addTextDone(self.data().options.strip());

        {
            // reset selection
            var count: usize = 0;
            var bytes: usize = 0;
            var sel = self.textLayout.selection;
            var sstart: ?usize = null;
            var scursor: ?usize = null;
            var send: ?usize = null;
            // NOTE: We assume that all text in the area it valid utf8, loop with exit early on invalid utf8
            var utf8it = (std.unicode.Utf8View.initUnchecked(self.text[0..self.len])).iterator();
            while (utf8it.nextCodepoint()) |codepoint| {
                if (sstart == null and sel.start == count * pc.len) sstart = bytes;
                if (scursor == null and sel.cursor == count * pc.len) scursor = bytes;
                if (send == null and sel.end == count * pc.len) send = bytes;
                count += 1;
                bytes += std.unicode.utf8CodepointSequenceLength(codepoint) catch unreachable;
            } else {
                if (sstart == null and sel.start >= count * pc.len) sstart = bytes;
                if (scursor == null and sel.cursor >= count * pc.len) scursor = bytes;
                if (send == null and sel.end >= count * pc.len) send = bytes;
            }
            sel.start = sstart.?;
            sel.cursor = scursor.?;
            sel.end = send.?;
        }

        return true;
    }

    // syntax highlighting
    if (dvui.useTreeSitter) {
        if (self.init_opts.tree_sitter) |ts| {
            // parse is lazy
            var iter = ts.parse(self.data().id, "parser", self.text[0..self.len]);
            defer iter.deinit();

            iter.debug = ts.log_captures;

            // reparse if needed
            if (self.text_changed and !dvui.firstFrame(self.data().id)) {
                var edit: ?dvui.c.TSInputEdit = null;
                if (self.init_opts.cache_layout) {
                    edit = @as(dvui.c.TSInputEdit, undefined);
                    edit.?.start_byte = @intCast(self.text_changed_start);
                    edit.?.old_end_byte = @intCast(self.text_changed_end);
                    edit.?.new_end_byte = @intCast(@as(i64, @intCast(self.text_changed_end)) + self.text_changed_added);

                    edit.?.start_point = .{ .row = 0, .column = 0 };
                    edit.?.old_end_point = .{ .row = 0, .column = 0 };
                    edit.?.new_end_point = .{ .row = 0, .column = 0 };
                }

                iter.reparse(edit);
            }

            const normal_opts = self.data().options.strip();
            outer: while (true) {
                const cln = self.textLayout.cacheLayoutNext();
                iter.setByteRange(cln.start, cln.end);
                while (iter.next()) |h| {
                    self.textLayout.addText(h.text, h.opts orelse normal_opts);
                    if (self.textLayout.bytes_seen >= cln.end) continue :outer;
                } else {
                    break :outer;
                }
            }

            self.textLayout.addTextDone(normal_opts);
            return true;
        }
    }

    return false;
}

pub fn drawBeforeText(self: *TextEntryWidget) void {
    const focused = !self.init_opts.disabled and self.data().id == dvui.focusedWidgetId();

    if (focused) {
        dvui.wantTextInput(self.data().borderRectScale().r.toNatural());
    }

    // set clip back to what textLayout had, so we don't draw over the scrollbars
    dvui.clipSet(self.textClip);

    if (self.init_opts.cache_layout) {
        self.textLayout.cacheLayoutEdit(
            self.text_changed_start,
            self.text_changed_end,
            self.text_changed_added,
        );
    }
}

pub fn drawAfterText(self: *TextEntryWidget) void {
    const focused = !self.init_opts.disabled and self.data().id == dvui.focusedWidgetId();
    if (focused) {
        self.drawCursor();
        // an input method places its window by the caret, which drawBeforeText
        // didn't know yet
        if (self.caretRect()) |r| {
            const shown = r.intersect(self.data().borderRectScale().r.toNatural());
            if (!shown.empty()) dvui.wantTextInput(shown);
        }
    }

    dvui.clipSet(self.prevClip);

    if (focused) {
        self.data().focusBorderAlways();
    }
}

/// Returns the caret's rect on the screen, in natural pixels, as the text was
/// laid out this frame, also while the caret blinks off and while the entry
/// has no focus, for a window to be placed beside it, as a list of
/// completions under the caret is.  It is outside the entry where the caret
/// is scrolled out of view.  Returns null before the text is laid out, so
/// before `draw` or `drawText` is done.
pub fn caretRect(self: *TextEntryWidget) ?Rect.Natural {
    if (!self.textLayout.add_text_done) return null;
    const caret = dvui.themeGet().caret;
    var r = self.textLayout.cursor_rect.plus(.{ .x = -caret.width / 2 });
    r.w = caret.width;
    return self.textLayout.screenRectScale(r).r.toNatural();
}

/// Returns the text an input method composes, as a range of the text, which
/// is drawn underlined, or null if there is none.  It is in the text, which
/// the program may leave unread until the input method commits it.
pub fn composing(self: *const TextEntryWidget) ?TextLayoutWidget.Region {
    const c = self.composition.*;
    if (!c.active) return null;
    return .{ .start = c.start, .end = c.end };
}

/// A change of the caret this much before its time is taken as due, since the
/// loop of a backend may wake a little early for the timer it was given.
const caret_blink_slack_ns = 5 * std.time.ns_per_ms;

/// Whether the caret is shown this frame, by `Window.caret_blink`: shown at
/// once as the entry takes the focus and at each key, text or press of a
/// pointer, and blinking from then.  Asks for a frame at its next change, by a
/// timer, and for none between.  In a window without the system's focus it is
/// hidden and asks for none, and it is shown at once as the window gains it.
pub fn caretShown(self: *TextEntryWidget) bool {
    const cw = dvui.currentWindow();
    const id = self.data().id;
    if (!cw.hasSystemFocus()) {
        dvui.dataRemove(null, id, "_caret_since");
        return false;
    }
    const blink = cw.caret_blink orelse return true;
    const now = cw.frame_time_ns;
    var input = false;
    for (dvui.events()) |*e| switch (e.evt) {
        .key => |k| input = input or k.action != .up,
        .text => input = true,
        .mouse => |m| input = input or m.action == .press,
        else => {},
    };
    const since = if (input) null else dvui.dataGet(null, id, "_caret_since", i128);
    const from = since orelse now;
    dvui.dataSet(null, id, "_caret_since", from);
    const state = blink.at(now - from + caret_blink_slack_ns);
    if (state.next_ns) |next| {
        const micros = std.math.divCeil(i128, next, std.time.ns_per_us) catch unreachable;
        dvui.timer(id.update("_caret"), @intCast(std.math.clamp(micros, 1, std.math.maxInt(i32))));
    }
    return state.shown;
}

pub fn drawCursor(self: *TextEntryWidget) void {
    var sel = self.textLayout.selectionGet(self.len);
    self.caret_shown = sel.empty() and self.caretShown();
    if (self.caret_shown) {
        // the cursor can be slightly outside the textLayout clip
        dvui.clipSet(self.scrollClip);

        const caret = dvui.themeGet().caret;
        var crect = self.textLayout.cursor_rect.plus(.{ .x = -caret.width / 2 });
        crect.w = caret.width;
        const color: dvui.ColorOrGradient = switch (caret.color) {
            .focus => .{ .color = dvui.themeGet().focus },
            .text => self.data().options.color(.text),
            .color => |c| .{ .color = c },
        };
        self.textLayout.screenRectScale(crect).r.fill(.{}, .{ .color = color, .fade = 1.0 });
    }
}

pub fn widget(self: *TextEntryWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *TextEntryWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *TextEntryWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    _ = id;
    return dvui.placeIn(self.data().contentRect().justSize(), min_size, e, g);
}

pub fn screenRectScale(self: *TextEntryWidget, rect: Rect) RectScale {
    return self.data().contentRectScale().rectToRectScale(rect);
}

pub fn minSizeForChild(self: *TextEntryWidget, s: Size) void {
    self.data().minSizeMax(self.data().options.padSize(s));
}

/// Tells the entry that `start..end` of the text is about to be removed, for
/// `cache_layout` and to move `InitOptions.marks`.  A program that edits the
/// text's buffer itself calls it, or `textChangedAdded`, for each edit.
pub fn textChangedRemoved(self: *TextEntryWidget, start: usize, end: usize) void {
    self.marksEdit(start, end, 0);
    self.textChanged(start, end, @as(i64, @intCast(start)) - @as(i64, @intCast(end)));
}

/// Tells the entry that `added` bytes are inserted at `pos` of the text, as
/// `textChangedRemoved` does for a removal.  Inserting text is at a single
/// point in the previous frame's indexing.
pub fn textChangedAdded(self: *TextEntryWidget, pos: usize, added: usize) void {
    self.marksEdit(pos, pos, added);
    self.textChanged(pos, pos, @intCast(added));
}

/// Moves `InitOptions.marks` and the text composed for an edit that
/// replaces `start..end` of the text with `added` bytes.
fn marksEdit(self: *TextEntryWidget, start: usize, end: usize, added: usize) void {
    for (self.init_opts.marks) |*m| m.edit(start, end, added);
    self.composition.edit(start, end, added);
}

/// Widens a selection that ends within a box of `InitOptions.marks` to hold
/// all of it, and moves a cursor within one after it, so an edit changes a
/// box whole.
fn selectionSnap(self: *TextEntryWidget) void {
    const sel = self.textLayout.selectionGet(self.len);
    for (self.init_opts.marks) |m| {
        if (m.kind != .box or m.empty()) continue;
        if (sel.empty()) {
            if (sel.cursor > m.start and sel.cursor < m.end) sel.moveCursor(m.end, false);
            continue;
        }
        if (sel.start > m.start and sel.start < m.end) {
            if (sel.cursor == sel.start) sel.cursor = m.start;
            sel.start = m.start;
        }
        if (sel.end > m.start and sel.end < m.end) {
            if (sel.cursor == sel.end) sel.cursor = m.end;
            sel.end = m.end;
        }
    }
}

/// Selects the box of `InitOptions.marks` just before the cursor, or after it
/// if `after`, so that a key that deletes next to a box deletes all of it.
/// Does nothing if the selection is not empty or no box is there.
fn selectBoxBeside(self: *TextEntryWidget, after: bool) void {
    const sel = self.textLayout.selectionGet(self.len);
    if (!sel.empty()) return;
    for (self.init_opts.marks) |m| {
        if (m.kind != .box or m.empty()) continue;
        if (after and m.start == sel.cursor) {
            sel.end = m.end;
            return;
        }
        if (!after and m.end == sel.cursor) {
            sel.start = m.start;
            return;
        }
    }
}

// Only needed when cache_layout is true.  We are maintaining an interval of
// bytes from last frame plus a total number added (might be negative) in that
// interval.  This is sent to textLayout so it will process at least this
// interval (plus whatever is visible).
pub fn textChanged(self: *TextEntryWidget, start: usize, end: usize, added: i64) void {
    self.text_changed = true;
    if (end > self.text_changed_start) {
        // end is in current bytes, so we update it to previous frame's indexing
        var end_old: usize = undefined;
        if (self.text_changed_added >= 0) {
            end_old = end - @as(usize, @intCast(self.text_changed_added));
        } else {
            end_old = end + @as(usize, @intCast(-self.text_changed_added));
        }
        // This assumes that the current update happens after (in bytes) all
        // previous updates.  This is not exact, but will always give an
        // interval that includes all the updates.
        self.text_changed_end = @max(self.text_changed_end, end_old);
    } else {
        // before previous updates then indexing is the same
        self.text_changed_end = @max(self.text_changed_end, end);
    }

    // if we are before the previous updates then the indexing is the same
    self.text_changed_start = @min(self.text_changed_start, start);
    self.text_changed_added += added;

    if (self.textLayout.add_text_done) {
        self.edited_outside_last_frame.* = true;
    }

    //std.debug.print("textChanged {d} {d} {d}\n", .{ self.text_changed_start, self.text_changed_end, self.text_changed_added });
}

/// Return text as a slice to the backing storage.  The returned slice is
/// valid after `deinit`, and is only invalidated by events or functions that
/// change the text (like `textSet` or `paste`).
pub fn textGet(self: *const TextEntryWidget) []u8 {
    return self.text[0..self.len];
}

/// Deprecated in favor of `textGet`.
pub fn getText(self: *const TextEntryWidget) []u8 {
    return self.textGet();
}

/// Set the text anew, dropping the history of its changes.
pub fn textSet(self: *TextEntryWidget, text: []const u8, selected: bool) void {
    self.textLayout.selection.selectAll();
    self.history_paused = true;
    self.textTyped(text, selected);
    self.history_paused = false;
    if (self.history) |h| h.clear();

    // setting the text programatically should not scroll
    self.textLayout.scroll_to_cursor_next_frame = false;
}

/// Set the text as one step that can be undone, which brings back the text
/// and the selection before it.
pub fn textReplace(self: *TextEntryWidget, text: []const u8, selected: bool) void {
    self.history_sel_before = historySelection(self.textLayout.selectionGet(self.len).*);
    self.textLayout.selection.selectAll();
    self.textInsert(text, selected, .other);
    self.history_sel_before = null;
    if (self.history) |h| h.seal();

    // setting the text programatically should not scroll
    self.textLayout.scroll_to_cursor_next_frame = false;
}

/// Insert `new` at the cursor, replacing the selection, as typed: one
/// character joins a run of typing in the history, more are a step.
pub fn textTyped(self: *TextEntryWidget, new: []const u8, selected: bool) void {
    self.textInsert(new, selected, typedKind(new));
}

fn typedKind(new: []const u8) TextEditHistory.Kind {
    if (new.len == 0) return .other;
    const n = std.unicode.utf8ByteSequenceLength(new[0]) catch return .other;
    return if (n == new.len) .typing else .other;
}

/// Insert `new` like `textTyped`, told to the history as `kind`.
fn textInsert(self: *TextEntryWidget, text: []const u8, selected: bool, kind: TextEditHistory.Kind) void {
    // strip out carriage returns, which we get from copy/paste on windows
    const new = without(text, '\r');

    // an undo puts back the bytes it took, boxes or not
    if (!self.history_paused) self.selectionSnap();
    var sel = self.textLayout.selectionGet(self.len);
    var insert_kind = kind;
    if (!sel.empty()) {
        // delete selection
        self.historyChange(sel.start, sel.end, "", .caret(sel.start), kind);
        insert_kind = .join;
        self.textChangedRemoved(sel.start, sel.end);
        @memmove(self.text[sel.start..][0 .. self.len - sel.end], self.text[sel.end..self.len]);
        self.len -= (sel.end - sel.start);
        sel.end = sel.start;
        sel.cursor = sel.start;
    }

    const space_left = self.text.len - self.len;
    if (space_left < new.len) {
        var new_size = realloc_bin_size * (@divTrunc(self.len + new.len, realloc_bin_size) + 1);
        switch (self.init_opts.text) {
            .buffer => {},
            .buffer_dynamic => |b| {
                new_size = @min(new_size, b.limit);
                b.backing.* = b.allocator.realloc(self.text, new_size) catch |err| blk: {
                    dvui.logError(@src(), err, "{x} TextEntryWidget.textTyped failed to realloc backing (current size {d}, new size {d})", .{ self.data().id, self.text.len, new_size });
                    break :blk b.backing.*;
                };
                self.text = b.backing.*;
            },
            .array_list => |al| {
                new_size = @min(new_size, al.limit);
                al.backing.ensureTotalCapacity(al.allocator, new_size) catch |err| {
                    dvui.logError(@src(), err, "{x} TextEntryWidget.textTyped failed to realloc ArrayList backing (current size {d}, new size {d})", .{ self.data().id, self.text.len, new_size });
                };
                self.text = al.backing.items.ptr[0..@min(al.limit, al.backing.capacity)];
            },
            .internal => |i| {
                new_size = @min(new_size, i.limit);
                // If we are the same size then there is no work to do
                // This is important because same sized data allocations will be reused
                if (new_size != self.text.len) {
                    // NOTE: Using prev_text is safe because data is trashed and stays valid until the end of the frame
                    const prev_text = self.text;
                    dvui.dataSetSliceCopies(null, self.data().id, "_buffer", &[_]u8{0}, new_size);
                    self.text = dvui.dataGetSlice(null, self.data().id, "_buffer", []u8).?;
                    const min_len = @min(prev_text.len, self.text.len);
                    if (self.text.ptr != prev_text.ptr) {
                        @memcpy(self.text[0..min_len], prev_text[0..min_len]);
                    }
                }
            },
        }
    }
    var new_len = @min(new.len, self.text.len - self.len);

    // find start of last utf8 char
    var last: usize = new_len -| 1;
    while (last < new_len and new[last] & 0xc0 == 0x80) {
        last -|= 1;
    }

    // if the last utf8 char can't fit, don't include it
    if (last < new_len) {
        const utf8_size = std.unicode.utf8ByteSequenceLength(new[last]) catch 0;
        if (utf8_size != (new_len - last)) {
            new_len = last;
        }
    }

    const sel_after: TextEditHistory.Selection = if (selected)
        .{ .start = sel.cursor, .cursor = sel.cursor + new_len, .end = sel.cursor + new_len }
    else
        .caret(sel.cursor + new_len);
    self.historyChange(sel.cursor, sel.cursor, new[0..new_len], sel_after, insert_kind);

    // make room if we can
    if (new_len > 0 and sel.cursor + new_len < self.text.len) {
        @memmove(self.text[sel.cursor + new_len ..][0 .. self.len - sel.cursor], self.text[sel.cursor..self.len]);
    }

    if (new_len > 0) {
        self.textChangedAdded(sel.cursor, new_len);
    }

    // update our len and maintain 0 termination if possible
    self.setLen(self.len + new_len);

    // insert
    @memmove(self.text[sel.cursor..][0..new_len], new[0..new_len]);
    if (selected) {
        sel.start = sel.cursor;
        sel.cursor += new_len;
        sel.end = sel.cursor;
    } else {
        sel.cursor += new_len;
        sel.end = sel.cursor;
        sel.start = sel.cursor;
    }
    if (std.mem.findScalar(u8, new[0..new_len], '\n') != null) {
        sel.affinity = .after;
    }

    // we might have dropped to a new line, so make sure the cursor is visible
    self.textLayout.scroll_to_cursor_next_frame = true;
    dvui.refresh(null, @src(), self.data().id);
}

/// Remove all characters that not present in filter_chars.
/// Designed to run after event processing and before drawing.
pub fn filterIn(self: *TextEntryWidget, filter_chars: []const u8) void {
    if (filter_chars.len == 0) {
        return;
    }
    const old = self.historyCopy();
    defer self.historyFiltered(old);

    var i: usize = 0;
    var j: usize = 0;
    const n = self.len;
    while (i < n) {
        if (std.mem.findScalar(u8, filter_chars, self.text[i]) == null) {
            // the byte at i is at j of the text as it is filtered so far
            self.marksEdit(j, j + 1, 0);
            self.len -= 1;
            var sel = self.textLayout.selection;
            if (sel.start > i) sel.start -= 1;
            if (sel.cursor > i) sel.cursor -= 1;
            if (sel.end > i) sel.end -= 1;
            self.text_changed = true;

            i += 1;
        } else {
            self.text[j] = self.text[i];
            i += 1;
            j += 1;
        }
    }

    if (j < self.text.len)
        self.text[j] = 0;
}

/// Remove all instances of the string needle.
/// Designed to run after event processing and before drawing.
pub fn filterOut(self: *TextEntryWidget, needle: []const u8) void {
    if (needle.len == 0) {
        return;
    }
    const old = self.historyCopy();
    defer self.historyFiltered(old);

    var i: usize = 0;
    var j: usize = 0;
    const n = self.len;
    while (i < n) {
        if (std.mem.startsWith(u8, self.text[i..], needle)) {
            self.marksEdit(j, j + needle.len, 0);
            self.len -= needle.len;
            var sel = self.textLayout.selection;
            if (sel.start > i) sel.start -= needle.len;
            if (sel.cursor > i) sel.cursor -= needle.len;
            if (sel.end > i) sel.end -= needle.len;
            self.text_changed = true;

            i += needle.len;
        } else {
            self.text[j] = self.text[i];
            i += 1;
            j += 1;
        }
    }

    if (j < self.text.len)
        self.text[j] = 0;
}

/// Sets the new length and does fixups:
/// - add null terminator if there is space
/// - shrink allocation if needed
/// - fixup array_list backing
pub fn setLen(self: *TextEntryWidget, newlen: usize) void {
    self.len = newlen;

    // add null terminator if there is space
    if (self.len < self.text.len) {
        self.text[self.len] = 0;
    }

    // shrink allocation if needed
    const needed_binds = @divTrunc(self.len, realloc_bin_size) + 1;
    const current_bins = @divTrunc(self.text.len, realloc_bin_size);
    // dvui.log.debug("TextEntry {x} needs {d} bins, has {d}", .{ self.data().id, needed_binds, current_bins });
    if (self.len == 0 or needed_binds < current_bins) {
        // we want to shrink the allocation
        const new_len = if (self.len == 0) 0 else realloc_bin_size * needed_binds;
        switch (self.init_opts.text) {
            .buffer => {},
            .buffer_dynamic => |b| {
                if (b.allocator.resize(self.text, new_len)) {
                    b.backing.*.len = new_len;
                    self.text.len = new_len;
                } else {
                    dvui.logError(@src(), std.mem.Allocator.Error.OutOfMemory, "{x} TextEntryWidget.textTyped failed to realloc backing (current size {d}, new size {d})", .{ self.data().id, self.text.len, new_len });
                }
            },
            .array_list => |al| {
                if (new_len < al.backing.capacity / 2) {
                    al.backing.items.len = al.backing.capacity;
                    al.backing.shrinkAndFree(al.allocator, new_len);
                    self.text = al.backing.items.ptr[0..@min(al.limit, al.backing.capacity)];
                }
            },
            .internal => {
                // NOTE: Using prev_text is safe because data is trashed and stays valid until the end of the frame
                const prev_text = self.text;
                dvui.dataSetSliceCopies(null, self.data().id, "_buffer", &[_]u8{0}, new_len);
                self.text = dvui.dataGetSlice(null, self.data().id, "_buffer", []u8).?;
                const min_len = @min(prev_text.len, self.text.len);
                @memcpy(self.text[0..min_len], prev_text[0..min_len]);
            },
        }
    }

    // fixup array_list backing
    switch (self.init_opts.text) {
        .array_list => |al| {
            al.backing.items.len = self.len;
        },
        else => {},
    }
}

pub fn processEvent(self: *TextEntryWidget, e: *Event) void {
    if (self.init_opts.disabled) return;
    if (e.evt == .key and std.mem.findScalar(dvui.enums.Key, self.init_opts.pass_keys, e.evt.key.code) != null) return;
    // scroll gets first crack, because it is logically outside the text area
    self.scroll.scroll.?.processEvent(e);
    if (e.handled) return;

    switch (e.evt) {
        .key => |ke| blk: {
            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("next_widget")) {
                e.handle(@src(), self.data());
                dvui.tabIndexNext(e.num);
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("prev_widget")) {
                e.handle(@src(), self.data());
                dvui.tabIndexPrev(e.num);
                break :blk;
            }

            if (self.history != null and (ke.action == .down or ke.action == .repeat)) {
                if (ke.matchBind("undo")) {
                    e.handle(@src(), self.data());
                    self.undo();
                    break :blk;
                }
                if (ke.matchBind("redo")) {
                    e.handle(@src(), self.data());
                    self.redo();
                    break :blk;
                }
            }

            if (ke.action == .down and ke.matchBind("paste")) {
                e.handle(@src(), self.data());
                self.paste();
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("cut")) {
                e.handle(@src(), self.data());
                self.cut();
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("copy")) {
                e.handle(@src(), self.data());
                self.copy();
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("text_start")) {
                e.handle(@src(), self.data());
                self.textLayout.selection.moveCursor(0, false);
                self.textLayout.scroll_to_cursor = true;
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("text_end")) {
                e.handle(@src(), self.data());
                self.textLayout.selection.moveCursor(std.math.maxInt(usize), false);
                self.textLayout.scroll_to_cursor = true;
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("line_start")) {
                e.handle(@src(), self.data());
                if (self.textLayout.sel_move == .none) {
                    self.textLayout.sel_move = .{ .expand_pt = .{ .select = false, .which = .home } };
                }
                break :blk;
            }

            if (ke.action == .down and ke.matchBind("line_end")) {
                e.handle(@src(), self.data());
                if (self.textLayout.sel_move == .none) {
                    self.textLayout.sel_move = .{ .expand_pt = .{ .select = false, .which = .end } };
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("word_left")) {
                e.handle(@src(), self.data());
                if (!self.textLayout.selection.empty()) {
                    self.textLayout.selection.moveCursor(self.textLayout.selection.start, false);
                    self.textLayout.scroll_to_cursor = true;
                } else {
                    if (self.textLayout.sel_move == .none) {
                        self.textLayout.sel_move = .{ .word_left_right = .{ .select = false } };
                    }
                    if (self.textLayout.sel_move == .word_left_right) {
                        self.textLayout.sel_move.word_left_right.count -= 1;
                    }
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("word_right")) {
                e.handle(@src(), self.data());
                if (!self.textLayout.selection.empty()) {
                    self.textLayout.selection.moveCursor(self.textLayout.selection.end, false);
                    self.textLayout.selection.affinity = .before;
                    self.textLayout.scroll_to_cursor = true;
                } else {
                    if (self.textLayout.sel_move == .none) {
                        self.textLayout.sel_move = .{ .word_left_right = .{ .select = false } };
                    }
                    if (self.textLayout.sel_move == .word_left_right) {
                        self.textLayout.sel_move.word_left_right.count += 1;
                    }
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("char_left")) {
                e.handle(@src(), self.data());
                if (!self.textLayout.selection.empty()) {
                    self.textLayout.selection.moveCursor(self.textLayout.selection.start, false);
                } else {
                    if (self.textLayout.sel_move == .none) {
                        self.textLayout.sel_move = .{ .char_left_right = .{ .select = false } };
                    }
                    if (self.textLayout.sel_move == .char_left_right) {
                        self.textLayout.sel_move.char_left_right.count -= 1;
                    }
                }
                break :blk;
            }

            if ((ke.action == .down or ke.action == .repeat) and ke.matchBind("char_right")) {
                e.handle(@src(), self.data());
                if (!self.textLayout.selection.empty()) {
                    self.textLayout.selection.moveCursor(self.textLayout.selection.end, false);
                    self.textLayout.selection.affinity = .before;
                } else {
                    if (self.textLayout.sel_move == .none) {
                        self.textLayout.sel_move = .{ .char_left_right = .{ .select = false } };
                    }
                    if (self.textLayout.sel_move == .char_left_right) {
                        self.textLayout.sel_move.char_left_right.count += 1;
                    }
                }
                break :blk;
            }

            if (self.init_opts.multiline and (ke.action == .down or ke.action == .repeat)) {
                const Move = struct { name: []const u8, down: bool, select: bool, page: bool };
                const moves = [_]Move{
                    .{ .name = "paragraph_up", .down = false, .select = false, .page = false },
                    .{ .name = "paragraph_down", .down = true, .select = false, .page = false },
                    .{ .name = "paragraph_up_select", .down = false, .select = true, .page = false },
                    .{ .name = "paragraph_down_select", .down = true, .select = true, .page = false },
                    .{ .name = "page_up", .down = false, .select = false, .page = true },
                    .{ .name = "page_down", .down = true, .select = false, .page = true },
                    .{ .name = "page_up_select", .down = false, .select = true, .page = true },
                    .{ .name = "page_down_select", .down = true, .select = true, .page = true },
                };
                for (moves) |m| {
                    if (!ke.matchBind(m.name)) continue;
                    e.handle(@src(), self.data());
                    if (m.page) self.movePage(m.down, m.select) else self.moveParagraph(m.down, m.select);
                    break :blk;
                }
            }

            if (self.init_opts.multiline and (ke.action == .down or ke.action == .repeat) and ke.matchBind("char_up")) {
                e.handle(@src(), self.data());
                if (self.textLayout.sel_move == .none) {
                    self.textLayout.sel_move = .{ .cursor_updown = .{ .select = false } };
                }
                if (self.textLayout.sel_move == .cursor_updown) {
                    self.textLayout.sel_move.cursor_updown.count -= 1;
                }
                break :blk;
            }

            if (self.init_opts.multiline and (ke.action == .down or ke.action == .repeat) and ke.matchBind("char_down")) {
                e.handle(@src(), self.data());
                if (self.textLayout.sel_move == .none) {
                    self.textLayout.sel_move = .{ .cursor_updown = .{ .select = false } };
                }
                if (self.textLayout.sel_move == .cursor_updown) {
                    self.textLayout.sel_move.cursor_updown.count += 1;
                }
                break :blk;
            }

            switch (ke.code) {
                .backspace => {
                    if (ke.action == .down or ke.action == .repeat) {
                        e.handle(@src(), self.data());
                        self.selectionSnap();
                        self.selectBoxBeside(false);
                        var sel = self.textLayout.selectionGet(self.len);
                        if (!sel.empty()) {
                            // just delete selection
                            self.historyChange(sel.start, sel.end, "", .caret(sel.start), .other);
                            self.textChangedRemoved(sel.start, sel.end);
                            @memmove(self.text[sel.start..][0 .. self.len - sel.end], self.text[sel.end..self.len]);
                            self.setLen(self.len - (sel.end - sel.start));
                            sel.end = sel.start;
                            sel.cursor = sel.start;
                            self.textLayout.scroll_to_cursor = true;
                        } else if (ke.matchBind("delete_to_line_start")) {
                            // delete from the start of the current line up to the cursor

                            const oldcur = sel.cursor;
                            // line starts just after the previous newline, or at buffer start
                            sel.cursor = if (std.mem.findLastAny(u8, self.text[0..oldcur], "\n")) |nl| nl + 1 else 0;

                            // delete from sel.cursor to oldcur
                            self.historyChange(sel.cursor, oldcur, "", .caret(sel.cursor), .other);
                            if (sel.cursor != oldcur) self.textChangedRemoved(sel.cursor, oldcur);
                            @memmove(self.text[sel.cursor..][0 .. self.len - oldcur], self.text[oldcur..self.len]);
                            self.setLen(self.len - (oldcur - sel.cursor));
                            sel.end = sel.cursor;
                            sel.start = sel.cursor;
                            self.textLayout.scroll_to_cursor = true;
                        } else if (ke.matchBind("delete_prev_word")) {
                            // delete word before cursor

                            const oldcur = sel.cursor;
                            // find end of last word
                            if (sel.cursor > 0 and std.mem.findAny(u8, self.text[sel.cursor - 1 ..][0..1], " \n") != null) {
                                sel.cursor = std.mem.findLastNone(u8, self.text[0..sel.cursor], " \n") orelse 0;
                            }

                            // find start of word
                            if (std.mem.findLastAny(u8, self.text[0..sel.cursor], " \n")) |last_space| {
                                sel.cursor = last_space + 1;
                            } else {
                                sel.cursor = 0;
                            }

                            // delete from sel.cursor to oldcur
                            self.historyChange(sel.cursor, oldcur, "", .caret(sel.cursor), .other);
                            if (sel.cursor != oldcur) self.textChangedRemoved(sel.cursor, oldcur);
                            @memmove(self.text[sel.cursor..][0 .. self.len - oldcur], self.text[oldcur..self.len]);
                            self.setLen(self.len - (oldcur - sel.cursor));
                            sel.end = sel.cursor;
                            sel.start = sel.cursor;
                            self.textLayout.scroll_to_cursor = true;
                        } else if (sel.cursor > 0) {
                            // delete the grapheme cluster just before cursor,
                            // a letter with its combining marks or an emoji
                            // of several code points as one
                            const at = dvui.grapheme.prev(self.text[0..self.len], sel.cursor);
                            const i = sel.cursor - at;
                            self.historyChange(at, sel.cursor, "", .caret(at), .delete_backward);
                            self.textChangedRemoved(sel.cursor - i, sel.cursor);
                            @memmove(self.text[sel.cursor - i ..][0 .. self.len - sel.cursor], self.text[sel.cursor..self.len]);
                            self.setLen(self.len - i);
                            sel.cursor -= i;
                            sel.start = sel.cursor;
                            sel.end = sel.cursor;
                            self.textLayout.scroll_to_cursor = true;
                        }
                    }
                },
                .delete => {
                    if (ke.action == .down or ke.action == .repeat) {
                        e.handle(@src(), self.data());
                        self.selectionSnap();
                        self.selectBoxBeside(true);
                        var sel = self.textLayout.selectionGet(self.len);
                        if (!sel.empty()) {
                            // just delete selection
                            self.historyChange(sel.start, sel.end, "", .caret(sel.start), .other);
                            self.textChangedRemoved(sel.start, sel.end);
                            @memmove(self.text[sel.start..][0 .. self.len - sel.end], self.text[sel.end..self.len]);
                            self.setLen(self.len - (sel.end - sel.start));
                            sel.end = sel.start;
                            sel.cursor = sel.start;
                            self.textLayout.scroll_to_cursor = true;
                        } else if (ke.matchBind("delete_to_line_end")) {
                            // delete from the cursor up to the end of the current line

                            const oldcur = sel.cursor;
                            // line ends at the next newline, or at buffer end
                            const line_end = if (std.mem.findAny(u8, self.text[oldcur..self.len], "\n")) |rel| oldcur + rel else self.len;

                            // delete from oldcur to line_end
                            self.historyChange(oldcur, line_end, "", .caret(oldcur), .other);
                            if (line_end != oldcur) self.textChangedRemoved(oldcur, line_end);
                            @memmove(self.text[oldcur..][0 .. self.len - line_end], self.text[line_end..self.len]);
                            self.setLen(self.len - (line_end - oldcur));
                            sel.cursor = oldcur;
                            sel.end = sel.cursor;
                            sel.start = sel.cursor;
                            self.textLayout.scroll_to_cursor = true;
                        } else if (ke.matchBind("delete_next_word")) {
                            // delete word after cursor

                            const oldcur = sel.cursor;
                            // find start of next word
                            if (sel.cursor < self.len and std.mem.findAny(u8, self.text[sel.cursor..][0..1], " \n") != null) {
                                sel.cursor = std.mem.findNonePos(u8, self.text, sel.cursor, " \n") orelse self.len;
                            }

                            // find end of word
                            if (std.mem.findAny(u8, self.text[sel.cursor..self.len], " \n")) |last_space| {
                                sel.cursor = sel.cursor + last_space;
                            } else {
                                sel.cursor = self.len;
                            }

                            // delete from oldcur to sel.cursor
                            self.historyChange(oldcur, sel.cursor, "", .caret(oldcur), .other);
                            if (sel.cursor != oldcur) self.textChangedRemoved(oldcur, sel.cursor);
                            @memmove(self.text[oldcur..][0 .. self.len - sel.cursor], self.text[sel.cursor..self.len]);
                            self.setLen(self.len - (sel.cursor - oldcur));
                            sel.cursor = oldcur;
                            sel.end = sel.cursor;
                            sel.start = sel.cursor;
                            self.textLayout.scroll_to_cursor = true;
                        } else if (sel.cursor < self.len) {
                            // delete the grapheme cluster just after the cursor
                            const i = dvui.grapheme.next(self.text[0..self.len], sel.cursor) - sel.cursor;

                            self.historyChange(sel.cursor, sel.cursor + i, "", .caret(sel.cursor), .delete_forward);
                            self.textChangedRemoved(sel.cursor, sel.cursor + i);
                            const remaining = self.len - (sel.cursor + i);
                            @memmove(self.text[sel.cursor..][0..remaining], self.text[sel.cursor + i ..][0..remaining]);
                            self.setLen(self.len - i);
                            self.textLayout.scroll_to_cursor = true;
                        }
                    }
                },
                .enter => {
                    if (ke.action == .down or ke.action == .repeat) {
                        const passes = !self.init_opts.multiline and self.init_opts.pass_enter and ke.action == .down;
                        if (!passes) e.handle(@src(), self.data());
                        if (self.init_opts.multiline) {
                            self.textTyped("\n", false);
                        } else if (ke.action == .down) {
                            self.enter_pressed = true;
                            dvui.refresh(null, @src(), self.data().id);
                        }
                    }
                },
                else => {},
            }
        },
        .text => |te| {
            switch (te.action) {
                .value => |set| {
                    e.handle(@src(), self.data());
                    const new = std.mem.sliceTo(set.txt, 0);
                    if (set.composing or self.composition.active) {
                        self.compose(new, set.composing);
                        return;
                    }
                    // a paste is a step of its own, even of one character
                    const kind: TextEditHistory.Kind = if (self.paste_pending.*) .other else typedKind(new);
                    self.paste_pending.* = false;
                    self.insertLines(new, set.selected, kind);
                },
                else => {},
            }
        },
        .mouse => |me| {
            if (me.action == .focus) {
                e.handle(@src(), self.data());
                dvui.focusWidget(self.data().id, null, e.num);
            } else if (me.action == .press and me.button == .middle) {
                e.handle(@src(), self.data());
                dvui.focusWidget(self.data().id, null, e.num);
                if (!self.init_opts.disabled and dvui.primarySelectionHas()) {
                    // the cursor moves to the click in this frame's layout,
                    // and the next frame pastes there
                    const p = self.textLayout.data().contentRectScale().pointFromPhysical(me.p);
                    self.textLayout.sel_move = .{ .mouse = .{ .down_pt = p } };
                    self.primary_paste_pending.* = true;
                    dvui.refresh(null, @src(), self.data().id);
                }
            }
        },
        else => {},
    }

    if (!e.handled) {
        self.textLayout.processEvent(e);

        if (!e.handled and e.evt == .key) blk: {
            if (!self.init_opts.multiline and (e.evt.key.matchBind("char_up") or e.evt.key.matchBind("char_down")))
                break :blk; // used to move focus

            // without a history, undo and redo are for what holds the entry
            if (self.history == null and (e.evt.key.matchBind("undo") or e.evt.key.matchBind("redo")))
                break :blk;

            // the keys of a menu bar, `dvui.menuBar`, those that type no text
            // and the chords with Control or Command the entry binds nothing
            // to are for what holds the entry
            if (forMenuBar(e) or typesNoText(e.evt.key.code) or forWindow(e)) break :blk;

            switch (e.evt.key.code) {
                .escape => {}, // used to exit a popup
                .enter => if (self.init_opts.multiline or !self.init_opts.pass_enter) e.handle(@src(), self.data()),
                .page_up, .page_down => {}, // those the text leaves scroll the scroll container
                else => {
                    // Mark all remaining key events as handled. This allows
                    // having keybinds (like "d") that overlap with normal
                    // typing.
                    //
                    // Strategy - check the keybind after the text entry
                    // * if text entry has focus, it marks it handled here
                    // * if no text entry has focus, you'll get it after
                    e.handle(@src(), self.data());
                },
            }
        }
    }
}

/// Whether the key event `e`, which the entry has no use for, is one a menu bar
/// takes: Alt pressed or released alone, the keybind "menu_bar" (F10), or a key
/// with Alt that types no text.  A key with Control, Command or AltGr is none:
/// Windows reports AltGr as Control with Alt.  A key with Alt types where the
/// next event is text, as Option with a letter does on macOS, or AltGr where
/// the system reports it as Alt.
fn forMenuBar(e: *const Event) bool {
    const ke = e.evt.key;
    if (ke.code == .left_alt or ke.code == .right_alt) return true;
    if (ke.matchBind("menu_bar")) return true;
    if (!ke.mod.alt() or ke.mod.control() or ke.mod.command() or ke.mod.has(.altgr)) return false;
    return !typesText(e);
}

/// Whether the event after the key event `e` is text, so that the key typed it.
fn typesText(e: *const Event) bool {
    const evts = dvui.events();
    for (evts, 0..) |*other, i| {
        if (other != e) continue;
        return i + 1 < evts.len and evts[i + 1].evt == .text;
    }
    return false;
}

/// The keybinds of `Window.keybinds` the entry or its `TextLayoutWidget`
/// answers.  A chord that matches one stays the entry's in each of its actions,
/// its press, its repeat and its release.
const entry_binds = [_][]const u8{
    "undo",             "redo",             "cut",                  "copy",
    "paste",            "select_all",       "next_widget",          "prev_widget",
    "text_start",       "text_end",         "text_start_select",    "text_end_select",
    "line_start",       "line_end",         "line_start_select",    "line_end_select",
    "word_left",        "word_right",       "word_left_select",     "word_right_select",
    "char_left",        "char_right",       "char_left_select",     "char_right_select",
    "char_up",          "char_down",        "char_up_select",       "char_down_select",
    "paragraph_up",     "paragraph_down",   "paragraph_up_select",  "paragraph_down_select",
    "page_up",          "page_down",        "page_up_select",       "page_down_select",
    "delete_prev_word", "delete_next_word", "delete_to_line_start", "delete_to_line_end",
};

/// Whether the key event `e`, which the entry has no use for, is an accelerator
/// of what holds the entry: a key with Control or Command that matches none of
/// `entry_binds` and types no text, as Control+N does on Windows and Linux and
/// Command+N on macOS.  A key with AltGr, or with Control and Alt, is none, as
/// Windows reports AltGr as Control with Alt; nor is a modifier pressed alone,
/// which begins a chord the entry may take.
fn forWindow(e: *const Event) bool {
    const ke = e.evt.key;
    if (!ke.mod.control() and !ke.mod.command()) return false;
    if (ke.mod.has(.altgr) or (ke.mod.control() and ke.mod.alt())) return false;
    if (ke.code.isModifier()) return false;
    for (entry_binds) |name| {
        if (ke.matchBind(name)) return false;
    }
    return !typesText(e);
}

/// Whether `code` is a key that types no text with any modifier in any layout,
/// and moves nothing in a text: the function keys, the Menu key, which opens a
/// context menu, Print Screen, Pause, and the lock keys.  The entry leaves
/// those it binds nothing to to what holds it, so a window's binding of a
/// function key works while an entry has the focus.  A modifier pressed alone
/// is none: it begins a chord the entry may take.
fn typesNoText(code: dvui.enums.Key) bool {
    return switch (code) {
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13 => true,
        .f14, .f15, .f16, .f17, .f18, .f19, .f20, .f21, .f22, .f23, .f24, .f25 => true,
        .menu, .print, .pause, .scroll_lock, .num_lock, .caps_lock => true,
        else => false,
    };
}

/// The start of the paragraph before `at`: of the paragraph `at` is in, or
/// where `at` is its start, of the one before it.  A paragraph ends with a
/// newline.
pub fn paragraphStartBefore(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    if (i > 0 and text[i - 1] == '\n') i -= 1;
    return if (std.mem.findScalarLast(u8, text[0..i], '\n')) |nl| nl + 1 else 0;
}

/// The start of the paragraph after the one `at` is in, or the end of `text`
/// where it is the last.
pub fn paragraphStartAfter(text: []const u8, at: usize) usize {
    return if (std.mem.findScalarPos(u8, text, @min(at, text.len), '\n')) |nl| nl + 1 else text.len;
}

/// Move the cursor to the start of the paragraph before it, or after it if
/// `down`, as the keybinds "paragraph_up" and "paragraph_down" do, extending
/// the selection if `select`.
pub fn moveParagraph(self: *TextEntryWidget, down: bool, select: bool) void {
    const sel = self.textLayout.selectionGet(self.len);
    const txt = self.text[0..self.len];
    const to = if (down) paragraphStartAfter(txt, sel.cursor) else paragraphStartBefore(txt, sel.cursor);
    sel.moveCursor(to, select);
    self.textLayout.scroll_to_cursor = true;
    dvui.refresh(null, @src(), self.data().id);
}

/// Move the cursor a page of lines up, or down if `down`, and scroll the text
/// as far, as the keybinds "page_up" and "page_down" do, extending the
/// selection if `select`.  A page is the lines the entry shows, at least one.
pub fn movePage(self: *TextEntryWidget, down: bool, select: bool) void {
    const line_height = self.textLayout.data().options.fontGet().lineHeight();
    const shown = if (line_height > 0) @floor(self.scroll.si.viewport.h / line_height) else 1;
    const lines: i16 = @intFromFloat(std.math.clamp(shown, 1, 1000));

    const tl = &self.textLayout;
    if (tl.sel_move == .none) tl.sel_move = .{ .cursor_updown = .{ .select = select } };
    if (tl.sel_move == .cursor_updown) {
        if (down) {
            tl.sel_move.cursor_updown.count +|= lines;
        } else {
            tl.sel_move.cursor_updown.count -|= lines;
        }
        const by = @as(f32, @floatFromInt(lines)) * line_height;
        self.scroll.si.scrollByOffset(.vertical, if (down) by else -by);
    }
    dvui.refresh(null, @src(), self.data().id);
}

/// Ask the backend for the clipboard's text, which arrives as a text event
/// and is pasted as one step of the history.
pub fn paste(self: *TextEntryWidget) void {
    if (self.init_opts.disabled) return;
    self.paste_pending.* = true;
    dvui.clipboardPasteRequest();
}

/// Inserts the text of the primary selection at the cursor, as one step of
/// the history. Inserts nothing on a system without a primary selection.
pub fn pastePrimary(self: *TextEntryWidget) void {
    if (self.init_opts.disabled) return;
    const text = dvui.primarySelectionText();
    if (text.len == 0) return;
    self.insertLines(text, false, .other);
}

/// Puts `new` in place of the text an input method composes, or of the
/// selection where there is none, as the text composed if `composing` and as
/// the text the input method commits if not.  An empty `new` ends the
/// composition with no text, as an input method cancels it.
fn compose(self: *TextEntryWidget, new: []const u8, composing_now: bool) void {
    const c = self.composition;
    const sel = self.textLayout.selectionGet(self.len);
    if (c.active) {
        sel.start = c.start;
        sel.end = c.end;
        sel.cursor = c.end;
    }
    c.* = .{};
    self.selectionSnap();
    const from = sel.start;
    self.insertLines(new, false, typedKind(new));
    if (composing_now and sel.cursor > from) c.* = .{ .active = true, .start = from, .end = sel.cursor };
}

/// Insert `text` at the cursor, told to the history as `kind`; a single
/// line leaves out the newlines.
fn insertLines(self: *TextEntryWidget, text: []const u8, selected: bool, kind: TextEditHistory.Kind) void {
    self.textInsert(if (self.init_opts.multiline) text else without(text, '\n'), selected, kind);
}

/// `text` without `char`, in the frame's arena where it holds one.
fn without(text: []const u8, char: u8) []const u8 {
    const first = std.mem.findScalar(u8, text, char) orelse return text;
    const out = dvui.currentWindow().arena().alloc(u8, text.len) catch |err| {
        dvui.logError(@src(), err, "TextEntryWidget dropped the text after a {d}", .{char});
        return text[0..first];
    };
    var n: usize = 0;
    for (text) |c| {
        if (c == char) continue;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

pub fn cut(self: *TextEntryWidget) void {
    self.selectionSnap();
    var sel = self.textLayout.selectionGet(self.len);
    if (!sel.empty()) {
        // copy selection to clipboard
        dvui.clipboardTextSet(self.text[sel.start..sel.end]);

        // delete selection
        self.historyChange(sel.start, sel.end, "", .caret(sel.start), .other);
        self.textChangedRemoved(sel.start, sel.end);
        @memmove(self.text[sel.start..][0 .. self.len - sel.end], self.text[sel.end..self.len]);
        self.setLen(self.len - (sel.end - sel.start));
        sel.end = sel.start;
        sel.cursor = sel.start;
        self.textLayout.scroll_to_cursor = true;
    }
}

/// This could use textLayout.copy(), but that doesn't work if we have a masked
/// password field (textLayout only sees the password char).
pub fn copy(self: *TextEntryWidget) void {
    var sel = self.textLayout.selectionGet(self.len);
    if (!sel.empty()) {
        // copy selection to clipboard
        dvui.clipboardTextSet(self.text[sel.start..sel.end]);
    }
}

/// Undo the last step of the history, bringing back its text and selection.
pub fn undo(self: *TextEntryWidget) void {
    if (self.init_opts.disabled) return;
    const h = self.history orelse return;
    if (h.undo()) |edit| self.applyEdit(edit);
}

/// Redo the last step undone.
pub fn redo(self: *TextEntryWidget) void {
    if (self.init_opts.disabled) return;
    const h = self.history orelse return;
    if (h.redo()) |edit| self.applyEdit(edit);
}

/// Whether there is a step to undo, as for a menu's Undo.
pub fn canUndo(self: *const TextEntryWidget) bool {
    const h = self.history orelse return false;
    return h.canUndo();
}

/// Whether there is a step to redo, as for a menu's Redo.
pub fn canRedo(self: *const TextEntryWidget) bool {
    const h = self.history orelse return false;
    return h.canRedo();
}

fn applyEdit(self: *TextEntryWidget, edit: TextEditHistory.Edit) void {
    const sel = self.textLayout.selection;
    sel.start = edit.start;
    sel.cursor = edit.end;
    sel.end = edit.end;
    self.history_paused = true;
    self.textInsert(edit.inserted, false, .other);
    self.history_paused = false;
    sel.start = edit.selection.start;
    sel.cursor = edit.selection.cursor;
    sel.end = edit.selection.end;
    sel.affinity = .after;
}

fn historySelection(sel: TextLayoutWidget.Selection) TextEditHistory.Selection {
    return .{ .start = sel.start, .cursor = sel.cursor, .end = sel.end };
}

/// Tell the history that `text[start..end]` is about to be replaced by
/// `inserted`, leaving the selection `sel_after`.
fn historyChange(
    self: *TextEntryWidget,
    start: usize,
    end: usize,
    inserted: []const u8,
    sel_after: TextEditHistory.Selection,
    kind: TextEditHistory.Kind,
) void {
    const h = self.history orelse return;
    if (self.history_paused) return;
    const before = self.history_sel_before orelse historySelection(self.textLayout.selectionGet(self.len).*);
    h.change(self.text[0..self.len], start, end, inserted, before, sel_after, kind, dvui.frameTimeNS());
}

/// A copy of the text, for `historyFiltered`, where there is a history.
fn historyCopy(self: *TextEntryWidget) ?[]const u8 {
    if (self.history == null or self.history_paused) return null;
    return dvui.currentWindow().arena().dupe(u8, self.text[0..self.len]) catch null;
}

/// Tell the history what a filter removed from `old`, as a part of the
/// change before it, as a character typed and filtered out leaves nothing.
fn historyFiltered(self: *TextEntryWidget, old: ?[]const u8) void {
    const o = old orelse return;
    const h = self.history orelse return;
    const new = self.text[0..self.len];
    const prefix = std.mem.findDiff(u8, o, new) orelse return;
    var suffix: usize = 0;
    while (suffix < @min(o.len, new.len) - prefix and o[o.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
    const sel = historySelection(self.textLayout.selectionGet(self.len).*);
    h.change(o, prefix, o.len - suffix, new[prefix .. new.len - suffix], sel, sel, .join, dvui.frameTimeNS());
}

fn internalHistory(id: dvui.Id, options: TextEditHistory.Options) ?*TextEditHistory {
    if (dvui.dataGetPtr(null, id, "_history", TextEditHistory)) |h| {
        h.options = options;
        return h;
    }
    dvui.dataSet(null, id, "_history", TextEditHistory.init(dvui.currentWindow().gpa, options));
    dvui.dataSetDeinitFunction(null, id, "_history", &historyDeinit);
    return dvui.dataGetPtr(null, id, "_history", TextEditHistory);
}

fn historyDeinit(ptr: *anyopaque) void {
    const h: *TextEditHistory = @ptrCast(@alignCast(ptr));
    h.deinit();
}

pub fn deinit(self: *TextEntryWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;

    if (self.history) |h| h.seen(self.text[0..self.len]);

    // set clip back to what textLayout had, because it might need it to set
    // the mouse cursor
    dvui.clipSet(self.textClip);
    if (!self.textLayout.add_text_done) self.textLayout.addTextDone(.{});
    if (self.textLayout.primary_selection_due) {
        // the layout may hold highlighted pieces or skip what is not shown,
        // so the text selected is taken from the entry's own
        const sel = self.textLayout.selectionGet(self.len);
        dvui.primarySelectionSet(self.text[sel.start..sel.end]);
    }
    self.textLayout.deinit();
    self.scroll.deinit();

    dvui.clipSet(self.prevClip);
    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
    dvui.parentReset(self.data().id, self.data().parent);
}

test {
    @import("std").testing.refAllDecls(@This());
}

test "the caret blinks by Window.caret_blink, a frame at each change and none between" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{
        .caret_blink = .{ .shown_ms = 500, .hidden_ms = 250, .stop_ms = 1600 },
    } });
    defer t.deinit();
    // the fades of the focus end at once, so that the frames left are the caret's
    dvui.reduce_motion = true;
    defer dvui.reduce_motion = false;
    const Local = struct {
        var shown: ?bool = null;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();
            entry.processEvents();
            entry.draw();
            shown = if (entry.data().id == dvui.focusedWidgetId()) entry.caret_shown else null;
            return .ok;
        }

        /// The frames drawn as a backend's loop draws them, each at the time
        /// the one before asked for, until one asks for none: the caret each
        /// drew, and the milliseconds since the first when it was drawn. Of
        /// the frames asked for at once, as the input's are, the last is
        /// kept, and the caret is shown in the others.
        fn frames(out: *std.ArrayList(Frame)) !void {
            out.clearRetainingCapacity();
            const cw = dvui.currentWindow();
            const start = cw.frame_time_ns;
            for (0..20) |_| {
                _ = try frame();
                const drawn = shown;
                const at: u32 = @intCast(@divFloor(cw.frame_time_ns - start + ms / 2, ms));
                const wait = try cw.end(.{});
                // a frame asked for at once still moves the clock, as a loop's does
                try cw.begin(cw.frame_time_ns + @as(i128, @max(1, wait orelse 0)) * std.time.ns_per_us);
                if (wait == 0) {
                    if (drawn) |d| try std.testing.expect(d);
                    continue;
                }
                try out.appendBounded(.{ drawn, at });
                if (wait == null) return;
            }
            return error.StillBlinking;
        }
        const Frame = struct { ?bool, u32 };
        const ms = std.time.ns_per_ms;

        fn click() !void {
            const cw = dvui.currentWindow();
            _ = try cw.addEventPointer(.{ .button = .left, .action = .press, .clicks = 1 });
            _ = try cw.addEventPointer(.{ .button = .left, .action = .release, .clicks = 1 });
        }

        /// A frame, and the next `ns` later, whose caret `shown` holds.
        fn after(ns: i128) !void {
            const cw = dvui.currentWindow();
            _ = try frame();
            _ = try cw.end(.{});
            try cw.begin(cw.frame_time_ns + ns);
            _ = try frame();
            _ = try cw.end(.{});
            try cw.begin(cw.frame_time_ns + std.time.ns_per_us);
        }
    };
    const ms = Local.ms;
    var buffer: [20]Local.Frame = undefined;
    var seen: std.ArrayList(Local.Frame) = .initBuffer(&buffer);

    // without the focus there is no caret, and no frame is asked for
    try dvui.testing.settle(Local.frame);
    try Local.frames(&seen);
    try std.testing.expectEqualSlices(Local.Frame, &.{.{ null, 0 }}, seen.items);

    // the focus shows the caret at once, and it blinks from then: hidden at
    // 500 ms, shown at 750, hidden at 1250, shown at 1500, and then for good,
    // since it stops at 1600 before it would hide; a frame at each change and
    // none between, each 5 ms early, as a loop may wake a little early
    const blinking = [_]Local.Frame{
        .{ true, 0 },
        .{ false, 495 },
        .{ true, 745 },
        .{ false, 1245 },
        .{ true, 1495 },
    };
    try dvui.testing.pressKey(.tab, .none);
    try Local.frames(&seen);
    try dvui.testing.expectFocused("entry");
    try std.testing.expectEqualSlices(Local.Frame, &blinking, seen.items);

    // a key typed shows it at once and it blinks again from then
    try dvui.testing.writeText("a");
    try Local.frames(&seen);
    try std.testing.expectEqualSlices(Local.Frame, &blinking, seen.items);

    // a click too, once it stopped and while it is hidden: each a click of
    // its own, as the system counts it, not a double click, which selects
    try dvui.testing.moveTo("entry");
    try Local.click();
    try Local.after(600 * ms);
    try std.testing.expectEqual(false, Local.shown);
    try Local.click();
    try Local.frames(&seen);
    try std.testing.expectEqualSlices(Local.Frame, &blinking, seen.items);

    // without the focus it neither shows nor asks for a frame
    try dvui.testing.writeText("b");
    try Local.after(200 * ms);
    try std.testing.expectEqual(true, Local.shown);
    dvui.focusWidget(null, null, null);
    try Local.frames(&seen);
    try std.testing.expectEqualSlices(Local.Frame, &.{.{ null, 0 }}, seen.items);

    // with no blink the caret is shown, and no frame is asked for
    t.window.caret_blink = null;
    try dvui.testing.pressKey(.tab, .none);
    try Local.frames(&seen);
    try dvui.testing.expectFocused("entry");
    try std.testing.expectEqualSlices(Local.Frame, &.{.{ true, 0 }}, seen.items);
}

test "a window without the system's focus draws no caret and asks for no blink" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{
        .caret_blink = .{ .shown_ms = 500, .hidden_ms = 500 },
    } });
    defer t.deinit();
    dvui.reduce_motion = true;
    defer dvui.reduce_motion = false;
    const Local = struct {
        var shown = false;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();
            entry.processEvents();
            entry.draw();
            shown = entry.caret_shown;
            return .ok;
        }
    };
    const ms = std.time.ns_per_ms;
    const win = t.window;

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");
    try std.testing.expect(Local.shown);

    // the window loses the focus: a frame is drawn, with no caret, and it
    // asks for none after, though the entry keeps the focus
    win.systemFocusChanged(false);
    try std.testing.expect(win.extra_frames_needed > 0);
    try dvui.testing.settle(Local.frame);
    _ = try Local.frame();
    try std.testing.expectEqual(null, try win.end(.{}));
    try std.testing.expect(!Local.shown);
    try win.begin(win.frame_time_ns + 300 * ms);
    try dvui.testing.expectFocused("entry");
    // a change to what it already has draws no frame
    win.extra_frames_needed = 0;
    win.systemFocusChanged(false);
    try std.testing.expectEqual(0, win.extra_frames_needed);

    // it gains it after the caret would have hidden: shown at once
    win.systemFocusChanged(true);
    _ = try Local.frame();
    try std.testing.expect(Local.shown);
    try std.testing.expect((try win.end(.{})) != null);
    try win.begin(win.frame_time_ns + 300 * ms);

    // a program that says the window has no focus hides it too
    win.system_focus_override = false;
    _ = try Local.frame();
    try std.testing.expect(!Local.shown);
    _ = try win.end(.{});
    try win.begin(win.frame_time_ns + ms);
    win.system_focus_override = null;
}

test "the caret is drawn as wide as the theme says, in the color it names" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    dvui.reduce_motion = true;
    defer dvui.reduce_motion = false;
    const Local = struct {
        /// The width, in natural pixels, of what was drawn in the text's red,
        /// the caret alone.
        var width: ?f32 = null;

        fn frame() !dvui.App.Result {
            const cw = dvui.currentWindow();
            var drawn: std.ArrayList(dvui.RenderCommand) = .empty;
            const rendering = dvui.renderingSet(false);
            const deferred = cw.defer_render_cmds;
            cw.defer_render_cmds = &drawn;
            {
                var entry: TextEntryWidget = undefined;
                entry.init(@src(), .{}, .{ .tag = "entry", .color_text = .{ .color = .red } });
                defer entry.deinit();
                entry.processEvents();
                entry.draw();
            }
            cw.defer_render_cmds = deferred;
            _ = dvui.renderingSet(rendering);
            width = null;
            for (drawn.items) |cmd| switch (cmd.cmd) {
                .pathFillConvex => |pf| if (pf.opts.color == .color and std.meta.eql(pf.opts.color.color, .red)) {
                    const tri = try pf.path.fillConvexTriangles(cw.arena(), pf.opts);
                    width = tri.bounds.w / dvui.windowNaturalScale();
                },
                else => {},
            };
            return .ok;
        }

        fn caretWidth(caret: dvui.Theme.Caret) !f32 {
            var theme = dvui.themeGet();
            theme.caret = caret;
            dvui.themeSet(theme);
            try dvui.testing.settle(frame);
            return width orelse error.NoCaret;
        }
    };
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");
    // by default it is drawn in the theme's focus color, not the text's
    try std.testing.expectEqual(null, Local.width);
    const one = try Local.caretWidth(.{ .width = 1, .color = .text });
    const three = try Local.caretWidth(.{ .width = 3, .color = .text });
    try std.testing.expectApproxEqAbs(@as(f32, 2), three - one, 0.01);
    _ = try Local.caretWidth(.{ .width = 1, .color = .{ .color = .red } });
}

test "text internal" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";

        // Set a limit that is not a multiple of the bin size
        const limit = realloc_bin_size * 5 / 2;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{
                .text = .{ .internal = .{ .limit = limit } },
            }, .{ .tag = "entry" });
            defer entry.deinit();

            entry.processEvents();
            entry.draw();
            text = entry.getText();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");

    const text = "This is some short sample text!";
    // text length should not be a multiple of the limit or bin size
    try std.testing.expect(Local.limit % text.len != 0);
    try std.testing.expect(realloc_bin_size % text.len != 0);

    try dvui.testing.writeText(text);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings(text, Local.text);

    for (0..@divFloor(Local.limit, text.len)) |_| {
        // Fill the internal buffer
        try dvui.testing.writeText(text);
    }
    try dvui.testing.settle(Local.frame);

    const full_text_buffer = comptime blk: {
        var text_buf: []const u8 = text;
        while (text_buf.len < Local.limit) text_buf = text_buf ++ text;
        break :blk text_buf;
    }[0..Local.limit];
    try std.testing.expectEqualStrings(full_text_buffer, Local.text);
}

test "a disabled entry takes no key, click or Tab, gives up its focus and opens no suggestion" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var disabled = false;
        var text: []const u8 = "";
        var changed = false;
        var opened = false;

        fn frame() !dvui.App.Result {
            var before = dvui.textEntry(@src(), .{}, .{ .tag = "before" });
            before.deinit();

            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .text_initial = "kept", .disabled = disabled }, .{ .tag = "entry" });
            const sug = dvui.suggestion(&entry, .{ .button = true, .open_on_focus = false });
            entry.draw();
            text = entry.getText();
            if (disabled) {
                changed = changed or entry.text_changed;
                opened = opened or sug.willOpen();
            }
            sug.deinit();
            entry.deinit();

            var after = dvui.textEntry(@src(), .{}, .{ .tag = "after" });
            after.deinit();
            return .ok;
        }
        fn key(code: dvui.enums.Key) !void {
            try dvui.testing.pressKey(code, .none);
            try dvui.testing.settle(frame);
        }
    };

    // focused while enabled, it gives up the focus as it is disabled
    try dvui.testing.settle(Local.frame);
    try dvui.testing.moveTo("entry");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");
    Local.disabled = true;
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectNotFocused("entry");

    // a click, a key and a text reach nothing, and no list opens
    try dvui.testing.click(.left);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectNotFocused("entry");
    try Local.key(.down);
    try dvui.testing.writeText("typed");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("kept", Local.text);
    try std.testing.expect(!Local.changed);
    try std.testing.expect(!Local.opened);

    // Tab passes over it
    try dvui.testing.moveTo("before");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("before");
    try Local.key(.tab);
    try dvui.testing.expectFocused("after");
}

test "text dynamic buffer" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";

        // Set a limit that is not a multiple of the bin size
        const limit = realloc_bin_size * 5 / 2;

        var buffer: [limit]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buffer);
        var backing: []u8 = &.{};

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{
                .text = .{ .buffer_dynamic = .{
                    .backing = &backing,
                    .allocator = fba.allocator(),
                    .limit = limit,
                } },
            }, .{ .tag = "entry" });
            defer entry.deinit();

            entry.processEvents();
            entry.draw();
            text = entry.getText();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");

    const text = "This is some short sample text!";
    // limit should not be a multiple of the text length
    try std.testing.expect(Local.limit % text.len != 0);
    try std.testing.expect(realloc_bin_size % text.len != 0);

    try dvui.testing.writeText(text);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings(text, Local.text);

    for (0..@divFloor(Local.limit, text.len)) |_| {
        // Fill the internal buffer
        // This verifies that any OOM error is handled by writing past the buffer size
        try dvui.testing.writeText(text);
    }
    try dvui.testing.settle(Local.frame);

    const full_text_buffer = comptime blk: {
        var text_buf: []const u8 = text;
        while (text_buf.len < Local.limit) text_buf = text_buf ++ text;
        break :blk text_buf;
    }[0..Local.limit];
    try std.testing.expectEqualStrings(full_text_buffer, Local.text);
}

test "text buffer" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";

        // Set a limit that is not a multiple of the bin size
        const limit = realloc_bin_size * 5 / 2;

        var buffer: [limit]u8 = undefined;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{
                .text = .{ .buffer = &buffer },
            }, .{ .tag = "entry" });
            defer entry.deinit();

            entry.processEvents();
            entry.draw();
            text = entry.getText();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");

    const text = "This is some short sample text!";
    // limit should not be a multiple of the text length
    try std.testing.expect(Local.limit % text.len != 0);
    try std.testing.expect(realloc_bin_size % text.len != 0);

    try dvui.testing.writeText(text);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings(text, Local.text);

    for (0..@divFloor(Local.limit, text.len)) |_| {
        // Fill the internal buffer
        // This verifies that any OOM error is handled by writing past the buffer size
        try dvui.testing.writeText(text);
    }
    try dvui.testing.settle(Local.frame);

    const full_text_buffer = comptime blk: {
        var text_buf: []const u8 = text;
        while (text_buf.len < Local.limit) text_buf = text_buf ++ text;
        break :blk text_buf;
    }[0..Local.limit];
    try std.testing.expectEqualStrings(full_text_buffer, Local.text);
}

test "text array_list" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";
        var al: std.ArrayList(u8) = .empty;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .text = .{ .array_list = .{
                .backing = &al,
                .allocator = std.testing.allocator,
            } } }, .{ .tag = "entry" });
            defer entry.deinit();

            entry.processEvents();
            entry.draw();
            text = entry.getText();

            return .ok;
        }
    };

    defer Local.al.deinit(std.testing.allocator);

    _ = try dvui.testing.step(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    _ = try dvui.testing.step(Local.frame);
    try dvui.testing.expectFocused("entry");

    const text = "Testing text";
    try dvui.testing.writeText(text);
    _ = try dvui.testing.step(Local.frame);
    try std.testing.expectEqualStrings(text, Local.text);
}

test "text delete to line start and end" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    // testing.init pins the .windows keybind set, so the line-delete chord is
    // Ctrl+Shift+Backspace / Ctrl+Shift+Delete regardless of host OS
    var ctrl_shift: dvui.enums.Mod = .lcontrol;
    ctrl_shift.combine(.lshift);

    const Local = struct {
        var text: []const u8 = "";
        // When set, the frame replaces the buffer with this and clears the flag,
        // giving each case known starting point with the cursor at the end
        var reset: ?[]const u8 = null;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();

            if (reset) |s| {
                entry.textSet(s, false);
                reset = null;
            }

            entry.processEvents();
            entry.draw();
            text = entry.getText();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");

    // Delete to line start clears everything before the cursor
    // With the cursor at end of single-line entry, that empties the field
    Local.reset = "hello world";
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("hello world", Local.text);
    try dvui.testing.pressKey(.backspace, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("", Local.text);

    // Delete to line end clears everything from the cursor onward
    // With the cursor at start (Ctrl+Home), that empties the field
    Local.reset = "hello world";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.home, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.delete, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("", Local.text);

    // Mid-line delete to start removes only text left of cursor
    // The cursor sits just before 'w', so "hello " goes and "world" stays
    Local.reset = "hello world";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.home, .lcontrol);
    try dvui.testing.settle(Local.frame);
    for (0..6) |_| try dvui.testing.pressKey(.right, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.backspace, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("world", Local.text);

    // Mid-line delete to end removes only text right of the cursor
    // The cursor sits just after "hello", so " world" goes and "hello" stays
    Local.reset = "hello world";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.home, .lcontrol);
    try dvui.testing.settle(Local.frame);
    for (0..5) |_| try dvui.testing.pressKey(.right, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.delete, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("hello", Local.text);

    // Regression for the shift=false correction on the word binds
    // plain Ctrl+Backspace must still delete the previous word, not whole line
    Local.reset = "hello world";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.backspace, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("hello ", Local.text);
}

test "text delete to line start and end multiline" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    var ctrl_shift: dvui.enums.Mod = .lcontrol;
    ctrl_shift.combine(.lshift);

    const Local = struct {
        var text: []const u8 = "";
        var reset: ?[]const u8 = null;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .multiline = true }, .{ .tag = "entry" });
            defer entry.deinit();

            if (reset) |s| {
                entry.textSet(s, false);
                reset = null;
            }

            entry.processEvents();
            entry.draw();
            text = entry.getText();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");

    // Three lines: "abc" / "def" / "ghi"
    // Positioning uses line-boundary snaps (Ctrl+Home, Home, End, Up)
    // so it never depends on how many caret steps a newline costs

    // Delete to line start stops at the newline before the current line:
    // only the last line's text is removed, the earlier lines and newlines stay
    Local.reset = "abc\ndef\nghi";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.backspace, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("abc\ndef\n", Local.text);

    // Delete to line end stops at the newline after the current line:
    // only the first line's text is removed, its trailing newline and the rest stay
    Local.reset = "abc\ndef\nghi";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.home, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.delete, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("\ndef\nghi", Local.text);

    // On the middle line, delete to start with cursor at line end removes
    // exactly that line's content, leaving both surrounding newlines
    Local.reset = "abc\ndef\nghi";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.up, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.end, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.backspace, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("abc\n\nghi", Local.text);

    // Column 0 of a middle line: delete to start is no-op
    // It must not eat preceding newline and join with line above
    Local.reset = "abc\ndef\nghi";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.up, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.home, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.backspace, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("abc\ndef\nghi", Local.text);
    // Same cursor, delete to end removes the line's content
    // Confirms cursor really was at start of middle line
    try dvui.testing.pressKey(.delete, ctrl_shift);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("abc\n\nghi", Local.text);
}

test "undo and redo typing, a paste over a selection, a cut and a text set" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";
        var sel: TextLayoutWidget.Selection = .{};
        var can_undo = false;
        var set: ?[]const u8 = null;
        var replace: ?[]const u8 = null;
        var pasting = false;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();
            if (pasting) entry.paste_pending.* = true;
            pasting = false;
            if (set) |s| entry.textSet(s, false);
            if (replace) |s| entry.textReplace(s, false);
            set = null;
            replace = null;
            entry.processEvents();
            entry.draw();
            text = entry.textGet();
            sel = entry.textLayout.selection.*;
            can_undo = entry.canUndo();
            return .ok;
        }
        fn press(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
            try dvui.testing.pressKey(code, mod);
            try dvui.testing.settle(frame);
        }
        fn typeChars(s: []const u8) !void {
            for (s) |c| {
                try dvui.testing.writeText(&.{c});
                try dvui.testing.settle(frame);
            }
        }
    };

    try dvui.testing.settle(Local.frame);
    try Local.press(.tab, .none);
    try dvui.testing.expectFocused("entry");

    // a word typed is a step, the space after it with it
    try Local.typeChars("hello world");
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("hello ", Local.text);
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("", Local.text);
    try std.testing.expect(!Local.can_undo);
    try Local.press(.y, .lcontrol);
    try Local.press(.y, .lcontrol);
    try std.testing.expectEqualStrings("hello world", Local.text);
    try std.testing.expectEqual(11, Local.sel.cursor);

    // a paste over the whole text, undone, brings the selection back; the
    // pasted text arrives as `paste` leaves it, without the system's clipboard
    try Local.press(.a, .lcontrol);
    Local.pasting = true;
    try dvui.testing.writeText("X");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("X", Local.text);
    try Local.typeChars("Y");
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("X", Local.text);
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("hello world", Local.text);
    try std.testing.expectEqual(0, Local.sel.start);
    try std.testing.expectEqual(11, Local.sel.end);

    // a new change drops what could be redone
    try Local.press(.end, .none);
    try Local.typeChars("!");
    try Local.press(.y, .lcontrol);
    try std.testing.expectEqualStrings("hello world!", Local.text);

    // a cut, a deletion of a selection and a run of backspaces are a step
    // each; a cut sets the clipboard, which only the testing backend fakes
    if (dvui.backend.kind == .testing) {
        try Local.press(.a, .lcontrol);
        try Local.press(.x, .lcontrol);
        try std.testing.expectEqualStrings("", Local.text);
        try Local.press(.z, .lcontrol);
        try std.testing.expectEqualStrings("hello world!", Local.text);
    }
    try Local.press(.a, .lcontrol);
    try Local.press(.delete, .none);
    try std.testing.expectEqualStrings("", Local.text);
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("hello world!", Local.text);
    try Local.press(.end, .none);
    for (0..3) |_| try Local.press(.backspace, .none);
    try std.testing.expectEqualStrings("hello wor", Local.text);
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("hello world!", Local.text);

    // a text replaced by the program is a step, a text set starts anew
    Local.replace = "replaced";
    try dvui.testing.settle(Local.frame);
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("hello world!", Local.text);
    Local.set = "fresh";
    try dvui.testing.settle(Local.frame);
    try std.testing.expect(!Local.can_undo);
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("fresh", Local.text);
}

test "a history the program keeps, a buffer it changes, and no history" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{ .keybinds = .linux } });
    defer t.deinit();

    var ctrl_shift: dvui.enums.Mod = .lcontrol;
    ctrl_shift.combine(.lshift);

    const Local = struct {
        var buffer: [64]u8 = @splat(0);
        var history: TextEditHistory = undefined;
        var keep: InitOptions.Undo = .{ .history = &history };
        var text: []const u8 = "";
        var undo_unhandled = false;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .text = .{ .buffer = &buffer }, .undo = keep }, .{ .tag = "entry" });
            entry.processEvents();
            entry.draw();
            text = entry.textGet();
            entry.deinit();
            for (dvui.events()) |*e| {
                if (e.evt == .key and e.evt.key.code == .z and !e.handled) undo_unhandled = true;
            }
            return .ok;
        }
        fn press(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
            try dvui.testing.pressKey(code, mod);
            try dvui.testing.settle(frame);
        }
    };
    Local.history = .init(std.testing.allocator, .{});
    defer Local.history.deinit();

    try dvui.testing.settle(Local.frame);
    try Local.press(.tab, .none);
    try dvui.testing.writeText("abc");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("abc", Local.text);
    try std.testing.expect(Local.history.canUndo());

    // Linux redoes by Shift+Ctrl+Z
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("", Local.text);
    try Local.press(.z, ctrl_shift);
    try std.testing.expectEqualStrings("abc", Local.text);

    // the program changes its buffer: the history no longer fits and is dropped
    Local.buffer[1] = 'X';
    try dvui.testing.settle(Local.frame);
    try std.testing.expect(!Local.history.canUndo());
    try Local.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("aXc", Local.text);
    try std.testing.expect(!Local.undo_unhandled);

    // without a history, the keys are left to what holds the entry
    Local.keep = .none;
    try Local.press(.z, .lcontrol);
    try std.testing.expect(Local.undo_unhandled);
}

test "a character typed and filtered out leaves nothing to undo" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";
        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();
            entry.processEvents();
            entry.filterIn("0123456789");
            entry.draw();
            text = entry.textGet();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    for ("12a3") |c| {
        try dvui.testing.writeText(&.{c});
        try dvui.testing.settle(Local.frame);
    }
    try std.testing.expectEqualStrings("123", Local.text);
    try dvui.testing.pressKey(.z, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("", Local.text);
    try dvui.testing.pressKey(.y, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("123", Local.text);
}

test "paragraphStartBefore and paragraphStartAfter" {
    const txt = "ab\ncd\n\nef";
    try std.testing.expectEqual(0, paragraphStartBefore(txt, 0));
    try std.testing.expectEqual(0, paragraphStartBefore(txt, 2));
    try std.testing.expectEqual(0, paragraphStartBefore(txt, 3));
    try std.testing.expectEqual(3, paragraphStartBefore(txt, 5));
    try std.testing.expectEqual(3, paragraphStartBefore(txt, 6));
    try std.testing.expectEqual(6, paragraphStartBefore(txt, 7));
    try std.testing.expectEqual(7, paragraphStartBefore(txt, 9));
    try std.testing.expectEqual(3, paragraphStartAfter(txt, 0));
    try std.testing.expectEqual(3, paragraphStartAfter(txt, 2));
    try std.testing.expectEqual(6, paragraphStartAfter(txt, 3));
    try std.testing.expectEqual(7, paragraphStartAfter(txt, 6));
    try std.testing.expectEqual(9, paragraphStartAfter(txt, 7));
    try std.testing.expectEqual(9, paragraphStartAfter(txt, 9));
}

/// A multiline entry for the tests of the moves of the cursor, its text set
/// by `set` and what it shows read after each frame.
const MoveTest = struct {
    var text: []const u8 = "";
    var sel: TextLayoutWidget.Selection = .{};
    var set: ?[]const u8 = null;
    var scroll_y: f32 = 0;
    var page_lines: f32 = 0;

    fn frame() !dvui.App.Result {
        var entry: TextEntryWidget = undefined;
        entry.init(@src(), .{ .multiline = true }, .{
            .tag = "entry",
            .min_size_content = .{ .w = 200, .h = 100 },
            .max_size_content = .{ .w = 200, .h = 100 },
        });
        if (set) |s| entry.textSet(s, false);
        set = null;
        entry.processEvents();
        entry.draw();
        text = entry.textGet();
        sel = entry.textLayout.selection.*;
        scroll_y = entry.scroll.si.viewport.y;
        page_lines = @floor(entry.scroll.si.viewport.h / entry.textLayout.data().options.fontGet().lineHeight());
        entry.deinit();
        return .ok;
    }
    fn press(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }
    fn typeChars(s: []const u8) !void {
        for (s) |c| {
            try dvui.testing.writeText(&.{c});
            try dvui.testing.settle(frame);
        }
    }
    fn start(txt: []const u8) !void {
        try dvui.testing.settle(frame);
        try press(.tab, .none);
        try dvui.testing.expectFocused("entry");
        set = txt;
        try dvui.testing.settle(frame);
        try press(.home, .lcontrol);
    }
    fn expectCursor(at: usize) !void {
        try std.testing.expectEqual(at, sel.cursor);
        try std.testing.expectEqual(at, sel.start);
        try std.testing.expectEqual(at, sel.end);
    }
    fn expectSelected(start_at: usize, end_at: usize, cursor_at: usize) !void {
        try std.testing.expectEqual(start_at, sel.start);
        try std.testing.expectEqual(end_at, sel.end);
        try std.testing.expectEqual(cursor_at, sel.cursor);
    }
};

test "Ctrl+Up and Ctrl+Down move by paragraph, with Shift selecting" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    var ctrl_shift: dvui.enums.Mod = .lcontrol;
    ctrl_shift.combine(.lshift);

    // paragraphs start at 0, 3, 6 (an empty one) and 7; the text ends at 9
    try MoveTest.start("ab\ncd\n\nef");
    for ([_]usize{ 3, 6, 7, 9, 9 }) |at| {
        try MoveTest.press(.down, .lcontrol);
        try MoveTest.expectCursor(at);
    }
    for ([_]usize{ 7, 6, 3, 0, 0 }) |at| {
        try MoveTest.press(.up, .lcontrol);
        try MoveTest.expectCursor(at);
    }

    // from within a paragraph, up goes to its start
    try MoveTest.press(.down, .lcontrol);
    try MoveTest.press(.right, .none);
    try MoveTest.expectCursor(4);
    try MoveTest.press(.up, .lcontrol);
    try MoveTest.expectCursor(3);

    // Shift extends the selection from where it started, back past it too
    try MoveTest.press(.down, ctrl_shift);
    try MoveTest.press(.down, ctrl_shift);
    try MoveTest.expectSelected(3, 7, 7);
    try MoveTest.press(.up, ctrl_shift);
    try MoveTest.expectSelected(3, 6, 6);
    try MoveTest.press(.up, ctrl_shift);
    try MoveTest.press(.up, ctrl_shift);
    try MoveTest.expectSelected(0, 3, 0);

    // a move without Shift drops the selection
    try MoveTest.press(.down, .lcontrol);
    try MoveTest.expectCursor(3);
}

test "a move by paragraph ends a step of typing" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    try MoveTest.start("one\ntwo");
    try MoveTest.press(.end, .lcontrol);
    try MoveTest.typeChars("xy");
    try MoveTest.press(.up, .lcontrol);
    try MoveTest.expectCursor(4);
    try MoveTest.typeChars("z");
    try std.testing.expectEqualStrings("one\nztwoxy", MoveTest.text);
    try MoveTest.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("one\ntwoxy", MoveTest.text);
    try MoveTest.press(.z, .lcontrol);
    try std.testing.expectEqualStrings("one\ntwo", MoveTest.text);
}

test "Page Up and Page Down move the cursor a page and scroll with it" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    // fifty lines of four bytes each: "l00\n" "l01\n" ...
    var buf: [200]u8 = undefined;
    for (0..50) |i| _ = try std.fmt.bufPrint(buf[i * 4 ..][0..4], "l{d:0>2}\n", .{i});
    try MoveTest.start(buf[0..199]);

    try MoveTest.press(.page_down, .none);
    const page: usize = @intFromFloat(MoveTest.page_lines);
    try std.testing.expect(page >= 1 and page < 49);
    try MoveTest.expectCursor(page * 4);
    try std.testing.expect(MoveTest.scroll_y > 0);

    try MoveTest.press(.page_down, .none);
    try MoveTest.expectCursor(2 * page * 4);
    try MoveTest.press(.page_up, .none);
    try MoveTest.expectCursor(page * 4);
    try MoveTest.press(.page_up, .none);
    try MoveTest.expectCursor(0);
    try std.testing.expectEqual(0, MoveTest.scroll_y);

    // Shift extends the selection
    try MoveTest.press(.page_down, .lshift);
    try MoveTest.expectSelected(0, page * 4, page * 4);
    try MoveTest.press(.page_up, .lshift);
    try MoveTest.expectCursor(0);

    // past the last line the cursor stops at the end, before the first on the
    // first line, where it keeps its place across: at most after "l49"
    for (0..50) |_| try MoveTest.press(.page_down, .none);
    try MoveTest.expectCursor(199);
    for (0..50) |_| try MoveTest.press(.page_up, .none);
    try std.testing.expect(MoveTest.sel.cursor <= 3);
    try MoveTest.expectCursor(MoveTest.sel.cursor);
}

test "Mac's keys: Option+Page Down moves the cursor, Page Down alone scrolls" {
    var t = try dvui.testing.init(.{ .window_init_opts = .{ .keybinds = .mac } });
    defer t.deinit();

    var buf: [200]u8 = undefined;
    for (0..50) |i| _ = try std.fmt.bufPrint(buf[i * 4 ..][0..4], "l{d:0>2}\n", .{i});
    try MoveTest.start(buf[0..199]);
    try MoveTest.press(.up, .lcommand);
    try MoveTest.press(.down, .none);
    try MoveTest.expectCursor(4);

    const page: usize = @intFromFloat(MoveTest.page_lines);
    try MoveTest.press(.page_down, .lalt);
    try MoveTest.expectCursor(4 + page * 4);
    try MoveTest.press(.page_up, .lshift);
    try MoveTest.expectSelected(4, 4 + page * 4, 4);

    // Page Down alone scrolls and leaves the cursor
    try MoveTest.press(.up, .lcommand);
    try MoveTest.press(.page_down, .none);
    try MoveTest.expectCursor(0);
    try std.testing.expect(MoveTest.scroll_y > 0);
}

test "the caret's rect follows the text as it is typed and scrolled, and the input method's rect is the caret's" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const Local = struct {
        var caret: ?Rect.Natural = null;
        var input: ?Rect.Natural = null;
        var entry_rect: Rect.Natural = .{};
        var cursor: ?usize = null;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();
            if (cursor) |c| entry.textLayout.selection.moveCursor(c, false);
            if (cursor != null) entry.textLayout.scroll_to_cursor = true;
            cursor = null;
            entry.processEvents();
            try std.testing.expectEqual(null, entry.caretRect());
            entry.draw();
            caret = entry.caretRect();
            input = dvui.currentWindow().textInputRequested();
            entry_rect = entry.data().borderRectScale().r.toNatural();
            return .ok;
        }
    };
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    const empty = Local.caret.?;
    try std.testing.expect(Local.entry_rect.contains(empty.topLeft()));

    try dvui.testing.writeText("abc");
    try dvui.testing.settle(Local.frame);
    const typed = Local.caret.?;
    try std.testing.expect(typed.x > empty.x);
    try std.testing.expectEqual(empty.y, typed.y);
    try std.testing.expectEqual(typed.x, Local.input.?.x);
    try std.testing.expectEqual(typed.h, Local.input.?.h);

    // a text longer than the entry scrolls, and the caret stays in view
    for (0..10) |_| try dvui.testing.writeText("abcdefghij");
    try dvui.testing.settle(Local.frame);
    const scrolled = Local.caret.?;
    try std.testing.expect(scrolled.x <= Local.entry_rect.x + Local.entry_rect.w);
    try std.testing.expect(scrolled.x > typed.x);
    try std.testing.expect(Local.entry_rect.contains(Local.input.?.topLeft()));

    // back at the start, the text scrolls back
    Local.cursor = 0;
    try dvui.testing.settle(Local.frame);
    try std.testing.expectApproxEqAbs(empty.x, Local.caret.?.x, 0.01);
}

test "marks move with what is typed, and a box is passed, typed beside and deleted whole" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const Local = struct {
        var marks = [_]Mark{
            .{ .start = 0, .end = 2, .kind = .{ .style = .{ .color_text = .{ .color = .red } } } },
            .{ .start = 3, .end = 6, .kind = .{ .box = .{ .size = .{ .w = 30, .h = 10 } } } },
        };
        var cursor: ?usize = null;
        var text: []const u8 = "";
        var box: ?MarkBox = null;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .text_initial = "ab #12 cd", .marks = &marks }, .{ .tag = "entry" });
            defer entry.deinit();
            if (cursor) |c| entry.textLayout.selection.moveCursor(c, false);
            cursor = null;
            entry.processEvents();
            entry.drawBeforeText();
            box = null;
            while (entry.drawText()) |b| {
                box = b;
                var pill = dvui.box(@src(), .{}, .{ .rect = b.box.rect, .id_extra = b.index });
                pill.deinit();
            }
            entry.drawAfterText();
            text = entry.textGet();
            return .ok;
        }

        fn typeAt(at: usize, txt: []const u8) !void {
            cursor = at;
            try dvui.testing.settle(frame);
            try dvui.testing.writeText(txt);
            try dvui.testing.settle(frame);
        }

        fn expectMarks(style: [2]usize, box_range: [2]usize) !void {
            try std.testing.expectEqual(style, [2]usize{ marks[0].start, marks[0].end });
            try std.testing.expectEqual(box_range, [2]usize{ marks[1].start, marks[1].end });
        }
    };
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqual(1, Local.box.?.index);
    try std.testing.expectEqual(30, Local.box.?.box.rect.w);

    // text typed at a range's start is before it, and within it is in it
    try Local.typeAt(0, "x");
    try std.testing.expectEqualStrings("xab #12 cd", Local.text);
    try Local.expectMarks(.{ 1, 3 }, .{ 4, 7 });
    try Local.typeAt(2, "y");
    try std.testing.expectEqualStrings("xayb #12 cd", Local.text);
    try Local.expectMarks(.{ 1, 4 }, .{ 5, 8 });
    // at its end it is after it
    try Local.typeAt(4, "w");
    try std.testing.expectEqualStrings("xaybw #12 cd", Local.text);
    try Local.expectMarks(.{ 1, 4 }, .{ 6, 9 });

    // the cursor passes the box as one character
    Local.cursor = 6;
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.right, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.writeText("z");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("xaybw #12z cd", Local.text);
    try Local.expectMarks(.{ 1, 4 }, .{ 6, 9 });

    // a Backspace after the box deletes all of it
    Local.cursor = 9;
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.backspace, .none);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("xaybw z cd", Local.text);
    try std.testing.expect(Local.marks[1].empty());
    try std.testing.expectEqual(null, Local.box);
    try Local.expectMarks(.{ 1, 4 }, .{ 6, 6 });
}

test "a cursor within a box types after it, and Delete before a box deletes all of it" {
    var marks = [_]Mark{.{ .start = 2, .end = 5, .kind = .{ .box = .{ .size = .{ .w = 30, .h = 10 } } } }};
    var m = marks[0];
    try std.testing.expectEqual(Mark{ .start = 2, .end = 5, .kind = m.kind }, m.moved(5, 5, 1));
    try std.testing.expectEqual(Mark{ .start = 3, .end = 6, .kind = m.kind }, m.moved(2, 2, 1));
    try std.testing.expectEqual(Mark{ .start = 2, .end = 2, .kind = m.kind }, m.moved(3, 4, 0));
    try std.testing.expectEqual(Mark{ .start = 1, .end = 1, .kind = m.kind }, m.moved(1, 6, 0));
    m.kind = .{ .style = .{} };
    try std.testing.expectEqual(Mark{ .start = 2, .end = 4, .kind = m.kind }, m.moved(3, 4, 0));
    try std.testing.expectEqual(Mark{ .start = 2, .end = 3, .kind = m.kind }, m.moved(3, 6, 0));
    try std.testing.expectEqual(Mark{ .start = 1, .end = 3, .kind = m.kind }, m.moved(1, 3, 0));

    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const Local = struct {
        var ms: []Mark = &.{};
        var cursor: ?usize = null;
        var text: []const u8 = "";

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .text_initial = "a [b] c", .marks = ms }, .{ .tag = "entry" });
            defer entry.deinit();
            if (cursor) |c| entry.textLayout.selection.cursor = c;
            if (cursor) |c| entry.textLayout.selection.start = c;
            if (cursor) |c| entry.textLayout.selection.end = c;
            cursor = null;
            entry.processEvents();
            entry.draw();
            text = entry.textGet();
            return .ok;
        }
    };
    Local.ms = &marks;
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);

    // a cursor set within the box, and typed at before the layout moved it
    Local.cursor = 3;
    try dvui.testing.writeText("x");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("a [b]x c", Local.text);

    Local.cursor = 2;
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.delete, .none);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("a x c", Local.text);
    try std.testing.expect(marks[0].empty());
}

test "the text an input method composes replaces itself until it is committed" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const Local = struct {
        var text: []const u8 = "";
        var composed: ?TextLayoutWidget.Region = null;
        var selection: TextLayoutWidget.Selection = .{};

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .text_initial = "ab" }, .{ .tag = "entry" });
            defer entry.deinit();
            entry.processEvents();
            entry.draw();
            text = entry.textGet();
            composed = entry.composing();
            selection = entry.textLayout.selection.*;
            return .ok;
        }

        fn compose(txt: []const u8) !void {
            _ = try dvui.currentWindow().addEventText(.{ .text = txt, .selected = true, .composing = true });
            try dvui.testing.settle(frame);
        }
    };
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.right, .none);
    try dvui.testing.pressKey(.right, .none);
    try dvui.testing.settle(Local.frame);

    try Local.compose("k");
    try std.testing.expectEqualStrings("abk", Local.text);
    try std.testing.expectEqual(TextLayoutWidget.Region{ .start = 2, .end = 3 }, Local.composed.?);
    // it is not selected, and the caret is after it
    const sel = Local.selection;
    try std.testing.expectEqual([3]usize{ 3, 3, 3 }, [3]usize{ sel.start, sel.end, sel.cursor });

    try Local.compose("ka");
    try std.testing.expectEqualStrings("abka", Local.text);
    try std.testing.expectEqual(TextLayoutWidget.Region{ .start = 2, .end = 4 }, Local.composed.?);

    try dvui.testing.writeText("\u{304b}");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("ab\u{304b}", Local.text);
    try std.testing.expectEqual(null, Local.composed);

    // one that is cancelled leaves nothing
    try Local.compose("n");
    try Local.compose("");
    try std.testing.expectEqualStrings("ab\u{304b}", Local.text);
    try std.testing.expectEqual(null, Local.composed);
}

test "keys passed are left to what holds the entry" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const Local = struct {
        var passed: usize = 0;
        var text: []const u8 = "";

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{ .multiline = true, .text_initial = "a\nb", .pass_keys = &.{ .up, .tab } }, .{
                .tag = "entry",
            });
            defer entry.deinit();
            entry.processEvents();
            entry.draw();
            text = entry.textGet();
            for (dvui.events()) |*e| {
                if (e.handled or e.evt != .key or e.evt.key.action != .down) continue;
                if (e.evt.key.code == .up or e.evt.key.code == .tab) {
                    e.handle(@src(), entry.data());
                    passed += 1;
                }
            }
            return .ok;
        }
    };
    try dvui.testing.settle(Local.frame);
    dvui.focusWidget(dvui.tagGet("entry").?.id, null, null);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.up, .none);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.pressKey(.down, .none);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqual(2, Local.passed);
    try dvui.testing.expectFocused("entry");
}

test "a letter with its combining marks and an emoji of several code points are one step and one Backspace" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Local = struct {
        var text: []const u8 = "";
        var reset: ?[]const u8 = null;

        fn frame() !dvui.App.Result {
            var entry: TextEntryWidget = undefined;
            entry.init(@src(), .{}, .{ .tag = "entry" });
            defer entry.deinit();

            if (reset) |s| {
                entry.textSet(s, false);
                reset = null;
            }

            entry.processEvents();
            entry.draw();
            text = entry.getText();
            return .ok;
        }
    };

    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.tab, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.expectFocused("entry");

    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    const cases = [_]struct { text: []const u8, after_backspace: []const u8 }{
        // a name with a combining diaeresis
        .{ .text = "Zoe\u{308}", .after_backspace = "Zo" },
        // a name with two combining marks on one letter
        .{ .text = "Nguye\u{302}\u{303}n", .after_backspace = "Nguye\u{302}\u{303}" },
        .{ .text = "a" ++ family, .after_backspace = "a" },
        .{ .text = "\u{1F44D}\u{1F3FD}", .after_backspace = "" },
    };
    for (cases) |case| {
        Local.reset = case.text;
        try dvui.testing.settle(Local.frame);
        try dvui.testing.pressKey(.backspace, .none);
        try dvui.testing.settle(Local.frame);
        try std.testing.expectEqualStrings(case.after_backspace, Local.text);
    }

    // one step right goes past a letter and its mark, and Delete takes the emoji whole
    Local.reset = "e\u{301}" ++ family ++ "x";
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.home, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.right, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.writeText("|");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("e\u{301}|" ++ family ++ "x", Local.text);
    try dvui.testing.pressKey(.delete, .none);
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("e\u{301}|x", Local.text);

    // one step left goes back over the emoji and over the letter with its mark
    Local.reset = "e\u{301}" ++ family;
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.end, .lcontrol);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.left, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.writeText("|");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("e\u{301}|" ++ family, Local.text);
    try dvui.testing.pressKey(.left, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.pressKey(.left, .none);
    try dvui.testing.settle(Local.frame);
    try dvui.testing.writeText("<");
    try dvui.testing.settle(Local.frame);
    try std.testing.expectEqualStrings("<e\u{301}|" ++ family, Local.text);
}
