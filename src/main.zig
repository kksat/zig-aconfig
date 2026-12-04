//! `aconfig` — the ansible-config dump CLI.
//!
//! Mirrors `ansible-config dump`:
//!   aconfig dump [-c FILE] [-t TYPE] [-f FORMAT] [--only-changed] [NAME...]
//! plus the resolution inputs ansible gets from the process:
//!   --ansible-home DIR   path to the ansible python package (plugin dumps)
//!   (env vars, cwd and config discovery come from the environment)

const std = @import("std");
const aconfig = @import("aconfig");


const usage =
    \\usage: aconfig dump [options] [plugin ...]
    \\
    \\  -c, --config FILE     path to configuration file (default: discovery)
    \\  -t, --type TYPE        base, all (default), or a plugin type
    \\  -f, --format FORMAT    display (default) or json
    \\      --only-changed     only show configurations that changed from default
    \\      --ansible-home DIR path to the ansible python package
    \\      --version          print version and exit
    \\
;

const Version = struct {
    const major: u8 = 0;
    const minor: u8 = 1;
    const patch: u8 = 0;
};

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    const env_map = init.environ_map;
    _ = args_it.next(); // argv0

    var opts: ParsedOptions = .{};
    while (args_it.next()) |arg| {
        const arg_s = std.mem.sliceTo(arg, 0);
        if (std.mem.eql(u8, arg_s, "dump")) continue;
        if (std.mem.eql(u8, arg_s, "-c") or std.mem.eql(u8, arg_s, "--config")) {
            opts.config_file = try nextValue(&args_it, arg_s);
        } else if (std.mem.eql(u8, arg_s, "-t") or std.mem.eql(u8, arg_s, "--type")) {
            opts.type_name = try nextValue(&args_it, arg_s);
        } else if (std.mem.eql(u8, arg_s, "-f") or std.mem.eql(u8, arg_s, "--format")) {
            opts.format_name = try nextValue(&args_it, arg_s);
        } else if (std.mem.eql(u8, arg_s, "--only-changed") or std.mem.eql(u8, arg_s, "--changed-only")) {
            opts.only_changed = true;
        } else if (std.mem.eql(u8, arg_s, "--ansible-home")) {
            opts.ansible_home = try nextValue(&args_it, arg_s);
        } else if (std.mem.eql(u8, arg_s, "--version")) {
            var buf: [64]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "aconfig {d}.{d}.{d}\n", .{ Version.major, Version.minor, Version.patch });
            try std.Io.File.stdout().writeStreamingAll(io, msg);
            return;
        } else if (std.mem.eql(u8, arg_s, "-h") or std.mem.eql(u8, arg_s, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(io, usage);
            return;
        } else if (std.mem.startsWith(u8, arg_s, "-")) {
            std.debug.print("unknown option: {s}\n{s}", .{ arg_s, usage });
            std.process.exit(2);
        } else {
            if (opts.args == null) opts.args = .empty;
            try opts.args.?.append(a, arg_s);
        }
    }

    runDump(a, io, opts, env_map) catch |e| switch (e) {
        error.InvalidConfig => {
            std.debug.print("error: could not parse the config file\n", .{});
            std.process.exit(4);
        },
        error.InvalidType, error.InvalidChoice, error.Required => {
            std.debug.print("error: invalid configuration value\n", .{});
            std.process.exit(4);
        },
        error.InvalidPython => {
            std.debug.print("[ERROR]: Unexpected Exception, this is probably a bug: unterminated string literal\n", .{});
            std.process.exit(4);
        },
        else => return e,
    };
}

const ParsedOptions = struct {
    config_file: ?[]const u8 = null,
    type_name: ?[]const u8 = null,
    format_name: ?[]const u8 = null,
    only_changed: bool = false,
    ansible_home: ?[]const u8 = null,
    args: ?std.ArrayList([]const u8) = null,
};

fn nextValue(it: *std.process.Args.Iterator, flag: []const u8) ![]const u8 {
    const next = it.next() orelse {
        std.debug.print("missing value for {s}\n", .{flag});
        std.process.exit(2);
    };
    return std.mem.sliceTo(next, 0);
}

fn runDump(a: std.mem.Allocator, io: std.Io, opts: ParsedOptions, env_map: *std.process.Environ.Map) !void {
    const adoc = aconfig.adoc;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch 0;
    const cwd = if (cwd_len > 0) try a.dupe(u8, cwd_buf[0..cwd_len]) else ".";
    const home = env_map.get("HOME") orelse "";

    var manager = try aconfig.Manager.init(a, io, .{
        .env = .{ .map = env_map },
        .cwd = cwd,
        .home = home,
        .config_file = opts.config_file,
        .ansible_home = opts.ansible_home,
    });

    // Plugin registry (collection resolution + doc fragments) for -t dumps.
    var registry: ?*adoc.plugins.Registry = null;
    if (opts.ansible_home != null) {
        const colls_setting = try manager.getSetting("COLLECTIONS_PATHS");
        var roots: std.ArrayList([]const u8) = .empty;
        if (colls_setting.value == .list) {
            for (colls_setting.value.list) |p| {
                if (p.str()) |s| try roots.append(a, s);
            }
        }
        const colls = try adoc.collections.discover(a, io, roots.items);
        const reg = try a.create(adoc.plugins.Registry);
        reg.* = adoc.plugins.Registry.init(a, io, opts.ansible_home.?, colls);
        registry = reg;
    }

    var dump_opts: aconfig.dump.Options = .{
        .only_changed = opts.only_changed,
        .registry = registry,
    };
    if (opts.format_name) |f| {
        if (std.mem.eql(u8, f, "json")) {
            dump_opts.format = .json;
        } else if (std.mem.eql(u8, f, "display")) {
            dump_opts.format = .display;
        } else {
            std.debug.print("unknown format: {s}\n", .{f});
            std.process.exit(2);
        }
    }
    if (opts.type_name) |t| {
        if (std.mem.eql(u8, t, "base")) {
            dump_opts.type = .base;
        } else if (std.mem.eql(u8, t, "all")) {
            dump_opts.type = .all;
        } else if (adoc.model.PluginType.fromString(t)) |ptype| {
            dump_opts.type = .{ .plugin = ptype };
        } else {
            std.debug.print("unknown type: {s}\n", .{t});
            std.process.exit(2);
        }
    }
    if (opts.args) |list| {
        dump_opts.args = list.items;
    }
    var out_buf: [64 * 1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &out_buf);
    try aconfig.dump.writeDumpTo(&manager, dump_opts, &fw.interface);
    try fw.interface.flush();

    // Clean up the tmppath side-effect dirs like ansible's atexit handler.
    for (manager.tmp_dirs.items) |dir| {
        std.Io.Dir.deleteDirAbsolute(io, dir) catch {};
    }
}
