# Parity notes

zig-aconfig reproduces `ansible-config dump` byte-for-byte for the
pinned ansible-core line (2.22.0) across the scenarios in
`tools/compare.sh`. This file records the quirks that had to be
replicated deliberately, and the known deviations.

## Replicated quirks

These are ansible behaviors (several arguably bugs) that are visible in
dump output and therefore part of parity:

- **`ignore_private` only drops `_Z_` settings** (2.22): private
  `_ANSIBALLZ_*`/`_TEMPLAR_*` settings ARE dumped; only ansible's own
  `_Z_TEST` entries are filtered.
- **`-c FILE` builds a fresh ConfigManager**: values resolve against
  the file, but the fresh manager has no plugin definitions, so every
  plugin section renders empty (`-t all` still prints the per-type
  headers), and the galaxy server list comes from import-time config
  *discovery*, not the `-c` file. The `-c` path is also unfrackpath'd
  (reported absolute as the `CONFIG_FILE` origin).
- **Required lookup `_terms` returns `(None, None)`**: 2.22's
  required-setting branch neither raises nor sets `origin` for
  `INTERNAL_DEFS` names, which `_get_plugin_configs` then relabels
  `REQUIRED`. Required settings outside `INTERNAL_DEFS` raise and are
  caught as `REQUIRED` instead.
- **Repeated final names mutate the defs accumulator**:
  `_get_plugin_configs` replaces each def entry with its resolved value
  dict; when the same plugin name renders twice (e.g.
  `dump -t lookup a.b.full ... a.b.full`), the second pass resolves
  against those value dicts — no default/env/ini/required keys — and
  prints `NAME(default) = None` for every setting.
- **Shared class objects across args**: all `loader.get()` calls happen
  before rendering, and plugins resolved from the same file share one
  class whose `_load_name` the last get overwrites.
  `dump -t lookup env ansible.builtin.env` therefore prints the dotted
  module name twice (and `... ansible.builtin.env env` prints `env`
  twice), followed by the mutated second pass above.
- **`str`-typed settings stringify non-string defaults**: an `int`
  default with `type: str` renders as text (`"1"`), per `to_text`.
- **List-typed settings keep sequence defaults as-is**: the templated
  `{{ REJECT_EXTS + [...] }}` renders to a list (REJECT_EXTS is a list
  in 2.22 — "cannot be tuple"), and `str()` of it is Python list repr.
- **`DEFAULT_LOCAL_TMP` creates a directory** (`tmppath`:
  `makedirs_safe` + `tempfile.mkdtemp` with an
  `ansible-local-<pid><random>` name). aconfig does the same (cleaned
  up on CLI exit, disabled with `Manager{.create_tmp = false}`); the
  comparison normalizes the random suffix.
- **json format details**: base/plugin entries carry `name`, `origin`,
  `value` (sorted keys, indent 4); galaxy-server entries additionally
  carry the namedtuple's `type: null` and keep *definition* order
  (display sorts alphabetically). Empty galaxy lists still print the
  `GALAXY_SERVERS:` header in display format.
- **Display trailing-newline handling**: `display()` strips trailing
  newlines and appends exactly one; section headers embed their own
  leading/trailing blank lines.
- **Named plugins with tokenize-level python errors crash
  ansible-config** (the module import raises through the CLI); aconfig
  exits with an error instead of printing partial output. The same file
  reached through `-t` enumeration is skipped with a warning (no
  section), which aconfig also does.

## Known deviations

- **Colors**: `stringc` colorization only applies to a tty; aconfig
  never emits ANSI codes (matching piped `ansible-config`, which is
  what the comparison and any embedding consume).
- **`-f yaml`**: not implemented (PyYAML dump byte-parity is a separate
  project; zals does not consume it).
- **Base-class check**: ansible imports each plugin and verifies the
  class subclasses the type's base (`LookupBase` etc.); aconfig checks
  statically that the source defines `class <ClassName>`. A plugin
  defining the class with a wrong base would render in aconfig but be
  skipped by ansible; no such plugin exists in the comparison corpus
  (the check exists precisely so missing-class plugins are skipped like
  ansible's).
- **Syntax errors beyond tokenization**: a named plugin whose python
  fails to *compile* (not tokenize) crashes ansible-config; aconfig
  only detects tokenize-level failures (unterminated literals). Such
  files render as "no config defs" instead of crashing.
- **`_all_directories` walk order**: package subdirectory enumeration
  is sorted for determinism; ansible follows `os.walk` order. No
  ansible-core release to date ships configurable-type plugins in
  nested package subdirectories with `*.py` files (only `__pycache__`,
  which both sides skip), so this is unobservable for builtin trees.
- **`~user` expansion** (`expanduser`) is passed through unchanged
  (ansible would consult passwd); no base.yml default or realistic
  config uses it.
- **`COLLECTIONS_SCAN_SYS_PATH`** (finding collections on `sys.path`)
  is not modeled; collection roots come from `COLLECTIONS_PATHS`
  resolution only. The comparison environments have no collections on
  `sys.path`.
- **stderr warnings** (deprecations, skipped plugins, config noise) are
  not reproduced; parity is over stdout.
