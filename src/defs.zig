//! Configuration definitions: the vendored base.yml data (generated from
//! the pinned ansible-core by tools/gen_base_defs.py) plus the
//! constructed galaxy-server and CONFIG_FILE definitions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const adoc = @import("adoc");
const Value = adoc.value.Value;

/// The ansible-core version the vendored definitions were generated from.
pub const pinned_core_version = "2.22.0";

const data = @embedFile("base_defs.json");

pub const IniEntry = struct {
    section: []const u8,
    key: []const u8,
};

pub const Def = struct {
    name: []const u8,
    type: ?[]const u8 = null,
    default: Value = .null,
    /// Environment variable names, lowest precedence first (last found wins).
    envs: []const []const u8 = &.{},
    /// Ini entries, in definition order (last found wins).
    inis: []const IniEntry = &.{},
    /// `vars:` entry names (play-variable overrides).
    vars: []const []const u8 = &.{},
    aliases: []const []const u8 = &.{},
    required: bool = false,
    choices: ?Value = null,
};

/// The hardcoded `ansible.constants` needed to template defaults.
/// REJECT_EXTS is a list in modern ansible-core ("this is concatenated
/// with other config settings as lists; cannot be tuple").
pub fn rejectExts(a: Allocator) Value {
    const exts = [_][]const u8{ ".pyc", ".pyo", ".swp", ".bak", "~", ".rpm", ".md", ".txt", ".rst" };
    var items = a.alloc(Value, exts.len) catch @panic("oom");
    for (exts, 0..) |e, i| items[i] = .{ .string = e };
    return .{ .list = items };
}

/// Load the base defs (in base.yml order) plus the synthetic CONFIG_FILE
/// entry, and return the raw parsed document for constant building.
pub fn loadBaseDefs(a: Allocator) !struct {
    defs: []Def,
    core_version: []const u8,
} {
    const parsed = adoc.yaml.parse(a, data) catch return error.OutOfMemory;
    const root = (parsed orelse return error.OutOfMemory).asMap() orelse return error.OutOfMemory;
    const version = root.get("ansible_core_version").?.str() orelse "";
    const base_defs = root.get("base_defs").?.asMap() orelse return error.OutOfMemory;

    var defs: std.ArrayList(Def) = .empty;
    for (base_defs.entries.items) |entry| {
        const def = try defFromMap(a, entry.key, entry.value);
        try defs.append(a, def);
    }
    // ConfigManager.__init__ always appends this entry.
    try defs.append(a, .{ .name = "CONFIG_FILE", .type = "path", .default = .null });

    return .{ .defs = try defs.toOwnedSlice(a), .core_version = version };
}

/// Build one Def from a base.yml / plugin-options map entry.
pub fn defFromMap(a: Allocator, name: []const u8, v: Value) !Def {
    const m = v.asMap() orelse return Def{ .name = name };
    var def = Def{ .name = try a.dupe(u8, name) };

    if (m.get("type")) |t| {
        if (t.str()) |s| def.type = try a.dupe(u8, s);
    }
    if (m.get("default")) |d| def.default = d;
    if (m.get("required")) |r| {
        def.required = r == .bool and r.bool;
    }
    if (m.get("choices")) |c| {
        if (!c.isNull()) def.choices = c;
    }
    if (m.get("aliases")) |al| {
        if (al == .list) {
            var out: std.ArrayList([]const u8) = .empty;
            for (al.list) |item| {
                if (item.str()) |s| try out.append(a, try a.dupe(u8, s));
            }
            def.aliases = try out.toOwnedSlice(a);
        }
    }
    if (m.get("env")) |envs| {
        if (envs == .list) {
            const items = envs.list;
            var out: std.ArrayList([]const u8) = .empty;
            for (items) |item| {
                if (item.asMap()) |em| {
                    if (em.get("name")) |n| {
                        if (n.str()) |s| try out.append(a, try a.dupe(u8, s));
                    }
                }
            }
            def.envs = try out.toOwnedSlice(a);
        }
    }
    if (m.get("ini")) |inis| {
        if (inis == .list) {
            const items = inis.list;
            var out: std.ArrayList(IniEntry) = .empty;
            for (items) |item| {
                if (item.asMap()) |im| {
                    const section = if (im.get("section")) |s| (s.str() orelse "defaults") else "defaults";
                    const key = if (im.get("key")) |k| (k.str() orelse continue) else continue;
                    try out.append(a, .{
                        .section = try a.dupe(u8, section),
                        .key = try a.dupe(u8, key),
                    });
                }
            }
            def.inis = try out.toOwnedSlice(a);
        }
    }
    if (m.get("vars")) |vars| {
        if (vars == .list) {
            const items = vars.list;
            var out: std.ArrayList([]const u8) = .empty;
            for (items) |item| {
                if (item.asMap()) |vm| {
                    if (vm.get("name")) |n| {
                        if (n.str()) |s| try out.append(a, try a.dupe(u8, s));
                    }
                }
            }
            def.vars = try out.toOwnedSlice(a);
        }
    }
    return def;
}

/// `GALAXY_SERVER_DEF` from ansible's config manager: the per-server
/// option definitions, in definition order.
pub const GalaxyServerField = struct {
    key: []const u8,
    required: bool,
    type: []const u8,
};

pub const galaxy_server_fields = [_]GalaxyServerField{
    .{ .key = "url", .required = true, .type = "str" },
    .{ .key = "username", .required = false, .type = "str" },
    .{ .key = "password", .required = false, .type = "str" },
    .{ .key = "token", .required = false, .type = "str" },
    .{ .key = "auth_url", .required = false, .type = "str" },
    .{ .key = "validate_certs", .required = false, .type = "bool" },
    .{ .key = "client_id", .required = false, .type = "str" },
    .{ .key = "client_secret", .required = false, .type = "str" },
    .{ .key = "timeout", .required = false, .type = "int" },
};

/// `GALAXY_SERVER_ADDITIONAL` merges into the constructed defs.
pub fn galaxyServerDef(a: Allocator, server: []const u8, field: GalaxyServerField, timeout_default: Value) !Def {
    var def = Def{
        .name = try a.dupe(u8, field.key),
        .required = field.required,
    };
    def.type = field.type;
    if (std.mem.eql(u8, field.key, "token")) {
        def.default = .null;
    }
    if (std.mem.eql(u8, field.key, "timeout")) {
        def.default = timeout_default;
    }

    // env: ANSIBLE_GALAXY_SERVER_<SERVER>_<KEY>
    var env_buf: std.ArrayList(u8) = .empty;
    _ = &env_buf;
    const server_upper_buf = try a.alloc(u8, server.len);
    const server_upper = std.ascii.upperString(server_upper_buf, server);
    const key_upper_buf = try a.alloc(u8, field.key.len);
    const key_upper = std.ascii.upperString(key_upper_buf, field.key);
    try env_buf.print(a, "ANSIBLE_GALAXY_SERVER_{s}_{s}", .{ server_upper, key_upper });
    const envs = try a.alloc([]const u8, 1);
    envs[0] = env_buf.items;
    def.envs = envs;

    // ini: [galaxy_server.<server>] key
    const inis = try a.alloc(IniEntry, 1);
    inis[0] = .{
        .section = try std.fmt.allocPrint(a, "galaxy_server.{s}", .{server}),
        .key = try a.dupe(u8, field.key),
    };
    def.inis = inis;
    return def;
}

test "base defs load" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadBaseDefs(a);
    try std.testing.expectEqualStrings("2.22.0", loaded.core_version);
    // CONFIG_FILE is appended last
    try std.testing.expectEqualStrings("CONFIG_FILE", loaded.defs[loaded.defs.len - 1].name);
    // spot-check a known def
    var found: ?Def = null;
    for (loaded.defs) |d| {
        if (std.mem.eql(u8, d.name, "ANSIBLE_HOME")) found = d;
    }
    const home = found.?;
    try std.testing.expectEqualStrings("path", home.type.?);
    try std.testing.expectEqualStrings("~/.ansible", home.default.string);
    try std.testing.expectEqualStrings("ANSIBLE_HOME", home.envs[0]);
    try std.testing.expectEqualStrings("defaults", home.inis[0].section);
    try std.testing.expectEqualStrings("home", home.inis[0].key);
}
