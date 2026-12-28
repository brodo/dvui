//! The changes made to a text, which can be undone and redone.
//!
//! A history holds no text: it is told of each change before the change is
//! made, as the bytes `text[start..end]` replaced by `inserted`, and `undo`
//! and `redo` return the `Edit` that takes the text back or forward, which
//! the owner of the text makes. `TextEntryWidget` keeps one for its text,
//! and a program that edits a text itself can keep one the same way.
//!
//! Changes are joined into steps as the systems join them: a run of typing
//! is one step until a word ends, the caret moves, or the typing pauses
//! longer than `Options.pause_ns`; a run of Backspace or of Delete is one
//! step the same way; a paste, a cut, a deletion of a selection and a
//! replacement are each a step of their own.
const std = @import("std");

const TextEditHistory = @This();

pub const Options = struct {
    /// The most steps kept; the oldest is dropped past it.
    max_steps: usize = 100,
    /// The most bytes kept across the steps, removed and inserted; the
    /// oldest steps are dropped past it, and a step larger than this alone
    /// drops the whole history.
    max_bytes: usize = 1 << 20,
    /// A pause in typing longer than this starts a new step.
    pause_ns: i128 = std.time.ns_per_s,
};

/// Where the caret and the selection are, as byte offsets into the text.
pub const Selection = struct {
    start: usize = 0,
    cursor: usize = 0,
    end: usize = 0,

    pub fn caret(at: usize) Selection {
        return .{ .start = at, .cursor = at, .end = at };
    }
};

/// What a change is, which decides whether it joins the step before it.
pub const Kind = enum {
    /// A character typed: joins a run of typing.
    typing,
    /// A character before the caret deleted: joins a run of them.
    delete_backward,
    /// A character after the caret deleted: joins a run of them.
    delete_forward,
    /// Any other change (a paste, a cut, a replacement): a step of its own.
    other,
    /// A part of the change recorded just before, as typing over a
    /// selection is a deletion and then an insertion: joins that step.
    join,
};

/// A change to make to the text: `text[start..end]` replaced by `inserted`,
/// then the selection set to `selection`. `inserted` is owned by the
/// history and valid until its next call.
pub const Edit = struct {
    start: usize,
    end: usize,
    inserted: []const u8,
    selection: Selection,
};

const Step = struct {
    start: usize,
    removed: []u8,
    inserted: []u8,
    sel_before: Selection,
    sel_after: Selection,
    kind: Kind,
    time_ns: i128,

    fn bytes(self: Step) usize {
        return self.removed.len + self.inserted.len;
    }
};

gpa: std.mem.Allocator,
options: Options,
steps: std.ArrayList(Step) = .empty,
/// `steps[0..done]` can be undone, `steps[done..]` redone.
done: usize = 0,
/// Whether the last step done can take the next change.
open: bool = false,
bytes: usize = 0,
/// The hash of the text as the history last left it, see `check` and `seen`.
text_hash: u64 = 0,

pub fn init(gpa: std.mem.Allocator, options: Options) TextEditHistory {
    return .{ .gpa = gpa, .options = options };
}

pub fn deinit(self: *TextEditHistory) void {
    for (self.steps.items) |s| self.free(s);
    self.steps.deinit(self.gpa);
    self.* = undefined;
}

/// Drop every step, as when a program sets a text anew.
pub fn clear(self: *TextEditHistory) void {
    for (self.steps.items) |s| self.free(s);
    self.steps.clearRetainingCapacity();
    self.done = 0;
    self.open = false;
    self.bytes = 0;
}

pub fn canUndo(self: *const TextEditHistory) bool {
    return self.done > 0;
}

pub fn canRedo(self: *const TextEditHistory) bool {
    return self.done < self.steps.items.len;
}

/// End the step under way, so that the next change starts one.
pub fn seal(self: *TextEditHistory) void {
    self.open = false;
}

/// Note `text` as it is after the changes told: a later `check` with
/// another text drops the history.
pub fn seen(self: *TextEditHistory, text: []const u8) void {
    if (self.steps.items.len == 0) return;
    self.text_hash = std.hash.Wyhash.hash(0, text);
}

/// Drop the history if `text` is not the one `seen` last noted: it was
/// changed by what the history wasn't told of, and its steps no longer fit.
pub fn check(self: *TextEditHistory, text: []const u8) void {
    if (self.steps.items.len == 0) return;
    if (std.hash.Wyhash.hash(0, text) != self.text_hash) self.clear();
}

/// Tell the history of a change before it is made to `text`: the bytes
/// `text[start..end]` are replaced by `inserted`, with the selection
/// `sel_before` before it and `sel_after` after it, at `now_ns`. A history
/// that runs out of memory is dropped.
pub fn change(
    self: *TextEditHistory,
    text: []const u8,
    start: usize,
    end: usize,
    inserted: []const u8,
    sel_before: Selection,
    sel_after: Selection,
    kind: Kind,
    now_ns: i128,
) void {
    if (start == end and inserted.len == 0) return;
    self.changeOrFail(text, start, end, inserted, sel_before, sel_after, kind, now_ns) catch {
        self.clear();
    };
}

fn changeOrFail(
    self: *TextEditHistory,
    text: []const u8,
    start: usize,
    end: usize,
    inserted: []const u8,
    sel_before: Selection,
    sel_after: Selection,
    kind: Kind,
    now_ns: i128,
) std.mem.Allocator.Error!void {
    // what can be redone is gone with a new change
    while (self.steps.items.len > self.done) self.free(self.steps.pop().?);

    if (self.joins(text, start, end, inserted, sel_before, kind, now_ns)) {
        const last = &self.steps.items[self.done - 1];
        try self.merge(last, text, start, end, inserted);
        last.sel_after = sel_after;
        last.time_ns = now_ns;
    } else {
        const removed = try self.gpa.dupe(u8, text[start..end]);
        errdefer self.gpa.free(removed);
        const ins = try self.gpa.dupe(u8, inserted);
        errdefer self.gpa.free(ins);
        try self.steps.append(self.gpa, .{
            .start = start,
            .removed = removed,
            .inserted = ins,
            .sel_before = sel_before,
            .sel_after = sel_after,
            .kind = if (kind == .join) .other else kind,
            .time_ns = now_ns,
        });
        self.bytes += removed.len + ins.len;
        self.done += 1;
    }
    self.open = true;

    const last = self.steps.items[self.done - 1];
    if (last.bytes() > self.options.max_bytes) {
        self.clear();
        return;
    }
    while (self.steps.items.len > 1 and
        (self.steps.items.len > self.options.max_steps or self.bytes > self.options.max_bytes))
    {
        self.free(self.steps.orderedRemove(0));
        self.done -= 1;
    }
}

/// Whether the change joins the step done last.
fn joins(
    self: *const TextEditHistory,
    text: []const u8,
    start: usize,
    end: usize,
    inserted: []const u8,
    sel_before: Selection,
    kind: Kind,
    now_ns: i128,
) bool {
    if (!self.open or self.done == 0) return false;
    const last = self.steps.items[self.done - 1];
    if (kind == .join) return true;
    if (kind != last.kind) return false;
    if (!std.meta.eql(sel_before, last.sel_after)) return false;
    if (now_ns - last.time_ns > self.options.pause_ns) return false;
    const last_end = last.start + last.inserted.len;
    switch (kind) {
        .typing => {
            if (start != end or start != last_end) return false;
            // a word typed after a space starts a step
            const prev_space = last_end > 0 and isSpace(text[last_end - 1]);
            const next_space = inserted.len > 0 and isSpace(inserted[0]);
            return !(prev_space and !next_space);
        },
        .delete_backward => return inserted.len == 0 and end == last.start,
        .delete_forward => return inserted.len == 0 and start == last.start,
        .other, .join => return false,
    }
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// Make `last` the one replacement that is `last` and then the change
/// `text[start..end]` to `inserted`, where `text` is the text after `last`.
fn merge(
    self: *TextEditHistory,
    last: *Step,
    text: []const u8,
    start: usize,
    end: usize,
    inserted: []const u8,
) std.mem.Allocator.Error!void {
    const a_end = last.start + last.inserted.len;
    const u_start = @min(last.start, start);
    const u_end = @max(a_end, end);
    const removed = try std.mem.concat(self.gpa, u8, &.{
        text[u_start..last.start], last.removed, text[a_end..u_end],
    });
    errdefer self.gpa.free(removed);
    const ins = try std.mem.concat(self.gpa, u8, &.{
        text[u_start..start], inserted, text[end..u_end],
    });
    self.bytes -= last.bytes();
    self.free(last.*);
    last.start = u_start;
    last.removed = removed;
    last.inserted = ins;
    self.bytes += last.bytes();
}

/// The edit that undoes the last step done, or null if there is none.
pub fn undo(self: *TextEditHistory) ?Edit {
    if (self.done == 0) return null;
    self.open = false;
    self.done -= 1;
    const s = self.steps.items[self.done];
    return .{
        .start = s.start,
        .end = s.start + s.inserted.len,
        .inserted = s.removed,
        .selection = s.sel_before,
    };
}

/// The edit that redoes the last step undone, or null if there is none.
pub fn redo(self: *TextEditHistory) ?Edit {
    if (self.done == self.steps.items.len) return null;
    self.open = false;
    const s = self.steps.items[self.done];
    self.done += 1;
    return .{
        .start = s.start,
        .end = s.start + s.removed.len,
        .inserted = s.inserted,
        .selection = s.sel_after,
    };
}

fn free(self: *TextEditHistory, s: Step) void {
    self.gpa.free(s.removed);
    self.gpa.free(s.inserted);
}

/// Apply `edit` to a text held in `buf`, for tests.
fn apply(buf: *std.ArrayList(u8), edit: Edit) !void {
    try buf.replaceRange(std.testing.allocator, edit.start, edit.end - edit.start, edit.inserted);
}

/// Type `chars` one by one at the end of `buf`, telling `h`.
fn typeChars(h: *TextEditHistory, buf: *std.ArrayList(u8), chars: []const u8, now_ns: i128) !void {
    for (chars) |c| {
        const at = buf.items.len;
        h.change(buf.items, at, at, &.{c}, .caret(at), .caret(at + 1), .typing, now_ns);
        try buf.append(std.testing.allocator, c);
    }
}

test "a run of typing is a step for each word" {
    var h: TextEditHistory = .init(std.testing.allocator, .{});
    defer h.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    try typeChars(&h, &buf, "hello world", 0);
    try std.testing.expectEqual(2, h.steps.items.len);

    var e = h.undo().?;
    try apply(&buf, e);
    try std.testing.expectEqualStrings("hello ", buf.items);
    try std.testing.expectEqual(Selection.caret(6), e.selection);

    e = h.undo().?;
    try apply(&buf, e);
    try std.testing.expectEqualStrings("", buf.items);
    try std.testing.expectEqual(null, h.undo());

    try apply(&buf, h.redo().?);
    try apply(&buf, h.redo().?);
    try std.testing.expectEqualStrings("hello world", buf.items);
    try std.testing.expectEqual(null, h.redo());
}

test "a pause, a move of the caret and a change of kind each start a step" {
    var h: TextEditHistory = .init(std.testing.allocator, .{ .pause_ns = 1000 });
    defer h.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    try typeChars(&h, &buf, "ab", 0);
    try typeChars(&h, &buf, "cd", 5000);
    try std.testing.expectEqual(2, h.steps.items.len);

    // a caret moved to the start
    h.change(buf.items, 0, 0, "x", .caret(0), .caret(1), .typing, 5000);
    try buf.insert(std.testing.allocator, 0, 'x');
    try std.testing.expectEqual(3, h.steps.items.len);

    // two backspaces at the end are one step
    for (0..2) |_| {
        const n = buf.items.len;
        h.change(buf.items, n - 1, n, "", .caret(n), .caret(n - 1), .delete_backward, 5000);
        _ = buf.pop();
    }
    try std.testing.expectEqual(4, h.steps.items.len);
    try std.testing.expectEqualStrings("xab", buf.items);

    try apply(&buf, h.undo().?);
    try std.testing.expectEqualStrings("xabcd", buf.items);
    try apply(&buf, h.undo().?);
    try std.testing.expectEqualStrings("abcd", buf.items);
}

test "typing over a selection is one step, and a new change drops the redo" {
    var h: TextEditHistory = .init(std.testing.allocator, .{});
    defer h.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try buf.appendSlice(std.testing.allocator, "one two");

    // "two" selected, replaced by typing "3" and "4"
    const sel: Selection = .{ .start = 4, .cursor = 7, .end = 7 };
    h.change(buf.items, 4, 7, "", sel, .caret(4), .typing, 0);
    buf.shrinkRetainingCapacity(4);
    h.change(buf.items, 4, 4, "3", .caret(4), .caret(5), .join, 0);
    try buf.append(std.testing.allocator, '3');
    try typeChars(&h, &buf, "4", 0);
    try std.testing.expectEqual(1, h.steps.items.len);

    const e = h.undo().?;
    try apply(&buf, e);
    try std.testing.expectEqualStrings("one two", buf.items);
    try std.testing.expectEqual(sel, e.selection);

    try apply(&buf, h.redo().?);
    try apply(&buf, h.undo().?);
    try typeChars(&h, &buf, "!", 0);
    try std.testing.expect(!h.canRedo());
}

test "the limits drop the oldest steps, and a text changed outside drops all" {
    var h: TextEditHistory = .init(std.testing.allocator, .{ .max_steps = 2, .max_bytes = 8 });
    defer h.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    for ([_][]const u8{ "a", "b", "c" }) |s| {
        const n = buf.items.len;
        h.change(buf.items, n, n, s, .caret(n), .caret(n + 1), .other, 0);
        try buf.appendSlice(std.testing.allocator, s);
    }
    try std.testing.expectEqual(2, h.steps.items.len);

    // larger than max_bytes alone
    h.change(buf.items, 0, 3, "123456789", .caret(0), .caret(9), .other, 0);
    try std.testing.expect(!h.canUndo());

    h.change(buf.items, 3, 3, "d", .caret(3), .caret(4), .other, 0);
    try buf.append(std.testing.allocator, 'd');
    h.seen(buf.items);
    h.check(buf.items);
    try std.testing.expect(h.canUndo());
    h.check("something else");
    try std.testing.expect(!h.canUndo());
}
