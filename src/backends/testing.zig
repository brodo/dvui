//! This is a testing backend that does no rendering at all intended for non graphical
//! dvui logic tests.

allocator: std.mem.Allocator,

arena: std.mem.Allocator = undefined,

size: dvui.Size.Natural,
size_pixels: dvui.Size.Physical,
time: i128 = 0,
/// The clipboard and the primary selection, held in memory for a test to read
clipboard: dvui.Clipboard,
paste_requested: bool = false,
/// How many times `raise` was called
raises: u32 = 0,
/// How many times `refresh` was called, from any thread
refreshes: std.atomic.Value(u32) = .init(0),
/// What `fileDialogShow` answers, from a thread of its own: no dialog is shown
file_dialog_reply: FileDialogReply = .cancelled,
/// The request `fileDialogShow` kept for `.keep`, for the test to finish
file_dialog_kept: ?*dvui.FileDialog.Pending = null,
/// How many times `fileDialogShow` was called
file_dialogs_shown: u32 = 0,
/// The thread that answers the last request, until `fileDialogJoin`
file_dialog_thread: ?std.Thread = null,
/// What `systemAppearance` reports, which a test changes with
/// `systemAppearanceFeed` as a system's settings change
system_appearance: dvui.SystemAppearance = .{},

pub const FileDialogReply = union(enum) {
    chosen: []const [*:0]const u8,
    cancelled,
    /// The system's message
    failed: []const u8,
    /// Kept in `file_dialog_kept`, unanswered
    keep,
};
pub const kind: dvui.enums.Backend = .testing;

pub const TestingBackend = @This();
pub const Context = *TestingBackend;

pub const InitOptions = struct {
    allocator: std.mem.Allocator,
    size: dvui.Size.Natural,
    size_pixels: dvui.Size.Physical,
};

pub fn init(opts: InitOptions) TestingBackend {
    return .{
        .allocator = opts.allocator,
        .size = opts.size,
        .size_pixels = opts.size_pixels,
        .clipboard = .init(opts.allocator),
    };
}

pub fn deinit(self: *TestingBackend) void {
    self.fileDialogJoin();
    self.clipboard.deinit();
    self.* = undefined;
}

/// Get monotonic nanosecond timestamp. Doesn't have to be system time.
pub fn nanoTime(self: *TestingBackend) i128 {
    defer self.time += 1 * std.time.ns_per_ms; // arbitrary clock increment
    return self.time; // maybe should return static value?
}

pub fn realTime(self: *TestingBackend) i128 {
    defer self.time += 1 * std.time.ns_per_ms; // arbitrary clock increment
    return self.time; // maybe should return static value?
}

/// Sleep for nanoseconds.
pub fn sleep(_: *TestingBackend, _: u64) void {}

/// Called by dvui during Window.begin(), so prior to any dvui
/// rendering.  Use to setup anything needed for this frame.  The arena
/// arg is cleared before begin is called next, useful for any temporary
/// allocations needed only for this frame.
pub fn begin(self: *TestingBackend, arena: std.mem.Allocator) !void {
    self.arena = arena;

    if (self.paste_requested) {
        self.paste_requested = false;

        if (self.clipboard.hasText()) {
            const text = self.arena.dupe(u8, self.clipboard.text.items) catch "Paste Error";
            _ = try dvui.currentWindow().addEventText(.{ .text = text });
        }
    }
}

/// Called by dvui during Window.end(), but currently unused by any
/// backends.  Probably will be removed.
pub fn end(_: *TestingBackend) !void {}

/// Return size of the window in physical pixels.  For a 300x200 retina
/// window (so actually 600x400), this should return 600x400.
pub fn pixelSize(self: *TestingBackend) dvui.Size.Physical {
    return self.size_pixels;
}

/// Return size of the window in logical pixels.  For a 300x200 retina
/// window (so actually 600x400), this should return 300x200.
pub fn windowSize(self: *TestingBackend) dvui.Size.Natural {
    return self.size;
}

/// Return the detected additional scaling.  This represents the user's
/// additional display scaling (usually set in their window system's
/// settings).  Read by each `Window.begin`.
pub fn contentScale(_: *TestingBackend) f32 {
    return 1;
}

/// Render a triangle list using the idx indexes into the vtx vertexes
/// clipped to to clipr (if given).  Vertex positions and clipr are in
/// physical pixels.  If texture is given, the vertexes uv coords are
/// normalized (0-1).
pub fn drawClippedTriangles(_: *TestingBackend, _: ?dvui.Texture, _: []const dvui.Vertex, _: []const dvui.Vertex.Index, _: ?dvui.Rect.Physical) !void {}

/// Create a texture from the given pixels in RGBA.  The returned
/// pointer is what will later be passed to drawClippedTriangles.
pub fn textureCreate(self: *TestingBackend, maybe_pixels: ?[*]const u8, options: dvui.Texture.CreateOptions) !dvui.Texture {
    const new_pixels: []u8 = if (maybe_pixels) |pixels|
        self.allocator.dupe(u8, pixels[0 .. options.width * options.height * 4]) catch @panic("Couldn't create texture: OOM")
    else
        self.allocator.alloc(u8, options.width * options.height * 4) catch @panic("Couldn't create texture: OOM");
    return .{
        .width = options.width,
        .height = options.height,
        .ptr = new_pixels.ptr,
        .format = options.format,
        .color_space = options.resolveColorSpace(),
        .interpolation = options.interpolation,
        .wrap_u = options.wrap_u,
        .wrap_v = options.wrap_v,
    };
}

/// Create a texture that can be rendered to with renderTarget().  The
/// returned pointer is what will later be passed to drawClippedTriangles.
pub fn textureCreateTarget(_: *TestingBackend, _: dvui.Texture.CreateOptions) !dvui.TextureTarget {
    return error.TextureCreate;
}

pub fn textureClearTarget(_: *TestingBackend, _: dvui.TextureTarget) void {}

/// Read pixel data (RGBA) from texture into pixel.
pub fn textureReadTarget(_: *TestingBackend, texture: dvui.TextureTarget, pixels: [*]u8) !void {
    const ptr: [*]const u8 = @ptrCast(texture.ptr);
    @memcpy(pixels, ptr[0..(texture.width * texture.height * 4)]);
}

/// Destroy texture that was previously made with textureCreate() or
/// textureFromTarget().  After this call, this texture pointer will not
/// be used by dvui.
pub fn textureDestroy(self: *TestingBackend, texture: dvui.Texture) void {
    const ptr: [*]const u8 = @ptrCast(texture.ptr);
    self.allocator.free(ptr[0..(texture.width * texture.height * 4)]);
}

pub fn textureDestroyTarget(_: *TestingBackend, _: dvui.Texture.Target) void {}

pub fn textureFromTarget(_: *TestingBackend, texture: dvui.TextureTarget) !dvui.Texture {
    return .cast(texture);
}

pub fn textureFromTargetTemp(_: *TestingBackend, texture: dvui.TextureTarget) !dvui.Texture {
    return .cast(texture);
}

/// Render future drawClippedTriangles() to the passed texture (or screen
/// if null).
pub fn renderTarget(_: *TestingBackend, _: ?dvui.TextureTarget) !void {}

pub fn setCursor(_: *TestingBackend, _: dvui.enums.Cursor) void {}
pub fn textInputRect(_: *TestingBackend, _: ?dvui.Rect.Natural) void {}
pub fn renderPresent(_: *TestingBackend) void {}

/// Get clipboard content (text only)
pub fn clipboardPasteRequest(self: *TestingBackend) !void {
    self.paste_requested = true; // handled in begin()
}

/// Whether the clipboard of the backend's own holds text
pub fn clipboardHasText(self: *TestingBackend) bool {
    return self.clipboard.hasText();
}

/// Set clipboard content (text only)
pub fn clipboardTextSet(self: *TestingBackend, text: []const u8) std.mem.Allocator.Error!void {
    try self.clipboard.set(text);
}

/// Sets the clipboard of the backend's own to one copy in each of `formats`
pub fn clipboardFormatsSet(self: *TestingBackend, formats: []const dvui.ClipboardFormat) std.mem.Allocator.Error!void {
    try self.clipboard.setFormats(formats);
}

/// Returns a copy in the frame's arena of what the clipboard of the backend's
/// own holds in the format `mime_type`, or null if it holds none in it
pub fn clipboardFormatGet(self: *TestingBackend, mime_type: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const data = self.clipboard.get(mime_type) orelse return null;
    return try self.arena.dupe(u8, data);
}

/// The backend holds a primary selection of its own, as X11 and Wayland do,
/// for the tests of what a selection puts there
pub fn primarySelectionHas(_: *TestingBackend) bool {
    return true;
}

pub fn primarySelectionText(self: *TestingBackend) std.mem.Allocator.Error![]const u8 {
    return try self.arena.dupe(u8, self.clipboard.primary.items);
}

pub fn primarySelectionSet(self: *TestingBackend, text: []const u8) std.mem.Allocator.Error!void {
    self.clipboard.primary.clearRetainingCapacity();
    try self.clipboard.primary.appendSlice(self.allocator, text);
}

/// Open URL in system browser
pub fn openURL(_: *TestingBackend, _: []const u8, _: bool) std.mem.Allocator.Error!void {}

pub fn preferredColorScheme(_: *TestingBackend) ?dvui.enums.ColorScheme {
    return null;
}

pub fn systemAppearance(self: *TestingBackend) dvui.SystemAppearance {
    return self.system_appearance;
}

/// Changes what `systemAppearance` reports to `appearance` and wakes the
/// program, as a backend does that is told the system's settings changed.
/// The primary window takes it in its next `Window.begin`.
pub fn systemAppearanceFeed(self: *TestingBackend, appearance: dvui.SystemAppearance) void {
    self.system_appearance = appearance;
    self.refresh();
}

/// A window of the tests has the focus; a test takes it with
/// `Window.systemFocusChanged`, as a backend that is told does.
pub fn hasFocus(_: *@This()) bool {
    return true;
}

pub fn prefersReducedMotion(_: *@This()) bool {
    return false;
}

/// Called by dvui.refresh() when it is called from a background
/// thread.  Used to wake up the gui thread.  It only has effect if you
/// are using waitTime() or some other method of waiting until a new
/// event comes in.
pub fn refresh(self: *TestingBackend) void {
    _ = self.refreshes.fetchAdd(1, .monotonic);
}

pub fn raise(self: *TestingBackend, _: *dvui.Window) void {
    self.raises += 1;
}

/// Answers with `file_dialog_reply` from another thread, as a system's dialog may.
pub fn fileDialogShow(self: *TestingBackend, _: *dvui.Window, pending: *dvui.FileDialog.Pending) void {
    self.file_dialogs_shown += 1;
    const reply = self.file_dialog_reply;
    if (reply == .keep) {
        self.file_dialog_kept = pending;
        return;
    }
    self.fileDialogJoin();
    self.file_dialog_thread = std.Thread.spawn(.{}, fileDialogAnswer, .{ pending, reply }) catch blk: {
        fileDialogAnswer(pending, reply);
        break :blk null;
    };
}

/// Waits for the thread of the last request to have answered.
pub fn fileDialogJoin(self: *TestingBackend) void {
    if (self.file_dialog_thread) |t| t.join();
    self.file_dialog_thread = null;
}

fn fileDialogAnswer(pending: *dvui.FileDialog.Pending, reply: FileDialogReply) void {
    pending.finish(switch (reply) {
        .chosen => |paths| .{ .chosen = .{ .paths = paths } },
        .cancelled => .cancelled,
        .failed => |message| .{ .failed = .{ .reason = .system, .message = message } },
        .keep => unreachable,
    });
}
pub fn backend(self: *TestingBackend) dvui.Backend {
    return dvui.Backend.init(self);
}

test {
    //std.debug.print("testing backend test\n", .{});
    std.testing.refAllDecls(@This());
}

pub const dvui = @import("dvui");
pub const std = @import("std");
