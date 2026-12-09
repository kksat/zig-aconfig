//! Offline golden test: run `ansible-config dump` equivalents over the
//! checked-in fixtures (fake ansible-core plugin tree, legacy plugin path,
//! generated collection, config file) and compare byte-for-byte against
//! test/golden/ after normalizing temp paths and the random tmppath dir.
//!
//! This is the cheap, network-free parity canary for downstream CI — the
//! live `zig build compare` gate against real ansible-config remains the
//! authoritative (heavier) check. Regenerate the golden files with
//! `zig build test -Dregen-golden=true` after an intentional output
//! change.

const std = @import("std");
const aconfig = @import("aconfig");
const adoc = @import("adoc");
const options = @import("golden_options");

const testing = std.testing;

const Scenario = struct {
    name: []const u8,
    golden: []const u8,
    /// dump args
    dump_opts: aconfig.dump.Options,
    manager_opts: aconfig.manager.Options,
};

test "golden dumps" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try a.dupe(u8, buf[0..n]);

    // Stage the fixtures into the temp root:
    //   core/       fake ansible package (plugin tree)
    //   home/       empty HOME
    //   cwd/        working directory holding ansible.cfg
    //   legacy/     configured (legacy) lookup plugin path
    //   ansible_collections/aconfig_test/testcoll
    const core = try join(a, &.{ root, "core" });
    try copyTree(a, io, "test/fixtures/core", core);
    const home = try join(a, &.{ root, "home" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{});
    const cwd = try join(a, &.{ root, "cwd" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, cwd, .{});
    {
        const cfg_data = adoc.fsio.readFile(a, io, "test/fixtures/cfg/ansible.cfg", 1 << 20) orelse return error.FixtureMissing;
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = try join(a, &.{ cwd, "ansible.cfg" }),
            .data = cfg_data,
        });
    }
    const legacy = try join(a, &.{ root, "legacy" });
    try copyTree(a, io, "test/fixtures/legacy/lookup", legacy);
    const coll_root = try join(a, &.{ root, "ansible_collections" });
    try copyTree(a, io, "test/fixtures/testcoll", try join(a, &.{ try join(a, &.{ coll_root, "aconfig_test" }), "testcoll" }));

    const galaxy_env = "ANSIBLE_GALAXY_SERVER_LIST=srv1,srv2 ANSIBLE_GALAXY_SERVER_SRV1_URL=https://one ANSIBLE_GALAXY_SERVER_SRV2_TIMEOUT=55";
    const base_env = try std.fmt.allocPrint(a, "{s} ANSIBLE_CACHE_PLUGIN_TIMEOUT=90 ANSIBLE_NOCOLOR=1 ANSIBLE_ACONFIG_STR=env-str ANSIBLE_ACONFIG_LIST=a,b,c ANSIBLE_ACONFIG_MULTI_TWO=second", .{galaxy_env});
    const coll_env = try std.fmt.allocPrint(a, "ANSIBLE_COLLECTIONS_PATH={s} ANSIBLE_LOOKUP_PLUGINS={s}", .{ coll_root, legacy });

    const colls = try adoc.collections.discover(a, io, &.{root});
    const registry = try a.create(adoc.plugins.Registry);
    registry.* = adoc.plugins.Registry.init(a, io, core, colls);

    const scenarios = [_]Scenario{
        .{
            .name = "base with env + config file",
            .golden = "test/golden/base.txt",
            .dump_opts = .{ .type = .base },
            .manager_opts = .{
                .env = try envFromString(a, base_env),
                .cwd = cwd,
                .home = home,
                .ansible_home = core,
            },
        },
        .{
            .name = "base json",
            .golden = "test/golden/base.json",
            .dump_opts = .{ .type = .base, .format = .json },
            .manager_opts = .{
                .env = try envFromString(a, base_env),
                .cwd = cwd,
                .home = home,
                .ansible_home = core,
            },
        },
        .{
            .name = "lookup enumeration (fake core + legacy paths)",
            .golden = "test/golden/lookup.txt",
            .dump_opts = .{ .type = .{ .plugin = .lookup }, .registry = registry },
            .manager_opts = .{
                .env = try envFromString(a, try std.fmt.allocPrint(a, "{s} ANSIBLE_ALPHA_STR=alpha-env ANSIBLE_ACONFIG_LEGACY=leg-env", .{coll_env})),
                .cwd = cwd,
                .home = home,
                .ansible_home = core,
            },
        },
        .{
            .name = "collection + builtin args",
            .golden = "test/golden/args.txt",
            .dump_opts = .{
                .type = .{ .plugin = .lookup },
                .args = &.{
                    "aconfig_test.testcoll.full",
                    "aconfig_test.testcoll.frag",
                    "aconfig_test.testcoll.noopts",
                    "aconfig_test.testcoll.sidecar",
                    "aconfig_test.testcoll.old",
                    "aconfig_test.testcoll.removed",
                    "aconfig_test.testcoll.full",
                    "alpha",
                    "ansible.builtin.alpha",
                    "missing_plugin",
                },
                .registry = registry,
            },
            .manager_opts = .{
                .env = try envFromString(a, coll_env),
                .cwd = cwd,
                .home = home,
                .ansible_home = core,
            },
        },
        .{
            .name = "full dump with config file (display)",
            .golden = "test/golden/full.txt",
            .dump_opts = .{ .type = .all, .registry = registry },
            .manager_opts = .{
                .env = try envFromString(a, coll_env),
                .cwd = cwd,
                .home = home,
                .ansible_home = core,
            },
        },
        .{
            .name = "only-changed",
            .golden = "test/golden/only-changed.txt",
            .dump_opts = .{ .type = .all, .only_changed = true, .registry = registry },
            .manager_opts = .{
                .env = try envFromString(a, coll_env),
                .cwd = cwd,
                .home = home,
                .ansible_home = core,
            },
        },
    };

    for (scenarios) |sc| {
        var m = try aconfig.Manager.init(a, io, sc.manager_opts);
        var aw: std.Io.Writer.Allocating = .init(a);
        try aconfig.dump.writeDumpTo(&m, sc.dump_opts, &aw.writer);
        const normalized = try normalize(a, root, aw.written());

        if (options.regen_golden) {
            _ = try std.Io.Dir.cwd().createDirPathOpen(io, "test/golden", .{});
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sc.golden, .data = normalized });
            std.debug.print("regenerated {s} ({d} bytes)\n", .{ sc.golden, normalized.len });
            continue;
        }

        const want = adoc.fsio.readFile(a, io, sc.golden, 64 << 20) orelse {
            std.debug.print("missing {s}; regenerate with: zig build test -Dregen-golden=true\n", .{sc.golden});
            return error.GoldenFileMissing;
        };
        testing.expectEqualStrings(want, normalized) catch |e| {
            const at = firstDiff(want, normalized);
            const ctx_start = at - @min(at, 160);
            std.debug.print(
                "{s}: golden mismatch at byte {d} of {d}/{d}:\n  want: {s}\n  mine: {s}\nregenerate with: zig build test -Dregen-golden=true\n",
                .{
                    sc.name,
                    at,
                    want.len,
                    normalized.len,
                    want[ctx_start..@min(want.len, at + 80)],
                    normalized[ctx_start..@min(normalized.len, at + 80)],
                },
            );
            return e;
        };
    }
}

fn firstDiff(x: []const u8, y: []const u8) usize {
    const n = @min(x.len, y.len);
    var at: usize = 0;
    while (at < n and x[at] == y[at]) at += 1;
    return at;
}

/// Parse a "K=V K=V" string into a static env source.
fn envFromString(a: std.mem.Allocator, s: []const u8) !aconfig.env.EnvSource {
    var pairs: std.ArrayList([2][]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try pairs.append(a, .{ kv[0..eq], kv[eq + 1 ..] });
    }
    return .{ .static = try pairs.toOwnedSlice(a) };
}

/// Replace the temp root with <ROOT> and the random tmppath suffix with a
/// fixed marker.
fn normalize(a: std.mem.Allocator, root: []const u8, text: []const u8) ![]const u8 {
    var out = try replaceAll(a, text, root, "<ROOT>");
    // Paths also live inside JSON strings and Python-repr'd list elements
    // where Windows roots get every backslash escaped (`D:\\a\\...`);
    // replace the escaped form too so the golden bytes stay
    // platform-independent.
    {
        var esc: std.Io.Writer.Allocating = .init(a);
        try adoc.value.writeJsonString(&esc.writer, root);
        const escaped = esc.written();
        out = try replaceAll(a, out, escaped[1 .. escaped.len - 1], "<ROOT>");
    }
    // DEFAULT_LOCAL_TMP: ~/.ansible/tmp/ansible-local-<pid><random>
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, out, i, "ansible-local-")) |start| {
        var end = start + "ansible-local-".len;
        while (end < out.len and (std.ascii.isAlphanumeric(out[end]) or out[end] == '_')) end += 1;
        out = try replaceAll(a, out, out[start..end], "ansible-local-X");
        i = start + "ansible-local-X".len;
    }
    return out;
}

fn replaceAll(a: std.mem.Allocator, text: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    const size = std.mem.replacementSize(u8, text, needle, replacement);
    const out = try a.alloc(u8, size);
    _ = std.mem.replace(u8, text, needle, replacement, out);
    return out;
}

fn join(a: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts, 0..) |p, i| {
        if (i > 0) try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    return out.items;
}

fn copyTree(a: std.mem.Allocator, io: std.Io, src_dir: []const u8, dst_dir: []const u8) !void {
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, dst_dir, .{});
    const entries = adoc.fsio.listDir(a, io, src_dir) orelse return;
    for (entries) |e| {
        const s = try join(a, &.{ src_dir, e.name });
        const d = try join(a, &.{ dst_dir, e.name });
        switch (e.kind) {
            .directory => try copyTree(a, io, s, d),
            .file => {
                const data = adoc.fsio.readFile(a, io, s, 16 << 20) orelse continue;
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = d, .data = data });
            },
            .sym_link => {
                // Preserve symlinks (alias fixtures) via relative copy.
                var link_buf: [std.fs.max_path_bytes]u8 = undefined;
                const link_len = std.Io.Dir.cwd().readLink(io, s, &link_buf) catch continue;
                const target = link_buf[0..link_len];
                try std.Io.Dir.cwd().symLink(io, target, d, .{});
            },
            else => {},
        }
    }
}
