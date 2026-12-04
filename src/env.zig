//! Environment-variable lookup abstraction.
//!
//! `ansible-config` reads setting values from the process environment. The
//! library takes an explicit source so embedders (and tests) can inject a
//! different environment, mirroring how zig-adoc injects `std.Io`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const EnvSource = union(enum) {
    /// No environment (nothing is ever set).
    none,
    /// A static list of `.{ name, value }` pairs (tests, fixtures).
    static: []const [2][]const u8,
    /// A `std.process.Environ.Map` (e.g. `init.environ_map`).
    map: *std.process.Environ.Map,

    /// Look up an environment variable. An empty value is a present value
    /// (ansible treats `container.get(name) is not None` as set).
    pub fn get(self: EnvSource, name: []const u8) ?[]const u8 {
        switch (self) {
            .none => return null,
            .static => |pairs| {
                for (pairs) |kv| {
                    if (std.mem.eql(u8, kv[0], name)) return kv[1];
                }
                return null;
            },
            .map => |m| return m.get(name),
        }
    }
};

const testing = std.testing;

test "static env source" {
    const src: EnvSource = .{ .static = &.{
        .{ "A", "1" },
        .{ "EMPTY", "" },
    } };
    try testing.expectEqualStrings("1", src.get("A").?);
    try testing.expectEqualStrings("", src.get("EMPTY").?);
    try testing.expect(src.get("MISSING") == null);
    { const n: EnvSource = .none; try testing.expect(n.get("A") == null); }
}
