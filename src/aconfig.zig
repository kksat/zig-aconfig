//! zig-aconfig: a pure-Zig reimplementation of `ansible-config dump`.

const std = @import("std");

/// The zig-adoc dependency (plugin docs machinery), re-exported for
/// embedders that build registries.
pub const adoc = @import("adoc");

pub const core = @import("core.zig");
pub const env = @import("env.zig");
pub const ini = @import("ini.zig");
pub const path = @import("path.zig");
pub const pystr = @import("pystr.zig");
pub const ensure = @import("ensure.zig");
pub const template = @import("template.zig");
pub const defs = @import("defs.zig");
pub const manager = @import("manager.zig");
pub const plugins = @import("plugins.zig");
pub const dump = @import("dump.zig");

pub const Manager = manager.Manager;
pub const Setting = manager.Setting;

test {
    _ = @import("core.zig");
    _ = @import("env.zig");
    _ = @import("ini.zig");
    _ = @import("path.zig");
    _ = @import("pystr.zig");
    _ = @import("ensure.zig");
    _ = @import("template.zig");
    _ = @import("defs.zig");
    _ = @import("manager.zig");
    _ = @import("plugins.zig");
    _ = @import("dump.zig");
}
