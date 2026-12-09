//! The config manager: `ansible.config.manager.ConfigManager` equivalent.
//!
//! Owns the base definitions, the discovered (or overridden) config file,
//! the resolved "constants" map used to template defaults, and the
//! dynamically registered galaxy-server and plugin definitions. Setting
//! resolution follows ansible's precedence for `ansible-config dump`:
//! vars (constants) -> env -> ini -> default (templated), then
//! `ensure_type` casting and choices validation.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const adoc = @import("adoc");
const Value = adoc.value.Value;

const defs_mod = @import("defs.zig");
const env_mod = @import("env.zig");
const ini_mod = @import("ini.zig");
const path_mod = @import("path.zig");
const ensure_mod = @import("ensure.zig");
const template_mod = @import("template.zig");
const Def = defs_mod.Def;

pub const Error = error{
    OutOfMemory,
    /// The config file could not be parsed (configparser error).
    InvalidConfig,
    /// Type cast failed for a setting value.
    InvalidType,
    /// Value not in the setting's allowed choices.
    InvalidChoice,
    /// A required setting had no value.
    Required,
};

pub const Setting = struct {
    name: []const u8,
    value: Value,
    origin: []const u8,
};

pub const Options = struct {
    /// Environment variables (setting sources + path expansion).
    env: env_mod.EnvSource = .none,
    /// Working directory: `./ansible.cfg` discovery and relative-path base.
    cwd: []const u8 = ".",
    /// Home directory: `~` expansion and `~/.ansible.cfg` discovery.
    home: []const u8 = "",
    /// Path to the installed `ansible` python package: plugin enumeration
    /// (`-t` dumps) and doc-fragment resolution. Null disables plugin
    /// sections (base-only dumps still work).
    ansible_home: ?[]const u8 = null,
    /// Explicit config file (`ansible-config -c`); null = discover.
    /// When set, the manager mirrors ansible's fresh `ConfigManager(-c)`:
    /// values resolve against this file, but plugin config definitions are
    /// empty and the galaxy server list comes from config discovery (the
    /// import-time resolution), not from the file.
    config_file: ?[]const u8 = null,
    /// Skip creating the tmppath directory (DEFAULT_LOCAL_TMP side effect).
    create_tmp: bool = true,
};

pub const Manager = struct {
    a: Allocator,
    io: std.Io,
    opts: Options,
    path_ctx: path_mod.Ctx,

    defs: []Def,
    /// The ansible-core version the vendored definitions were generated
    /// from (NOT the installed core — probe that with `core.probe` /
    /// `Manager.installedCore`).
    defs_core_version: []const u8,

    config_file: ?[]const u8,
    /// True when the config file came from an explicit `-c` override
    /// (ansible constructs a fresh ConfigManager with no plugin defs).
    fresh: bool = false,
    ini: ?ini_mod.IniFile = null,

    /// name -> resolved value, the `ansible.constants` map for templating.
    constants: adoc.value.Map,
    constants_loaded: bool = false,

    galaxy_servers: std.ArrayList(GalaxyServer) = .empty,
    galaxy_loaded: bool = false,

    /// Plugin configuration definitions registered as they are extracted
    /// (`_load_config_defs`), keyed "<ptype>/<plugin name>".
    plugin_defs: std.StringHashMap([]Def),

    /// Temp dirs created by tmppath settings (cleaned by the CLI).
    tmp_dirs: std.ArrayList([]const u8) = .empty,

    pub const GalaxyServer = struct {
        name: []const u8,
        defs: []Def,
    };

    pub fn init(a: Allocator, io: std.Io, opts: Options) Error!Manager {
        const loaded = defs_mod.loadBaseDefs(a) catch return error.OutOfMemory;

        var m = Manager{
            .a = a,
            .io = io,
            .opts = opts,
            .path_ctx = .{
                .a = a,
                .io = io,
                .env = opts.env,
                .home = opts.home,
                .cwd = opts.cwd,
            },
            .defs = loaded.defs,
            .defs_core_version = loaded.core_version,
            .config_file = null,
            .constants = .{},
            .plugin_defs = std.StringHashMap([]Def).init(a),
        };

        if (opts.config_file) |cf| {
            // CLI.run: unfrackpath(context.CLIARGS['config_file'], follow=False)
            m.config_file = path_mod.unfrackpath(m.path_ctx, cf, null);
            m.fresh = true;
        } else {
            m.config_file = m.discoverConfigFile();
        }

        if (m.config_file) |cf| {
            const text = adoc.fsio.readFile(a, io, cf, 4 * 1024 * 1024);
            if (text) |txt| {
                m.ini = ini_mod.parse(a, txt) catch return error.InvalidConfig;
            } else {
                // Exists check passed discovery; unreadable files behave
                // like ansible's os.access failure: treated as absent.
                m.config_file = null;
            }
        }
        return m;
    }

    pub fn deinit(self: *Manager) void {
        _ = self;
    }

    /// `find_ini_config_file`: ANSIBLE_CONFIG env, ./ansible.cfg (skipped
    /// in world-writable cwds), ~/.ansible.cfg, /etc/ansible/ansible.cfg.
    fn discoverConfigFile(self: *Manager) ?[]const u8 {
        if (self.opts.env.get("ANSIBLE_CONFIG")) |raw| {
            const p = path_mod.unfrackpath(self.path_ctx, raw, null);
            const candidate = if (isDir(self.io, p))
                std.fmt.allocPrint(self.a, "{s}/ansible.cfg", .{p}) catch return null
            else
                p;
            if (fileExists(self.io, candidate)) return candidate;
        }
        {
            const cwd_cfg = std.fmt.allocPrint(self.a, "{s}/ansible.cfg", .{self.opts.cwd}) catch return null;
            if (!cwdWorldWritable(self.io, self.opts.cwd) and fileExists(self.io, cwd_cfg)) return cwd_cfg;
        }
        {
            const home_cfg = std.fmt.allocPrint(self.a, "{s}/.ansible.cfg", .{self.opts.home}) catch return null;
            if (fileExists(self.io, home_cfg)) return home_cfg;
        }
        if (fileExists(self.io, "/etc/ansible/ansible.cfg")) return "/etc/ansible/ansible.cfg";
        return null;
    }

    fn defByName(self: *const Manager, name: []const u8) ?Def {
        for (self.defs) |d| {
            if (std.mem.eql(u8, d.name, name)) return d;
        }
        return null;
    }

    /// Build the constants map: every base setting resolved in definition
    /// order (like `ansible/constants.py`'s set_constant loop), seeded with
    /// the hardcoded constants used by default templates.
    fn ensureConstants(self: *Manager) Error!void {
        if (self.constants_loaded) return;
        self.constants_loaded = true;
        try self.constants.put(self.a, "REJECT_EXTS", defs_mod.rejectExts(self.a));
        for (self.defs) |d| {
            const setting = self.resolveDef(d) catch |e| switch (e) {
                error.Required, error.InvalidType, error.InvalidChoice, error.InvalidConfig => Setting{
                    .name = d.name,
                    .value = .null,
                    .origin = "default",
                },
                else => return e,
            };
            try self.constants.put(self.a, d.name, setting.value);
        }
    }

    /// Resolve a base setting by name (`C.config.get_config_value`).
    pub fn getSetting(self: *Manager, name: []const u8) Error!Setting {
        if (std.mem.eql(u8, name, "CONFIG_FILE")) {
            return .{ .name = name, .value = if (self.config_file) |cf| .{ .string = cf } else .null, .origin = "" };
        }
        const def = self.defByName(name) orelse return error.Required; // not defined
        return self.resolveDef(def);
    }

    /// Resolve a definition through the dump precedence chain.
    pub fn resolveDef(self: *Manager, def: Def) Error!Setting {
        try self.ensureConstants();

        // vars: only the constants map is in play for `ansible-config dump`.
        for (def.vars) |var_name| {
            if (self.constants.get(var_name)) |v| {
                const origin = try std.fmt.allocPrint(self.a, "var: {s}", .{var_name});
                return .{ .name = def.name, .value = v, .origin = origin };
            }
        }

        // env vars: last present entry wins.
        for (def.envs) |env_name| {
            if (self.opts.env.get(env_name)) |v| {
                const origin = try std.fmt.allocPrint(self.a, "env: {s}", .{env_name});
                return self.finishDef(def, .{ .string = v }, origin, false);
            }
        }

        // config file entries: last present entry wins.
        if (self.config_file != null and self.ini != null) {
            for (def.inis) |entry| {
                if (self.ini.?.get(self.a, entry.section, entry.key)) |v| {
                    return self.finishDef(def, .{ .string = v }, self.config_file.?, true);
                }
            }
        }

        // required, or templated default
        if (def.required) return error.Required;
        var value = def.default;
        if (template_mod.templateDefault(self.a, value, &self.constants) catch null) |t| {
            value = t;
        }
        return self.finishDef(def, value, "default", false);
    }

    fn finishDef(self: *Manager, def: Def, value: Value, origin: []const u8, origin_ini: bool) Error!Setting {
        const is_file_origin = origin_ini and self.config_file != null;
        const ctx = ensure_mod.Ctx{
            .path = self.path_ctx,
            .origin = if (is_file_origin) self.config_file else null,
            .origin_ini = origin_ini,
            .tmp_dirs = &self.tmp_dirs,
            .create_tmp = self.opts.create_tmp,
        };
        const final = ensure_mod.ensureType(self.a, ctx, value, def.type) catch |e| switch (e) {
            error.InvalidType => |inner| blk: {
                // Empty env var for a non-string setting falls back to the
                // default (ansible's special case).
                if (std.mem.startsWith(u8, origin, "env:") and value == .string and value.string.len == 0) {
                    var dflt = def.default;
                    if (template_mod.templateDefault(self.a, dflt, &self.constants) catch null) |t| dflt = t;
                    break :blk ensure_mod.ensureType(self.a, ctx, dflt, def.type) catch return inner;
                }
                return inner;
            },
                else => return e,
        };

        // choices validation
        if (def.choices) |choices| {
            if (final != .null and !self.valueInChoices(final, choices)) return error.InvalidChoice;
        }

        // display-format re-templating of string defaults is a no-op after
        // the resolution-time templating above
        return .{ .name = def.name, .value = final, .origin = origin };
    }

    fn valueInChoices(self: *const Manager, value: Value, choices: Value) bool {
        _ = self;
        switch (choices) {
            .list => |items| {
                if (value == .list) {
                    // list type: all elements must be allowed
                    for (value.list) |el| {
                        var ok = false;
                        for (items) |c| {
                            if (valueEq(el, c)) ok = true;
                        }
                        if (!ok) return false;
                    }
                    return true;
                }
                for (items) |c| {
                    if (valueEq(value, c)) return true;
                }
                return false;
            },
            .map => |m| {
                for (m.entries.items) |e| {
                    if (valueEq(value, .{ .string = e.key })) return true;
                }
                return false;
            },
            else => return valueEq(value, choices),
        }
    }

    /// The galaxy servers from GALAXY_SERVER_LIST, with their constructed
    /// definitions (`load_galaxy_server_defs`). The server LIST is an
    /// import-time constant (`C.GALAXY_SERVER_LIST`): with an explicit
    /// config file it comes from config discovery, not the override.
    pub fn galaxyServers(self: *Manager) Error![]const GalaxyServer {
        if (self.galaxy_loaded) return self.galaxy_servers.items;
        self.galaxy_loaded = true;

        var list_setting: Setting = undefined;
        if (self.fresh) {
            var global = Manager.init(self.a, self.io, .{
                .env = self.opts.env,
                .cwd = self.opts.cwd,
                .home = self.opts.home,
                .ansible_home = self.opts.ansible_home,
                .create_tmp = false,
            }) catch null;
            if (global) |*g| {
                list_setting = g.getSetting("GALAXY_SERVER_LIST") catch Setting{
                    .name = "GALAXY_SERVER_LIST",
                    .value = .null,
                    .origin = "default",
                };
            } else {
                list_setting = .{ .name = "GALAXY_SERVER_LIST", .value = .null, .origin = "default" };
            }
        } else {
            list_setting = self.getSetting("GALAXY_SERVER_LIST") catch Setting{
                .name = "GALAXY_SERVER_LIST",
                .value = .null,
                .origin = "default",
            };
        }
        const servers = switch (list_setting.value) {
            .list => |items| items,
            else => return self.galaxy_servers.items,
        };

        // timeout default: resolved GALAXY_SERVER_TIMEOUT
        const timeout_setting = self.getSetting("GALAXY_SERVER_TIMEOUT") catch Setting{
            .name = "GALAXY_SERVER_TIMEOUT",
            .value = .{ .int = 60 },
            .origin = "default",
        };
        const timeout = timeout_setting.value;

        for (servers) |s| {
            const name = s.str() orelse continue;
            if (name.len == 0) continue;
            var server_defs: std.ArrayList(Def) = .empty;
            for (defs_mod.galaxy_server_fields) |field| {
                const d = defs_mod.galaxyServerDef(self.a, name, field, timeout) catch return error.OutOfMemory;
                try server_defs.append(self.a, d);
            }
            try self.galaxy_servers.append(self.a, .{
                .name = try self.a.dupe(u8, name),
                .defs = try server_defs.toOwnedSlice(self.a),
            });
        }
        return self.galaxy_servers.items;
    }

    /// Register plugin configuration definitions (`_load_config_defs`).
    /// Only the first registration per (ptype, name) wins.
    pub fn registerPluginDefs(self: *Manager, ptype: []const u8, plugin_name: []const u8, defs: []Def) !void {
        const key = try std.fmt.allocPrint(self.a, "{s}/{s}", .{ ptype, plugin_name });
        if (self.plugin_defs.contains(key)) return;
        try self.plugin_defs.put(key, defs);
    }

    pub fn getPluginDefs(self: *Manager, ptype: []const u8, plugin_name: []const u8) ?[]Def {
        var buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}/{s}", .{ ptype, plugin_name }) catch return null;
        return self.plugin_defs.get(key);
    }

    /// The ansible home passed in Options (convenience for callers that
    /// build registries).
    pub fn ansibleHome(self: *const Manager) ?[]const u8 {
        return self.opts.ansible_home;
    }

    /// Probe the installed ansible-core version under `ansible_home`
    /// (the version contract — see `core.support`). Null when no
    /// ansible_home was given or the install cannot be probed.
    pub fn installedCore(self: *Manager) ?@import("core.zig").Version {
        const home = self.opts.ansible_home orelse return null;
        return @import("core.zig").probe(self.a, self.io, home) catch null;
    }

    /// COLLECTIONS_PATHS as a string list (the zals module-index input).
    /// Empty when unresolvable; callers fall back to their own paths.
    pub fn collectionsPaths(self: *Manager) []const []const u8 {
        const setting = self.getSetting("COLLECTIONS_PATHS") catch return &.{};
        return self.stringList(setting.value);
    }

    /// DEFAULT_ROLES_PATH as a string list (the zals role-resolution
    /// input).
    pub fn rolesPath(self: *Manager) []const []const u8 {
        const setting = self.getSetting("DEFAULT_ROLES_PATH") catch return &.{};
        return self.stringList(setting.value);
    }

    /// The resolved config file path, if any (the value ansible reports
    /// for CONFIG_FILE).
    pub fn configFilePath(self: *const Manager) ?[]const u8 {
        return self.config_file;
    }

    fn stringList(self: *Manager, v: Value) []const []const u8 {
        switch (v) {
            .list => |items| {
                var buf: std.ArrayList([]const u8) = .empty;
                for (items) |item| {
                    if (item.str()) |s| buf.append(self.a, s) catch return &.{};
                }
                return buf.items;
            },
            else => return &.{},
        }
    }
};

fn valueEq(a: Value, b: Value) bool {
    return switch (a) {
        .string => |s| b == .string and std.mem.eql(u8, s, b.string),
        .int => |i| b == .int and i == b.int,
        .bool => |x| b == .bool and x == b.bool,
        else => false,
    };
}

fn fileExists(io: std.Io, path: []const u8) bool {
    return adoc.fsio.fileExists(io, path);
}

fn isDir(io: std.Io, path: []const u8) bool {
    return adoc.fsio.isDir(io, path);
}

fn cwdWorldWritable(io: std.Io, cwd: []const u8) bool {
    // The world-writable check is a POSIX permissions concept; on
    // Windows `Permissions` models FILE_ATTRIBUTE flags instead of mode
    // bits, so there is nothing to check.
    if (builtin.os.tag == .windows) return false;
    const st = std.Io.Dir.cwd().statFile(io, cwd, .{}) catch return false;
    return st.permissions.toMode() & 0o002 != 0;
}

const testing = std.testing;

test "manager resolves settings with env precedence and typed defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var m = try Manager.init(a, io, .{
        .env = .{ .static = &.{
            .{ "ANSIBLE_CACHE_PLUGIN_TIMEOUT", "90" },
            .{ "ANSIBLE_NOCOLOR", "1" },
        } },
        .cwd = "/w",
        .home = "/h",
        .create_tmp = false,
    });

    // env override, int cast
    const timeout = try m.getSetting("CACHE_PLUGIN_TIMEOUT");
    try testing.expectEqualStrings("env: ANSIBLE_CACHE_PLUGIN_TIMEOUT", timeout.origin);
    try testing.expectEqual(@as(i64, 90), timeout.value.int);

    // bool cast
    const nocolor = try m.getSetting("ANSIBLE_NOCOLOR");
    try testing.expect(nocolor.value == .bool and nocolor.value.bool);

    // templated pathspec default over an empty home
    const home_setting = try m.getSetting("ANSIBLE_HOME");
    try testing.expectEqualStrings("/h/.ansible", home_setting.value.string);
    const colls = try m.getSetting("COLLECTIONS_PATHS");
    try testing.expectEqualStrings("/h/.ansible/collections", colls.value.list[0].string);
    try testing.expectEqualStrings("/usr/share/ansible/collections", colls.value.list[1].string);

    // list default from concatenated constants
    const ignore = try m.getSetting("INVENTORY_IGNORE_EXTS");
    try testing.expectEqual(@as(usize, 12), ignore.value.list.len);
    try testing.expectEqualStrings(".retry", ignore.value.list[11].string);

    // no config file discovered -> CONFIG_FILE is None with empty origin
    const cf = try m.getSetting("CONFIG_FILE");
    try testing.expect(cf.value == .null);
    try testing.expectEqualStrings("", cf.origin);
    try testing.expect(m.configFilePath() == null);

    // zals-facing getters
    const cp = m.collectionsPaths();
    try testing.expectEqual(@as(usize, 2), cp.len);
    const rp = m.rolesPath();
    try testing.expectEqual(@as(usize, 3), rp.len);
    try testing.expectEqualStrings("/etc/ansible/roles", rp[2]);
}

test "manager reads ini values from a discovered config file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    const cfg = try std.fmt.allocPrint(a, "{s}/ansible.cfg", .{root});
    try tmp.dir.writeFile(io, .{
        .sub_path = "ansible.cfg",
        .data =
        \\[defaults]
        \\forks = 42
        \\stdout_callback = 'quoted'
        \\[galaxy]
        \\server_list = srvA
        \\[galaxy_server.srvA]
        \\url = https://a.example
        \\
        ,
    });

    var m = try Manager.init(a, io, .{
        .cwd = root,
        .home = "/h",
        .create_tmp = false,
    });
    try testing.expectEqualStrings(cfg, m.configFilePath().?);

    const forks = try m.getSetting("DEFAULT_FORKS");
    try testing.expectEqual(@as(i64, 42), forks.value.int);
    try testing.expectEqualStrings(cfg, forks.origin);

    // ini string values are unquoted
    const cb = try m.getSetting("DEFAULT_STDOUT_CALLBACK");
    try testing.expectEqualStrings("quoted", cb.value.string);

    // galaxy servers from the config file
    const servers = try m.galaxyServers();
    try testing.expectEqual(@as(usize, 1), servers.len);
    try testing.expectEqualStrings("srvA", servers[0].name);
    const url = try m.resolveDef(servers[0].defs[0]);
    try testing.expectEqualStrings("https://a.example", url.value.string);
    try testing.expectEqualStrings(cfg, url.origin);
}
