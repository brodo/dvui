//! The system's dialog to open a file, files or a folder, or to choose where to save, asked for
//! without blocking.
//!
//! `dvui.fileDialogShow` asks in a frame and returns at once. The backend shows the system's
//! dialog, modal to the window where the system allows, and the program goes on drawing frames.
//! When the person answers, the answer is handed to the window from whatever thread the system
//! answers on, `dvui.refresh` wakes the window, and `dvui.fileDialogAnswer` takes it in a later
//! frame, by the id the request was made with.
//!
//! A backend that has no such dialog answers `.failed` with `.unsupported`. A window that goes
//! away before the answer drops it when it comes. The blocking dialogs of `native_dialogs.zig`
//! are apart from this.

pub const Kind = enum {
    /// Open one file.
    open_file,
    /// Open one file or more.
    open_files,
    /// Choose a folder.
    open_folder,
    /// Choose a file to save to, that may not exist yet.
    save_file,
};

pub const Filter = struct {
    /// What the person reads, as "Images".
    name: []const u8,
    /// Extensions without their dot, apart by ';', as "png;jpg", or "*" for every file.
    pattern: []const u8,
};

pub const Request = struct {
    kind: Kind,
    /// The dialog's title, where the system shows one.
    title: ?[]const u8 = null,
    /// The label of the button that accepts, as "Export", where the system allows.
    accept_label: ?[]const u8 = null,
    /// The label of the button that cancels, where the system allows.
    cancel_label: ?[]const u8 = null,
    /// The types of file shown. Ignored for `.open_folder`.
    filters: []const Filter = &.{},
    /// The folder the dialog starts in. The system may start elsewhere.
    folder: ?[]const u8 = null,
    /// The name proposed for `.save_file`. Ignored for the others.
    name: ?[]const u8 = null,
};

pub const Answer = struct {
    id: dvui.Id,
    outcome: Outcome,
    /// The index in `Request.filters` of the filter chosen in the dialog, where the system says.
    filter: ?usize = null,
    /// Owns what `outcome` holds.
    gpa: std.mem.Allocator,

    pub const Outcome = union(enum) {
        /// The paths chosen: one, except for `.open_files`.
        chosen: []const [:0]const u8,
        /// The person cancelled, or chose nothing.
        cancelled,
        failed: Failure,
    };

    pub const Failure = struct {
        reason: Reason,
        /// What the system said, where it said something.
        message: []const u8,

        pub const Reason = enum {
            /// The backend has no such dialog.
            unsupported,
            /// The system could not show the dialog.
            system,
            /// Memory ran out while the answer was made.
            out_of_memory,
        };
    };

    /// Frees what the answer holds. The caller owns an answer it took with
    /// `dvui.fileDialogAnswer`, and calls this once it is done with it.
    pub fn deinit(self: *Answer) void {
        switch (self.outcome) {
            .chosen => |paths| {
                for (paths) |p| self.gpa.free(p);
                self.gpa.free(paths);
            },
            .cancelled => {},
            .failed => |f| self.gpa.free(f.message),
        }
        self.* = undefined;
    }
};

/// A filter as C reads one: the layout of `SDL_DialogFileFilter`.
pub const CFilter = extern struct {
    name: [*:0]const u8,
    pattern: [*:0]const u8,
};

/// A request as a backend reads it, from `Backend.fileDialogShow` until it calls `finish`.
pub const Pending = struct {
    kind: Kind,
    title: ?[:0]const u8,
    accept_label: ?[:0]const u8,
    cancel_label: ?[:0]const u8,
    /// Where the dialog starts: the folder, ending in a separator, or for `.save_file` with a
    /// name the folder and the name, or the name alone.
    location: ?[:0]const u8,
    filters: []const CFilter,

    id: dvui.Id,
    inbox: *Inbox,
    /// Owns the strings and the filters above, and lives until `finish`.
    arena: std.heap.ArenaAllocator,

    pub const Result = union(enum) {
        chosen: struct {
            paths: []const [*:0]const u8,
            filter: ?usize = null,
        },
        cancelled,
        failed: struct {
            reason: Answer.Failure.Reason,
            message: []const u8 = "",
        },
    };

    /// Hands the answer to the window that asked, and frees the request. Called once, from any
    /// thread: the request is not to be read after it. No paths are `.cancelled`.
    pub fn finish(self: *Pending, result: Result) void {
        const inbox = self.inbox;
        const gpa = inbox.gpa;
        var answer = makeAnswer(gpa, self.id, result);

        const io = dvui.io;
        inbox.mutex.lockUncancelable(io);
        for (inbox.waiting.items, 0..) |id, i| {
            if (id == self.id) {
                _ = inbox.waiting.swapRemove(i);
                break;
            }
        }
        if (inbox.backend) |b| {
            if (inbox.answers.append(inbox.gpa, answer)) {
                b.refresh();
            } else |_| {
                answer.deinit();
            }
        } else {
            answer.deinit();
        }
        inbox.refs -= 1;
        const last = inbox.refs == 0;
        inbox.mutex.unlock(io);

        if (last) inbox.destroy();
        var arena = self.arena;
        gpa.destroy(self);
        arena.deinit();
    }

    fn makeAnswer(gpa: std.mem.Allocator, id: dvui.Id, result: Result) Answer {
        var answer: Answer = .{ .id = id, .outcome = .cancelled, .gpa = gpa };
        switch (result) {
            .chosen => |chosen| {
                answer.filter = chosen.filter;
                if (chosen.paths.len == 0) return answer;
                answer.outcome = .{ .chosen = copyPaths(gpa, chosen.paths) catch
                    return .{ .id = id, .outcome = outOfMemory(), .gpa = gpa } };
            },
            .cancelled => {},
            .failed => |f| answer.outcome = .{ .failed = .{
                .reason = f.reason,
                .message = gpa.dupe(u8, f.message) catch return .{ .id = id, .outcome = outOfMemory(), .gpa = gpa },
            } },
        }
        return answer;
    }

    fn outOfMemory() Answer.Outcome {
        return .{ .failed = .{ .reason = .out_of_memory, .message = &.{} } };
    }

    fn copyPaths(gpa: std.mem.Allocator, paths: []const [*:0]const u8) ![]const [:0]const u8 {
        const copies = try gpa.alloc([:0]const u8, paths.len);
        var made: usize = 0;
        errdefer {
            for (copies[0..made]) |p| gpa.free(p);
            gpa.free(copies);
        }
        for (paths, copies) |p, *copy| {
            copy.* = try gpa.dupeSentinel(u8, std.mem.span(p), 0);
            made += 1;
        }
        return copies;
    }
};

/// What a window and its requests share: the answers that came and the ids still waiting. It
/// outlives the window while a request waits, so that an answer that comes late has somewhere
/// to go.
pub const Inbox = struct {
    mutex: std.Io.Mutex = .init,
    /// The window's, and one for each request that waits.
    refs: u32 = 1,
    /// Must be thread-safe: answers are made on the thread the system answers on.
    gpa: std.mem.Allocator,
    /// To wake the window, until it goes away.
    backend: ?dvui.Backend,
    answers: std.ArrayList(Answer) = .empty,
    waiting: std.ArrayList(dvui.Id) = .empty,

    /// Called by `Window.deinit`: the answers not taken are freed, and those still to come are
    /// dropped as they come.
    pub fn windowGone(self: *Inbox) void {
        const io = dvui.io;
        self.mutex.lockUncancelable(io);
        self.backend = null;
        for (self.answers.items) |*a| a.deinit();
        self.answers.clearAndFree(self.gpa);
        self.refs -= 1;
        const last = self.refs == 0;
        self.mutex.unlock(io);
        if (last) self.destroy();
    }

    fn destroy(self: *Inbox) void {
        for (self.answers.items) |*a| a.deinit();
        self.answers.deinit(self.gpa);
        self.waiting.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

/// See `dvui.fileDialogShow`.
pub fn show(win: *dvui.Window, id: dvui.Id, request: Request) void {
    const inbox = win.file_dialogs orelse blk: {
        const made = win.gpa.create(Inbox) catch |err| {
            dvui.logError(@src(), err, "fileDialogShow could not ask", .{});
            return;
        };
        made.* = .{ .gpa = win.gpa, .backend = win.backend };
        win.file_dialogs = made;
        break :blk made;
    };

    const pending = makePending(inbox, id, request) catch |err| {
        dvui.logError(@src(), err, "fileDialogShow could not ask", .{});
        return;
    };

    const io = dvui.io;
    inbox.mutex.lockUncancelable(io);
    const already = for (inbox.waiting.items) |w| {
        if (w == id) break true;
    } else false;
    const queued = !already and if (inbox.waiting.append(inbox.gpa, id)) true else |_| false;
    if (queued) inbox.refs += 1;
    inbox.mutex.unlock(io);

    if (!queued) {
        if (already) dvui.log.debug("fileDialogShow: a request with id {x} waits for its answer", .{id});
        pending.arena.deinit();
        inbox.gpa.destroy(pending);
        return;
    }

    if (dvui.Backend.support_file_dialog) {
        win.backend.fileDialogShow(win, pending);
    } else {
        pending.finish(.{ .failed = .{ .reason = .unsupported } });
    }
}

fn makePending(inbox: *Inbox, id: dvui.Id, request: Request) !*Pending {
    const gpa = inbox.gpa;
    const pending = try gpa.create(Pending);
    errdefer gpa.destroy(pending);
    pending.arena = .init(gpa);
    errdefer pending.arena.deinit();
    const a = pending.arena.allocator();

    const filters = try a.alloc(CFilter, if (request.kind == .open_folder) 0 else request.filters.len);
    for (filters, request.filters[0..filters.len]) |*cf, f| cf.* = .{
        .name = try a.dupeSentinel(u8, f.name, 0),
        .pattern = try a.dupeSentinel(u8, f.pattern, 0),
    };

    pending.kind = request.kind;
    pending.title = try dupeOptional(a, request.title);
    pending.accept_label = try dupeOptional(a, request.accept_label);
    pending.cancel_label = try dupeOptional(a, request.cancel_label);
    pending.location = try location(a, request);
    pending.filters = filters;
    pending.id = id;
    pending.inbox = inbox;
    return pending;
}

fn dupeOptional(a: std.mem.Allocator, s: ?[]const u8) !?[:0]const u8 {
    return if (s) |t| try a.dupeSentinel(u8, t, 0) else null;
}

/// The systems read a location that ends in a separator as a folder, and one that doesn't as
/// a file in its folder.
fn location(a: std.mem.Allocator, request: Request) !?[:0]const u8 {
    const name = if (request.kind == .save_file) request.name else null;
    const folder = request.folder orelse return dupeOptional(a, name);
    const ends_in_sep = folder.len > 0 and std.fs.path.isSep(folder[folder.len - 1]);
    const sep: []const u8 = if (ends_in_sep or folder.len == 0) "" else std.fs.path.sep_str;
    return try std.fmt.allocPrintSentinel(a, "{s}{s}{s}", .{ folder, sep, name orelse "" }, 0);
}

/// See `dvui.fileDialogAnswer`.
pub fn take(win: *dvui.Window, id: dvui.Id) ?Answer {
    const inbox = win.file_dialogs orelse return null;
    const io = dvui.io;
    inbox.mutex.lockUncancelable(io);
    defer inbox.mutex.unlock(io);
    for (inbox.answers.items, 0..) |a, i| {
        if (a.id == id) return inbox.answers.orderedRemove(i);
    }
    return null;
}

/// See `dvui.fileDialogWaiting`.
pub fn waiting(win: *dvui.Window, id: dvui.Id) bool {
    const inbox = win.file_dialogs orelse return false;
    const io = dvui.io;
    inbox.mutex.lockUncancelable(io);
    defer inbox.mutex.unlock(io);
    for (inbox.waiting.items) |w| {
        if (w == id) return true;
    }
    return false;
}

test "a save's location joins the folder and the name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = std.fs.path.sep_str;
    const save_in_tmp = try location(a, .{ .kind = .save_file, .folder = "/tmp", .name = "a.txt" });
    try std.testing.expectEqualStrings("/tmp" ++ s ++ "a.txt", save_in_tmp.?);
    const save_in_tmp_sep = try location(a, .{ .kind = .save_file, .folder = "/tmp/", .name = "a.txt" });
    try std.testing.expectEqualStrings("/tmp/a.txt", save_in_tmp_sep.?);
    try std.testing.expectEqualStrings("a.txt", (try location(a, .{ .kind = .save_file, .name = "a.txt" })).?);
    const open_in_tmp = try location(a, .{ .kind = .open_file, .folder = "/tmp", .name = "a.txt" });
    try std.testing.expectEqualStrings("/tmp" ++ s, open_in_tmp.?);
    try std.testing.expectEqual(null, try location(a, .{ .kind = .open_folder }));
}

test "an answer is taken once, by its id, in a later frame" {
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const id: dvui.Id = @fromBackingInt(@intCast(1));
    const other: dvui.Id = @fromBackingInt(@intCast(2));

    t.backend.file_dialog_reply = .{ .chosen = &.{ "/a/one", "/a/two" } };
    dvui.fileDialogShow(id, .{
        .kind = .open_files,
        .title = "Pick",
        .filters = &.{.{ .name = "Text", .pattern = "txt" }},
        .folder = "/a",
    });
    t.backend.fileDialogJoin();
    try std.testing.expect(t.backend.refreshes.load(.monotonic) >= 1);
    try std.testing.expect(!dvui.fileDialogWaiting(id));
    try std.testing.expectEqual(null, dvui.fileDialogAnswer(other));

    var answer = dvui.fileDialogAnswer(id).?;
    try std.testing.expectEqual(null, dvui.fileDialogAnswer(id));
    // The window's frames free nothing the caller took.
    _ = try dvui.testing.step(struct {
        fn frame() !dvui.App.Result {
            return .ok;
        }
    }.frame);
    try std.testing.expectEqual(2, answer.outcome.chosen.len);
    try std.testing.expectEqualStrings("/a/one", answer.outcome.chosen[0]);
    try std.testing.expectEqualStrings("/a/two", answer.outcome.chosen[1]);
    answer.deinit();
}

test "a cancel and a failure are answers" {
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const id: dvui.Id = @fromBackingInt(@intCast(1));

    t.backend.file_dialog_reply = .cancelled;
    dvui.fileDialogShow(id, .{ .kind = .open_file });
    t.backend.fileDialogJoin();
    var cancelled = dvui.fileDialogAnswer(id).?;
    try std.testing.expectEqual(.cancelled, std.meta.activeTag(cancelled.outcome));
    cancelled.deinit();

    t.backend.file_dialog_reply = .{ .chosen = &.{} };
    dvui.fileDialogShow(id, .{ .kind = .save_file, .name = "x" });
    t.backend.fileDialogJoin();
    var none = dvui.fileDialogAnswer(id).?;
    try std.testing.expectEqual(.cancelled, std.meta.activeTag(none.outcome));
    none.deinit();

    t.backend.file_dialog_reply = .{ .failed = "no portal" };
    dvui.fileDialogShow(id, .{ .kind = .open_folder });
    t.backend.fileDialogJoin();
    var failed = dvui.fileDialogAnswer(id).?;
    try std.testing.expectEqual(.system, failed.outcome.failed.reason);
    try std.testing.expectEqualStrings("no portal", failed.outcome.failed.message);
    failed.deinit();
}

test "a second request with the id of one that waits is refused" {
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const id: dvui.Id = @fromBackingInt(@intCast(1));

    t.backend.file_dialog_reply = .keep;
    dvui.fileDialogShow(id, .{ .kind = .save_file, .folder = "/f", .name = "n.txt", .accept_label = "Export" });
    try std.testing.expect(dvui.fileDialogWaiting(id));
    dvui.fileDialogShow(id, .{ .kind = .open_file });
    try std.testing.expectEqual(1, t.backend.file_dialogs_shown);

    const kept = t.backend.file_dialog_kept.?;
    try std.testing.expectEqual(.save_file, kept.kind);
    try std.testing.expectEqualStrings("Export", kept.accept_label.?);
    try std.testing.expectEqualStrings("/f" ++ std.fs.path.sep_str ++ "n.txt", kept.location.?);
    kept.finish(.{ .chosen = .{ .paths = &.{"/f/n.txt"}, .filter = 0 } });
    t.backend.file_dialog_kept = null;
    try std.testing.expect(!dvui.fileDialogWaiting(id));
    var answer = dvui.fileDialogAnswer(id).?;
    defer answer.deinit();
    try std.testing.expectEqual(0, answer.filter);
}

test "an answer after the window went away is dropped" {
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    const id: dvui.Id = @fromBackingInt(@intCast(1));

    t.backend.file_dialog_reply = .keep;
    dvui.fileDialogShow(id, .{ .kind = .open_file, .filters = &.{.{ .name = "All", .pattern = "*" }} });
    const kept = t.backend.file_dialog_kept.?;
    t.backend.file_dialog_kept = null;
    const backend = t.backend;
    const refreshes = backend.refreshes.load(.monotonic);
    // The window goes, its backend stays until the answer, as a system's dialog may.
    _ = try t.window.end(.{});
    t.window.deinit();
    t.allocator.destroy(t.window);
    // What the request holds stays readable until it is finished.
    try std.testing.expectEqualStrings("*", std.mem.span(kept.filters[0].pattern));
    kept.finish(.{ .chosen = .{ .paths = &.{"/late"} } });
    try std.testing.expectEqual(refreshes, backend.refreshes.load(.monotonic));
    backend.deinit();
    t.allocator.destroy(backend);
}

test "answers not taken are freed with the window" {
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    t.backend.file_dialog_reply = .{ .chosen = &.{"/never/taken"} };
    dvui.fileDialogShow(@fromBackingInt(@intCast(1)), .{ .kind = .open_file });
    t.backend.fileDialogJoin();
    t.backend.file_dialog_reply = .{ .failed = "also never taken" };
    dvui.fileDialogShow(@fromBackingInt(@intCast(2)), .{ .kind = .open_file });
    t.backend.fileDialogJoin();
}

const std = @import("std");
const dvui = @import("dvui.zig");
