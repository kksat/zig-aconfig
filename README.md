# zig-aconfig

A pure-Zig reimplementation of `ansible-config dump`
([zals](https://github.com/kksat/zals) currently shells out to
`ansible-config` to resolve `COLLECTIONS_PATHS` and `DEFAULT_ROLES_PATH`;
this library replaces that subprocess with in-process code, the same way
[zig-adoc](https://github.com/kksat/zig-adoc) replaced `ansible-doc`).

`ansible-config dump` walks the configuration system: the vendored
`base.yml` definitions of ansible-core, ini config files
(`ANSIBLE_CONFIG` / `./ansible.cfg` / `~/.ansible.cfg` /
`/etc/ansible/ansible.cfg`), environment variables, default-value
templating against `ansible.constants`, dynamically constructed
galaxy-server definitions, and — for `-t` dumps — the configuration
options parsed out of every plugin's `DOCUMENTATION` (builtin, legacy
config paths, and named collection plugins). It prints `KEY(origin) =
value` lines (display format) or `json.dumps(..., sort_keys=True,
indent=4)` (json format).

zig-aconfig reproduces both formats **byte-identically** for the pinned
ansible-core line, without a Python runtime, and exposes the resolved
values as a library (`Manager.getSetting`, `collectionsPaths`,
`rolesPath`, ...).

## Status

Complete for the pinned reference version, with **byte-identical output**:

- `zig build compare` runs real `ansible-config` (pinned ansible-core
  2.22.0) against `aconfig dump` over 31 scenarios: the default `-t all`
  dump, per-type dumps, env overrides, galaxy servers, config files via
  cwd/`-c`/`ANSIBLE_CONFIG` (including the fresh-manager quirks of
  `-c`), json and `--only-changed` formats, collection plugin args over
  community.general and a generated edge-case collection (doc fragments
  incl. `name.VAR` indirection, redirects, tombstones, broken python,
  sidecar-only docs, repeated-arg state mutation), and legacy plugin
  paths (subdirectories, deprecated `_file.py`, symlinked aliases) —
  requiring byte-for-byte equality after normalizing the random
  `DEFAULT_LOCAL_TMP` directory.
- `zig build test` additionally runs offline golden tests over the
  checked-in fixtures (no network) plus unit tests, so downstream CI can
  verify cheaply.

Components:

- `defs.zig` — the vendored base definitions (`src/base_defs.json`,
  generated from the pinned `ansible/config/base.yml` by
  `tools/gen_base_defs.py`) and the constructed galaxy-server defs;
- `ini.zig` — a `configparser.ConfigParser(inline_comment_prefixes=(';',))`
  subset (option lowercasing, `[DEFAULT]` fallback, continuations,
  inline comments, duplicate rejection);
- `path.zig` — `unfrackpath`/`resolve_path` (`{{CWD}}`, `~`, `$VAR`,
  config-file-relative paths, lexical normpath);
- `ensure.zig` — `ensure_type` casting (boolean/int/float/list/none/
  path/tmppath/pathspec/pathlist/dict/str) incl. `boolean(strict=False)`
  and ini unquoting;
- `template.zig` — the jinja-native default expressions
  (`{{ ANSIBLE_HOME ~ "..." }}`, `{{ REJECT_EXTS + [...] }}`);
- `manager.zig` — the `ConfigManager` equivalent: config discovery,
  vars/env/ini/default precedence, choices validation, the constants
  map, galaxy servers, plugin-def registration;
- `plugins.zig` — `loader.all()` enumeration semantics (configured
  plugin paths with one sublevel, package dirs via `_all_directories`,
  basename sort, dedupe, alias/deprecated handling) and
  `_load_config_defs` (DOCUMENTATION options extraction with
  doc-fragment resolution, on top of zig-adoc);
- `dump.zig` — `execute_dump` rendering: display and json formats,
  including ansible's accumulator quirks (mutated defs on repeated
  plugin names, shared-class `_load_name` across args);
- `pystr.zig` — Python `str()`/`repr()` rendering of values.

## Usage

CLI (mirrors `ansible-config dump`):

```console
$ aconfig dump [--ansible-home DIR] [-c FILE] [-t TYPE] [-f FORMAT]
               [--only-changed] [PLUGIN ...]
```

Library: see [docs/embedding.md](docs/embedding.md) for the embedding
surface and [docs/parity.md](docs/parity.md) for the replicated quirks
and known deviations.

## Supported ansible-core versions

Parity is pinned to ansible-core 2.22.0 (see `requirements.txt`): the
vendored base definitions and the dump semantics are byte-exact only for
that line. aconfig resolves against the vendored data regardless of the
installed core, so the installed version is a contract to gate on:

| installed core | status | behavior |
| --- | --- | --- |
| 2.22.x | supported | byte-identical to `ansible-config dump` |
| other 2.x stable | untested | resolves; drift not verified |
| pre-release / other major | unsupported | gate and fall back |

Probe with `aconfig.core.probe(a, io, ansible_home)` and classify with
`aconfig.core.support(v)` (`Manager.installedCore()` on the handle). The
pin and the vendored data are cross-checked by a unit test. Re-vendor
with `tools/gen_base_defs.py <ansible-home> src/base_defs.json` when
bumping the pin, then regenerate goldens and re-run the comparison.

## Relation to zig-adoc

zig-aconfig depends on [zig-adoc](https://github.com/kksat/zig-adoc) for
the plugin-documentation machinery: the PyYAML-compatible YAML parser,
python docstring extraction, collection discovery, and plugin routing
(redirects/tombstones). Plugin configuration definitions come from the
same `DOCUMENTATION` blocks that `ansible-doc` renders.

## License

GPL-3.0-or-later (see [LICENSE](LICENSE)), matching zig-adoc and
ansible-core.
