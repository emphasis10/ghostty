//! Linux GTK embedding ABI for cmux.
//!
//! This is intentionally small and C-shaped: cmux owns the outer GTK app and
//! dynamically loads this shared object when the user selects the Ghostty
//! terminal backend.

const std = @import("std");
const builtin = @import("builtin");

const build_config = @import("build_config.zig");
const main = @import("main_ghostty.zig");
const state = &@import("global.zig").state;
const CoreApp = @import("App.zig");
const apprt = @import("apprt.zig");
const configpkg = @import("config.zig");
const terminal = @import("terminal/main.zig");

const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const Application = @import("apprt/gtk/class/application.zig").Application;
const Surface = @import("apprt/gtk/class/surface.zig").Surface;

pub const std_options = main.std_options;

const abi_version = 1;

const EmbedInfo = extern struct {
    abi_version: u32,
    version: [*]const u8,
    version_len: usize,
    capabilities: u64,
};

const SurfaceConfig = extern struct {
    command: ?[*:0]const u8,
    working_directory: ?[*:0]const u8,
    title: ?[*:0]const u8,
};

const EmbedString = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const SurfaceHealth = extern struct {
    alive: bool,
    child_exited: bool,
    rows: u32,
    cols: u32,
};

const EmbedState = struct {
    core_app: *CoreApp,
    rt_app: apprt.App,
    gtk_app: *Application,
    tick_source: c_uint,
};

var initialized = false;
var embed_state: ?*EmbedState = null;

pub export fn ghostty_gtk_embed_init(argc: usize, argv: [*][*:0]u8) c_int {
    if (initialized) return 0;

    std.os.argv = argv[0..argc];
    state.init() catch |err| {
        std.log.err("failed to initialize Ghostty GTK embed state err={}", .{err});
        return 1;
    };

    const alloc = state.alloc;
    const core_app = CoreApp.create(alloc) catch |err| {
        std.log.err("failed to create Ghostty core app err={}", .{err});
        return 1;
    };

    const holder = alloc.create(EmbedState) catch |err| {
        std.log.err("failed to allocate Ghostty GTK embed state err={}", .{err});
        core_app.destroy();
        return 1;
    };
    holder.core_app = core_app;
    holder.rt_app.init(core_app, .{}) catch |err| {
        std.log.err("failed to initialize Ghostty GTK runtime err={}", .{err});
        alloc.destroy(holder);
        core_app.destroy();
        return 1;
    };

    const gtk_app = Application.new(&holder.rt_app, core_app) catch |err| {
        std.log.err("failed to create Ghostty GTK application err={}", .{err});
        holder.rt_app.terminate();
        alloc.destroy(holder);
        core_app.destroy();
        return 1;
    };
    holder.gtk_app = gtk_app;

    var err_: ?*glib.Error = null;
    if (gtk_app.as(gio.Application).register(null, &err_) == 0) {
        if (err_) |err| {
            defer err.free();
            std.log.err("failed to register Ghostty GTK application: {s}", .{err.f_message orelse "(unknown)"});
        }
        gtk_app.unref();
        holder.rt_app.terminate();
        alloc.destroy(holder);
        core_app.destroy();
        return 1;
    }

    holder.tick_source = glib.timeoutAdd(16, tick, holder);
    embed_state = holder;
    initialized = true;
    return 0;
}

pub export fn ghostty_gtk_embed_info() EmbedInfo {
    return .{
        .abi_version = abi_version,
        .version = build_config.version_string.ptr,
        .version_len = build_config.version_string.len,
        .capabilities = 0xffff,
    };
}

pub export fn ghostty_gtk_surface_new(config: ?*const SurfaceConfig) ?*gtk.Widget {
    if (!initialized) return null;

    const alloc = state.alloc;
    var command: ?configpkg.Command = null;
    if (config) |cfg| {
        if (cfg.command) |command_z| {
            const command_slice = std.mem.span(command_z);
            if (command_slice.len > 0) {
                command = .{ .shell = alloc.dupeZ(u8, command_slice) catch return null };
            }
        }
    }
    defer if (command) |*cmd| cmd.deinit(alloc);

    const working_directory = if (config) |cfg| cfg.working_directory else null;
    const title = if (config) |cfg|
        if (cfg.title) |title_z| std.mem.span(title_z) else null
    else
        null;

    const surface = Surface.new(.{
        .command = command,
        .working_directory = if (working_directory) |wd| std.mem.span(wd) else null,
        .title = title,
    });

    const widget = surface.as(gtk.Widget);
    _ = widget.as(gobject.Object).ref();
    return widget;
}

pub export fn ghostty_gtk_surface_free(widget: ?*gtk.Widget) void {
    const surface = asSurface(widget) orelse return;
    surface.as(gobject.Object).unref();
}

pub export fn ghostty_gtk_surface_focus(widget: ?*gtk.Widget, focused: bool) void {
    const surface = asSurface(widget) orelse return;
    if (focused) {
        surface.grabFocus();
        return;
    }
    if (surface.core()) |core| {
        core.focusCallback(false) catch |err| {
            std.log.warn("Ghostty GTK embed focus loss failed err={}", .{err});
        };
    }
}

pub export fn ghostty_gtk_surface_resize(
    widget: ?*gtk.Widget,
    width_px: c_int,
    height_px: c_int,
    _: f64,
    _: f64,
) void {
    const surface = asSurface(widget) orelse return;
    const gtk_widget = surface.as(gtk.Widget);
    gtk_widget.setSizeRequest(width_px, height_px);
    gtk_widget.queueResize();
}

pub export fn ghostty_gtk_surface_send_text(
    widget: ?*gtk.Widget,
    bytes: ?[*]const u8,
    len: usize,
) bool {
    const surface = asSurface(widget) orelse return false;
    const core = surface.core() orelse return false;
    const ptr = bytes orelse return false;
    core.textCallback(ptr[0..len]) catch |err| {
        std.log.warn("Ghostty GTK embed send text failed err={}", .{err});
        return false;
    };
    return true;
}

pub export fn ghostty_gtk_surface_send_key(
    widget: ?*gtk.Widget,
    key_ptr: ?[*]const u8,
    key_len: usize,
) bool {
    const key = if (key_ptr) |ptr| ptr[0..key_len] else return false;
    if (std.mem.eql(u8, key, "enter") or std.mem.eql(u8, key, "return")) {
        return ghostty_gtk_surface_send_text(widget, "\r".ptr, 1);
    } else if (std.mem.eql(u8, key, "tab")) {
        return ghostty_gtk_surface_send_text(widget, "\t".ptr, 1);
    } else if (std.mem.eql(u8, key, "backspace")) {
        return ghostty_gtk_surface_send_text(widget, "\x7f".ptr, 1);
    } else if (std.mem.eql(u8, key, "escape")) {
        return ghostty_gtk_surface_send_text(widget, "\x1b".ptr, 1);
    } else if (std.mem.eql(u8, key, "up")) {
        return ghostty_gtk_surface_send_text(widget, "\x1b[A".ptr, 3);
    } else if (std.mem.eql(u8, key, "down")) {
        return ghostty_gtk_surface_send_text(widget, "\x1b[B".ptr, 3);
    } else if (std.mem.eql(u8, key, "right")) {
        return ghostty_gtk_surface_send_text(widget, "\x1b[C".ptr, 3);
    } else if (std.mem.eql(u8, key, "left")) {
        return ghostty_gtk_surface_send_text(widget, "\x1b[D".ptr, 3);
    }
    return ghostty_gtk_surface_send_text(widget, key.ptr, key.len);
}

pub export fn ghostty_gtk_surface_mouse_input(_: ?*gtk.Widget, _: ?*const anyopaque) bool {
    return false;
}

pub export fn ghostty_gtk_surface_read_text(widget: ?*gtk.Widget, out: ?*EmbedString) bool {
    const result = out orelse return false;
    result.* = .{ .ptr = null, .len = 0 };

    const surface = asSurface(widget) orelse return false;
    const core = surface.core() orelse return false;

    core.renderer_state.mutex.lock();
    defer core.renderer_state.mutex.unlock();

    const active_screen = core.renderer_state.terminal.screens.active;
    const start = active_screen.pages.getTopLeft(.viewport);
    const end = active_screen.pages.getBottomRight(.viewport) orelse return false;
    const text = core.dumpTextLocked(state.alloc, .{
        .bounds = .{ .untracked = .{
            .start = start,
            .end = end,
        } },
        .rectangle = false,
    }) catch |err| {
        std.log.warn("Ghostty GTK embed read text failed err={}", .{err});
        return false;
    };

    result.* = .{
        .ptr = text.text.ptr,
        .len = text.text.len,
    };
    return true;
}

pub export fn ghostty_gtk_string_free(value: EmbedString) void {
    const ptr = value.ptr orelse return;
    state.alloc.free(ptr[0..value.len :0]);
}

pub export fn ghostty_gtk_surface_refresh(widget: ?*gtk.Widget) void {
    const surface = asSurface(widget) orelse return;
    surface.redraw();
}

pub export fn ghostty_gtk_surface_health(widget: ?*gtk.Widget) SurfaceHealth {
    const surface = asSurface(widget) orelse return .{
        .alive = false,
        .child_exited = true,
        .rows = 0,
        .cols = 0,
    };
    const core = surface.core() orelse return .{
        .alive = true,
        .child_exited = false,
        .rows = 0,
        .cols = 0,
    };
    const active_screen = core.renderer_state.terminal.screens.active;
    return .{
        .alive = !core.child_exited,
        .child_exited = core.child_exited,
        .rows = @intCast(active_screen.pages.rows),
        .cols = @intCast(active_screen.pages.cols),
    };
}

fn asSurface(widget: ?*gtk.Widget) ?*Surface {
    const raw = widget orelse return null;
    return gobject.ext.cast(Surface, raw);
}

fn tick(ud: ?*anyopaque) callconv(.c) c_int {
    const holder: *EmbedState = @ptrCast(@alignCast(ud orelse return 0));
    holder.core_app.tick(&holder.rt_app) catch |err| {
        std.log.warn("Ghostty GTK embed tick failed err={}", .{err});
    };
    return 1;
}

comptime {
    if (builtin.target.os.tag != .linux) {
        @compileError("main_gtk_embed.zig is Linux-only");
    }
    _ = terminal;
}
