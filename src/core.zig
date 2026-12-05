//! ansible-core version probing and the parity support contract.
//!
//! aconfig resolves settings against **vendored** base definitions
//! (`src/base_defs.json`, generated from the pinned ansible-core line),
//! not against the installed core's `base.yml`. The installed version is
//! therefore an *input contract*, not an output: when it drifts from the
//! pin, ini/env semantics and plugin DOCUMENTATION shapes may resolve
//! differently than the pinned line would, and the vendored defaults are
//! certainly wrong for new settings.
//!
//! Embedding consumers should probe the installed core under
//! `ansible_home` and decide whether to proceed or fall back to their own
//! subprocess path:
//!
//! ```zig
//! const v = try aconfig.core.probe(a, io, ansible_home);
//! switch (aconfig.core.support(v)) {
//!     .supported => {},      // same major.minor as the pin (2.22.x)
//!     .untested => {},       // stable core, different minor
//!     .unsupported => {},    // pre-release or different major
//! }
//! ```
//!
//! The probing itself (release.py / dist-info METADATA reading) is
//! shared with zig-adoc, which pins the same line; aconfig re-exports it
//! so consumers need only one import, with the support classification
//! made against *aconfig's* vendored pin.

const std = @import("std");
const adoc = @import("adoc");

/// The ansible-core line the vendored definitions were generated from
/// (requirements.txt / the `zig build compare` gate). A unit test asserts
/// this equals the version recorded in base_defs.json, so re-vendoring
/// without bumping the pin fails the build.
pub const pinned = Version{
    .major = 2,
    .minor = 22,
    .patch = 0,
    .raw = "2.22.0",
};

pub const Version = adoc.core.Version;
pub const ProbeError = adoc.core.ProbeError;

/// Read the installed ansible-core version from `ansible_home`
/// (`ansible/release.py`, falling back to the adjacent dist-info
/// METADATA). Returns error.NotFound when neither is present — treat
/// that as an unusable `ansible_home`.
pub const probe = adoc.core.probe;

/// Parse "MAJOR.MINOR[.PATCH]" (patch defaults to 0).
pub const parse = adoc.core.parse;

/// How an installed core relates to the vendored pin.
///
/// - `supported`: same major.minor as `pinned` (patch releases are
///   accepted; they do not change the config surface).
/// - `untested`: a stable ansible-core release on a different minor of
///   the same major. Settings resolve (ini/env are read live), but the
///   vendored definitions and any semantic drift are not verified
///   against it.
/// - `unsupported`: pre-release builds or a different major version.
pub const Support = enum { supported, untested, unsupported };

pub fn support(v: Version) Support {
    if (v.isPrerelease()) return .unsupported;
    if (v.major != pinned.major) return .unsupported;
    if (v.minor == pinned.minor) return .supported;
    return .untested;
}

pub fn isSupported(v: Version) bool {
    return support(v) == .supported;
}

const testing = std.testing;

test "support classification" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { raw: []const u8, want: Support }{
        .{ .raw = "2.22.0", .want = .supported },
        .{ .raw = "2.22.3", .want = .supported },
        .{ .raw = "2.23.0", .want = .untested },
        .{ .raw = "2.18.20", .want = .untested },
        .{ .raw = "2.23.0.dev0", .want = .unsupported },
        .{ .raw = "3.0.0", .want = .unsupported },
    };
    for (cases) |c| {
        const v = parse(arena.allocator(), c.raw) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(c.want, support(v));
    }
}

test "pinned matches the vendored base defs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = @import("defs.zig").loadBaseDefs(a) catch return error.TestUnexpectedResult;
    try testing.expectEqualStrings(pinned.raw, loaded.core_version);
}
