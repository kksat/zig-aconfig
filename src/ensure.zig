//! `ensure_type`: cast a raw config value (string from env/ini, or a typed
//! default) to the setting's declared type, mirroring
//! `ansible.config.manager.ensure_type` including the `boolean()`,
//! `unquote` and path-resolution behavior.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const value_mod = @import("adoc").value;
const Value = value_mod.Value;
const pystr = @import("pystr.zig");
const path_mod = @import("path.zig");

pub const Error = error{
    OutOfMemory,
    /// Type cast failed (ansible raises ValueError -> AnsibleOptionsError).
    InvalidType,
};

pub const Ctx = struct {
    /// For path resolution (`~`, `$VAR`, basedir, cwd).
    path: path_mod.Ctx,
    /// Origin of the value: the config file path for ini-sourced values
    /// (relative paths resolve against its directory), null otherwise.
    origin: ?[]const u8 = null,
    /// True when the value came from an ini file (str values get unquoted).
    origin_ini: bool = false,
    /// Collect created temp dirs (tmppath) so the caller can clean up.
    tmp_dirs: ?*std.ArrayList([]const u8) = null,
    /// Suppress the tmppath side effect (create dirs) for embedders that
    /// only want the value shape.
    create_tmp: bool = true,
};

const BOOLS_TRUE = [_][]const u8{ "y", "yes", "on", "1", "true", "t" };
const BOOLS_FALSE = [_][]const u8{ "n", "no", "off", "0", "false", "f" };

/// `ansible.module_utils.parsing.convert_bool.boolean(value, strict=False)`.
pub fn parseBoolean(value: Value) bool {
    switch (value) {
        .bool => |b| return b,
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t");
            var buf: [32]u8 = undefined;
            const lower = std.ascii.lowerString(buf[0..@min(buf.len, trimmed.len)], trimmed[0..@min(buf.len, trimmed.len)]);
            for (BOOLS_TRUE) |t| {
                if (std.mem.eql(u8, lower, t)) return true;
            }
            return false;
        },
        .int => |i| return i == 1,
        .float => |f| return f == 1.0,
        else => return false,
    }
}

/// `ansible.parsing.quoting.unquote`: strip one layer of matching quotes.
pub fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2) {
        const first = s[0];
        const last = s[s.len - 1];
        if ((first == '"' and last == '"') or (first == '\'' and last == '\'')) {
            return s[1 .. s.len - 1];
        }
    }
    return s;
}

pub fn ensureType(a: Allocator, ctx: Ctx, value: Value, type_name: ?[]const u8) Error!Value {
    const t = normalizeType(type_name);

    if (value == .null) return value;

    switch (t) {
        .boolean => return .{ .bool = parseBoolean(value) },
        .integer => switch (value) {
            .int => return value,
            .bool => return value, // Python: isinstance(True, int)
            .string => |s| {
                // decimal.Decimal(value) == int(decimal_value)
                const parsed = parseDecimalInt(s) orelse return error.InvalidType;
                return .{ .int = parsed };
            },
            else => return error.InvalidType,
        },
        .float => switch (value) {
            .float => return value,
            .int => |i| return .{ .float = @floatFromInt(i) },
            .string => |s| {
                const trimmed = std.mem.trim(u8, s, " \t");
                const f = std.fmt.parseFloat(f64, trimmed) catch return error.InvalidType;
                return .{ .float = f };
            },
            else => return error.InvalidType,
        },
        .list => switch (value) {
            .string => |s| {
                var items: std.ArrayList(Value) = .empty;
                var it = std.mem.splitScalar(u8, s, ',');
                while (it.next()) |part| {
                    const stripped = std.mem.trim(u8, part, " \t");
                    try items.append(a, .{ .string = unquote(stripped) });
                }
                return .{ .list = try items.toOwnedSlice(a) };
            },
            .list => return value,
            else => return error.InvalidType,
        },
        .none => switch (value) {
            .string => |s| {
                if (std.mem.eql(u8, s, "None")) return .null;
                return error.InvalidType;
            },
            else => return error.InvalidType,
        },
        .path => switch (value) {
            .string => |s| return .{ .string = try resolvePathValue(a, ctx, s) },
            else => return error.InvalidType,
        },
        .tmppath => switch (value) {
            .string => |s| {
                const resolved = try resolvePathValue(a, ctx, s);
                if (!ctx.create_tmp) return .{ .string = resolved };
                const dir = try mkTempDir(a, ctx, resolved);
                if (ctx.tmp_dirs) |dirs| dirs.append(a, dir) catch {};
                return .{ .string = dir };
            },
            else => return error.InvalidType,
        },
        .pathspec => switch (value) {
            .string => |s| {
                var items: std.ArrayList(Value) = .empty;
                // Split on `:` like os.pathsep on POSIX, but keep Windows
                // drive specs (`C:\...`) intact: templated defaults embed
                // the (already expanded) ANSIBLE_HOME before this split.
                var start: usize = 0;
                var i: usize = 0;
                while (i < s.len) : (i += 1) {
                    if (s[i] != ':') continue;
                    if (i == start + 1 and std.ascii.isAlphabetic(s[start])) continue;
                    if (i > start) {
                        try items.append(a, .{ .string = try resolvePathValue(a, ctx, s[start..i]) });
                    }
                    start = i + 1;
                }
                if (start < s.len) {
                    try items.append(a, .{ .string = try resolvePathValue(a, ctx, s[start..]) });
                }
                return .{ .list = try items.toOwnedSlice(a) };
            },
            .list => |items| {
                var out = try a.alloc(Value, items.len);
                for (items, 0..) |item, i| {
                    const s = item.str() orelse return error.InvalidType;
                    out[i] = .{ .string = try resolvePathValue(a, ctx, s) };
                }
                return .{ .list = out };
            },
            else => return error.InvalidType,
        },
        .pathlist => switch (value) {
            .string => |s| {
                var items: std.ArrayList(Value) = .empty;
                var it = std.mem.splitScalar(u8, s, ',');
                while (it.next()) |part| {
                    const stripped = std.mem.trim(u8, part, " \t");
                    if (stripped.len == 0) continue;
                    try items.append(a, .{ .string = try resolvePathValue(a, ctx, stripped) });
                }
                return .{ .list = try items.toOwnedSlice(a) };
            },
            .list => |items| {
                var out = try a.alloc(Value, items.len);
                for (items, 0..) |item, i| {
                    const s = item.str() orelse return error.InvalidType;
                    out[i] = .{ .string = try resolvePathValue(a, ctx, s) };
                }
                return .{ .list = out };
            },
            else => return error.InvalidType,
        },
        .dict => switch (value) {
            .map => return value,
            else => return error.InvalidType,
        },
        .str => switch (value) {
            .string => |s| return .{ .string = if (ctx.origin_ini) unquote(s) else s },
            // to_text(): bool/int/float scalars stringify
            .bool, .int, .float, .timestamp => {
                var buf: std.Io.Writer.Allocating = .init(a);
                pystr.writeStr(&buf.writer, value) catch return error.OutOfMemory;
                const text = a.dupe(u8, buf.written()) catch return error.OutOfMemory;
                return .{ .string = text };
            },
            else => return error.InvalidType,
        },
        .any => switch (value) {
            .string => |s| return .{ .string = if (ctx.origin_ini) unquote(s) else s },
            else => return value,
        },
    }
}

const Type = enum { boolean, integer, float, list, none, path, tmppath, pathspec, pathlist, dict, str, any };

fn normalizeType(name: ?[]const u8) Type {
    const n = name orelse return .any;
    if (std.ascii.eqlIgnoreCase(n, "boolean") or std.ascii.eqlIgnoreCase(n, "bool")) return .boolean;
    if (std.ascii.eqlIgnoreCase(n, "integer") or std.ascii.eqlIgnoreCase(n, "int")) return .integer;
    if (std.ascii.eqlIgnoreCase(n, "float")) return .float;
    if (std.ascii.eqlIgnoreCase(n, "list")) return .list;
    if (std.ascii.eqlIgnoreCase(n, "none")) return .none;
    if (std.ascii.eqlIgnoreCase(n, "path")) return .path;
    if (std.ascii.eqlIgnoreCase(n, "tmp") or std.ascii.eqlIgnoreCase(n, "temppath") or std.ascii.eqlIgnoreCase(n, "tmppath")) return .tmppath;
    if (std.ascii.eqlIgnoreCase(n, "pathspec")) return .pathspec;
    if (std.ascii.eqlIgnoreCase(n, "pathlist")) return .pathlist;
    if (std.ascii.eqlIgnoreCase(n, "dict") or std.ascii.eqlIgnoreCase(n, "dictionary")) return .dict;
    if (std.ascii.eqlIgnoreCase(n, "str") or std.ascii.eqlIgnoreCase(n, "string")) return .str;
    return .any;
}

/// decimal.Decimal(s) == int(...): integral decimals only, no stripping.
fn parseDecimalInt(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var body = s;
    var sign: i64 = 1;
    if (body[0] == '-' or body[0] == '+') {
        if (body[0] == '-') sign = -1;
        body = body[1..];
    }
    if (body.len == 0) return null;
    for (body) |c| {
        if (!std.ascii.isDigit(c)) return null; // rejects "1.5", " 1", "1e3"
    }
    const v = std.fmt.parseInt(i64, body, 10) catch return null;
    return sign * v;
}

/// `resolve_path`: `{{CWD}}` substitution then `unfrackpath` with the
/// origin-based basedir.
fn resolvePathValue(a: Allocator, ctx: Ctx, s: []const u8) Error![]const u8 {
    var path = s;
    if (std.mem.indexOf(u8, path, "{{CWD}}") != null) {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < path.len) {
            if (std.mem.startsWith(u8, path[i..], "{{CWD}}")) {
                try out.appendSlice(a, ctx.path.cwd);
                i += 7;
            } else {
                try out.append(a, path[i]);
                i += 1;
            }
        }
        path = out.items;
    }
    return path_mod.unfrackpath(ctx.path, path, ctx.origin);
}

/// Portable pid for the `ansible-local-<pid>` prefix: `std.os.linux.getpid()`
/// is Linux-only (and traps on Windows).
fn currentPid() u32 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.posix.system.getpid()),
    };
}

/// `makedirs_safe(value, 0o700)` + `tempfile.mkdtemp(prefix=ansible-local-<pid>)`
/// inside it, like ensure_type's tmppath branch.
fn mkTempDir(a: Allocator, ctx: Ctx, base: []const u8) Error![]const u8 {
    std.Io.Dir.cwd().createDirPath(ctx.path.io, base) catch {};
    var rand_bytes: [8]u8 = undefined;
    const seed: u64 = (@as(u64, currentPid()) << 32) ^ 0x9e3779b97f4a7c15;
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(&rand_bytes);
    var suffix_buf: [17]u8 = undefined;
    const suffix = blk: {
        for (&rand_bytes, 0..) |b, i| {
            _ = std.fmt.bufPrint(suffix_buf[i * 2 ..][0..2], "{x:0>2}", .{b}) catch break :blk "tmp";
        }
        break :blk suffix_buf[0 .. rand_bytes.len * 2];
    };
    const dir = std.fmt.allocPrint(a, "{s}/ansible-local-{d}{s}", .{ base, currentPid(), suffix }) catch return error.OutOfMemory;
    std.Io.Dir.cwd().createDirPath(ctx.path.io, dir) catch return error.OutOfMemory;
    return dir;
}

const testing = std.testing;
const EnvSource = @import("env.zig").EnvSource;

fn testCtx(a: Allocator) Ctx {
    return .{
        .path = .{
            .a = a,
            .io = testing.io,
            .env = .none,
            .home = "/home/u",
            .cwd = "/cwd",
        },
    };
}

test "ensure type basics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = testCtx(a);

    try testing.expectEqual(Value{ .bool = true }, try ensureType(a, ctx, .{ .string = "yes" }, "boolean"));
    try testing.expectEqual(Value{ .bool = false }, try ensureType(a, ctx, .{ .string = "whatever" }, "boolean"));
    try testing.expectEqual(Value{ .int = 60 }, try ensureType(a, ctx, .{ .string = "60" }, "int"));
    try testing.expectError(error.InvalidType, ensureType(a, ctx, .{ .string = "60.5" }, "int"));
    try testing.expectError(error.InvalidType, ensureType(a, ctx, .{ .string = " 60" }, "int"));
    try testing.expectEqual(Value{ .float = 1.5 }, try ensureType(a, ctx, .{ .string = " 1.5 " }, "float"));

    const l = try ensureType(a, ctx, .{ .string = "a, 'b c', d" }, "list");
    try testing.expectEqual(@as(usize, 3), l.list.len);
    try testing.expectEqualStrings("a", l.list[0].string);
    try testing.expectEqualStrings("b c", l.list[1].string);

    const ps = try ensureType(a, ctx, .{ .string = "/x/y:~/z" }, "pathspec");
    try testing.expectEqual(@as(usize, 2), ps.list.len);
    try testing.expectEqualStrings("/home/u/z", ps.list[1].string);

    // Windows drive specs survive the `:` split (templated defaults embed
    // an expanded ANSIBLE_HOME like `C:\\...` before this runs).
    const ps_drive = try ensureType(a, ctx, .{ .string = "C:\\a\\b:/posix/two" }, "pathspec");
    try testing.expectEqual(@as(usize, 2), ps_drive.list.len);
    try testing.expectEqualStrings("/posix/two", ps_drive.list[1].string);

    const pl = try ensureType(a, ctx, .{ .string = " /a , /b " }, "pathlist");
    try testing.expectEqualStrings("/a", pl.list[0].string);
    try testing.expectEqualStrings("/b", pl.list[1].string);

    try testing.expectEqual(Value.null, try ensureType(a, ctx, .{ .string = "None" }, "none"));
    try testing.expectError(error.InvalidType, ensureType(a, ctx, .{ .string = "x" }, "none"));

    const p = try ensureType(a, ctx, .{ .string = "rel/x" }, "path");
    try testing.expectEqualStrings("/cwd/rel/x", p.string);

    const q = try ensureType(a, ctx, .{ .string = "'quoted'" }, "str");
    try testing.expectEqualStrings("'quoted'", q.string); // not ini: no unquote
    const q2 = try ensureType(a, .{ .path = ctx.path, .origin_ini = true }, .{ .string = "'quoted'" }, "str");
    try testing.expectEqualStrings("quoted", q2.string);
}
