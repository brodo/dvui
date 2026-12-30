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
const BoxWidget = dvui.BoxWidget;
const AccessKit = dvui.AccessKit;
const TypeAhead = dvui.TypeAhead;

const enums = dvui.enums;

const MenuWidget = @This();

/// This allows for other widgets to register as the root
/// of some widget chain to be notified when, for example,
/// the menu chain closes.
///
/// This is used by `dvui.ContextWidget`
pub const Root = struct {
    ptr: *anyopaque,
    close: *const fn (ptr: *anyopaque, reason: CloseReason) void,

    var current: ?Root = null;

    pub fn set(root: ?Root) ?Root {
        defer Root.current = root;
        return Root.current;
    }
};

pub const CloseReason = enum {
    /// The user pressed some button that causes the menu to close
    intentional,
    /// The menu lost focus or similar and should close, but the
    /// user didn't explicitly close the menu themselves.
    unintentional,
};

var menu_current: ?*MenuWidget = null;

pub fn current() ?*MenuWidget {
    return menu_current;
}

fn menuSet(m: ?*MenuWidget) ?*MenuWidget {
    const ret = menu_current;
    menu_current = m;
    return ret;
}

pub var defaults: Options = .{
    .name = "Menu",
    .role = .menu,
    .style = .window,
};

pub const InitOptions = struct {
    dir: enums.Direction,
    parentSubwindowId: ?dvui.Id = null,
    keyboard_nav: dvui.FloatingMenuWidget.Style = .menu,
    /// The menu bar of its subwindow, as `dvui.menuBar` makes: the keys of
    /// `Window.keybinds` "menu_bar" (F10) and a press of Alt alone move the
    /// focus to its first item and back, and Alt with the access key of one
    /// of its items picks it wherever the focus is in the subwindow.  As its
    /// menus close, the focus goes back to the widget that had it before.
    menu_bar: bool = false,
};

/// An item of a menu that has an access key, or words the letters typed reach,
/// as it was drawn this frame.  See `MenuItemWidget.InitOptions.access_key` and
/// `MenuItemWidget.InitOptions.type_ahead`.
pub const AccessKeyItem = struct {
    /// The key, a character with its case folded (`TypeAhead.fold`): the
    /// access key, or the first character of the words.
    key: u21,
    id: dvui.Id,
    submenu: bool,
    kind: Kind = .access_key,
    /// The item's words, for `.type_ahead`.
    words: []const u8 = "",
    /// Whether the item is disabled, which a search passes over.
    disabled: bool = false,

    pub const Kind = enum {
        /// The item's access key.
        access_key,
        /// The item's words, which the keys typed reach.
        type_ahead,
    };
};

/// The menu bar of a window as it was drawn this frame, which `Window.end`
/// gives the keys no widget took.  See `InitOptions.menu_bar`.
pub const Bar = struct {
    id: dvui.Id,
    subwindow: dvui.Id,
    items: []const AccessKeyItem,
    first_item: ?dvui.Id,
    /// Whether one of its menus is open.
    open: bool,
    /// Whether one of its items has the focus of its subwindow.
    focused: bool,
};

wd: WidgetData,

init_opts: InitOptions,
winId: dvui.Id,
parentMenu: ?*MenuWidget = null,
last_focus: dvui.Id,
/// SAFETY: Set in `install`
group: dvui.FocusGroupWidget = undefined,
/// SAFETY: Set in `install`
box: BoxWidget = undefined,

// whether submenus should be open
submenus_activated: bool = false,

// Includes menu/group itself, this is used to know if hovering the mouse over
// a menuItem should focus it.  If there is a non-menItem widget in the menu,
// then if that has focus we don't want to focus menuItems on mouse over.
focused_menuItem: bool = false,
focused_menuItem_this_frame: bool = false,

submenu_menuItem_this_frame: bool = false,

mouse_over: bool = false,

// if we have a child popup menu, save it's rect for next frame
// supports mouse skipping over menu items if towards the submenu
child_popup_rect: ?Rect.Physical = null,

// false means the last interaction we got was keyboard, so don't highlight the
// entry that happens to be under the mouse
mouse_mode: bool = false,

/// The items with an access key drawn so far this frame, in the arena.
access_keys: std.ArrayList(AccessKeyItem) = .empty,
/// The first item drawn this frame.
first_item: ?dvui.Id = null,

/// Whether an item of the menu had a mark in the frame before, so that each
/// item keeps the column of the marks.  See `MenuItemWidget.InitOptions.mark`.
marks: bool = false,
/// Whether an item drawn so far this frame has a mark.
marks_this_frame: bool = false,

/// It's expected to call this when `self` is `undefined`
pub fn init(self: *MenuWidget, src: std.builtin.SourceLocation, init_opts: InitOptions, opts: Options) void {
    self.* = MenuWidget{
        .wd = WidgetData.init(src, .{}, defaults.override(opts)),
        .init_opts = init_opts,
        .winId = dvui.subwindowCurrentId(),
        .last_focus = dvui.lastFocusedIdInFrame(),
    };

    if (dvui.dataGet(null, self.wd.id, "_sub_act", bool)) |a| {
        self.submenus_activated = a;
    }

    self.focused_menuItem = dvui.dataGet(null, self.wd.id, "_has_focused_menuItem", bool) orelse false;
    self.marks = dvui.dataGet(null, self.wd.id, "_marks", bool) orelse false;

    // keep this alive if it was set in MenuItemWidget
    _ = dvui.dataGet(null, self.wd.id, "_submenus_activating", void);
    // and this, set as the keyboard moved the focus into the menu
    _ = dvui.dataGet(null, self.wd.id, "_prev_focus", ?dvui.Id);

    if (dvui.dataGet(null, self.wd.id, "_mouse_mode", bool)) |mouse_mode| self.mouse_mode = mouse_mode;
    TypeAhead.keep(self.wd.id);

    dvui.parentSet(self.widget());
    self.parentMenu = menuSet(self);
    self.data().register();
    self.data().borderAndBackground(.{});

    const evts = dvui.events();
    for (evts) |*e| {
        // exempt modifier keys from turning off mouse mode
        if (e.evt == .key and e.evt.key.action == .down and !e.evt.key.code.isModifier()) {
            self.mouse_mode = false;
        } else if (e.evt == .mouse and e.evt.mouse.action != .position) {
            self.mouse_mode = true;
        }

        if (!dvui.eventMatchSimple(e, self.data()))
            continue;

        self.processEvent(e);
    }

    switch (self.init_opts.keyboard_nav) {
        .menu => self.group.init(@src(), .{ .nav_key_dir = self.init_opts.dir }, .{}),
        .popup => {},
    }

    // a floating menu could have been opened by mouse, but then a key is
    // pressed, so focus the group which will focus the first thing in the menu
    if (self.floating() and dvui.focusedWidgetIdInCurrentSubwindow() == null) {
        switch (self.init_opts.keyboard_nav) {
            .menu => dvui.focusWidget(self.group.data().id, null, null),
            .popup => dvui.focusWidget(self.data().id, null, null),
        }
    }

    self.box.init(@src(), .{ .dir = self.init_opts.dir }, self.data().options.strip().override(.{ .expand = .both }));
    self.box.drawBackground();
    if (self.data().accesskit_node()) |ak_node| {
        AccessKit.nodeAddAction(ak_node, AccessKit.Action.focus);
        AccessKit.nodeAddAction(ak_node, AccessKit.Action.click);
    }
}

pub fn close(self: *MenuWidget) void {
    dvui.refresh(null, @src(), self.data().id);
    self.close_chain(.intentional);
}

pub fn close_chain(self: *MenuWidget, reason: CloseReason) void {
    dvui.dataRemove(null, self.data().id, "_submenus_activating");
    self.submenus_activated = false;
    // close all submenus in the chain
    if (self.parentMenu) |pm| {
        pm.close_chain(reason);
    } else {
        if (Root.current) |root| {
            root.close(root.ptr, reason);
        }
        if (reason == .intentional) {
            // when a popup is closed because the user chose to, the
            // window that spawned it (which had focus previously)
            // should become focused again
            dvui.focusSubwindow(self.init_opts.parentSubwindowId orelse self.winId, null);
            focusBack(self.data().id, self.winId);
        }
    }
}

/// Gives the focus back to the widget that had it as the keyboard moved it
/// into the menu `id` of the subwindow `subwindow`, if it did.
fn focusBack(id: dvui.Id, subwindow: dvui.Id) void {
    const prev = dvui.dataGet(null, id, "_prev_focus", ?dvui.Id) orelse return;
    dvui.dataRemove(null, id, "_prev_focus");
    dvui.focusWidget(prev, subwindow, null);
}

pub fn accessKeyAdd(self: *MenuWidget, item: AccessKeyItem) void {
    var it = item;
    it.key = TypeAhead.fold(it.key);
    self.access_keys.append(dvui.currentWindow().arena(), it) catch |err| {
        dvui.logError(@src(), err, "Menu {x} could not keep an access key", .{self.data().id});
    };
}

/// Whether the event is typed with Alt held.
fn withAlt(e: *const Event) bool {
    return switch (e.evt) {
        .key => |ke| ke.mod.alt(),
        else => dvui.currentWindow().modifiers.alt(),
    };
}

/// What an access key did in a menu.
pub const Picked = enum { none, focused, submenu, item };

/// The item of `items` whose access key is `key` gets the focus of the
/// subwindow `subwindow` and is picked: its submenu opens, which the caller
/// does, or it is activated in the next frame.  Where several have the key,
/// the next of them after the focused one gets the focus and none is picked.
/// Where no item has the key as its access key and `type_ahead` names the id
/// that keeps a search (`TypeAhead`), the key extends that search, and the item
/// it reaches gets the focus, and none is picked: the next whose words start
/// with the keys typed within `TypeAhead.timeout_ns`, a disabled one passed over.
pub fn accessKey(
    items: []const AccessKeyItem,
    key: u21,
    type_ahead: ?dvui.Id,
    subwindow: dvui.Id,
    event_num: u16,
) Picked {
    const found = nextWithKey(items, key, .access_key, subwindow) orelse {
        const search_id = type_ahead orelse return .none;
        const search = TypeAhead.typed(search_id, key);
        const cw = dvui.currentWindow();
        const focused = if (cw.subwindows.get(subwindow)) |sw| sw.focused_widget_id else null;
        const at_focus = for (items, 0..) |it, i| {
            if (it.kind == .type_ahead and focused != null and it.id == focused.?) break i;
        } else null;
        const reached = search.pick(items.len, at_focus, Reachable{ .items = items }) orelse return .none;
        dvui.focusSubwindow(subwindow, event_num);
        dvui.focusWidget(items[reached].id, subwindow, event_num);
        return .focused;
    };
    if (type_ahead) |search_id| TypeAhead.end(search_id);
    const target = found.item;
    dvui.focusSubwindow(subwindow, event_num);
    if (found.count > 1) {
        dvui.focusWidget(target.id, subwindow, event_num);
        return .focused;
    }
    dvui.focusWidget(target.id, subwindow, event_num);
    if (target.submenu) return .submenu;
    dvui.dataSet(null, target.id, "_access_picked", {});
    dvui.refresh(null, @src(), target.id);
    return .item;
}

/// The items a search of `TypeAhead` reaches: those of their words, not disabled.
const Reachable = struct {
    items: []const AccessKeyItem,

    pub fn words(self: Reachable, i: usize) ?[]const u8 {
        const it = self.items[i];
        return if (it.kind == .type_ahead and !it.disabled) it.words else null;
    }
};

/// The item of `items` of `kind` with the key `key` that is next after the one
/// with the focus of `subwindow`, or the first, and how many have the key.
fn nextWithKey(
    items: []const AccessKeyItem,
    key: u21,
    kind: AccessKeyItem.Kind,
    subwindow: dvui.Id,
) ?struct { item: AccessKeyItem, count: usize } {
    const cw = dvui.currentWindow();
    const focused = if (cw.subwindows.get(subwindow)) |sw| sw.focused_widget_id else null;
    var count: usize = 0;
    var first: ?AccessKeyItem = null;
    var after_focused: ?AccessKeyItem = null;
    var seen_focused = false;
    for (items) |it| {
        if (it.kind != kind or it.key != key) continue;
        count += 1;
        if (first == null) first = it;
        if (seen_focused and after_focused == null) after_focused = it;
        if (focused != null and it.id == focused.?) seen_focused = true;
    }
    return .{ .item = after_focused orelse first orelse return null, .count = count };
}

/// What the menu bar `bar` does with a key event no widget took: F10 and a
/// tap of Alt (`alt_tap`) move the focus into it and back, Alt with an access
/// key picks its item.  True where it took the event.
pub fn barKey(bar: Bar, e: *Event, alt_tap: bool) bool {
    const cw = dvui.currentWindow();
    const active = bar.open or bar.focused;
    if (!active and cw.subwindows.focused_id != bar.subwindow) return false;
    const toggle = alt_tap or (e.evt == .key and e.evt.key.action == .down and e.evt.key.matchBind("menu_bar"));
    if (toggle) {
        if (active) {
            dvui.dataSet(null, bar.id, "_sub_act", false);
            // where the bar got the focus by a click, it leaves it
            if (dvui.dataGet(null, bar.id, "_prev_focus", ?dvui.Id) == null)
                dvui.focusWidget(null, bar.subwindow, null);
            focusBack(bar.id, bar.subwindow);
            dvui.focusSubwindow(bar.subwindow, null);
            cw.access_keys_cued = false;
        } else if (bar.first_item) |first| {
            remember(bar);
            dvui.focusSubwindow(bar.subwindow, e.num);
            dvui.focusWidget(first, bar.subwindow, e.num);
            cw.access_keys_cued = true;
        } else return false;
        dvui.refresh(null, @src(), bar.id);
        return true;
    }
    if (!withAlt(e)) return false;
    const key = TypeAhead.typedKey(e) orelse return false;
    if (!active) remember(bar);
    switch (accessKey(bar.items, key, null, bar.subwindow, e.num)) {
        .none => {
            if (!active) dvui.dataRemove(null, bar.id, "_prev_focus");
            return false;
        },
        .submenu => {
            dvui.dataSet(null, bar.id, "_sub_act", true);
            cw.access_keys_cued = true;
        },
        .focused => cw.access_keys_cued = true,
        // the item acts as clicked, and the focus stays where it was
        .item => if (!active) focusBack(bar.id, bar.subwindow),
    }
    dvui.refresh(null, @src(), bar.id);
    return true;
}

/// Keeps the widget that has the focus of the bar's subwindow, or that none
/// has, to give the focus back as the bar's menus close.
fn remember(bar: Bar) void {
    const sw = dvui.currentWindow().subwindows.get(bar.subwindow) orelse return;
    dvui.dataSet(null, bar.id, "_prev_focus", sw.focused_widget_id);
}

/// Whether Escape has something to close: a floating menu, a menu of this one
/// that is open, or the focus the keyboard moved into it, which it gives back.
/// A menu with nothing open, as a menu bar or a dropdown that is closed,
/// leaves Escape to what holds it, as a dialog that closes with it.
fn closesOnEscape(self: *MenuWidget) bool {
    return self.floating() or self.submenus_activated or
        dvui.dataGet(null, self.data().id, "_prev_focus", ?dvui.Id) != null;
}

pub fn floating(_: *MenuWidget) bool {
    return dvui.FloatingMenuWidget.currentGet() != null;
}

pub fn widget(self: *MenuWidget) Widget {
    return Widget.init(self, data, rectFor, screenRectScale, minSizeForChild);
}

pub fn data(self: *MenuWidget) *WidgetData {
    return self.wd.validate();
}

pub fn rectFor(self: *MenuWidget, id: dvui.Id, min_size: Size, e: Options.Expand, g: Options.Gravity) Rect {
    _ = id;
    return dvui.placeIn(self.data().contentRect().justSize(), min_size, e, g);
}

pub fn screenRectScale(self: *MenuWidget, rect: Rect) RectScale {
    return self.data().contentRectScale().rectToRectScale(rect);
}

pub fn minSizeForChild(self: *MenuWidget, s: Size) void {
    self.data().minSizeMax(self.data().options.padSize(s));
}

pub fn processEvent(self: *MenuWidget, e: *Event) void {
    switch (e.evt) {
        .mouse => |me| {
            if (me.action == .position) {
                if (dvui.mouseTotalMotion().nonZero()) {
                    if (dvui.dataGet(null, self.data().id, "_child_popup", ?Rect.Physical) orelse null) |r| {
                        const center = Point.Physical{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
                        const cw = dvui.currentWindow();
                        const to_center = center.diff(cw.mouse_pt_prev);
                        const movement = cw.mouse_pt.diff(cw.mouse_pt_prev);
                        const dot_prod = movement.x * to_center.x + movement.y * to_center.y;
                        const cos = dot_prod / (to_center.length() * movement.length());
                        if (std.math.acos(cos) < std.math.pi / 3.0) {
                            // there is an existing submenu and motion is
                            // towards the popup, so eat this event to
                            // prevent any menu items from focusing
                            e.handle(@src(), self.data());
                        }
                    }
                }

                if (self.mouse_mode and !e.handled) {
                    self.mouse_over = true;
                }
            }
        },
        else => {},
    }
}

pub fn processEventsAfter(self: *MenuWidget) void {
    const focus_id = dvui.lastFocusedIdInFrameSince(self.last_focus);

    const evts = dvui.events();
    for (evts) |*e| {
        if (!dvui.eventMatch(e, .{ .id = self.data().id, .focus_id = focus_id, .r = self.data().borderRectScale().r }))
            continue;

        // an access key: alone or with Alt in a floating menu that walks as a
        // menu or a menu bar, with Alt in another menu
        const alone = (self.floating() and self.init_opts.keyboard_nav == .menu) or self.init_opts.menu_bar;
        if (TypeAhead.typedKey(e)) |key| if (alone or withAlt(e)) {
            const search: ?dvui.Id = if (alone and !withAlt(e)) self.data().id else null;
            switch (accessKey(self.access_keys.items, key, search, self.winId, e.num)) {
                .none => {},
                .submenu => {
                    e.handle(@src(), self.data());
                    self.submenus_activated = true;
                    continue;
                },
                .focused, .item => {
                    e.handle(@src(), self.data());
                    continue;
                },
            }
        };

        switch (e.evt) {
            .key => |ke| {
                if (ke.action == .down or ke.action == .repeat) {
                    switch (ke.code) {
                        .escape => if (self.closesOnEscape()) {
                            e.handle(@src(), self.data());
                            self.close();
                        },
                        .up, .down => {
                            if (self.init_opts.keyboard_nav == .menu and self.init_opts.dir == .horizontal) {
                                e.handle(@src(), self.data());
                            }
                            // otherwise let focus group handle it
                        },
                        .left => {
                            if (self.init_opts.keyboard_nav == .menu and self.init_opts.dir == .vertical) {
                                e.handle(@src(), self.data());
                                if (self.parentMenu) |pm| {
                                    e.handle(@src(), self.data());
                                    pm.submenus_activated = false;
                                    if (self.init_opts.parentSubwindowId) |sid| {
                                        dvui.focusSubwindow(sid, null);
                                    }
                                }
                            }
                            // otherwise let focus group handle it
                        },
                        .right => {
                            if (self.init_opts.keyboard_nav == .menu and self.init_opts.dir == .vertical) {
                                e.handle(@src(), self.data());
                            }
                            // otherwise let focus group handle it
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
}

pub fn deinit(self: *MenuWidget) void {
    self.processEventsAfter();

    if (self.init_opts.keyboard_nav == .menu and self.group.data().id == dvui.focusedWidgetIdInCurrentSubwindow()) {
        self.focused_menuItem_this_frame = true;
    }

    // This prevents the following:
    // * click to open a menu
    // * click outside the menu, it closes
    // * hover back over a menu item (the menu should not reappear without clicking)
    // Only do this if we have a submenu menuItem, otherwise we'll screw up
    // suggestions, which never have a focused menuItem.
    if (self.submenu_menuItem_this_frame and !self.focused_menuItem_this_frame) {
        self.submenus_activated = false;
    }

    if (self.init_opts.menu_bar) {
        const cw = dvui.currentWindow();
        if (!self.submenus_activated and !self.focused_menuItem_this_frame) {
            // the focus left the bar some other way, as by a click
            dvui.dataRemove(null, self.data().id, "_prev_focus");
            cw.access_keys_cued = false;
        }
        cw.menu_bar = .{
            .id = self.data().id,
            .subwindow = self.winId,
            .items = self.access_keys.items,
            .first_item = self.first_item,
            .open = self.submenus_activated,
            .focused = self.focused_menuItem_this_frame,
        };
    }

    defer if (dvui.widgetIsAllocated(self)) dvui.widgetFree(self);
    defer self.* = undefined;
    self.box.deinit();
    if (self.init_opts.keyboard_nav == .menu) self.group.deinit();
    dvui.dataSet(null, self.data().id, "_mouse_mode", self.mouse_mode);
    dvui.dataSet(null, self.data().id, "_sub_act", self.submenus_activated);
    dvui.dataSet(null, self.data().id, "_has_focused_menuItem", self.focused_menuItem_this_frame);
    // the items are drawn again where the column of the marks comes or goes
    if (self.marks_this_frame != self.marks) dvui.refresh(null, @src(), self.data().id);
    dvui.dataSet(null, self.data().id, "_marks", self.marks_this_frame);
    // always overwrite with value from this frame to prevent saving stale value
    dvui.dataSet(null, self.data().id, "_child_popup", self.child_popup_rect);
    self.data().minSizeSetAndRefresh();
    self.data().minSizeReportToParent();
    _ = menuSet(self.parentMenu);
    dvui.parentReset(self.data().id, self.data().parent);
}

test {
    @import("std").testing.refAllDecls(@This());
}

const TestBar = struct {
    var picked: ?[]const u8 = null;
    /// Whether the bar is a `dvui.menuBar`, or a horizontal `dvui.menu`.
    var is_bar = true;

    fn pick(fw: *dvui.FloatingMenuWidget, what: []const u8) void {
        picked = what;
        fw.close();
    }

    /// A menu bar of File (Save with its key, Exit) and Edit (Copy with its key
    /// drawn by the program, Paste and Paste Special, both with the key p), and
    /// a button under it.
    fn frame() !dvui.App.Result {
        {
            var bar = if (is_bar) dvui.menuBar(@src(), .{}) else dvui.menu(@src(), .horizontal, .{});
            defer bar.deinit();
            if (dvui.menuItemLabel(@src(), "File", .{ .submenu = true, .access_key = 'F' }, .{ .tag = "file" })) |r| {
                var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
                defer fw.deinit();
                const save: MenuItemWidget.InitOptions = .{ .access_key = 's', .shortcut = "Ctrl+S" };
                if (dvui.menuItemLabel(@src(), "Save", save, .{ .tag = "save" }) != null) pick(fw, "save");
                if (dvui.menuItemLabel(@src(), "Exit", .{ .access_key = 'x' }, .{ .tag = "exit" }) != null)
                    pick(fw, "exit");
            }
            if (dvui.menuItemLabel(@src(), "Edit", .{ .submenu = true, .access_key = 'e' }, .{ .tag = "edit" })) |r| {
                var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
                defer fw.deinit();
                {
                    const copy: MenuItemWidget.InitOptions = .{ .access_key = 'c', .shortcut = "Ctrl+C" };
                    var mi = dvui.menuItem(@src(), copy, .{ .tag = "copy", .expand = .horizontal });
                    defer mi.deinit();
                    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
                    defer line.deinit();
                    dvui.labelAccessKey(@src(), "Copy", 'c', .{}, .{ .expand = .horizontal, .tag = "copy.label" });
                    dvui.menuItemShortcut(@src(), "Ctrl+C", .{ .tag = "copy.key" });
                    if (mi.activeRect() != null) pick(fw, "copy");
                }
                if (dvui.menuItemLabel(@src(), "Paste", .{ .access_key = 'p' }, .{ .tag = "paste" }) != null)
                    pick(fw, "paste");
                if (dvui.menuItemLabel(@src(), "Paste Special", .{ .access_key = 'p' }, .{ .tag = "special" }) != null)
                    pick(fw, "special");
            }
        }
        _ = dvui.button(@src(), "content", .{}, .{ .tag = "content" });
        var entry = dvui.textEntry(@src(), .{ .text = .{ .buffer = &entry_buffer } }, .{ .tag = "entry" });
        entry_text = entry.textGet();
        entry.deinit();
        for (dvui.events()) |*e| {
            if (e.handled or e.evt != .key or e.evt.key.action != .down) continue;
            if (e.evt.key.code == .escape) escapes += 1;
            for (window_binds) |name| {
                if (!e.evt.key.matchBind(name)) continue;
                e.handle(@src(), dvui.currentWindow().data());
                reached = name;
            }
        }
        return .ok;
    }

    /// The keybinds the window answers after its content, and the last of them
    /// that reached it.
    const window_binds = [_][]const u8{
        "test_f6", "test_f8", "test_d", "test_ctrl_n", "test_ctrl_shift_o", "test_ctrl_a", "test_ctrl_alt_e",
    };
    var reached: ?[]const u8 = null;
    /// The presses of Escape that reached the window unhandled.
    var escapes: usize = 0;

    fn bindForWindow() !void {
        const cw = dvui.currentWindow();
        try cw.keybinds.put(cw.gpa, "test_f6", .{ .key = .f6 });
        try cw.keybinds.put(cw.gpa, "test_f8", .{ .key = .f8 });
        try cw.keybinds.put(cw.gpa, "test_d", .{ .key = .d });
        try cw.keybinds.put(cw.gpa, "test_ctrl_n", .{ .key = .n, .control = true, .shift = false });
        try cw.keybinds.put(cw.gpa, "test_ctrl_shift_o", .{ .key = .o, .control = true, .shift = true });
        try cw.keybinds.put(cw.gpa, "test_ctrl_a", .{ .key = .a, .control = true });
        try cw.keybinds.put(cw.gpa, "test_ctrl_alt_e", .{ .key = .e, .control = true, .alt = true });
    }

    var entry_buffer: [32]u8 = @splat(0);
    /// What the text entry under the bar holds.
    var entry_text: []const u8 = "";

    /// Gives the focus to the text entry, emptied.
    fn startInEntry() !void {
        entry_buffer = @splat(0);
        try start();
        dvui.focusWidget((try dvui.testing.tagGet("entry")).id, null, null);
        try dvui.testing.settle(frame);
    }

    /// A key typing `text`, as a backend reports it: its press, the text, its
    /// release.
    fn keyTyping(code: enums.Key, mod: enums.Mod, text: []const u8) !void {
        const cw = dvui.currentWindow();
        _ = try cw.addEventKey(.{ .code = code, .mod = mod, .action = .down });
        _ = try cw.addEventText(.{ .text = text });
        _ = try cw.addEventKey(.{ .code = code, .mod = mod, .action = .up });
        try dvui.testing.settle(frame);
    }

    fn shown(tag_name: []const u8) bool {
        const t = dvui.tagGet(tag_name) orelse return false;
        return t.visible;
    }

    fn start() !void {
        picked = null;
        escapes = 0;
        try dvui.testing.settle(frame);
        dvui.focusWidget((try dvui.testing.tagGet("content")).id, null, null);
        try dvui.testing.settle(frame);
    }

    fn key(code: enums.Key, mod: enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }

    /// Alt pressed and released alone, as a backend reports it: the release
    /// has no modifier left.
    fn altTap() !void {
        const cw = dvui.currentWindow();
        _ = try cw.addEventKey(.{ .code = .left_alt, .mod = .lalt, .action = .down });
        _ = try cw.addEventKey(.{ .code = .left_alt, .mod = .none, .action = .up });
        try dvui.testing.settle(frame);
    }
};

test "Alt with an access key opens a menu of the bar, a letter picks its item, the focus goes back" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestBar.start();
    try std.testing.expect(!dvui.accessKeysShown());

    try TestBar.key(.f, .lalt);
    try std.testing.expect(TestBar.shown("save"));
    try dvui.testing.expectNotFocused("content");

    // a letter alone picks the item of the open menu, which closes
    try TestBar.key(.s, .none);
    try std.testing.expectEqualStrings("save", TestBar.picked.?);
    try std.testing.expect(!TestBar.shown("save"));
    try dvui.testing.expectFocused("content");

    // with Alt too, and without regard to case
    try TestBar.start();
    try TestBar.key(.f, .lalt);
    try TestBar.key(.x, .lalt);
    try std.testing.expectEqualStrings("exit", TestBar.picked.?);
    try dvui.testing.expectFocused("content");

    // Alt with another menu's key, while a menu is open, opens that menu
    try TestBar.start();
    try TestBar.key(.f, .lalt);
    try TestBar.key(.e, .lalt);
    try std.testing.expect(!TestBar.shown("save"));
    try std.testing.expect(TestBar.shown("copy"));
    try TestBar.key(.c, .none);
    try std.testing.expectEqualStrings("copy", TestBar.picked.?);

    // Escape closes the menu and gives the focus back
    try TestBar.start();
    try TestBar.key(.e, .lalt);
    try std.testing.expect(TestBar.shown("copy"));
    try TestBar.key(.escape, .none);
    try std.testing.expect(!TestBar.shown("copy"));
    try dvui.testing.expectFocused("content");

    // a key no item has, and a key with Control, picks nothing
    try TestBar.start();
    try TestBar.key(.q, .lalt);
    try TestBar.key(.f, .lcontrol);
    try std.testing.expect(!TestBar.shown("save"));
    try dvui.testing.expectFocused("content");
}

test "Escape closes an open menu of the bar and gives back the focus, and is left to the window with neither" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    defer TestBar.is_bar = true;

    for ([_]bool{ true, false }) |is_bar| {
        TestBar.is_bar = is_bar;
        // with the focus outside the bar, Escape is the window's
        try TestBar.start();
        try TestBar.key(.escape, .none);
        try std.testing.expectEqual(@as(usize, 1), TestBar.escapes);

        // an open menu closes, and the Escape goes no further
        try TestBar.start();
        try dvui.testing.moveTo("file");
        try dvui.testing.click(.left);
        try dvui.testing.settle(TestBar.frame);
        try std.testing.expect(TestBar.shown("save"));
        try TestBar.key(.escape, .none);
        try std.testing.expect(!TestBar.shown("save"));
        try std.testing.expectEqual(@as(usize, 0), TestBar.escapes);

        // the click left the focus on the bar, with no menu open: the
        // window's
        try dvui.testing.expectFocused("file");
        try TestBar.key(.escape, .none);
        try std.testing.expectEqual(@as(usize, 1), TestBar.escapes);
        try dvui.testing.expectFocused("file");
    }

    // the focus F10 moved into the bar goes back, and the Escape no further
    TestBar.is_bar = true;
    try TestBar.start();
    try TestBar.key(.f10, .none);
    try dvui.testing.expectFocused("file");
    try TestBar.key(.escape, .none);
    try dvui.testing.expectFocused("content");
    try std.testing.expectEqual(@as(usize, 0), TestBar.escapes);
}

test "a key two items of a menu have moves the focus between them and picks neither" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestBar.start();

    try TestBar.key(.e, .lalt);
    try TestBar.key(.p, .none);
    try dvui.testing.expectFocused("paste");
    try TestBar.key(.p, .none);
    try dvui.testing.expectFocused("special");
    try TestBar.key(.p, .none);
    try dvui.testing.expectFocused("paste");
    try std.testing.expect(TestBar.picked == null);
    try std.testing.expect(TestBar.shown("copy"));
}

test "F10 and a press of Alt alone move the focus to the menu bar and back, and show the access keys" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    for ([_]bool{ false, true }) |by_alt| {
        try TestBar.start();
        if (by_alt) try TestBar.altTap() else try TestBar.key(.f10, .none);
        try dvui.testing.expectFocused("file");
        try std.testing.expect(!TestBar.shown("save"));
        try std.testing.expect(dvui.accessKeysShown());

        // the bar walks by the arrows, and a letter alone opens its menu
        try TestBar.key(.right, .none);
        try dvui.testing.expectFocused("edit");
        try TestBar.key(.f, .none);
        try std.testing.expect(TestBar.shown("save"));
        try TestBar.key(.escape, .none);
        try dvui.testing.expectFocused("content");
        try std.testing.expect(!dvui.accessKeysShown());

        // the same key again leaves the bar
        if (by_alt) try TestBar.altTap() else try TestBar.key(.f10, .none);
        try dvui.testing.expectFocused("file");
        if (by_alt) try TestBar.altTap() else try TestBar.key(.f10, .none);
        try dvui.testing.expectFocused("content");
        try std.testing.expect(!dvui.accessKeysShown());
    }

    // where no widget had the focus, none has it after
    try TestBar.start();
    dvui.focusWidget(null, null, null);
    try dvui.testing.settle(TestBar.frame);
    try TestBar.key(.f10, .none);
    try dvui.testing.expectFocused("file");
    try TestBar.key(.f10, .none);
    try std.testing.expect(dvui.focusedWidgetId() == null);

    // where a click left the focus on the bar, F10 takes it off
    try dvui.testing.moveTo("file");
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestBar.frame);
    try TestBar.key(.escape, .none);
    try dvui.testing.expectFocused("file");
    try TestBar.key(.f10, .none);
    try dvui.testing.expectNotFocused("file");

    // Alt pressed with another key between is no tap, nor is Alt with Shift
    try TestBar.start();
    const cw = dvui.currentWindow();
    _ = try cw.addEventKey(.{ .code = .left_alt, .mod = .lalt, .action = .down });
    try dvui.testing.pressKey(.tab, .lalt);
    _ = try cw.addEventKey(.{ .code = .left_alt, .mod = .none, .action = .up });
    try dvui.testing.settle(TestBar.frame);
    try std.testing.expect(!TestBar.shown("save"));
    try dvui.testing.expectNotFocused("file");
}

test "with a text entry focused, the bar takes Alt with its key, F10 and Alt alone, and the entry what types" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();

    try TestBar.startInEntry();
    try TestBar.key(.f, .lalt);
    try std.testing.expect(TestBar.shown("save"));
    try TestBar.key(.escape, .none);
    try std.testing.expect(!TestBar.shown("save"));
    try dvui.testing.expectFocused("entry");

    for ([_]bool{ false, true }) |by_alt| {
        try TestBar.startInEntry();
        if (by_alt) try TestBar.altTap() else try TestBar.key(.f10, .none);
        try dvui.testing.expectFocused("file");
        if (by_alt) try TestBar.altTap() else try TestBar.key(.f10, .none);
        try dvui.testing.expectFocused("entry");
    }

    // a letter, Option with a letter as macOS types it, and AltGr as Windows
    // reports it, Control with Alt, type in the entry and open no menu
    try TestBar.startInEntry();
    try TestBar.keyTyping(.f, .none, "f");
    try TestBar.keyTyping(.f, .lalt, "ƒ");
    var altgr: enums.Mod = .lcontrol;
    altgr.combine(.ralt);
    try TestBar.keyTyping(.e, altgr, "€");
    try TestBar.keyTyping(.q, .altgr, "@");
    try std.testing.expectEqualStrings("fƒ€@", TestBar.entry_text);
    try std.testing.expect(!TestBar.shown("save"));
    try std.testing.expect(!TestBar.shown("copy"));
    try dvui.testing.expectFocused("entry");
}

test "with a text entry focused, the window takes F6 and F8 with any modifier, and the entry a letter" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    defer TestBar.reached = null;

    try TestBar.bindForWindow();
    try TestBar.startInEntry();
    const presses = [_]struct { code: enums.Key, mod: enums.Mod, bind: []const u8 }{
        .{ .code = .f6, .mod = .none, .bind = "test_f6" },
        .{ .code = .f6, .mod = .lshift, .bind = "test_f6" },
        .{ .code = .f8, .mod = .none, .bind = "test_f8" },
        .{ .code = .f8, .mod = .lcontrol, .bind = "test_f8" },
    };
    for (presses) |p| {
        TestBar.reached = null;
        try TestBar.key(p.code, p.mod);
        try std.testing.expectEqualStrings(p.bind, TestBar.reached orelse "");
        try dvui.testing.expectFocused("entry");
    }

    TestBar.reached = null;
    try TestBar.keyTyping(.d, .none, "d");
    try std.testing.expectEqual(null, TestBar.reached);
    try std.testing.expectEqualStrings("d", TestBar.entry_text);

    // with no entry focused, the letter is the window's
    dvui.focusWidget((try dvui.testing.tagGet("content")).id, null, null);
    try dvui.testing.settle(TestBar.frame);
    try TestBar.key(.d, .none);
    try std.testing.expectEqualStrings("test_d", TestBar.reached orelse "");
}

test "with a text entry focused, the window takes Ctrl with a key the entry binds nothing to" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    defer TestBar.reached = null;

    try TestBar.bindForWindow();
    try TestBar.startInEntry();
    try TestBar.keyTyping(.a, .none, "a");
    try TestBar.keyTyping(.b, .none, "b");

    var ctrl_shift: enums.Mod = .lcontrol;
    ctrl_shift.combine(.lshift);
    const presses = [_]struct { code: enums.Key, mod: enums.Mod, bind: []const u8 }{
        .{ .code = .n, .mod = .lcontrol, .bind = "test_ctrl_n" },
        .{ .code = .o, .mod = ctrl_shift, .bind = "test_ctrl_shift_o" },
    };
    for (presses) |p| {
        TestBar.reached = null;
        try TestBar.key(p.code, p.mod);
        try std.testing.expectEqualStrings(p.bind, TestBar.reached orelse "");
        try dvui.testing.expectFocused("entry");
        try std.testing.expectEqualStrings("ab", TestBar.entry_text);
    }

    // Ctrl+A is the entry's: it selects the text, which a letter then replaces
    TestBar.reached = null;
    try TestBar.key(.a, .lcontrol);
    try std.testing.expectEqual(null, TestBar.reached);
    try TestBar.keyTyping(.x, .none, "x");
    try std.testing.expectEqualStrings("x", TestBar.entry_text);

    // Ctrl+Alt is AltGr on Windows: the key that types stays the entry's
    var ctrl_alt: enums.Mod = .lcontrol;
    ctrl_alt.combine(.lalt);
    try TestBar.keyTyping(.e, ctrl_alt, "€");
    try std.testing.expectEqual(null, TestBar.reached);
    try std.testing.expectEqualStrings("x€", TestBar.entry_text);
    try dvui.testing.expectFocused("entry");
}

test "a menu that is no menu bar takes neither F10 nor a press of Alt, nor Alt with a key from outside" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    TestBar.is_bar = false;
    defer TestBar.is_bar = true;
    try TestBar.start();

    try TestBar.key(.f10, .none);
    try TestBar.altTap();
    try TestBar.key(.f, .lalt);
    try dvui.testing.expectFocused("content");
    try std.testing.expect(!TestBar.shown("save"));
}

test "Alt held shows the access keys; the shortcut is drawn at the item's right end" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestBar.start();

    const cw = dvui.currentWindow();
    _ = try cw.addEventKey(.{ .code = .left_alt, .mod = .lalt, .action = .down });
    try dvui.testing.settle(TestBar.frame);
    try std.testing.expect(dvui.accessKeysShown());
    var alt_control: enums.Mod = .lalt;
    alt_control.combine(.lcontrol);
    _ = try cw.addEventKey(.{ .code = .left_control, .mod = alt_control, .action = .down });
    try std.testing.expect(!dvui.accessKeysShown());
    _ = try cw.addEventKey(.{ .code = .left_alt, .mod = .none, .action = .up });
    try std.testing.expect(!dvui.accessKeysShown());

    try TestBar.key(.e, .lalt);
    const item = (try dvui.testing.tagGet("copy")).rect;
    const label = (try dvui.testing.tagGet("copy.label")).rect;
    const shortcut = (try dvui.testing.tagGet("copy.key")).rect;
    const s = dvui.windowNaturalScale();
    try std.testing.expect(shortcut.x >= label.x + label.w);
    try std.testing.expect(item.x + item.w - (shortcut.x + shortcut.w) < 12 * s);
    // the item is as wide as the widest, Paste Special, or as its label and key
    try std.testing.expect(item.w >= (try dvui.testing.tagGet("special")).rect.w - 1);
}

test "the access key's offsets in a label" {
    const at = dvui.accessKeyIndex("Exit", 'X').?;
    try std.testing.expectEqual(@as(usize, 1), at.start);
    try std.testing.expectEqual(@as(usize, 2), at.end);
    try std.testing.expectEqual(@as(usize, 0), dvui.accessKeyIndex("File", 'f').?.start);
    const umlaut = dvui.accessKeyIndex("Größe", 'ö').?;
    try std.testing.expectEqual(@as(usize, 2), umlaut.start);
    try std.testing.expectEqual(@as(usize, 4), umlaut.end);
    try std.testing.expect(dvui.accessKeyIndex("Copy", 'z') == null);
}

const TestMarks = struct {
    var picked: ?[]const u8 = null;
    /// Whether Show Hidden and the two of Sort have their marks.
    var marked = true;
    /// The role Show Hidden has.
    var hidden_role: ?AccessKit.Role = null;

    fn pick(fw: *dvui.FloatingMenuWidget, what: []const u8) void {
        picked = what;
        fw.close();
    }

    /// An item of words drawn by the program, its label tagged `label_tag`.
    fn item(
        src: std.builtin.SourceLocation,
        words: []const u8,
        item_opts: MenuItemWidget.InitOptions,
        tag: []const u8,
        label_tag: []const u8,
        data_out: ?*dvui.WidgetData,
    ) bool {
        var mi = dvui.menuItem(src, item_opts, .{ .tag = tag, .expand = .horizontal, .data_out = data_out });
        defer mi.deinit();
        dvui.labelNoFmt(@src(), words, .{}, mi.style().strip().override(.{ .tag = label_tag }));
        return mi.activeRect() != null;
    }

    /// A menu bar of View: New Window, with the access key w; Show Hidden, checked;
    /// Sort by Name and Sort by Date, of which Name has the dot; and Export,
    /// disabled with its reason.  Each item's words reach it by their first
    /// letter.
    fn frame() !dvui.App.Result {
        {
            var bar = dvui.menuBar(@src(), .{});
            defer bar.deinit();
            const view: MenuItemWidget.InitOptions = .{ .submenu = true, .access_key = 'v' };
            if (dvui.menuItemLabel(@src(), "View", view, .{ .tag = "view" })) |r| {
                var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
                defer fw.deinit();
                const new: MenuItemWidget.InitOptions = .{ .access_key = 'w', .type_ahead = "New Window" };
                if (item(@src(), "New Window", new, "new", "new.label", null)) pick(fw, "new");
                var wd: dvui.WidgetData = undefined;
                const hidden: MenuItemWidget.InitOptions = .{
                    .mark = if (marked) .{ .check = true } else null,
                    .type_ahead = "Show Hidden",
                };
                if (item(@src(), "Show Hidden", hidden, "hidden", "hidden.label", &wd)) pick(fw, "hidden");
                hidden_role = wd.options.role;
                const name: MenuItemWidget.InitOptions = .{
                    .mark = if (marked) .{ .radio = true } else null,
                    .type_ahead = "Sort by Name",
                };
                if (item(@src(), "Sort by Name", name, "name", "name.label", null)) pick(fw, "name");
                const date: MenuItemWidget.InitOptions = .{
                    .mark = if (marked) .{ .radio = false } else null,
                    .type_ahead = "Sort by Date",
                };
                if (item(@src(), "Sort by Date", date, "date", "date.label", null)) pick(fw, "date");
                const export_: MenuItemWidget.InitOptions = .{
                    .disabled = true,
                    .disabled_reason = "Nothing is selected to export",
                    .type_ahead = "Export",
                };
                if (item(@src(), "Export", export_, "export", "export.label", null)) pick(fw, "export");
            }
        }
        _ = dvui.button(@src(), "content", .{}, .{ .tag = "content" });
        return .ok;
    }

    fn open() !void {
        picked = null;
        try dvui.testing.settle(frame);
        dvui.focusWidget((try dvui.testing.tagGet("content")).id, null, null);
        try dvui.testing.settle(frame);
        try key(.v, .lalt);
        try std.testing.expect(TestBar.shown("new"));
    }

    fn key(code: enums.Key, mod: enums.Mod) !void {
        try dvui.testing.pressKey(code, mod);
        try dvui.testing.settle(frame);
    }

    /// Lets more than `TypeAhead.timeout_ns` pass, a frame at a time.
    fn pause() !void {
        const until = dvui.frameTimeNS() + TypeAhead.timeout_ns;
        while (dvui.frameTimeNS() <= until) _ = try dvui.testing.step(frame);
    }

    /// How far the label tagged `label_tag` starts right of its item `tag`.
    fn indent(tag: []const u8, label_tag: []const u8) !f32 {
        return (try dvui.testing.tagGet(label_tag)).rect.x - (try dvui.testing.tagGet(tag)).rect.x;
    }
};

test "the labels of a menu's items start at one left edge, with and without marks" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    defer TestMarks.marked = true;

    TestMarks.marked = false;
    try TestMarks.open();
    const bare = try TestMarks.indent("new", "new.label");
    try std.testing.expectEqual(bare, try TestMarks.indent("hidden", "hidden.label"));
    try std.testing.expectEqual(@as(?AccessKit.Role, .menu_item), TestMarks.hidden_role);
    try TestMarks.key(.escape, .none);

    TestMarks.marked = true;
    try TestMarks.open();
    const marked = try TestMarks.indent("new", "new.label");
    // the column of the marks: a mark as high as a line, and the space after it
    try std.testing.expect(marked > bare + 10 * dvui.windowNaturalScale());
    for ([_][2][]const u8{
        .{ "hidden", "hidden.label" },
        .{ "name", "name.label" },
        .{ "date", "date.label" },
        .{ "export", "export.label" },
    }) |tags| try std.testing.expectEqual(marked, try TestMarks.indent(tags[0], tags[1]));
    try std.testing.expectEqual(@as(?AccessKit.Role, .menu_item_check_box), TestMarks.hidden_role);
}

test "a letter typed in a menu reaches the next item whose words start with it, where no item has it as its key" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestMarks.open();

    try TestMarks.key(.s, .none);
    try dvui.testing.expectFocused("hidden");
    try TestMarks.key(.s, .none);
    try dvui.testing.expectFocused("name");
    try TestMarks.key(.s, .none);
    try dvui.testing.expectFocused("date");
    try TestMarks.key(.s, .none);
    try dvui.testing.expectFocused("hidden");
    try TestMarks.pause();
    try TestMarks.key(.n, .none);
    try dvui.testing.expectFocused("new");
    try std.testing.expect(TestMarks.picked == null);
    try std.testing.expect(TestBar.shown("new"));

    // the keys within a second of each other are one search
    try TestMarks.pause();
    try TestMarks.key(.s, .none);
    try dvui.testing.expectFocused("hidden");
    try TestMarks.key(.o, .none);
    try dvui.testing.expectFocused("name");
    // a disabled item is passed over
    try TestMarks.pause();
    try TestMarks.key(.e, .none);
    try dvui.testing.expectFocused("name");
    // a search that reaches none leaves the focus where it is
    try TestMarks.key(.x, .none);
    try dvui.testing.expectFocused("name");
    try TestMarks.pause();
    try TestMarks.key(.n, .none);
    try dvui.testing.expectFocused("new");

    // with Alt, a letter is an access key alone
    try TestMarks.key(.s, .lalt);
    try dvui.testing.expectFocused("new");

    // an access key picks its item
    try TestMarks.key(.w, .none);
    try std.testing.expectEqualStrings("new", TestMarks.picked.?);
}

test "a disabled item acts neither by a key nor by a click, and shows its reason as it is hovered or reached" {
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try TestMarks.open();
    const cw = dvui.currentWindow();
    const menu_open = cw.subwindows.stack.items.len;

    // the arrows reach it and show its reason, the pointer away
    const export_id = (try dvui.testing.tagGet("export")).id;
    for (0..6) |_| if (dvui.focusedWidgetId() != export_id) try TestMarks.key(.down, .none);
    try dvui.testing.expectFocused("export");
    try std.testing.expectEqual(menu_open + 1, cw.subwindows.stack.items.len);
    try TestMarks.key(.up, .none);
    try std.testing.expectEqual(menu_open, cw.subwindows.stack.items.len);
    try TestMarks.key(.down, .none);
    try dvui.testing.expectFocused("export");
    try std.testing.expectEqual(menu_open + 1, cw.subwindows.stack.items.len);

    try TestMarks.key(.enter, .none);
    try dvui.testing.moveTo("export");
    try dvui.testing.click(.left);
    try dvui.testing.settle(TestMarks.frame);
    try std.testing.expect(TestMarks.picked == null);
    try std.testing.expect(TestBar.shown("export"));

    // its tooltip is a subwindow of its own while the pointer rests on it,
    // which the press took away until the pointer leaves and comes back
    try std.testing.expectEqual(menu_open, cw.subwindows.stack.items.len);
    try dvui.testing.moveTo("new");
    try dvui.testing.settle(TestMarks.frame);
    try std.testing.expectEqual(menu_open, cw.subwindows.stack.items.len);
    try dvui.testing.moveTo("export");
    try dvui.testing.settle(TestMarks.frame);
    try std.testing.expectEqual(menu_open + 1, cw.subwindows.stack.items.len);
}

const MenuItemWidget = dvui.MenuItemWidget;
