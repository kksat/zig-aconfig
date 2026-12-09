//! Path canonicalization mirroring ansible's `unfrackpath(follow=False)`
//! and `resolve_path`: `{{CWD}}` substitution, `~` and `$VAR` expansion,
//! relative paths resolved against a basedir (the config file's directory
//! for ini-sourced path values), then a lexical `os.path.normpath`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const env_mod = @import("env.zig");
const EnvSource = env_mod.EnvSource;

pub const Ctx = struct {
    a: Allocator,
    io: std.Io,
    env: EnvSource,
    home: []const u8,
    cwd: []const u8,
};

/// os.path.expanduser: leading `~` -> home, `~/rest` -> home/rest. `~user`
/// is left unchanged (ansible's use of passwd lookups is not modeled; no
/// base.yml default or comparison scenario exercises it).
fn expandUser(ctx: Ctx, path: []const u8) []const u8 {
    if (path.len == 0 or path[0] != '~') return path;
    if (path.len == 1) return ctx.home;
    if (path[1] == '/') {
        return std.fmt.allocPrint(ctx.a, "{s}{s}", .{ ctx.home, path[1..] }) catch path;
    }
    return path;
}

/// os.path.expandvars: `$NAME` / `${NAME}`; unknown variables are left
/// untouched, a lone `$` stays.
fn expandVars(ctx: Ctx, path: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, path, '$') == null) return path;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < path.len) {
        if (path[i] != '$') {
            out.append(ctx.a, path[i]) catch return path;
            i += 1;
            continue;
        }
        // $ at end
        if (i + 1 >= path.len) {
            out.append(ctx.a, '$') catch return path;
            break;
        }
        var name: []const u8 = "";
        var consumed: usize = 0;
        if (path[i + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, path, i + 2, '}') orelse {
                // unterminated ${ -> literal
                out.append(ctx.a, '$') catch return path;
                i += 1;
                continue;
            };
            name = path[i + 2 .. close];
            consumed = close - i + 1;
        } else {
            var j = i + 1;
            while (j < path.len and (std.ascii.isAlphanumeric(path[j]) or path[j] == '_')) : (j += 1) {}
            if (j == i + 1) {
                // $ followed by non-name char: literal $
                out.append(ctx.a, '$') catch return path;
                i += 1;
                continue;
            }
            name = path[i + 1 .. j];
            consumed = j - i;
        }
        if (ctx.env.get(name)) |v| {
            out.appendSlice(ctx.a, v) catch return path;
        } else {
            // unknown var stays as written
            out.appendSlice(ctx.a, path[i .. i + consumed]) catch return path;
        }
        i += consumed;
    }
    return out.items;
}

/// os.path.normpath (POSIX, lexical): collapse separators, resolve `.` and
/// `..`, strip trailing slash (except root). POSIX keeps a leading `//`.
pub fn normPath(a: Allocator, path: []const u8) []const u8 {
    if (path.len == 0) return ".";
    const absolute = path[0] == '/';
    // Preserve the POSIX double-slash root.
    const double = absolute and path.len > 1 and path[1] == '/' and (path.len == 2 or path[2] != '/');

    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!absolute) {
                parts.append(a, "..") catch return path;
            }
            continue;
        }
        parts.append(a, p) catch return path;
    }

    var out: std.ArrayList(u8) = .empty;
    if (double) {
        out.appendSlice(a, "//") catch return path;
    } else if (absolute) {
        out.append(a, '/') catch return path;
    }
    for (parts.items, 0..) |p, i| {
        if (i > 0) out.append(a, '/') catch return path;
        out.appendSlice(a, p) catch return path;
    }
    if (out.items.len == 0) return if (absolute) "/" else ".";
    return out.items;
}

/// unfrackpath(follow=False, basedir): expand user and vars; join a basedir
/// (default cwd) when relative; normalize lexically. `basedir` may be a
/// file path (the config file): its directory is used.
pub fn unfrackpath(ctx: Ctx, path: []const u8, basedir: ?[]const u8) []const u8 {
    var base = basedir orelse ctx.cwd;
    if (isFile(ctx, base)) base = std.fs.path.dirname(base) orelse "/";

    const expanded = expandVars(ctx, expandUser(ctx, path));
    var joined: []const u8 = expanded;
    // `isAbsolute` keeps POSIX behavior (`path[0] == '/'`) on posix targets
    // while also recognizing drive-letter and UNC paths on Windows, where
    // home/cwd roots look like `C:\...` and must not be prefixed with cwd.
    if (expanded.len == 0 or !std.fs.path.isAbsolute(expanded)) {
        joined = std.fmt.allocPrint(ctx.a, "{s}/{s}", .{ base, expanded }) catch expanded;
    }
    return normPath(ctx.a, joined);
}

fn isFile(ctx: Ctx, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
    return st.kind == .file;
}

const testing = std.testing;

test "expand vars and user" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: Ctx = .{
        .a = arena.allocator(),
        .io = std.testing.io,
        .env = .{ .static = &.{ .{ "VAR", "/vv" } } },
        .home = "/home/u",
        .cwd = "/cwd",
    };
    try testing.expectEqualStrings("/vv/x", expandVars(ctx, "$VAR/x"));
    try testing.expectEqualStrings("/vv/x", expandVars(ctx, "${VAR}/x"));
    try testing.expectEqualStrings("$ nope", expandVars(ctx, "$ nope"));
    try testing.expectEqualStrings("a$NOPE/b", expandVars(ctx, "a$NOPE/b"));
    try testing.expectEqualStrings("a/", expandVars(ctx, "a/"));
    try testing.expectEqualStrings("/home/u/x", expandUser(ctx, "~/x"));
    try testing.expectEqualStrings("/home/u", expandUser(ctx, "~"));
    try testing.expectEqualStrings("~root/x", expandUser(ctx, "~root/x"));
}

test "normpath" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/a/b", normPath(a, "/a//b/./"));
    try testing.expectEqualStrings("/a", normPath(a, "/a/b/.."));
    try testing.expectEqualStrings("../a", normPath(a, "../a/"));
    try testing.expectEqualStrings("..", normPath(a, ".."));
    try testing.expectEqualStrings("/", normPath(a, "/.."));
    try testing.expectEqualStrings(".", normPath(a, "./"));
    try testing.expectEqualStrings("a b", normPath(a, "a b"));
}
