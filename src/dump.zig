//! `ansible-config dump` rendering: the display format
//! (`NAME(origin) = value` lines with section headers) and the json format
//! (`json.dumps(..., sort_keys=True, indent=4)`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const adoc = @import("adoc");
const Value = adoc.value.Value;
const PluginType = adoc.model.PluginType;
const Registry = adoc.plugins.Registry;

const manager_mod = @import("manager.zig");
const Manager = manager_mod.Manager;
const Setting = manager_mod.Setting;
const plugins_mod = @import("plugins.zig");
const defs_mod = @import("defs.zig");
const pystr = @import("pystr.zig");

/// Per-section plugin def resolution, replicating `_get_plugin_configs`'s
/// accumulator: `config_entries[finalname] = defs`, and each values pass
/// REPLACES the def entries with value dicts. When the same final name
/// occurs twice (e.g. `... ansible.builtin.env env`), the second pass
/// resolves against the mutated entries -- plain dicts with no
/// default/env/ini/required keys -- yielding `(None, default)` for every
/// setting. ansible's output depends on this; so does ours.
const PluginEntries = struct {
    m: *Manager,
    scratch: std.heap.ArenaAllocator,
    ptype: PluginType,
    registry: ?*Registry,
    by_final_name: std.StringHashMap([]defs_mod.Def),

    fn init(m: *Manager, ptype: PluginType, registry: ?*Registry) PluginEntries {
        return .{
            .m = m,
            .scratch = std.heap.ArenaAllocator.init(m.a),
            .ptype = ptype,
            .registry = registry,
            .by_final_name = std.StringHashMap([]defs_mod.Def).init(m.a),
        };
    }

    fn deinit(self: *PluginEntries) void {
        self.scratch.deinit();
    }

    /// Defs for the next render pass of `ref`.
    fn defsFor(self: *PluginEntries, ref: plugins_mod.PluginRef) Error!?[]defs_mod.Def {
        const a = self.m.a;
        // Fresh manager (`-c`): no plugin definitions are registered, so
        // every plugin section renders empty (ansible's fresh
        // ConfigManager has an empty _plugins dict).
        if (self.m.fresh) return null;
        if (self.by_final_name.get(ref.final_name)) |prev| {
            // Mutated entries: name only, everything else absent.
            var mutated = a.alloc(defs_mod.Def, prev.len) catch return error.OutOfMemory;
            for (prev, 0..) |d, i| {
                mutated[i] = .{ .name = d.name };
            }
            self.by_final_name.put(ref.final_name, mutated) catch return error.OutOfMemory;
            return mutated;
        }

        var defs: ?[]defs_mod.Def = self.m.getPluginDefs(@tagName(self.ptype), ref.load_name);
        if (defs == null) {
            const extracted = plugins_mod.extractPluginDefs(
                a,
                self.scratch.allocator(),
                self.m.io,
                self.registry.?,
                self.ptype,
                ref.path,
            ) catch return error.OutOfMemory;
            if (extracted) |d| {
                self.m.registerPluginDefs(@tagName(self.ptype), ref.load_name, d) catch return error.OutOfMemory;
                defs = d;
            }
        }
        if (defs) |d| {
            self.by_final_name.put(ref.final_name, d) catch return error.OutOfMemory;
        }
        return defs;
    }
};

pub const Format = enum { display, json };

pub const DumpType = union(enum) {
    base,
    all,
    plugin: PluginType,
};

pub const Options = struct {
    format: Format = .display,
    only_changed: bool = false,
    /// `-t`: defaults to `.all` like ansible-config >= 2.19.
    type: DumpType = .all,
    /// Explicitly named plugins (`ansible-config dump -t lookup a.b.c`).
    args: []const []const u8 = &.{},
    /// Plugin registry for collection resolution and doc fragments; null
    /// disables plugin sections entirely.
    registry: ?*Registry = null,
};

pub const Error = error{
    OutOfMemory,
    InvalidConfig,
    InvalidType,
    InvalidChoice,
    Required,
    WriteFailed,
    /// A named plugin file failed to tokenize (ansible-config crashes).
    InvalidPython,
};

/// Settings whose `changed` flag is forced off for --only-changed.
const ignore_changed = [_][]const u8{ "_terms", "_input" };

pub fn writeDumpTo(m: *Manager, opts: Options, w: *std.Io.Writer) Error!void {
    switch (opts.format) {
        .display => try writeDisplay(m, opts, w),
        .json => try writeJson(m, opts, w),
    }
}

// ----------------------------------------------------------------------
// display format
// ----------------------------------------------------------------------

fn writeDisplay(m: *Manager, opts: Options, w: *std.Io.Writer) Error!void {
    var lines: std.ArrayList([]const u8) = .empty;
    const a = m.a;

    const include_base = switch (opts.type) {
        .base, .all => true,
        .plugin => false,
    };
    if (include_base) {
        try renderBaseSettings(m, opts, &lines);
        // GALAXY_SERVERS header is unconditional in display format.
        try appendLine(a, &lines, "\nGALAXY_SERVERS:\n");
        try renderGalaxyServers(m, opts, &lines);
    }

    switch (opts.type) {
        .all => {
            for (plugins_mod.configurable_types) |ptype| {
                var section: std.ArrayList([]const u8) = .empty;
                try renderPluginSection(m, opts, ptype, &section);
                if (opts.only_changed and section.items.len == 0) continue;
                const pname = try upperAlloc(a, @tagName(ptype));
                const header = try std.fmt.allocPrint(a, "\n{s}:\n{s}", .{
                    pname,
                    try repeat(a, '=', pname.len),
                });
                try appendLine(a, &lines, header);
                try appendLines(a, &lines, section.items);
            }
        },
        .plugin => |ptype| {
            try renderPluginSection(m, opts, ptype, &lines);
        },
        .base => {},
    }

    // display() strips trailing newlines and appends exactly one.
    var buf: std.Io.Writer.Allocating = .init(a);
    for (lines.items, 0..) |line, i| {
        if (i > 0) buf.writer.writeByte('\n') catch return error.OutOfMemory;
        buf.writer.writeAll(line) catch return error.OutOfMemory;
    }
    var text = buf.written();
    while (text.len > 0 and text[text.len - 1] == '\n') text = text[0 .. text.len - 1];
    try w.writeAll(text);
    try w.writeByte('\n');
}

fn appendLine(a: Allocator, lines: *std.ArrayList([]const u8), line: []const u8) Error!void {
    lines.append(a, line) catch return error.OutOfMemory;
}

fn appendLines(a: Allocator, lines: *std.ArrayList([]const u8), extra: []const []const u8) Error!void {
    for (extra) |l| try appendLine(a, lines, l);
}

fn renderBaseSettings(m: *Manager, opts: Options, lines: *std.ArrayList([]const u8)) Error!void {
    const a = m.a;
    // get_configuration_definitions(ignore_private=True): drop _-prefixed.
    var defs: std.ArrayList([]const u8) = .empty;
    for (m.defs) |d| {
        if (std.mem.startsWith(u8, d.name, "_Z_")) continue;
        defs.append(a, d.name) catch return error.OutOfMemory;
    }
    std.mem.sort([]const u8, defs.items, {}, lessThanStr);
    for (defs.items) |name| {
        const setting = try resolveForDump(m, name);
        try appendSettingLine(a, opts, setting, lines);
    }
}

fn renderGalaxyServers(m: *Manager, opts: Options, lines: *std.ArrayList([]const u8)) Error!void {
    const a = m.a;
    const servers = try m.galaxyServers();
    for (servers) |server| {
        const equals = try repeat(a, '=', server.name.len);
        const header = try std.fmt.allocPrint(a, "\n{s}\n{s}", .{ server.name, equals });
        try appendLine(a, lines, header);
        var sorted: std.ArrayList([]const u8) = .empty;
        for (server.defs) |d| sorted.append(a, d.name) catch return error.OutOfMemory;
        std.mem.sort([]const u8, sorted.items, {}, lessThanStr);
        for (sorted.items) |name| {
            for (server.defs) |d| {
                if (std.mem.eql(u8, d.name, name)) {
                    const setting = try resolveForDumpDef(m, d);
                    try appendSettingLine(a, opts, setting, lines);
                }
            }
        }
    }
}

fn renderPluginSection(
    m: *Manager,
    opts: Options,
    ptype: PluginType,
    lines: *std.ArrayList([]const u8),
) Error!void {
    const a = m.a;
    var entries = PluginEntries.init(m, ptype, opts.registry);
    defer entries.deinit();

    const refs = try collectRefs(m, opts, ptype);

    for (refs) |ref| {
        const plugin_defs = (try entries.defsFor(ref)) orelse continue;

        var results: std.ArrayList([]const u8) = .empty;
        var sorted: std.ArrayList([]const u8) = .empty;
        for (plugin_defs) |d| sorted.append(a, d.name) catch return error.OutOfMemory;
        std.mem.sort([]const u8, sorted.items, {}, lessThanStr);
        for (sorted.items) |name| {
            for (plugin_defs) |d| {
                if (std.mem.eql(u8, d.name, name)) {
                    const setting = try resolveForDumpDef(m, d);
                    try appendSettingLine(a, opts, setting, &results);
                }
            }
        }
        if (results.items.len == 0) continue;
        const header = try std.fmt.allocPrint(a, "\n{s}:\n{s}", .{
            ref.final_name,
            try repeat(a, '_', ref.final_name.len),
        });
        try appendLine(a, lines, header);
        try appendLines(a, lines, results.items);
    }
}

fn appendSettingLine(a: Allocator, opts: Options, setting: Setting, lines: *std.ArrayList([]const u8)) Error!void {
    if (opts.only_changed and !settingChanged(setting)) return;
    var buf: std.Io.Writer.Allocating = .init(a);
    buf.writer.print("{s}({s}) = ", .{ setting.name, setting.origin }) catch return error.OutOfMemory;
    pystr.writeStr(&buf.writer, setting.value) catch return error.OutOfMemory;
    lines.append(a, buf.written()) catch return error.OutOfMemory;
}

fn settingChanged(setting: Setting) bool {
    if (std.mem.eql(u8, setting.origin, "default") or std.mem.eql(u8, setting.origin, "REQUIRED")) return false;
    for (ignore_changed) |name| {
        if (std.mem.eql(u8, setting.name, name)) return false;
    }
    return true;
}

// ----------------------------------------------------------------------
// json format
// ----------------------------------------------------------------------

fn writeJson(m: *Manager, opts: Options, w: *std.Io.Writer) Error!void {
    const a = m.a;
    const root = Value.newMap(a) catch return error.OutOfMemory;
    _ = root;
    // The json document is a LIST of entries; build it as a Value list.
    const list = a.alloc(Value, 0) catch return error.OutOfMemory;
    var items: std.ArrayList(Value) = .empty;
    items.appendSlice(a, list) catch return error.OutOfMemory;

    const include_base = switch (opts.type) {
        .base, .all => true,
        .plugin => false,
    };
    if (include_base) {
        var defs: std.ArrayList([]const u8) = .empty;
        for (m.defs) |d| {
            if (std.mem.startsWith(u8, d.name, "_Z_")) continue;
            defs.append(a, d.name) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, defs.items, {}, lessThanStr);
        for (defs.items) |name| {
            const setting = try resolveForDump(m, name);
            items.append(a, try settingJson(a, setting, false)) catch return error.OutOfMemory;
        }

        // {'GALAXY_SERVERS': {server: [entries]}}
        const servers_obj = Value.newMap(a) catch return error.OutOfMemory;
        const servers_map = servers_obj.asMap().?;
        const servers = try m.galaxyServers();
        for (servers) |server| {
            var entries: std.ArrayList(Value) = .empty;
            // json galaxy entries keep definition order (display sorts).
            for (server.defs) |d| {
                const setting = try resolveForDumpDef(m, d);
                if (opts.only_changed and !settingChanged(setting)) continue;
                entries.append(a, try settingJson(a, setting, true)) catch return error.OutOfMemory;
            }
            servers_map.put(a, server.name, Value{ .list = entries.items }) catch return error.OutOfMemory;
        }
        const wrapper = Value.newMap(a) catch return error.OutOfMemory;
        wrapper.asMap().?.put(a, "GALAXY_SERVERS", servers_obj) catch return error.OutOfMemory;
        items.append(a, wrapper) catch return error.OutOfMemory;
    }

    switch (opts.type) {
        .all => {
            for (plugins_mod.configurable_types) |ptype| {
                const section = try pluginSectionJson(m, opts, ptype);
                const wrapper = Value.newMap(a) catch return error.OutOfMemory;
                const pname = try std.fmt.allocPrint(a, "{s}_PLUGINS", .{std.ascii.upperString(
                    try a.alloc(u8, @tagName(ptype).len),
                    @tagName(ptype),
                )});
                wrapper.asMap().?.put(a, pname, Value{ .list = section }) catch return error.OutOfMemory;
                items.append(a, wrapper) catch return error.OutOfMemory;
            }
        },
        .plugin => |ptype| {
            const section = try pluginSectionJson(m, opts, ptype);
            for (section) |entry| items.append(a, entry) catch return error.OutOfMemory;
        },
        .base => {},
    }

    const doc = Value{ .list = items.items };
    adoc.value.writeJson(w, doc, 0) catch return error.WriteFailed;
    w.writeByte('\n') catch return error.WriteFailed;
}

fn pluginSectionJson(m: *Manager, opts: Options, ptype: PluginType) Error![]Value {
    const a = m.a;
    var entries = PluginEntries.init(m, ptype, opts.registry);
    defer entries.deinit();

    const refs = try collectRefs(m, opts, ptype);

    var out: std.ArrayList(Value) = .empty;
    for (refs) |ref| {
        const plugin_defs = (try entries.defsFor(ref)) orelse continue;

        var json_entries: std.ArrayList(Value) = .empty;
        var sorted: std.ArrayList([]const u8) = .empty;
        for (plugin_defs) |d| sorted.append(a, d.name) catch return error.OutOfMemory;
        std.mem.sort([]const u8, sorted.items, {}, lessThanStr);
        var any = false;
        for (sorted.items) |name| {
            for (plugin_defs) |d| {
                if (std.mem.eql(u8, d.name, name)) {
                    const setting = try resolveForDumpDef(m, d);
                    if (opts.only_changed and !settingChanged(setting)) continue;
                    json_entries.append(a, try settingJson(a, setting, false)) catch return error.OutOfMemory;
                    any = true;
                }
            }
        }
        if (!any) continue;
        const wrapper = Value.newMap(a) catch return error.OutOfMemory;
        wrapper.asMap().?.put(a, ref.final_name, Value{ .list = json_entries.items }) catch return error.OutOfMemory;
        out.append(a, wrapper) catch return error.OutOfMemory;
    }
    return out.items;
}

/// The plugin refs for a section: explicitly named args (resolved) or the
/// `all()` enumeration.
///
/// For args, all `loader.get()` calls happen before the render loop, and
/// plugins resolved from the same file share one class object whose
/// `_load_name` the LAST get overwrites. Every ref of a path group
/// therefore renders under the last arg's load name (ansible quirk:
/// `dump -t lookup env ansible.builtin.env` shows the dotted name twice).
fn collectRefs(m: *Manager, opts: Options, ptype: PluginType) Error![]plugins_mod.PluginRef {
    const a = m.a;
    var refs: std.ArrayList(plugins_mod.PluginRef) = .empty;
    if (opts.args.len > 0) {
        for (opts.args) |arg| {
            const ref = plugins_mod.resolveArg(a, m.io, m, opts.registry.?, ptype, arg) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPython => return error.InvalidPython,
            };
            if (ref) |r| refs.append(a, r) catch return error.OutOfMemory;
        }
        // Same-path refs adopt the last get's names.
        for (refs.items, 0..) |*ref, i| {
            for (refs.items[i + 1 ..]) |later| {
                if (std.mem.eql(u8, ref.path, later.path)) {
                    ref.load_name = later.load_name;
                    ref.final_name = later.final_name;
                }
            }
        }
    } else {
        const enumerated = plugins_mod.enumerate(a, m.io, m, ptype) catch return error.OutOfMemory;
        refs.appendSlice(a, enumerated) catch return error.OutOfMemory;
    }
    return refs.items;
}

/// json entry: {name, origin, value}; galaxy entries also carry the
/// namedtuple's `type` field (always null), matching Setting._fields.
fn settingJson(a: Allocator, setting: Setting, with_type: bool) Error!Value {
    const v = Value.newMap(a) catch return error.OutOfMemory;
    const m = v.asMap().?;
    m.put(a, "name", Value{ .string = setting.name }) catch return error.OutOfMemory;
    m.put(a, "value", setting.value) catch return error.OutOfMemory;
    m.put(a, "origin", Value{ .string = setting.origin }) catch return error.OutOfMemory;
    if (with_type) {
        m.put(a, "type", .null) catch return error.OutOfMemory;
    }
    return v;
}

// ----------------------------------------------------------------------

/// Resolve a base setting for the dump: required-missing plugin settings
/// render as (None, REQUIRED); type/choice errors propagate (ansible's
/// dump fails on them).
fn resolveForDump(m: *Manager, name: []const u8) Error!Setting {
    return m.getSetting(name) catch |e| switch (e) {
        error.Required => Setting{ .name = name, .value = .null, .origin = "REQUIRED" },
        else => e,
    };
}

fn resolveForDumpDef(m: *Manager, def: defs_mod.Def) Error!Setting {
    return m.resolveDef(def) catch |e| switch (e) {
        error.Required => Setting{ .name = def.name, .value = .null, .origin = "REQUIRED" },
        else => e,
    };
}

fn upperAlloc(a: Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const buf = try a.alloc(u8, s.len);
    return std.ascii.upperString(buf, s);
}

fn repeat(a: Allocator, ch: u8, n: usize) error{OutOfMemory}![]const u8 {
    const buf = try a.alloc(u8, n);
    @memset(buf, ch);
    return buf;
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}
