//! Plugin enumeration and configuration-definition extraction, mirroring
//! `ansible.plugins.loader.PluginLoader.all()` (the enumeration behind
//! `ansible-config dump -t`) and `_load_config_defs` (DOCUMENTATION
//! `options:` pushed into the config manager).
//!
//! `all()` walks, per plugin type: the configured plugin paths (from the
//! resolved `DEFAULT_*_PLUGIN_PATH` settings, one level of subdirectories,
//! legacy/non-internal) and then the ansible package's plugin directory
//! (internal); `*.py` files are globbed per directory, sorted by basename,
//! and deduplicated by name with path precedence. Collection plugins are
//! never enumerated by `all()` — they only appear when named explicitly
//! (`ansible-config dump -t lookup community.general.dig`), resolved
//! through the collection loader (redirects and tombstones included).

const std = @import("std");
const Allocator = std.mem.Allocator;
const adoc = @import("adoc");
const Value = adoc.value.Value;
const PluginType = adoc.model.PluginType;
const Registry = adoc.plugins.Registry;

const defs_mod = @import("defs.zig");
const manager_mod = @import("manager.zig");
const Manager = manager_mod.Manager;
const Def = defs_mod.Def;

/// `C.CONFIGURABLE_PLUGINS` — also the dump section order for `-t all`.
pub const configurable_types = [_]PluginType{
    .become, .cache, .callback, .cliconf, .connection,
    .httpapi, .inventory, .lookup, .netconf, .shell, .vars,
};

/// The loader `config` attribute per type: the setting that provides the
/// configured plugin paths. The shell loader uses the literal (relative)
/// path 'shell_plugins' instead of a constant.
fn pluginPathSetting(ptype: PluginType) ?[]const u8 {
    return switch (ptype) {
        .become => "BECOME_PLUGIN_PATH",
        .cache => "DEFAULT_CACHE_PLUGIN_PATH",
        .callback => "DEFAULT_CALLBACK_PLUGIN_PATH",
        .cliconf => "DEFAULT_CLICONF_PLUGIN_PATH",
        .connection => "DEFAULT_CONNECTION_PLUGIN_PATH",
        .httpapi => "DEFAULT_HTTPAPI_PLUGIN_PATH",
        .inventory => "DEFAULT_INVENTORY_PLUGIN_PATH",
        .lookup => "DEFAULT_LOOKUP_PLUGIN_PATH",
        .netconf => "DEFAULT_NETCONF_PLUGIN_PATH",
        .shell => null, // literal 'shell_plugins' relative path
        .vars => "DEFAULT_VARS_PLUGIN_PATH",
        else => null,
    };
}

/// The loader `class_name` per configurable type; a plugin file must
/// define this class (ansible's `getattr(module, class_name)` /
/// `issubclass` check — approximated statically).
pub fn className(ptype: PluginType) []const u8 {
    return switch (ptype) {
        .become => "BecomeModule",
        .cache => "CacheModule",
        .callback => "CallbackModule",
        .cliconf => "Cliconf",
        .connection => "Connection",
        .httpapi => "HttpApi",
        .inventory => "InventoryModule",
        .lookup => "LookupModule",
        .netconf => "Netconf",
        .shell => "ShellModule",
        .vars => "VarsModule",
        else => "",
    };
}

/// True when the python source defines `class <ClassName>` (the loader's
/// validity gate; a missing class means the plugin is skipped).
pub fn definesClass(source: []const u8, ptype: PluginType) bool {
    const cname = className(ptype);
    if (cname.len == 0) return true;
    var rest = source;
    while (std.mem.indexOf(u8, rest, "class ")) |idx| {
        const after = rest[idx + 6 ..];
        if (std.mem.startsWith(u8, after, cname)) {
            const end = after[cname.len..];
            if (end.len == 0 or !(std.ascii.isAlphanumeric(end[0]) or end[0] == '_')) return true;
        }
        rest = after;
    }
    return false;
}

/// Tokenize-level python failure text (unterminated string literal etc):
/// ansible-config crashes on such files when named explicitly.
pub fn pythonTokenizeError(a: Allocator, source: []const u8) ?[]const u8 {
    return adoc.pydoc.scanTokenizeError(a, source);
}

pub const PluginRef = struct {
    /// `_load_name`: file basename for enumerated plugins, the full python
    /// module name (`ansible_collections.<ns>.<col>.plugins.<type>.<name>`)
    /// for explicitly named collection plugins.
    load_name: []const u8,
    /// Display name: deprecated `_x.py` files become `x (DEPRECATED)`.
    final_name: []const u8,
    path: []const u8,
};

const DirEntry = struct {
    path: []const u8,
    /// Package (ansible builtin) directories are internal; config-path
    /// directories are legacy.
    internal: bool,
};

/// Enumerate the plugins of a type like `loader.all(class_only=True)`:
/// refs in loader order (path precedence, basename-sorted, deduped).
/// Symlinked `_alias.py` files are skipped (dump skips them); deprecated
/// non-symlink `_name.py` files keep their `(DEPRECATED)` display name.
pub fn enumerate(
    a: Allocator,
    io: std.Io,
    m: *Manager,
    ptype: PluginType,
) error{OutOfMemory}![]PluginRef {
    var dirs: std.ArrayList(DirEntry) = .empty;

    // Configured plugin paths (legacy, non-internal).
    if (pluginPathSetting(ptype)) |setting_name| {
        const setting = m.getSetting(setting_name) catch null;
        if (setting) |s| {
            if (s.value == .list) appendConfigDirs(a, io, &dirs, s.value.list);
        }
    } else if (ptype == .shell) {
        // The shell loader's config is the literal relative path
        // 'shell_plugins', absolutized against the cwd.
        const p = std.fmt.allocPrint(a, "{s}/shell_plugins", .{m.opts.cwd}) catch return error.OutOfMemory;
        appendConfigDirs(a, io, &dirs, &.{.{ .string = p }});
    }

    // Package paths (internal): the plugin dir plus every subdirectory of
    // a directory containing __init__.py (os.walk, _all_directories).
    if (m.opts.ansible_home) |home| {
        const pkg_dir = adoc.fsio.join3(a, home, "plugins", ptype.dirName());
        appendPackageDirs(a, io, &dirs, pkg_dir);
    }

    var refs: std.ArrayList(PluginRef) = .empty;
    var seen: std.StringHashMap(void) = .init(a);
    for (dirs.items) |dir| {
        const entries = adoc.fsio.listDir(a, io, dir.path) orelse continue;
        var files: std.ArrayList([]const u8) = .empty;
        for (entries) |e| {
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".py")) continue;
            files.append(a, e.name) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, files.items, {}, lessThanStr);
        for (files.items) |fname| {
            const base = fname[0 .. fname.len - 3];
            // Reserved names: package markers and the cache 'base' wrapper.
            if (std.mem.eql(u8, base, "__init__")) continue;
            if (ptype == .cache and std.mem.eql(u8, base, "base")) continue;

            // Dedupe key: internal files are ansible.builtin.<name>,
            // legacy files are the plain name.
            const ref_name = if (dir.internal)
                std.fmt.allocPrint(a, "ansible.builtin.{s}", .{base}) catch return error.OutOfMemory
            else
                base;
            if (seen.contains(ref_name)) continue;
            seen.put(ref_name, {}) catch return error.OutOfMemory;

            // `_`-prefixed files: symlinked aliases are skipped entirely;
            // non-symlinks are deprecated plugins with a renamed header.
            if (base.len > 0 and base[0] == '_') {
                const path = adoc.fsio.join(a, &.{ dir.path, fname });
                if (isSymlink(io, path)) continue;
                const final = std.fmt.allocPrint(a, "{s} (DEPRECATED)", .{base[1..]}) catch return error.OutOfMemory;
                refs.append(a, .{ .load_name = base, .final_name = final, .path = path }) catch return error.OutOfMemory;
                continue;
            }
            const path = adoc.fsio.join(a, &.{ dir.path, fname });
            refs.append(a, .{ .load_name = base, .final_name = base, .path = path }) catch return error.OutOfMemory;
        }
    }
    return refs.items;
}

/// Resolve an explicitly named plugin (`ansible-config dump -t <type>
/// <name>`): collection fqcns go through the registry (redirects and
/// tombstones); plain names resolve against the enumerated (config +
/// builtin) paths, with an `ansible.builtin.<name>` last-chance fallback.
/// Returns null when the plugin cannot be found (ansible warns and skips).
pub fn resolveArg(
    a: Allocator,
    io: std.Io,
    m: *Manager,
    registry: *Registry,
    ptype: PluginType,
    arg: []const u8,
) error{ OutOfMemory, InvalidPython }!?PluginRef {
    if (std.mem.indexOfScalar(u8, arg, '.') != null) {
        // FQCN: collection loader resolution.
        const result = registry.resolve(ptype, arg) catch return null;
        const module = try pythonModuleName(a, ptype, result.fqcn);
        try checkLoadable(a, io, result.path);
        return .{ .load_name = module, .final_name = module, .path = result.path };
    }

    // Plain name: config paths and the builtin package dir, then the
    // last-chance ansible.builtin.<name> fqcn resolution.
    const refs = try enumerate(a, io, m, ptype);
    for (refs) |ref| {
        if (std.mem.eql(u8, ref.load_name, arg)) {
            try checkLoadable(a, io, ref.path);
            return ref;
        }
    }
    const fqcn = std.fmt.allocPrint(a, "ansible.builtin.{s}", .{arg}) catch return error.OutOfMemory;
    const result = registry.resolve(ptype, fqcn) catch return null;
    const module = try pythonModuleName(a, ptype, result.fqcn);
    try checkLoadable(a, io, result.path);
    return .{ .load_name = module, .final_name = module, .path = result.path };
}

/// A named plugin whose file has tokenize-level python errors makes
/// ansible-config crash (the module import raises through the CLI); match
/// that with a hard error instead of a silent skip.
fn checkLoadable(a: Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, InvalidPython }!void {
    if (adoc.fsio.readFile(a, io, path, 16 << 20)) |source| {
        if (pythonTokenizeError(a, source)) |_| return error.InvalidPython;
    }
}

/// The python module name for a collection plugin path: always
/// `ansible_collections.<ns>.<col>.plugins.<type dir>.<name>` (the
/// ansible.builtin package is aliased into ansible_collections too).
fn pythonModuleName(a: Allocator, ptype: PluginType, fqcn: []const u8) error{OutOfMemory}![]const u8 {
    const leaf = pluginLeaf(fqcn);
    const prefix = fqcn[0 .. fqcn.len - leaf.len];
    return std.fmt.allocPrint(a, "ansible_collections.{s}plugins.{s}.{s}", .{
        prefix,
        ptype.dirName(),
        leaf,
    }) catch return error.OutOfMemory;
}

fn pluginLeaf(fqcn: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, fqcn, '.')) |dot| return fqcn[dot + 1 ..];
    return fqcn;
}

// ----------------------------------------------------------------------
// _load_config_defs: DOCUMENTATION options extraction with fragments
// ----------------------------------------------------------------------

/// Extract a plugin's configuration definitions from its python source:
/// read the module DOCUMENTATION (docstring or literal), parse it as YAML,
/// resolve `extends_documentation_fragment`, and convert the `options` map
/// into Defs. Mirrors `_load_config_defs` + `add_fragments`; returns null
/// when there is no usable DOCUMENTATION or no `options` key (the plugin
/// then simply has no config entries).
pub fn extractPluginDefs(
    a: Allocator,
    scratch: Allocator,
    io: std.Io,
    registry: *Registry,
    ptype: PluginType,
    path: []const u8,
) error{OutOfMemory}!?[]Def {
    const source = adoc.fsio.readFile(scratch, io, path, 16 << 20) orelse return null;
    if (!definesClass(source, ptype)) return null;

    var doc: ?Value = null;
    const strings = adoc.pydoc.extract(a, source) catch return null;
    if (strings.documentation.literal) |lit| {
        doc = lit;
    } else if (strings.documentation.text) |text| {
        const text_copy = a.dupe(u8, text) catch return error.OutOfMemory;
        doc = adoc.yaml.parse(a, text_copy) catch return null;
    }
    const d = doc orelse return null;
    if (d == .null) return null;

    addFragments(a, scratch, io, registry, d, ptype == .module) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null, // unresolvable fragment: no config defs
    };

    const dm = d.asMap() orelse return null;
    const options = dm.get("options") orelse return null;
    const om = options.asMap() orelse return null;

    var defs: std.ArrayList(Def) = .empty;
    for (om.entries.items) |entry| {
        const def = defs_mod.defFromMap(a, entry.key, entry.value) catch return error.OutOfMemory;
        try defs.append(a, def);
    }
    return try defs.toOwnedSlice(a);
}

/// `ansible.utils.plugin_docs.add_fragments` (adapted from zig-adoc's
/// docs.zig): notes/seealso append, options/attributes deep-merge with the
/// document winning, then the remaining fragment keys merge in.
pub const FragmentError = error{
    UnknownFragment,
    MissingOptionsOrAttributes,
    MergeTypeMismatch,
    OutOfMemory,
};

pub fn addFragments(
    a: Allocator,
    scratch: Allocator,
    io: std.Io,
    registry: *Registry,
    doc: Value,
    is_module: bool,
) FragmentError!void {
    _ = is_module;
    const dm = doc.asMap() orelse return;
    const edf = dm.get("extends_documentation_fragment") orelse return;
    dm.remove("extends_documentation_fragment");

    var slugs: std.ArrayList([]const u8) = .empty;
    switch (edf) {
        .string => |s| {
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |part| {
                try slugs.append(a, std.mem.trim(u8, part, " \t"));
            }
        },
        .list => |items| {
            for (items) |item| {
                if (item.str()) |s| try slugs.append(a, s);
            }
        },
        .null => return,
        else => return,
    }

    for (slugs.items) |slug| {
        const frag_info = registry.findFragment(slug) orelse return error.UnknownFragment;

        // Fragments keep their YAML in class attributes of ModuleDocFragment;
        // `name.VAR` references pick a specific attribute (uppercased).
        var fragment: ?Value = null;
        var have_attr = false;
        if (adoc.fsio.readFile(scratch, io, frag_info.path, 8 << 20)) |source| {
            var attrs = adoc.pydoc.extractClassStringAttrs(a, source, "ModuleDocFragment") catch return error.OutOfMemory;
            if (attrs.get(frag_info.var_name)) |text| {
                have_attr = true;
                const text_copy = a.dupe(u8, text) catch return error.OutOfMemory;
                fragment = adoc.yaml.parse(a, text_copy) catch return error.UnknownFragment;
            }
        }
        if (!have_attr and !std.mem.eql(u8, frag_info.var_name, "DOCUMENTATION")) {
            return error.UnknownFragment;
        }
        const frag = fragment orelse try Value.newMap(a);
        const fm = frag.asMap() orelse return error.MissingOptionsOrAttributes;

        // notes / seealso are appended, not merged.
        if (fm.get("notes")) |notes| {
            fm.remove("notes");
            if (notes != .null and !(notes == .list and notes.list.len == 0)) {
                const existing = dm.get("notes") orelse Value{ .list = &.{} };
                var merged: std.ArrayList(Value) = .empty;
                if (existing == .list) try merged.appendSlice(a, existing.list);
                if (notes == .list) try merged.appendSlice(a, notes.list);
                try dm.put(a, "notes", Value{ .list = merged.items });
            }
        }
        if (fm.get("seealso")) |seealso| {
            fm.remove("seealso");
            if (seealso != .null and !(seealso == .list and seealso.list.len == 0)) {
                const existing = dm.get("seealso") orelse Value{ .list = &.{} };
                var merged: std.ArrayList(Value) = .empty;
                if (existing == .list) try merged.appendSlice(a, existing.list);
                if (seealso == .list) try merged.appendSlice(a, seealso.list);
                try dm.put(a, "seealso", Value{ .list = merged.items });
            }
        }

        if (fm.get("options") == null and fm.get("attributes") == null) {
            return error.MissingOptionsOrAttributes;
        }

        for ([_][]const u8{ "options", "attributes" }) |doc_key| {
            if (fm.get(doc_key)) |frag_part| {
                fm.remove(doc_key);
                if (dm.get(doc_key)) |doc_part| {
                    mergeFragment(a, doc_part.asMap() orelse return error.MergeTypeMismatch, frag_part) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.MergeTypeMismatch,
                    };
                } else {
                    try dm.put(a, doc_key, frag_part);
                }
            }
        }

        mergeFragment(a, dm, frag) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MergeTypeMismatch,
        };
    }
}

/// merge_fragment(target, source): nested maps merge with target winning,
/// lists union+sort, scalars collide (error).
fn mergeFragment(a: Allocator, target: *adoc.value.Map, source: Value) !void {
    const sm = source.asMap() orelse return error.TypeMismatch;
    for (sm.entries.items) |e| {
        if (target.get(e.key)) |tval| {
            if (tval.asMap() != null) {
                // value.update(target[key]): nested target entries win.
                const sv = e.value;
                const svm = sv.asMap() orelse return error.TypeMismatch;
                const tm = tval.asMap().?;
                for (tm.entries.items) |te| {
                    try svm.put(a, te.key, te.value);
                }
                try target.put(a, e.key, sv);
            } else if (tval == .list) {
                const sv = e.value;
                if (sv != .list) return error.TypeMismatch;
                const merged = try sortedUnion(a, sv.list, tval.list);
                try target.put(a, e.key, merged);
            } else {
                return error.TypeMismatch;
            }
        } else {
            try target.put(a, e.key, e.value);
        }
    }
}

/// sorted(frozenset(a + b)) with python string ordering.
fn sortedUnion(a: Allocator, xs: []const Value, ys: []const Value) !Value {
    var out: std.ArrayList(Value) = .empty;
    outer: for (xs) |x| {
        const xs_ = x.str() orelse continue;
        for (out.items) |seen| {
            if (std.mem.eql(u8, seen.str() orelse "", xs_)) continue :outer;
        }
        try out.append(a, x);
    }
    outer2: for (ys) |y| {
        const ys_ = y.str() orelse continue;
        for (out.items) |seen| {
            if (std.mem.eql(u8, seen.str() orelse "", ys_)) continue :outer2;
        }
        try out.append(a, y);
    }
    std.sort.insertion(Value, out.items, {}, struct {
        fn lt(_: void, x: Value, y: Value) bool {
            return std.mem.order(u8, x.str() orelse "", y.str() orelse "") == .lt;
        }
    }.lt);
    return Value{ .list = out.items };
}

// ----------------------------------------------------------------------

/// Config paths: one level of subdirectories is searched (glob path/* and
/// path/*/*), then the path itself.
fn appendConfigDirs(a: Allocator, io: std.Io, dirs: *std.ArrayList(DirEntry), paths: []const Value) void {
    for (paths) |pv| {
        const p = pv.str() orelse continue;
        var subs: std.ArrayList([]const u8) = .empty;
        const level1 = adoc.fsio.listDir(a, io, p) orelse &.{};
        for (level1) |e| {
            if (e.kind != .directory) continue;
            if (e.name.len > 0 and e.name[0] == '.') continue;
            const full = adoc.fsio.join(a, &.{ p, e.name });
            subs.append(a, full) catch continue;
            const level2 = adoc.fsio.listDir(a, io, full) orelse continue;
            for (level2) |e2| {
                if (e2.kind != .directory) continue;
                if (e2.name.len > 0 and e2.name[0] == '.') continue;
                subs.append(a, adoc.fsio.join(a, &.{ full, e2.name })) catch continue;
            }
        }
        for (subs.items) |s| {
            if (!containsPath(dirs.items, s)) dirs.append(a, .{ .path = s, .internal = false }) catch {};
        }
        if (!containsPath(dirs.items, p)) dirs.append(a, .{ .path = a.dupe(u8, p) catch p, .internal = false }) catch {};
    }
}

/// `_all_directories`: the directory itself plus, recursively, every
/// subdirectory whose parent contains __init__.py.
fn appendPackageDirs(a: Allocator, io: std.Io, dirs: *std.ArrayList(DirEntry), root: []const u8) void {
    if (!adoc.fsio.isDir(io, root)) return;
    dirs.append(a, .{ .path = a.dupe(u8, root) catch root, .internal = true }) catch {};
    walkPackageDirs(a, io, dirs, root);
}

fn walkPackageDirs(a: Allocator, io: std.Io, dirs: *std.ArrayList(DirEntry), dir: []const u8) void {
    const entries = adoc.fsio.listDir(a, io, dir) orelse return;
    var has_init = false;
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, "__init__.py")) has_init = true;
    }
    if (!has_init) return;
    var subdirs: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        if (e.kind == .directory) subdirs.append(a, e.name) catch continue;
    }
    std.mem.sort([]const u8, subdirs.items, {}, lessThanStr);
    for (subdirs.items) |name| {
        const full = adoc.fsio.join(a, &.{ dir, name });
        dirs.append(a, .{ .path = full, .internal = true }) catch {};
        walkPackageDirs(a, io, dirs, full);
    }
}

fn isSymlink(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind == .sym_link) return true;
    // Windows without symlink support (core.symlinks=false) checks git
    // symlinks out as tiny regular files holding the target path; treat
    // that materialization as a symlink too so alias fixtures stay
    // aliases on every platform.
    return isGitMaterializedSymlink(io, path);
}

/// A regular file whose whole content is a single relative `.py` target
/// that exists next to it — exactly what git writes for a symlink when
/// it cannot create one.
fn isGitMaterializedSymlink(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file or st.size > 260) return false;
    const a = std.heap.page_allocator;
    const content = adoc.fsio.readFile(a, io, path, st.size) orelse return false;
    defer a.free(content);
    if (std.mem.indexOfScalar(u8, content, '\n') != null) return false;
    if (!std.mem.endsWith(u8, content, ".py")) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fs.path.dirname(path) orelse ".";
    const joined = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, content }) catch return false;
    const target_st = std.Io.Dir.cwd().statFile(io, joined, .{}) catch return false;
    return target_st.kind == .file;
}

fn containsPath(dirs: []const DirEntry, p: []const u8) bool {
    for (dirs) |d| {
        if (std.mem.eql(u8, d.path, p)) return true;
    }
    return false;
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}
