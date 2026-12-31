//! Reads the system's accent color, contrast and text scale from the desktop's
//! settings portal, `org.freedesktop.portal.Settings` on the session bus, and
//! follows its signal `SettingChanged` on a thread of its own.
//!
//! The accent and the contrast are the portal's standard keys of
//! `org.freedesktop.appearance`. The text scale is GNOME's
//! `text-scaling-factor` of `org.gnome.desktop.interface`, which GNOME's
//! portal gives; a desktop whose portal gives none keeps the default.
//!
//! libdbus is opened while the program runs, as SDL3 opens it for its own use
//! of the portal, so a program links nothing more. Where libdbus, the session
//! bus or the portal is missing, `start` returns null and no thread runs.

const std = @import("std");
const dvui = @import("../dvui.zig");
const SystemAppearance = dvui.SystemAppearance;

const SettingsPortal = @This();

api: Api = undefined,
lib: std.DynLib = undefined,
conn: *Connection = undefined,
thread: ?std.Thread = null,
stopping: std.atomic.Value(bool) = .init(false),
/// What the portal gave last, which only the thread changes once it runs.
appearance: SystemAppearance = .{},
changed: *const fn (SystemAppearance) void = undefined,

const Connection = opaque {};
const Message = opaque {};

const DBusError = extern struct {
    name: ?[*:0]const u8 = null,
    message: ?[*:0]const u8 = null,
    dummy: c_uint = 0,
    padding1: ?*anyopaque = null,
};

/// The iterator libdbus fills, of 72 bytes on a 64-bit system, given room to spare.
const Iter = extern struct { dummy: [16]usize = @splat(0) };

const type_string: c_int = 's';
const type_variant: c_int = 'v';
const type_struct: c_int = 'r';
const type_double: c_int = 'd';
const type_uint32: c_int = 'u';
const bus_session: c_int = 0;

/// The functions of libdbus that are used, each named as in libdbus without
/// its prefix `dbus_`.
const Api = struct {
    threads_init_default: *const fn () callconv(.c) u32,
    error_init: *const fn (*DBusError) callconv(.c) void,
    error_free: *const fn (*DBusError) callconv(.c) void,
    bus_get_private: *const fn (c_int, *DBusError) callconv(.c) ?*Connection,
    bus_add_match: *const fn (*Connection, [*:0]const u8, ?*DBusError) callconv(.c) void,
    connection_set_exit_on_disconnect: *const fn (*Connection, u32) callconv(.c) void,
    connection_close: *const fn (*Connection) callconv(.c) void,
    connection_unref: *const fn (*Connection) callconv(.c) void,
    connection_flush: *const fn (*Connection) callconv(.c) void,
    connection_send_with_reply_and_block: *const fn (*Connection, *Message, c_int, *DBusError) callconv(.c) ?*Message,
    connection_read_write: *const fn (*Connection, c_int) callconv(.c) u32,
    connection_pop_message: *const fn (*Connection) callconv(.c) ?*Message,
    message_new_method_call: *const fn (
        ?[*:0]const u8,
        [*:0]const u8,
        ?[*:0]const u8,
        [*:0]const u8,
    ) callconv(.c) ?*Message,
    message_unref: *const fn (*Message) callconv(.c) void,
    message_is_signal: *const fn (*Message, [*:0]const u8, [*:0]const u8) callconv(.c) u32,
    message_iter_init: *const fn (*Message, *Iter) callconv(.c) u32,
    message_iter_init_append: *const fn (*Message, *Iter) callconv(.c) void,
    message_iter_append_basic: *const fn (*Iter, c_int, *const anyopaque) callconv(.c) u32,
    message_iter_get_arg_type: *const fn (*Iter) callconv(.c) c_int,
    message_iter_recurse: *const fn (*Iter, *Iter) callconv(.c) void,
    message_iter_get_basic: *const fn (*Iter, *anyopaque) callconv(.c) void,
    message_iter_next: *const fn (*Iter) callconv(.c) u32,
};

const portal_name = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const settings_interface = "org.freedesktop.portal.Settings";
/// How long a read at `start` waits for the portal, which D-Bus may start first.
const read_timeout_ms = 1000;
/// How long the thread waits for a signal before it looks whether it is to stop.
const poll_ms = 100;

/// A setting that is read.
const Key = enum {
    accent,
    contrast,
    text_scale,

    fn namespace(key: Key) [:0]const u8 {
        return switch (key) {
            .accent, .contrast => "org.freedesktop.appearance",
            .text_scale => "org.gnome.desktop.interface",
        };
    }

    fn name(key: Key) [:0]const u8 {
        return switch (key) {
            .accent => "accent-color",
            .contrast => "contrast",
            .text_scale => "text-scaling-factor",
        };
    }

    /// Returns the key of `namespace` and `key_name`, or null if it is none that is read.
    fn of(namespace_name: []const u8, key_name: []const u8) ?Key {
        for (std.enums.values(Key)) |key| {
            if (std.mem.eql(u8, namespace_name, key.namespace()) and std.mem.eql(u8, key_name, key.name())) return key;
        }
        return null;
    }
};

/// Opens libdbus and the session bus, reads the settings, and starts the
/// thread that calls `changed` with the appearance as a setting changes. Returns
/// the appearance read, or null if there is no portal to read it from.
/// `changed` is called on the thread, never on the caller's.
pub fn start(self: *SettingsPortal, changed: *const fn (SystemAppearance) void) ?SystemAppearance {
    self.* = .{ .changed = changed };
    self.lib = std.DynLib.open("libdbus-1.so.3") catch return null;
    inline for (@typeInfo(Api).@"struct".field_names) |field| {
        @field(self.api, field) = self.lib.lookup(@FieldType(Api, field), "dbus_" ++ field) orelse {
            self.lib.close();
            return null;
        };
    }
    _ = self.api.threads_init_default();

    var err: DBusError = .{};
    self.api.error_init(&err);
    self.conn = self.api.bus_get_private(bus_session, &err) orelse {
        self.api.error_free(&err);
        self.lib.close();
        return null;
    };
    self.api.connection_set_exit_on_disconnect(self.conn, 0);

    for (std.enums.values(Key)) |key| {
        switch (self.read(key)) {
            .read, .missing => {},
            // No portal answers, or it is too old to have the settings.
            .failed => {
                self.close();
                return null;
            },
        }
    }

    self.api.bus_add_match(
        self.conn,
        "type='signal',interface='" ++ settings_interface ++ "',member='SettingChanged',path='" ++ portal_path ++ "'",
        null,
    );
    self.api.connection_flush(self.conn);
    self.thread = std.Thread.spawn(.{}, follow, .{self}) catch {
        self.close();
        return null;
    };
    return self.appearance;
}

/// Stops the thread and closes the connection. `changed` is no longer called.
pub fn stop(self: *SettingsPortal) void {
    const thread = self.thread orelse return;
    self.stopping.store(true, .release);
    thread.join();
    self.thread = null;
    self.close();
}

fn close(self: *SettingsPortal) void {
    self.api.connection_close(self.conn);
    self.api.connection_unref(self.conn);
    self.lib.close();
}

const ReadResult = enum { read, missing, failed };

/// Reads the setting `key` into `appearance`, with the portal's `ReadOne`, or
/// its older `Read` if the portal has no `ReadOne`.
fn read(self: *SettingsPortal, key: Key) ReadResult {
    for ([_][:0]const u8{ "ReadOne", "Read" }) |method| {
        const call = self.api.message_new_method_call(portal_name, portal_path, settings_interface, method) orelse
            return .failed;
        defer self.api.message_unref(call);
        var args: Iter = .{};
        self.api.message_iter_init_append(call, &args);
        const namespace: [*:0]const u8 = key.namespace();
        const name: [*:0]const u8 = key.name();
        if (self.api.message_iter_append_basic(&args, type_string, @ptrCast(&namespace)) == 0 or
            self.api.message_iter_append_basic(&args, type_string, @ptrCast(&name)) == 0) return .failed;

        var err: DBusError = .{};
        self.api.error_init(&err);
        const reply = self.api.connection_send_with_reply_and_block(self.conn, call, read_timeout_ms, &err) orelse {
            defer self.api.error_free(&err);
            const err_name = std.mem.span(err.name orelse return .failed);
            if (std.mem.eql(u8, err_name, "org.freedesktop.DBus.Error.UnknownMethod")) continue;
            if (std.mem.eql(u8, err_name, "org.freedesktop.portal.Error.NotFound")) return .missing;
            return .failed;
        };
        defer self.api.message_unref(reply);
        var value: Iter = .{};
        if (self.api.message_iter_init(reply, &value) == 0) return .missing;
        return if (self.apply(key, &value)) .read else .missing;
    }
    return .failed;
}

/// Sets the field of `key` in `appearance` from the value at `iter`, a variant
/// that may hold another as `Read` gives it. Returns false if the value is of
/// another type than the setting's.
fn apply(self: *SettingsPortal, key: Key, iter: *Iter) bool {
    var at = iter.*;
    while (self.api.message_iter_get_arg_type(&at) == type_variant) {
        var inner: Iter = .{};
        self.api.message_iter_recurse(&at, &inner);
        at = inner;
    }
    const kind = self.api.message_iter_get_arg_type(&at);
    switch (key) {
        .accent => {
            if (kind != type_struct) return false;
            var field: Iter = .{};
            self.api.message_iter_recurse(&at, &field);
            var rgb: [3]f64 = undefined;
            for (&rgb, 0..) |*v, i| {
                if (i > 0 and self.api.message_iter_next(&field) == 0) return false;
                if (self.api.message_iter_get_arg_type(&field) != type_double) return false;
                self.api.message_iter_get_basic(&field, v);
            }
            self.appearance.accent = SystemAppearance.colorFromUnit(rgb[0], rgb[1], rgb[2]);
        },
        .contrast => {
            if (kind != type_uint32) return false;
            var v: u32 = 0;
            self.api.message_iter_get_basic(&at, &v);
            self.appearance.contrast = if (v == 1) .high else .normal;
        },
        .text_scale => {
            if (kind != type_double) return false;
            var v: f64 = 1;
            self.api.message_iter_get_basic(&at, &v);
            self.appearance.text_scale = SystemAppearance.textScaleFromFactor(v);
        },
    }
    return true;
}

/// Waits for the portal's signals until `stop`, and calls `changed` after each
/// that changes a setting that is read.
fn follow(self: *SettingsPortal) void {
    while (!self.stopping.load(.acquire)) {
        // False once the bus is gone, after which no signal comes.
        if (self.api.connection_read_write(self.conn, poll_ms) == 0) return;
        while (self.api.connection_pop_message(self.conn)) |message| {
            defer self.api.message_unref(message);
            if (self.api.message_is_signal(message, settings_interface, "SettingChanged") == 0) continue;
            const before = self.appearance;
            if (self.applySignal(message) and !before.eql(self.appearance)) self.changed(self.appearance);
        }
    }
}

/// Applies the signal `SettingChanged` in `message`, of a namespace, a key and
/// a variant. Returns false if it is of no setting that is read.
fn applySignal(self: *SettingsPortal, message: *Message) bool {
    var iter: Iter = .{};
    if (self.api.message_iter_init(message, &iter) == 0) return false;
    var strings: [2][*:0]const u8 = undefined;
    for (&strings, 0..) |*s, i| {
        if (i > 0 and self.api.message_iter_next(&iter) == 0) return false;
        if (self.api.message_iter_get_arg_type(&iter) != type_string) return false;
        self.api.message_iter_get_basic(&iter, @ptrCast(s));
    }
    if (self.api.message_iter_next(&iter) == 0) return false;
    const key = Key.of(std.mem.span(strings[0]), std.mem.span(strings[1])) orelse return false;
    return self.apply(key, &iter);
}

test "the keys are those of the portal's settings" {
    try std.testing.expectEqual(Key.accent, Key.of("org.freedesktop.appearance", "accent-color").?);
    try std.testing.expectEqual(Key.text_scale, Key.of("org.gnome.desktop.interface", "text-scaling-factor").?);
    try std.testing.expectEqual(null, Key.of("org.freedesktop.appearance", "color-scheme"));
}
