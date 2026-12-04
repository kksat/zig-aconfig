//! Python `str()` / `repr()` rendering of config values.
//!
//! `ansible-config dump` (display format) prints `"%s(%s) = %s" % (name,
//! origin, value)`: scalars via `str()`, containers (lists, dicts) render
//! as their Python `repr()` — single-quoted strings with Python escapes,
//! floats via `repr()`.

const std = @import("std");
const value_mod = @import("adoc").value;
const Value = value_mod.Value;

/// Render like Python `str(value)` (which equals `repr()` for containers).
pub fn writeStr(w: *std.Io.Writer, v: Value) std.Io.Writer.Error!void {
    switch (v) {
        .null => try w.writeAll("None"),
        .bool => |b| try w.writeAll(if (b) "True" else "False"),
        .int => |i| try w.print("{d}", .{i}),
        .float => |f| try value_mod.writeFloat(w, f),
        .string => |s| try w.writeAll(s),
        .list => |items| {
            try w.writeAll("[");
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeRepr(w, item);
            }
            try w.writeAll("]");
        },
        .map => |m| {
            try w.writeAll("{");
            for (m.entries.items, 0..) |e, i| {
                if (i > 0) try w.writeAll(", ");
                try writeRepr(w, .{ .string = e.key });
                try w.writeAll(": ");
                try writeRepr(w, e.value);
            }
            try w.writeAll("}");
        },
        .timestamp => |s| try w.writeAll(s),
    }
}

/// Render like Python `repr(value)`.
pub fn writeRepr(w: *std.Io.Writer, v: Value) std.Io.Writer.Error!void {
    switch (v) {
        .string => |s| try writeReprString(w, s),
        else => try writeStr(w, v),
    }
}

/// Python string repr: single quotes by default, double quotes when the
/// string contains `'` but no `"`; backslash escapes for the usual control
/// characters, `\xHH` for other non-printable ASCII.
pub fn writeReprString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    const has_single = std.mem.indexOfScalar(u8, s, '\'') != null;
    const has_double = std.mem.indexOfScalar(u8, s, '"') != null;
    const quote: u8 = if (has_single and !has_double) '"' else '\'';

    try w.writeByte(quote);
    for (s) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c == quote) {
                    try w.writeByte('\\');
                    try w.writeByte(c);
                } else if (c < 0x20 or c == 0x7f) {
                    try w.print("\\x{x:0>2}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte(quote);
}

const testing = std.testing;

test "str and repr" {
    var buf: [256]u8 = undefined;
    {
        var w: std.Io.Writer = .fixed(&buf);
        try writeStr(&w, .{ .list = &.{ .{ .string = "a" }, .{ .string = "b'c" }, .{ .int = 2 }, .{ .bool = true }, .null } });
        try testing.expectEqualStrings("['a', \"b'c\", 2, True, None]", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try writeStr(&w, .{ .float = 1.5 });
        try testing.expectEqualStrings("1.5", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try writeReprString(&w, "line1\nline2");
        try testing.expectEqualStrings("'line1\\nline2'", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try writeReprString(&w, "it's");
        try testing.expectEqualStrings("\"it's\"", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try writeReprString(&w, "both ' and \" quotes");
        try testing.expectEqualStrings("'both \\' and \" quotes'", w.buffered());
    }
}
