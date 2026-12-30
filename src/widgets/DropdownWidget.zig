pub const DropdownWidget = @This();

options: Options,
init_options: InitOptions,
menu: MenuWidget,
menuItem: MenuItemWidget,
drop: ?FloatingMenuWidget = null,
drop_first_frame: bool = false,
/// SAFETY: Will always be set by `addChoice` before use
drop_mi: MenuItemWidget = undefined,
drop_mi_id: ?dvui.Id = null,
drop_mi_index: usize = 0,
drop_height: f32 = 0,
drop_adjust: f32 = 0,

pub var defaults: Options = .{
    .name = "Dropdown",
    .margin = Rect.all(4),
    .corners = .default,
    .padding = Rect.all(6),
    .background = true,
    .style = .control,
};

pub const InitOptions = struct {
    label: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    selected_index: ?usize = null,
    /// Whether the choice can't be changed now: drawn grayed, as a grayed
    /// button is, its label and its triangle blended into its fill, it takes
    /// no event, so neither opens by a click or a key nor takes the focus by
    /// Tab, and is told to AccessKit as disabled; `typed` and `dropped` find
    /// nothing.
    disabled: bool = false,
};

pub fn wrapOuter(opts: Options) Options {
    var ret = opts;
    ret.tab_index = null;
    ret.border = Rect{};
    ret.padding = Rect{};
    ret.background = false;
    ret.role = .none;
    ret.label = null;
    return ret;
}

pub fn wrapInner(opts: Options) Options {
    return opts.strip().override(.{
        .role = .combo_box,
        .tab_index = opts.tab_index,
        .border = opts.border,
        .padding = opts.padding,
        .corners = opts.corners,
        .background = opts.background,
        .expand = .both,
        .label = opts.label orelse .{ .label_widget = .next },
    });
}

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *DropdownWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    var options = defaults.override(opts);
    if (init_opts.disabled) {
        const text = options.color(.text).toColor();
        options.color_text = .{ .color = dvui.Color.average(text, options.color(.fill).toColor()) };
        // no stop of Tab
        options.tab_index = 0;
    }
    self.* = .{
        .options = options,
        .init_options = init_opts,
        // SAFETY: Set bellow
        .menu = undefined,
        // SAFETY: Set bellow
        .menuItem = undefined,
    };
    self.menu.init(src, .{ .dir = .horizontal }, wrapOuter(options));

    self.menuItem.init(@src(), .{
        .submenu = true,
        .focus_as_outline = true,
        .disabled = init_opts.disabled,
    }, wrapInner(self.options));
    if (init_opts.disabled) {
        // an open menu closes, and the focus it had leaves it
        self.menu.submenus_activated = false;
        if (self.menuItem.data().id == dvui.focusedWidgetId()) dvui.focusWidget(null, null, null);
    } else {
        self.menuItem.processEvents();
    }
    self.menuItem.drawBackground();

    if (dvui.dataGet(null, self.data().id, "_drop_adjust", f32)) |adjust| self.drop_adjust = adjust;
    TypeAhead.keep(self.data().id);

    const label_text: ?[]const u8 = blk: {
        if (self.init_options.selected_index == null) {
            if (self.init_options.placeholder) |placeholder| {
                break :blk placeholder;
            }
        }
        if (self.init_options.label) |label| {
            break :blk label;
        } else {
            break :blk null;
        }
    };
    if (label_text) |ll| {
        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
        defer hbox.deinit();

        var lw: LabelWidget = undefined;
        lw.initNoFmt(@src(), ll, .{}, self.options.strip().override(.{
            .gravity_y = 0.5,
            .color_text = if (self.init_options.selected_index == null and self.init_options.placeholder != null) self.data().options.color(.text).opacity(0.65) else null,
        }));
        lw.draw();
        lw.deinit();
        _ = dvui.spacer(@src(), .{ .min_size_content = .width(6) });
        dvui.icon(
            @src(),
            "dropdown_triangle",
            dvui.entypo.chevron_small_down,
            .{},
            self.options.strip().override(.{ .gravity_y = 0.5, .gravity_x = 1.0, .role = .none }),
        );
    }
    if (self.menuItem.data().accesskit_node()) |ak_node| {
        AccessKit.nodeAddAction(ak_node, AccessKit.Action.focus);
        AccessKit.nodeAddAction(ak_node, AccessKit.Action.click);
        if (self.init_options.selected_index == null)
            if (self.init_options.placeholder) |placeholder| {
                AccessKit.nodeSetPlaceholderWithLength(ak_node, placeholder.ptr, placeholder.len);
            };
        // AK TODO: Potential case for supporting expand, when supported by accesskit.
        //AccessKit.nodeAddAction(ak_node, AccessKit.Action.expand);
    }
}

pub fn data(self: *DropdownWidget) *WidgetData {
    return self.menu.data();
}

pub fn close(self: *DropdownWidget) void {
    self.menu.close();
}

pub fn dropped(self: *DropdownWidget) bool {
    if (self.drop != null) {
        // protect against calling this multiple times
        return true;
    }

    if (self.menuItem.activeRect()) |r| {
        var from = r;
        const s = dvui.parentGet().screenRectScale(Rect{}).s / dvui.windowNaturalScale();

        // move drop up-left to align first item
        const menuDefaults = dvui.FloatingMenuWidget.defaults;
        from.x -= menuDefaults.borderGet().x * s;
        from.x -= menuDefaults.paddingGet().x * s;
        from.y -= menuDefaults.borderGet().y * s;
        from.y -= menuDefaults.paddingGet().y * s;

        // move drop up so selected entry is aligned
        from.y -= self.drop_adjust * s;

        self.drop = @as(FloatingMenuWidget, undefined); // Needs to be a non-null value so `.?` bellow doesn't panic
        var drop = &self.drop.?;
        drop.init(@src(), .{ .from = from, .avoid = .none }, .{ .role = .none, .min_size_content = .cast(r.size()) });

        self.drop_first_frame = dvui.firstFrame(drop.data().id);

        // without this, if you trigger the dropdown with the keyboard and then
        // move the mouse, the entries are highlighted but not focused
        drop.menu.submenus_activated = true;

        // only want a mouse-up to choose something if the mouse has moved in
        // the dropup (past the drag threshold, trackpad clicks jitter)
        var eat_mouse_up = dvui.dataGet(null, drop.data().id, "_eat_mouse_up", bool) orelse true;
        var eat_motion = dvui.dataGet(null, drop.data().id, "_eat_motion", Point.Physical) orelse Point.Physical{};
        var drag_scroll = dvui.dataGet(null, drop.data().id, "_drag_scroll", bool) orelse false;

        const drop_rs = drop.data().rectScale();
        const scroll_rs = drop.scroll.data().contentRectScale();
        const evts = dvui.events();
        for (evts) |*e| {
            if (drag_scroll and e.evt == .mouse and !e.evt.mouse.button.touch() and (e.evt.mouse.action == .motion or e.evt.mouse.action == .position)) {
                if (e.evt.mouse.p.x >= scroll_rs.r.x and e.evt.mouse.p.x <= scroll_rs.r.x + scroll_rs.r.w and (e.evt.mouse.p.y <= scroll_rs.r.y or e.evt.mouse.p.y >= scroll_rs.r.y + scroll_rs.r.h)) {
                    if (e.evt.mouse.action == .motion) {
                        dvui.scrollDrag(.{
                            .mouse_pt = e.evt.mouse.p,
                            .screen_rect = drop.menu.data().rectScale().r,
                        });
                    } else if (e.evt.mouse.action == .position) {
                        dvui.currentWindow().inject_motion_event = true;
                    }
                }
            }

            if (!dvui.eventMatch(e, .{ .id = drop.data().id, .r = drop_rs.r }))
                continue;

            if (e.evt == .mouse) {
                if (e.evt.mouse.action == .release and e.evt.mouse.button.pointer()) {
                    if (eat_mouse_up) {
                        e.handle(@src(), drop.data());
                        eat_mouse_up = false;
                        dvui.dataSet(null, drop.data().id, "_eat_mouse_up", eat_mouse_up);
                    }
                } else if (e.evt.mouse.action == .motion or (e.evt.mouse.action == .press and e.evt.mouse.button.pointer())) {
                    if (eat_mouse_up and e.evt.mouse.action == .motion) {
                        eat_motion = eat_motion.plus(e.evt.mouse.action.motion);
                        dvui.dataSet(null, drop.data().id, "_eat_motion", eat_motion);
                    }
                    const moved = eat_motion.scale(1 / dvui.windowNaturalScale(), Point.Natural);
                    if (eat_mouse_up and (e.evt.mouse.action == .press or @abs(moved.x) > dvui.Dragging.threshold or @abs(moved.y) > dvui.Dragging.threshold)) {
                        eat_mouse_up = false;
                        dvui.dataSet(null, drop.data().id, "_eat_mouse_up", eat_mouse_up);
                    }

                    if (!drag_scroll) {
                        drag_scroll = true;
                        dvui.dataSet(null, drop.data().id, "_drag_scroll", drag_scroll);
                    }
                }
            }
        }
    }

    if (self.drop != null) {
        return true;
    }

    return false;
}

/// The choice the keys typed reach while the dropdown is closed and has the
/// focus, picked at once, as Windows' and GTK's dropdowns do: the next whose
/// words start with the keys typed within a second of each other, case
/// ignored, a letter typed again the next that starts with it
/// (`dvui.TypeAhead`), from the one `InitOptions.selected_index` names.  Of
/// `count` choices, in the order they are added; `context.words(i)` gives the
/// words of choice `i`, or null for one the keys can't reach, as one disabled
/// (`dvui.TypeAhead.Words` for a slice of words).  Null where no key reached
/// one, and while the dropdown is open, where the keys reach the items whose
/// `MenuItemWidget.InitOptions.type_ahead` are their words, as `addChoiceLabel`
/// gives them.
///
/// Call it after `init` and before `dropped`.
pub fn typed(self: *DropdownWidget, count: usize, context: anytype) ?usize {
    if (self.drop != null or self.init_options.disabled) return null;
    var picked: ?usize = null;
    for (dvui.events()) |*e| {
        if (!dvui.eventMatchSimple(e, self.menuItem.data())) continue;
        const key = TypeAhead.typedKey(e) orelse continue;
        if (e.evt == .key and e.evt.key.mod.alt()) continue;
        const search = TypeAhead.typed(self.data().id, key);
        const current = picked orelse self.init_options.selected_index;
        if (search.pick(count, current, context)) |i| picked = i;
        e.handle(@src(), self.menuItem.data());
    }
    if (picked != null) dvui.refresh(null, @src(), self.data().id);
    return picked;
}

pub fn addChoiceLabel(self: *DropdownWidget, label_text: []const u8) bool {
    var mi = self.addChoiceOptions(.{ .type_ahead = label_text });
    defer mi.deinit();

    dvui.labelNoFmt(@src(), label_text, .{}, mi.data().options.strip().override(mi.style()));

    if (mi.activeRect()) |_| {
        self.close();
        return true;
    }

    return false;
}

pub fn addChoice(self: *DropdownWidget) *MenuItemWidget {
    return self.addChoiceOptions(.{});
}

/// A choice as `addChoice` adds it, with the item's options `item_opts`: its
/// `type_ahead`, the words the keys typed reach while the dropdown is open.
pub fn addChoiceOptions(self: *DropdownWidget, item_opts: MenuItemWidget.InitOptions) *MenuItemWidget {
    // record how far down in our parent we would be
    if (self.drop_mi_id) |mid| {
        if (dvui.minSizeGet(mid)) |ms| {
            self.drop_height += ms.h;
        }
    }

    self.drop_mi.init(@src(), item_opts, self.options.styleOnly().override(.{
        .role = .list_item,
        .label = .{ .label_widget = .next },
        .id_extra = self.drop_mi_index,
        .expand = .horizontal,
    }));
    self.drop_mi_id = self.drop_mi.data().id;
    self.drop_mi.processEvents();
    self.drop_mi.drawBackground();

    if (self.drop_first_frame) {
        if (self.init_options.selected_index) |si| {
            if (si == self.drop_mi_index) {
                dvui.focusWidget(self.drop_mi.data().id, null, null);
                dvui.dataSet(null, self.data().id, "_drop_adjust", self.drop_height);
            }
        } else if (self.drop_mi_index == 0) {
            dvui.focusWidget(self.drop_mi.data().id, null, null);
            dvui.dataSet(null, self.data().id, "_drop_adjust", self.drop_height);
        }
    }
    self.drop_mi_index += 1;

    return &self.drop_mi;
}

pub fn deinit(self: *DropdownWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (self.drop != null) {
        self.drop.?.deinit();
        self.drop = null;
    }
    self.menuItem.deinit();
    self.menu.deinit();
}

const Options = dvui.Options;
const Point = dvui.Point;
const Rect = dvui.Rect;
const Event = dvui.Event;
const WidgetData = dvui.WidgetData;
const AccessKit = dvui.AccessKit;

const MenuWidget = dvui.MenuWidget;
const MenuItemWidget = dvui.MenuItemWidget;
const FloatingMenuWidget = dvui.FloatingMenuWidget;
const LabelWidget = dvui.LabelWidget;
const TypeAhead = dvui.TypeAhead;
const std = @import("std");
const dvui = @import("../dvui.zig");

test {
    @import("std").testing.refAllDecls(@This());
}

const TestTyped = struct {
    var choice: usize = 0;
    const entries: []const []const u8 = &.{ "Apache", "BSD", "BSD Zero", "MIT", "Älter" };

    fn frame() !dvui.App.Result {
        _ = dvui.dropdown(@src(), entries, .{ .choice = &choice }, .{}, .{ .tag = "dd" });
        _ = dvui.button(@src(), "other", .{}, .{ .tag = "other" });
        for (dvui.events()) |*e| {
            if (e.handled or e.evt != .key) continue;
            if (e.evt.key.code == .escape and e.evt.key.action == .down) escapes += 1;
        }
        return .ok;
    }

    /// The presses of Escape that the window saw unhandled.
    var escapes: usize = 0;

    fn key(code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }

    /// Lets more than `TypeAhead.timeout_ns` pass, a frame at a time.
    fn pause() !void {
        const until = dvui.frameTimeNS() + TypeAhead.timeout_ns;
        while (dvui.frameTimeNS() <= until) _ = try dvui.testing.step(frame);
    }

    /// Gives the dropdown the focus, closed, with `at` chosen.
    fn start(at: usize) !void {
        choice = at;
        escapes = 0;
        try dvui.testing.settle(frame);
        try key(.tab, .none);
        try std.testing.expect(dvui.focusedWidgetId() != null);
    }

    fn open() bool {
        return dvui.currentWindow().subwindows.stack.items.len > 1;
    }
};

test "a key typed in a closed dropdown chooses the next entry that starts with it, at once" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestTyped.start(0);

    try TestTyped.key(.b, .none);
    try std.testing.expectEqual(@as(usize, 1), TestTyped.choice);
    try std.testing.expect(!TestTyped.open());
    // the letter again, the next that starts with it, and from the first past the last
    try TestTyped.key(.b, .none);
    try std.testing.expectEqual(@as(usize, 2), TestTyped.choice);
    try TestTyped.key(.b, .none);
    try std.testing.expectEqual(@as(usize, 1), TestTyped.choice);
    try TestTyped.pause();
    try TestTyped.key(.m, .none);
    try std.testing.expectEqual(@as(usize, 3), TestTyped.choice);
    // the keys within a second of each other are one search, case ignored
    try TestTyped.pause();
    try TestTyped.key(.b, .lshift);
    try TestTyped.key(.s, .none);
    try TestTyped.key(.d, .none);
    try std.testing.expectEqual(@as(usize, 1), TestTyped.choice);
    // a search that reaches none leaves the choice
    try TestTyped.key(.q, .none);
    try std.testing.expectEqual(@as(usize, 1), TestTyped.choice);
    // a letter beyond ASCII, as a text
    try TestTyped.pause();
    try dvui.testing.writeText("ä");
    try dvui.testing.settle(TestTyped.frame);
    try std.testing.expectEqual(@as(usize, 4), TestTyped.choice);
    try std.testing.expect(!TestTyped.open());
}

test "Escape closes an open dropdown, and is left to the window while it is closed" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestTyped.start(1);

    try TestTyped.key(.escape, .none);
    try std.testing.expectEqual(@as(usize, 1), TestTyped.escapes);
    try std.testing.expect(!TestTyped.open());

    try dvui.testing.moveTo("dd");
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestTyped.frame);
    try std.testing.expect(TestTyped.open());
    try TestTyped.key(.escape, .none);
    try std.testing.expect(!TestTyped.open());
    try std.testing.expectEqual(@as(usize, 1), TestTyped.escapes);
    try std.testing.expectEqual(@as(usize, 1), TestTyped.choice);

    // closed again, the next Escape is the window's
    try TestTyped.key(.escape, .none);
    try std.testing.expectEqual(@as(usize, 2), TestTyped.escapes);
}

test "a key typed in an open dropdown moves the highlight, and Enter chooses" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestTyped.start(0);
    try dvui.testing.moveTo("dd");
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestTyped.frame);
    try std.testing.expect(TestTyped.open());

    try TestTyped.key(.b, .none);
    try TestTyped.key(.b, .none);
    try std.testing.expectEqual(@as(usize, 0), TestTyped.choice);
    try std.testing.expect(TestTyped.open());
    try TestTyped.key(.enter, .none);
    try std.testing.expectEqual(@as(usize, 2), TestTyped.choice);
    try std.testing.expect(!TestTyped.open());

    try dvui.testing.moveTo("dd");
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestTyped.frame);
    try TestTyped.pause();
    try TestTyped.key(.m, .none);
    try TestTyped.key(.enter, .none);
    try std.testing.expectEqual(@as(usize, 3), TestTyped.choice);
}

test "a disabled dropdown opens by no click and no key, and takes no focus by Tab" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const Temp = struct {
        var choice: usize = 0;
        var picked: u32 = 0;
        fn frame() !dvui.App.Result {
            _ = dvui.button(@src(), "before", .{}, .{ .tag = "before" });
            if (dvui.dropdown(@src(), TestTyped.entries, .{ .choice = &choice }, .{ .disabled = true }, .{
                .tag = "dd",
            })) picked += 1;
            _ = dvui.button(@src(), "after", .{}, .{ .tag = "after" });
            return .ok;
        }
        fn key(code: dvui.enums.Key) !void {
            try dvui.testing.pressKey(code, .none);
            try dvui.testing.settle(frame);
        }
    };

    try dvui.testing.settle(Temp.frame);
    try dvui.testing.moveTo("dd");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Temp.frame);
    try std.testing.expect(!TestTyped.open());
    try std.testing.expectEqual(null, dvui.focusedWidgetId());

    try dvui.testing.moveTo("before");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Temp.frame);
    try dvui.testing.expectFocused("before");
    try Temp.key(.tab);
    try dvui.testing.expectFocused("after");
    try std.testing.expectEqual(0, Temp.choice);
    try std.testing.expectEqual(0, Temp.picked);
}
