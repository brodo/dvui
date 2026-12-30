const std = @import("std");
const dvui = @import("../dvui.zig");

const Event = dvui.Event;
const Options = dvui.Options;
const Rect = dvui.Rect;
const RectScale = dvui.RectScale;
const CornerRect = dvui.CornerRect;
const Size = dvui.Size;
const Widget = dvui.Widget;
const WidgetData = dvui.WidgetData;
const AccessKit = dvui.AccessKit;

/// The parent menu of this item
const menu = dvui.MenuWidget.current;

const MenuItemWidget = @This();

pub var defaults: Options = .{
    .name = "Menu Item",
    .role = .menu_item,
    .corners = .default,
    .padding = Rect.all(6),
    .style = .control,
};

pub const InitOptions = struct {
    submenu: bool = false,
    highlight_only: bool = false,
    focus_as_outline: bool = false,

    /// The access key of the item, a letter or digit of its label, which
    /// `dvui.menuItemLabel` underlines while `dvui.accessKeysShown`.  Typed
    /// in its open menu, alone or with Alt, it picks the item; with Alt, it
    /// picks an item of a menu that is not floating, as a menu bar, where the
    /// focus is in that menu, and in a `dvui.menuBar` wherever the focus is
    /// in its subwindow.  Where several items of a menu have the key, it
    /// moves the focus to the next of them and picks none.  An item that
    /// opens a submenu opens it.  ASCII letters match without regard to case;
    /// another character matches the text typed.
    access_key: ?u21 = null,

    /// The words of the key of the item's command, as "Ctrl+S", which
    /// `dvui.menuItemLabel` draws at the item's right end.  The program acts
    /// on the key itself.
    shortcut: ?[]const u8 = null,

    /// The item's mark, a check or a radio dot, and whether it is on.  It is
    /// drawn in a column at the left of the item's contents, which every item
    /// of a menu keeps once one of its items has a mark, so their contents
    /// start at one left edge.  The item is told to AccessKit as a checkbox or
    /// a radio button of a menu, checked or unchecked.  Null for an item that
    /// marks nothing.
    mark: ?Mark = null,

    /// Whether the item can't act now: drawn grayed, it is neither activated
    /// nor opens its submenu, by a click, a key or its access key, and is told
    /// to AccessKit as disabled.  It still takes the focus, as the arrows and
    /// the pointer reach it.
    disabled: bool = false,

    /// Why the item is disabled, shown as its tooltip while the pointer rests
    /// on it and while the keyboard moved the focus to it
    /// (`FloatingTooltipWidget.InitOptions.focus_id`), and told to AccessKit
    /// as its description.  Read only where
    /// `disabled` is true.
    disabled_reason: ?[]const u8 = null,

    /// The item's words, which the keys typed in its open menu reach where no
    /// item of the menu has the key as its access key (`dvui.TypeAhead`): the
    /// keys typed within a second of each other move the focus to the next
    /// item whose words start with them, case ignored, a letter typed again to
    /// the next that starts with it; they pick none, and pass over a disabled
    /// item.  The menus that take it are those that take an access key alone,
    /// and a dropdown's.  Null for an item the keys don't reach.
    type_ahead: ?[]const u8 = null,
};

/// What an item's mark is, and whether it is on.
pub const Mark = union(enum) {
    /// A check, of an item that turns a setting on or off.
    check: bool,
    /// A dot, of one item of several of which one is on.
    radio: bool,

    pub fn on(self: Mark) bool {
        return switch (self) {
            inline else => |v| v,
        };
    }
};

wd: WidgetData,
highlight: bool = false,
init_opts: InitOptions,
activated: bool = false,
show_active: bool = false,
mouse_over: bool = false,
hover_t: f32 = 0,
/// The width of the column of the marks at the left of the contents, 0 in a
/// menu with no marks.
mark_column: f32 = 0,

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *MenuItemWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    var options = defaults.override(opts);
    if (init_opts.mark) |mark| if (opts.role == null) {
        options.role = switch (mark) {
            .check => .menu_item_check_box,
            .radio => .menu_item_radio,
        };
    };
    var column: f32 = 0;
    if (menu()) |m| {
        if (init_opts.mark != null) m.marks_this_frame = true;
        // the column of the marks, as the menu had it in the frame before
        if (m.marks) {
            column = markColumnWidth(options);
            var pad = options.paddingGet();
            pad.x += column;
            options.padding = pad;
        }
    }
    const wd = WidgetData.init(src, .{}, options);

    self.* = .{
        .wd = wd,
        .init_opts = init_opts,
        .mark_column = column,
    };

    self.data().register();

    dvui.tabIndexSet(self.data().id, self.data().options.tab_index, self.data().rectScale().r);

    if (self.init_opts.submenu) menu().?.submenu_menuItem_this_frame = true;

    // picked by its access key in the frame before, see `MenuWidget.accessKey`
    if (dvui.dataGet(null, self.data().id, "_access_picked", void) != null) {
        dvui.dataRemove(null, self.data().id, "_access_picked");
        self.activated = true;
    }
    if (menu()) |m| if (m.first_item == null) {
        m.first_item = self.data().id;
    };

    self.data().borderAndBackground(.{});

    dvui.parentSet(self.widget());
    if (self.data().accesskit_node()) |ak_node| {
        AccessKit.nodeAddAction(ak_node, AccessKit.Action.focus);
        AccessKit.nodeAddAction(ak_node, AccessKit.Action.click);
        if (self.init_opts.access_key) |key| {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(key, &buf) catch 0;
            if (len > 0) AccessKit.nodeSetAccessKeyWithLength(ak_node, &buf, len);
        }
        if (self.init_opts.shortcut) |sc| AccessKit.nodeSetKeyboardShortcutWithLength(ak_node, sc.ptr, sc.len);
        if (self.init_opts.mark) |mark|
            AccessKit.nodeSetToggled(ak_node, if (mark.on()) AccessKit.Toggled.ak_true else AccessKit.Toggled.ak_false);
        if (self.init_opts.disabled) {
            AccessKit.nodeSetDisabled(ak_node);
            if (self.init_opts.disabled_reason) |why| AccessKit.nodeSetDescriptionWithLength(ak_node, why.ptr, why.len);
        }
    }
}

/// The first character of `words`, null where they have none.
fn firstCharacter(words: []const u8) ?u21 {
    var it = (std.unicode.Utf8View.init(words) catch return null).iterator();
    return it.nextCodepoint();
}

/// The width of the column of the marks in a menu whose items have `options`:
/// a mark as high as a line of the text, and the space after it.
fn markColumnWidth(options: Options) f32 {
    return options.fontGet().textHeight() + options.paddingGet().x;
}

/// Draws the item's mark, where it is on, in the column at the left of its
/// contents, in the color of its text.
fn drawMark(self: *MenuItemWidget, mark: Mark) void {
    if (!mark.on() or !menu().?.marks) return;
    const opts = self.style();
    const rs = self.data().contentRectScale();
    const size = opts.fontGet().textHeight() * rs.s;
    const x = rs.r.x - self.mark_column * rs.s;
    const r: Rect.Physical = .{ .x = x, .y = rs.r.y + (rs.r.h - size) / 2, .w = size, .h = size };
    const color = opts.color(.text);
    switch (mark) {
        .check => {
            const thick = @max(1.0, size / 8);
            var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
            defer path.deinit();
            path.addPoint(.{ .x = r.x + 0.2 * r.w, .y = r.y + 0.52 * r.h });
            path.addPoint(.{ .x = r.x + 0.42 * r.w, .y = r.y + 0.74 * r.h });
            path.addPoint(.{ .x = r.x + 0.8 * r.w, .y = r.y + 0.28 * r.h });
            dvui.Path.stroke(&.{path.build()}, .{ .thickness = thick, .color = color });
        },
        .radio => dvui.Path.stroke(&.{.{ .start = r.center() }}, .{
            .thickness = size / 3,
            .color = color,
            .endcap_style = .round,
        }),
    }
}

pub fn drawBackground(self: *MenuItemWidget) void {
    self.hover_t = dvui.hoverFade(self.data().id, self.highlight);

    var focused: bool = self.data().id == dvui.focusedWidgetId();

    if (self.data().id == dvui.focusedWidgetIdInCurrentSubwindow()) {
        menu().?.focused_menuItem_this_frame = true;
    }

    if (focused and menu().?.mouse_over and !self.mouse_over and (menu().?.submenus_activated or menu().?.floating())) {
        // our menu got a mouse over but we didn't even though we were focused
        focused = false;
        dvui.focusWidget(menu().?.group.data().id, null, null);
    }

    if (focused or ((self.data().id == dvui.focusedWidgetIdInCurrentSubwindow()) and self.highlight)) {
        if (!self.init_opts.submenu or !menu().?.submenus_activated) {
            if (!self.init_opts.highlight_only) {
                if (self.init_opts.focus_as_outline) {
                    self.show_active = true;
                } else if (menu().?.mouse_mode and !menu().?.mouse_over) {
                    // following mouse but it's outside the menu
                } else {
                    self.show_active = true;
                }
            }
        }
    }

    if (self.data().visible()) {
        const cols = self.style();
        const rs = self.data().backgroundRectScale();
        const cr = self.data().options.cornersGet().scale(rs.s, CornerRect.Physical);
        if (self.show_active) {
            if (self.init_opts.focus_as_outline) {
                self.data().focusBorder();
                if (self.highlight) {
                    rs.r.fill(cr, .{ .color = cols.color(.fill), .fade = 1.0 });
                }
            } else {
                rs.r.fill(cr, .{ .color = cols.color(.fill), .fade = 1.0 });
            }
        } else if ((self.data().id == dvui.focusedWidgetIdInCurrentSubwindow()) or self.highlight or self.hover_t > 0) {
            rs.r.fill(cr, .{ .color = cols.color(.fill), .fade = 1.0 });
        } else if (self.data().options.backgroundGet()) {
            rs.r.fill(cr, .{ .color = cols.color(.fill), .fade = 1.0 });
        }
        if (self.init_opts.mark) |mark| self.drawMark(mark);
    }
}

/// Returns an `Options` struct with color/style overrides for the hover and press state
pub fn style(self: *MenuItemWidget) Options {
    var opts: Options = self.data().options.styleOnly();
    if (self.show_active and !self.init_opts.focus_as_outline) {
        const rest_fill = opts.color(.fill);
        opts.style = .highlight;
        const active_fill = opts.color_fill_hover orelse opts.color(.fill);
        const active_text = opts.color_text_hover orelse opts.color(.text_hover);
        if (self.highlight) {
            opts.color_fill = rest_fill.lerp(active_fill, self.hover_t);
            opts.color_text = active_text;
        } else {
            opts.color_fill = active_fill;
            opts.color_text = active_text;
        }
    } else if (self.hover_t > 0) {
        // mouse is over us (or just left us)
        opts.color_fill = opts.color(.fill).lerp(opts.color_fill_hover orelse opts.color(.fill_hover), self.hover_t);
        opts.color_text = opts.color(.text).lerp(opts.color_text_hover orelse opts.color(.text_hover), self.hover_t);
    }
    if (self.init_opts.disabled) {
        // grayed as a grayed button is
        opts.color_text = .{ .color = dvui.Color.average(opts.color(.text).toColor(), opts.color(.fill).toColor()) };
    }

    return opts;
}

pub fn matchEvent(self: *MenuItemWidget, e: *Event) bool {
    return dvui.eventMatchSimple(e, self.data());
}

pub fn processEvents(self: *MenuItemWidget) void {
    const evts = dvui.events();
    for (evts) |*e| {
        if (!self.matchEvent(e))
            continue;

        self.processEvent(e);
    }
}

/// The item's rect where it was activated, or where its submenu is to be open;
/// null for a disabled item.
pub fn activeRect(self: *const MenuItemWidget) ?Rect.Natural {
    if (self.init_opts.disabled) return null;
    var act = false;
    if (self.init_opts.submenu) {
        if (menu().?.submenus_activated and (self.data().id == dvui.focusedWidgetIdInCurrentSubwindow())) {
            act = true;
        }
    } else if (self.activated) {
        act = true;
    }

    if (act) {
        return self.data().backgroundRectScale().r.toNatural();
    } else {
        return null;
    }
}

pub fn widget(self: *MenuItemWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *const MenuItemWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *MenuItemWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    _ = id;
    return dvui.placeIn(self.data().contentRect().justSize(), min_size, e, g);
}

pub fn screenRectScale(self: *MenuItemWidget, rect: Rect) RectScale {
    return self.data().contentRectScale().rectToRectScale(rect);
}

pub fn minSizeForChild(self: *MenuItemWidget, s: Size) void {
    self.data().minSizeMax(self.data().options.padSize(s));
}

pub fn processEvent(self: *MenuItemWidget, e: *Event) void {
    switch (e.evt) {
        .mouse => |me| {
            if (me.action == .focus) {
                e.handle(@src(), self.data());
                dvui.focusWidget(self.data().id, null, e.num);
            } else if (me.action == .press and me.button.pointer()) {
                // This works differently than normal (like buttons) where we
                // captureMouse on press, to support the mouse
                // click-open-drag-select-release-activate pattern for menus
                // and dropdowns.  However, we still need to do the capture
                // pattern for touch.
                //
                // This is how dropdowns are triggered.
                e.handle(@src(), self.data());
                if (self.init_opts.submenu) {
                    dvui.dataRemove(null, menu().?.data().id, "_submenus_activating");
                    if (!menu().?.floating() and !menu().?.submenus_activated) {
                        // If not floating, then we are toggling focus-on-hover, set a bit
                        dvui.dataSet(null, menu().?.data().id, "_submenus_activating", {});
                    }
                    menu().?.submenus_activated = true;
                }

                if (me.button.touch()) {
                    // with touch we have to capture otherwise any motion will
                    // cause scroll to capture
                    dvui.captureMouse(self.data(), e.num);
                    dvui.dragPreStart(me.button, me.p, .{});
                }
            } else if (me.action == .release) {
                e.handle(@src(), self.data());
                if (self.init_opts.submenu) {
                    // Only non floating menus can toggle focus-on-hover
                    if (!menu().?.floating() and dvui.dataGet(null, menu().?.data().id, "_submenus_activating", void) == null) {
                        // Toggle the submenu closed
                        menu().?.submenus_activated = false;
                        dvui.refresh(null, @src(), self.data().id);
                    }
                } else if (self.data().id == dvui.focusedWidgetIdInCurrentSubwindow()) {
                    self.activated = true;
                    dvui.refresh(null, @src(), self.data().id);
                }

                if (dvui.captured(self.data().id)) {
                    // should only happen with touch
                    dvui.captureMouse(null, e.num);
                }
                dvui.dragEnd(me.button);
            } else if (me.action == .motion and me.button.touch()) {
                if (dvui.captured(self.data().id)) {
                    if (dvui.dragging(me, null)) |_| {
                        // if we overcame the drag threshold, then that
                        // means the person probably didn't want to touch
                        // this, maybe they were trying to scroll
                        dvui.captureMouse(null, e.num);
                        dvui.dragEnd(me.button);
                    }
                }
            } else if (me.action == .position) {
                // We get a .position mouse event every frame.  If we
                // focus the menu item under the mouse even if it's not
                // moving then it breaks keyboard navigation.
                if (dvui.mouseTotalMotion().nonZero()) {
                    if (menu().?.focused_menuItem or menu().?.submenus_activated) {
                        // we shouldn't have gotten this event if the motion
                        // was towards a submenu (caught in MenuWidget)
                        dvui.focusSubwindow(null, null); // focuses the window we are in
                        dvui.focusWidget(self.data().id, null, null);

                        if (self.init_opts.submenu and menu().?.floating()) {
                            menu().?.submenus_activated = true;
                        }
                    }
                }

                if (menu().?.mouse_mode) {
                    self.mouse_over = true;
                    dvui.cursorSet(.arrow);
                    self.highlight = true;
                }
            }
        },
        .key => |ke| {
            if (ke.action == .down and ke.matchBind("activate")) {
                e.handle(@src(), self.data());
                if (self.init_opts.submenu) {
                    menu().?.submenus_activated = true;
                } else {
                    self.activated = true;
                    dvui.refresh(null, @src(), self.data().id);
                }
            } else if (ke.code == .right and ke.action == .down) {
                if (self.init_opts.submenu and menu().?.init_opts.dir == .vertical) {
                    e.handle(@src(), self.data());
                    menu().?.submenus_activated = true;
                }
            } else if (ke.code == .down and ke.action == .down) {
                if (self.init_opts.submenu and menu().?.init_opts.dir == .horizontal) {
                    e.handle(@src(), self.data());
                    menu().?.submenus_activated = true;
                }
            }
        },
        else => {},
    }
}

pub fn deinit(self: *MenuItemWidget) void {
    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    if (self.init_opts.disabled) if (self.init_opts.disabled_reason) |why| {
        const at: dvui.FloatingTooltipWidget.InitOptions = .{
            .active_rect = self.data().borderRectScale().r,
            .focus_id = self.data().id,
        };
        dvui.tooltip(@src(), at, "{s}", .{why}, .{});
    };
    if (menu()) |m| {
        const id = self.data().id;
        const submenu = self.init_opts.submenu;
        if (self.init_opts.access_key) |key| m.accessKeyAdd(.{ .key = key, .id = id, .submenu = submenu });
        if (self.init_opts.type_ahead) |words| if (firstCharacter(words)) |first| m.accessKeyAdd(.{
            .key = first,
            .id = id,
            .submenu = submenu,
            .kind = .type_ahead,
            .words = words,
            .disabled = self.init_opts.disabled,
        });
    }
    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
    dvui.parentReset(self.data().id, self.data().parent);
}

test {
    @import("std").testing.refAllDecls(@This());
}

test "menuItem click sets last_focused_id_this_frame" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    const fns = struct {
        var last_focused_id_set: ?dvui.Id = null;

        fn frame() !dvui.App.Result {
            var m = dvui.menu(@src(), .vertical, .{ .padding = .all(10), .tag = "menu" });
            defer m.deinit();

            const last_focused = dvui.lastFocusedIdInFrame();

            if (dvui.menuItemLabel(@src(), "item 1", .{}, .{ .tag = "item 1" })) |_| {
                dvui.focusWidget(m.data().id, null, null);
            }
            _ = dvui.menuItemLabel(@src(), "item 2", .{}, .{ .tag = "item 2" });

            last_focused_id_set = dvui.lastFocusedIdInFrameSince(last_focused);

            return .ok;
        }
    };

    try dvui.testing.settle(fns.frame);

    // clicking on item 2 should tell us that it got focus this frame
    try dvui.testing.moveTo("item 2");
    try dvui.testing.click(.left);
    _ = try dvui.testing.step(fns.frame);
    try std.testing.expect(fns.last_focused_id_set == dvui.tagGet("item 2").?.id);
    try dvui.testing.expectFocused("item 2");

    // clicking on item 1 should tell us that menu got focus this frame
    try dvui.testing.moveTo("item 1");
    try dvui.testing.click(.left);
    _ = try dvui.testing.step(fns.frame);
    try std.testing.expect(fns.last_focused_id_set == dvui.tagGet("menu").?.id);
    try dvui.testing.expectFocused("menu");
}
