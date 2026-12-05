# Embedding zig-aconfig

This document is the embedding guide for consumers that replace the
`ansible-config` subprocess with in-process calls. zals is the reference
consumer; the proposed zals integration is at the end. The library
surface is `@import("aconfig")`.

## The one handle

Everything resolves through `aconfig.Manager`, constructed once per
resolution context:

```zig
var m = try aconfig.Manager.init(a, io, .{
    .env = .{ .map = init.environ_map }, // or .{ .static = &.{.{ "K", "v" }} } in tests
    .cwd = workspace_root,               // ./ansible.cfg discovery + relative-path base
    .home = home_dir,                    // ~ expansion + ~/.ansible.cfg discovery
    .ansible_home = try adoc.ansible_home.fromVenv(a, io, venv_root),
    .config_file = null,                 // null = discovery; a path = `ansible-config -c`
    .create_tmp = false,                 // skip the DEFAULT_LOCAL_TMP side effect
});
```

- All values live in an arena the caller owns (`a`); `Manager` never
  frees.
- `create_tmp = false` disables the one side effect `ansible-config`
  has (creating `~/.ansible/tmp/ansible-local-<pid><random>` for
  `DEFAULT_LOCAL_TMP`); embedders that want value-shape parity, not the
  directory, should leave it off.
- Resolution is lazy and cached: nothing is read at `init` beyond the
  config file; setting values resolve on first access (the constants
  map builds on first resolution).

## ansible-core version contract

aconfig resolves against **vendored** definitions from the pinned
ansible-core line (2.22.0), not the installed core's `base.yml`. The
installed version is an *input* to gate on, like zig-adoc's contract:

```zig
const v = try aconfig.core.probe(a, io, ansible_home); // release.py / dist-info
switch (aconfig.core.support(v)) {
    .supported => {},    // same major.minor as the pin (2.22.x)
    .untested => {},     // stable core, different minor: resolves, unverified
    .unsupported => {},  // pre-release or different major
}
```

`Manager.installedCore()` is the handle-level convenience (null when no
`ansible_home` was given). A consumer that already gates through
zig-adoc's probe can keep doing so — both libraries pin the same line —
but aconfig's own gate stays correct if the pins ever diverge. The
pinned-vs-vendored consistency is unit-tested: re-vendoring
`src/base_defs.json` without bumping `aconfig.core.pinned` fails
`zig build test`.

## Reading settings

```zig
const s = try m.getSetting("COLLECTIONS_PATHS");
// s.name, s.origin ("default" | "env: NAME" | "/path/to/ansible.cfg" | ...),
// s.value: adoc Value (.null/.bool/.int/.float/.string/.list/.map)

// The two getters zals needs:
const colls = m.collectionsPaths();  // []const []const u8
const roles = m.rolesPath();         // []const []const u8
const cfg = m.configFilePath();      // ?[]const u8
```

- `getSetting` errors with `error.Required` for required-and-missing
  settings (galaxy server urls), `error.InvalidType`/`InvalidChoice`
  when a configured value cannot be cast — the same cases where
  `ansible-config dump` fails; callers can treat those as "no value".
- Galaxy servers: `m.galaxyServers()` returns `[]{ name, defs }`; each
  def resolves through the same `resolveDef` precedence as base
  settings.

## Dumps

```zig
// Byte-identical to `ansible-config dump` (display format):
try aconfig.dump.writeDumpTo(&m, .{ .format = .display, .type = .all }, &w);

// Other knobs mirror the CLI: .type = .base / .{ .plugin = .lookup },
// .only_changed, .args = &.{"community.general.dig"}, .format = .json
```

Plugin sections (`-t`, args) need a plugin registry for collection
resolution and doc fragments:

```zig
const colls = try adoc.collections.discover(a, io, m.collectionsPaths());
const reg = try a.create(adoc.plugins.Registry);
reg.* = adoc.plugins.Registry.init(a, io, ansible_home, colls);
try aconfig.dump.writeDumpTo(&m, .{ .type = .all, .registry = reg }, &w);
```

(zig-adoc's `adoc.ansible_home.fromVenv`/`fromExecutable` locate the
`ansible` package for `ansible_home`; the same value feeds both
libraries.)

## Proposed zals integration

zals shells out to `ansible-config dump` in one place
(`src/services/ansible_config.zig`): `AnsibleConfig.ensureLoaded` runs
the command once per server lifetime via the exec `Runner`, parses two
`KEY(source) = value` lines, and caches `COLLECTIONS_PATHS` /
`DEFAULT_ROLES_PATH` in an arena. Downstream, `project_config.Context`
holds the results as `dump_roles` / `dump_collections` with a lazy
fallback to the service.

### Package interface

Add the dependency the same way `zig_cel` (and, per its integration
doc, `adoc`) is consumed:

```zig
// build.zig.zon
.aconfig = .{
    .url = "https://github.com/kksat/zig-aconfig/archive/<rev>.tar.gz",
    .hash = "aconfig-...",
},
// build.zig
const aconfig_dep = b.dependency("aconfig", .{ .target = target, .optimize = optimize });
mod (zals) gains .{ .name = "aconfig", .module = aconfig_dep.module("aconfig") }
```

### The change

`AnsibleConfig` becomes a thin wrapper over one `aconfig.Manager`
instead of a subprocess:

```zig
pub const AnsibleConfig = struct {
    arena: std.heap.ArenaAllocator,
    manager: aconfig.Manager,

    pub fn init(allocator: Allocator, ctx: *const WorkspaceCtx) !AnsibleConfig {
        // same inputs the subprocess saw: the server process env, plus
        // the workspace root as cwd (./ansible.cfg discovery parity)
        var arena = std.heap.ArenaAllocator.init(allocator);
        const a = arena.allocator();
        const m = try aconfig.Manager.init(a, io, .{
            .env = .{ .map = env_map },
            .cwd = ctx.workspace_root orelse server_cwd,
            .home = ctx.home,
            .ansible_home = venv_ansible_home, // already probed for the docs library
            .create_tmp = false,
        });
        return .{ .arena = arena, .manager = m };
    }

    pub fn collectionsPaths(self: *AnsibleConfig) []const []const u8 {
        return self.manager.collectionsPaths();
    }
    pub fn rolesPath(self: *AnsibleConfig) []const []const u8 {
        return self.manager.rolesPath();
    }
};
```

Notes:

- **Drop-in shape.** The two existing call sites (`lsp/server.zig`
  wiring, `project_config` fallback) keep their signatures: replace the
  `runner.run(&.{ "ansible-config", "dump" })` + `configField` parse
  with `Manager.collectionsPaths()` / `rolesPath()`. The `exec.Runner`
  dependency disappears from this service; tests inject a static
  `EnvSource` instead of a fake runner.
- **Same resolution context as today.** The subprocess inherited the
  server env and cwd; the Manager takes exactly those (plus the venv's
  `ansible_home`, which the docs library already resolves). This keeps
  `ANSIBLE_CONFIG`, `ANSIBLE_COLLECTIONS_PATH`, venv-selection and
  world-writable-cwd semantics identical to the subprocess behavior the
  pinned comparison proves out.
- **Failure behavior.** Today a failed subprocess leaves the lists
  empty and zals falls back to playbook-adjacent paths. `getSetting`
  errors map to the same outcome (`collectionsPaths()` returns empty on
  any resolution error), so no new failure path is introduced.
- **Future wins.** With the Manager in place, zals can resolve any
  other setting (`DEFAULT_MODULE_PATH`, `CALLBACKS_ENABLED`, inventory
  settings) without re-shelling, and `dump.writeDumpTo` gives the exact
  subprocess text for differential testing during the migration (a zals
  test can run both and require equality, mirroring this repo's
  comparison gate).
- **Cost.** One config-file read and ~220 setting resolutions in
  process (sub-millisecond); the subprocess costs a Python interpreter
  boot (~150 ms) per server lifetime, plus PATH-dependent behavior.

## Depending on zig-adoc directly alongside zig-aconfig

Consumers that use zig-adoc in their own right (zals embeds both) must
create **both** dependency accesses with identical build options:

```zig
// build.zig — both with the same .target/.optimize, or the build fails:
const adoc_dep = b.dependency("adoc", .{ .target = target, .optimize = optimize });
const aconfig_dep = b.dependency("aconfig", .{ .target = target, .optimize = optimize });
```

Zig keys module instances by (name, options); passing different
`target`/`optimize` (or omitting them on one side while a shared build
option differs) makes the package manager build zig-adoc twice and fail
with:

```
error: file exists in modules 'adoc' and 'adoc0'
```

because zig-aconfig's `aconfig` module and the consumer's own `adoc`
import now resolve to two distinct adoc modules that both want the same
source files. One `b.dependency("adoc", ...)` call site pattern, copied
verbatim for both consumers of the pair, avoids the whole class of
failure.
