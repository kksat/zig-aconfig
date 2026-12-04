//! A `configparser.ConfigParser(inline_comment_prefixes=(';',))` subset.
//!
//! ansible's config manager reads ini config files with Python's
//! configparser using these semantics:
//! - a line whose stripped form starts with `#` or `;` is a comment;
//! - `;` starts an inline comment when preceded by whitespace (inside the
//!   line, quotes do not protect it);
//! - keys are lowercased (optionxform), section names are case sensitive;
//! - `[DEFAULT]` is a special section whose values back every other
//!   section's lookups;
//! - a stripped line matching `name (=|:) value` is an option even when
//!   indented; an indented line without a delimiter continues the previous
//!   option's value (parts joined with `\n`, each stripped);
//! - duplicate sections/options are errors (the whole file is rejected);
//! - option names may contain spaces but not `=`, `:` or leading space.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, InvalidConfig };

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

pub const Section = struct {
    name: []const u8,
    entries: std.ArrayList(Entry) = .empty,

    fn get(self: *const Section, key: []const u8) ?[]const u8 {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    fn put(self: *Section, a: Allocator, key: []const u8, value: []const u8) Error!void {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key, key)) {
                // Duplicate option: configparser raises DuplicateOptionError.
                return error.InvalidConfig;
            }
        }
        try self.entries.append(a, .{ .key = key, .value = value });
    }
};

pub const IniFile = struct {
    sections: std.ArrayList(Section) = .empty,

    /// `configparser.get(section, key, raw=True)`: the section's value, or
    /// the DEFAULT section's value when missing from the section. The key
    /// is lowercased like optionxform does.
    pub fn get(self: *const IniFile, a: Allocator, section: []const u8, key: []const u8) ?[]const u8 {
        const lower = std.ascii.allocLowerString(a, key) catch return null;
        for (self.sections.items) |*s| {
            if (std.mem.eql(u8, s.name, section)) {
                if (s.get(lower)) |v| return v;
                break;
            }
        }
        for (self.sections.items) |*s| {
            if (std.mem.eql(u8, s.name, "DEFAULT")) return s.get(lower);
        }
        return null;
    }

    fn sectionPtr(self: *IniFile, name: []const u8) ?*Section {
        for (self.sections.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }
};

/// Parse ini text. Parse errors (bad section headers, options outside a
/// section, duplicates) are `error.InvalidConfig`.
pub fn parse(a: Allocator, text: []const u8) Error!IniFile {
    var file: IniFile = .{};
    var cur_section: ?*Section = null;
    var cur_entry: ?*Entry = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        // Drop the carriage return of CRLF files.
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0) continue;

        // Full-line comment: the stripped line starts with a comment prefix.
        const stripped_nl = std.mem.trim(u8, line, " \t");
        if (stripped_nl.len == 0) continue;
        if (stripped_nl[0] == '#' or stripped_nl[0] == ';') continue;

        // Value with the inline `;` comment cut (prefix must be preceded by
        // whitespace); then stripped, like configparser does.
        const no_comment = cutInlineComment(line);
        const value = std.mem.trim(u8, no_comment, " \t");
        if (value.len == 0) continue;

        const indented = line[0] == ' ' or line[0] == '\t';

        if (value[0] == '[') {
            if (value[value.len - 1] != ']') return error.InvalidConfig;
            const name = value[1 .. value.len - 1];
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '[') != null) return error.InvalidConfig;
            if (file.sectionPtr(name) != null) return error.InvalidConfig;
            try file.sections.append(a, .{ .name = try a.dupe(u8, name) });
            cur_section = &file.sections.items[file.sections.items.len - 1];
            cur_entry = null;
            continue;
        }

        if (cur_section == null) return error.InvalidConfig;

        // Option line? First '=' or ':' after a non-empty name.
        if (findFirstDelimiter(value)) |sep| {
            const raw_name = value[0..sep];
            // The regex `[^:=\s][^:=]*` disallows delimiters and leading
            // whitespace in names; trailing whitespace is consumed by \s*.
            const name = rstripSp(raw_name);
            if (name.len == 0) {
                if (indented and cur_entry != null) {
                    try appendContinuation(a, cur_entry.?, value);
                    continue;
                }
                return error.InvalidConfig;
            }
            const lower = try std.ascii.allocLowerString(a, name);
            var val = value[sep + 1 ..];
            val = std.mem.trim(u8, val, " \t");
            const sec = cur_section.?;
            const val_copy = try a.dupe(u8, val);
            try sec.put(a, lower, val_copy);
            for (sec.entries.items) |*e| {
                if (std.mem.eql(u8, e.key, lower)) {
                    cur_entry = e;
                    break;
                }
            }
            continue;
        }

        // No delimiter: continuation when indented (and a previous option
        // in this section), otherwise a parsing error.
        if (indented and cur_entry != null) {
            try appendContinuation(a, cur_entry.?, value);
            continue;
        }
        return error.InvalidConfig;
    }
    return file;
}

fn appendContinuation(a: Allocator, entry: *Entry, part: []const u8) Error!void {
    const joined = try std.fmt.allocPrint(a, "{s}\n{s}", .{ entry.value, part });
    entry.value = joined;
}

fn rstripSp(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and (s[end - 1] == ' ' or s[end - 1] == '\t')) end -= 1;
    return s[0..end];
}

fn findFirstDelimiter(value: []const u8) ?usize {
    for (value, 0..) |c, i| {
        if (c == '=' or c == ':') return i;
    }
    return null;
}

/// Cut an inline `;` comment: the prefix must be preceded by whitespace.
fn cutInlineComment(line: []const u8) []const u8 {
    var i: usize = 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == ';' and (line[i - 1] == ' ' or line[i - 1] == '\t')) {
            return line[0..i];
        }
    }
    return line;
}

const testing = std.testing;

test "parse basics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const txt =
        \\# full line comment
        \\[defaults]
        \\key = value
        \\colon_key: v2
        \\inline = keep this ; drop this
        \\semi = a;b
        \\empty =
        \\    continued line
        \\; comment line
        \\[other]
        \\x = 1
        \\[DEFAULT]
        \\d = from-default
        \\[uses_default]
        \\y = 2
        \\ own = 3
        \\
    ;
    var f = try parse(a, txt);
    try testing.expectEqualStrings("value", f.get(a, "defaults", "key").?);
    try testing.expectEqualStrings("v2", f.get(a, "defaults", "colon_key").?);
    try testing.expectEqualStrings("keep this", f.get(a, "defaults", "inline").?);
    try testing.expectEqualStrings("a;b", f.get(a, "defaults", "semi").?);
    // empty value with a continuation line: joined with a newline
    try testing.expectEqualStrings("\ncontinued line", f.get(a, "defaults", "empty").?);
    try testing.expectEqualStrings("from-default", f.get(a, "uses_default", "d").?);
    try testing.expectEqualStrings("1", f.get(a, "other", "x").?);
    // indented option lines are options, not continuations
    try testing.expectEqualStrings("3", f.get(a, "uses_default", "own").?);
}

test "default section fallback and case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try parse(a, "[DEFAULT]\nshared = yes\n[s]\nK = Up\n own = 1\n");
    try testing.expectEqualStrings("yes", f.get(a, "s", "shared").?);
    try testing.expectEqualStrings("Up", f.get(a, "s", "k").?);
    try testing.expectEqualStrings("1", f.get(a, "s", "own").?);
    try testing.expect(f.get(a, "s", "missing") == null);
}

test "invalid inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidConfig, parse(a, "[a]\nk=1\n[a]\nj=2\n"));
    try testing.expectError(error.InvalidConfig, parse(a, "[a]\nk=1\nk=2\n"));
    try testing.expectError(error.InvalidConfig, parse(a, "k=1\n"));
    try testing.expectError(error.InvalidConfig, parse(a, "[a]\nno_delimiter\n"));
    try testing.expectError(error.InvalidConfig, parse(a, "[unclosed\nk=1\n"));
}
