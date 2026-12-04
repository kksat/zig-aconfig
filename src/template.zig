//! Default-value templating: the `{{ ... }}` expressions in base.yml
//! defaults, rendered by jinja2's `NativeEnvironment` against the
//! `ansible.constants` attributes.
//!
//! The pinned ansible-core line only uses a small expression subset:
//! identifiers (constants), string literals, list literals, `~` (string
//! concatenation) and `+` (list/string concatenation), with parentheses.
//! Rendering failures keep the original string, exactly like ansible's
//! `template_default` (which swallows exceptions).

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("adoc").value;
const Value = value_mod.Value;
const pystr = @import("pystr.zig");

pub const Error = error{ OutOfMemory, Unsupported };

const Token = union(enum) {
    ident: []const u8,
    string: []const u8,
    lbracket,
    rbracket,
    lparen,
    rparen,
    comma,
    plus,
    tilde,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *Lexer) Error!?Token {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t')) self.pos += 1;
        if (self.pos >= self.src.len) return null;
        const c = self.src[self.pos];
        switch (c) {
            '[' => {
                self.pos += 1;
                return .lbracket;
            },
            ']' => {
                self.pos += 1;
                return .rbracket;
            },
            '(' => {
                self.pos += 1;
                return .lparen;
            },
            ')' => {
                self.pos += 1;
                return .rparen;
            },
            ',' => {
                self.pos += 1;
                return .comma;
            },
            '+' => {
                self.pos += 1;
                return .plus;
            },
            '~' => {
                self.pos += 1;
                return .tilde;
            },
            '"', '\'' => {
                const quote = c;
                self.pos += 1;
                const start = self.pos;
                while (self.pos < self.src.len and self.src[self.pos] != quote) {
                    if (self.src[self.pos] == '\\') {
                        if (self.pos + 1 < self.src.len) self.pos += 1;
                    }
                    self.pos += 1;
                }
                if (self.pos >= self.src.len) return error.Unsupported;
                const raw = self.src[start..self.pos];
                self.pos += 1;
                return .{ .string = raw };
            },
            else => {
                if (!std.ascii.isAlphabetic(c) and c != '_') return error.Unsupported;
                const start = self.pos;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (!std.ascii.isAlphanumeric(ch) and ch != '_') break;
                    self.pos += 1;
                }
                return .{ .ident = self.src[start..self.pos] };
            },
        }
    }

    fn peek(self: *Lexer) Error!?Token {
        const saved = self.pos;
        const t = try self.next();
        self.pos = saved;
        return t;
    }
};

const Parser = struct {
    lex: Lexer,
    a: Allocator,
    variables: *const value_mod.Map,

    fn primary(self: *Parser) Error!Value {
        const tok = (try self.lex.next()) orelse return error.Unsupported;
        switch (tok) {
            .ident => |name| {
                const v = self.variables.get(name) orelse return error.Unsupported;
                return v;
            },
            .string => |raw| return .{ .string = try unescape(self.a, raw) },
            .lparen => {
                const v = try self.expr();
                const close = (try self.lex.next()) orelse return error.Unsupported;
                if (close != .rparen) return error.Unsupported;
                return v;
            },
            .lbracket => {
                var items: std.ArrayList(Value) = .empty;
                if ((try self.lex.peek()) != null and (try self.lex.peek()).? == .rbracket) {
                    _ = try self.lex.next();
                    return .{ .list = try self.a.alloc(Value, 0) };
                }
                while (true) {
                    const v = try self.expr();
                    try items.append(self.a, v);
                    const sep = (try self.lex.next()) orelse return error.Unsupported;
                    if (sep == .comma) continue;
                    if (sep == .rbracket) break;
                    return error.Unsupported;
                }
                return .{ .list = try items.toOwnedSlice(self.a) };
            },
            else => return error.Unsupported,
        }
    }

    fn expr(self: *Parser) Error!Value {
        var left = try self.primary();
        while (true) {
            const op = (try self.lex.peek()) orelse return left;
            switch (op) {
                .plus => {
                    _ = try self.lex.next();
                    const right = try self.primary();
                    left = try self.concatPlus(left, right);
                },
                .tilde => {
                    _ = try self.lex.next();
                    const right = try self.primary();
                    left = try self.concatStr(left, right);
                },
                else => return left,
            }
        }
    }

    fn concatPlus(self: *Parser, left: Value, right: Value) Error!Value {
        if (left == .list and right == .list) {
            var out = try self.a.alloc(Value, left.list.len + right.list.len);
            @memcpy(out[0..left.list.len], left.list);
            @memcpy(out[left.list.len..], right.list);
            return .{ .list = out };
        }
        if (left == .string and right == .string) {
            return .{ .string = try std.fmt.allocPrint(self.a, "{s}{s}", .{ left.string, right.string }) };
        }
        // tuple + list and other mismatches are TypeErrors in Python: the
        // template fails and the raw default string survives.
        return error.Unsupported;
    }

    fn concatStr(self: *Parser, left: Value, right: Value) Error!Value {
        var lbuf: std.Io.Writer.Allocating = .init(self.a);
        var rbuf: std.Io.Writer.Allocating = .init(self.a);
        pystr.writeStr(&lbuf.writer, left) catch return error.OutOfMemory;
        pystr.writeStr(&rbuf.writer, right) catch return error.OutOfMemory;
        return .{ .string = try std.fmt.allocPrint(self.a, "{s}{s}", .{ lbuf.written(), rbuf.written() }) };
    }
};

fn unescape(a: Allocator, raw: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            try out.append(a, raw[i]);
        } else {
            try out.append(a, raw[i]);
        }
    }
    return out.items;
}

/// If `value` is a whole-string `{{ expr }}` template, render it against
/// `variables`; on any failure return `null` (caller keeps the raw string),
/// mirroring ansible's exception swallowing.
pub fn templateDefault(
    a: Allocator,
    value: Value,
    variables: *const value_mod.Map,
) Error!?Value {
    const s = value.str() orelse return null;
    const trimmed = std.mem.trim(u8, s, " \t");
    if (trimmed.len < 4 or !std.mem.startsWith(u8, trimmed, "{{") or !std.mem.endsWith(u8, trimmed, "}}")) return null;
    const expr_src = trimmed[2 .. trimmed.len - 2];
    if (expr_src.len == 0) return null;

    var parser = Parser{
        .lex = .{ .src = expr_src },
        .a = a,
        .variables = variables,
    };
    const result = parser.expr() catch return null;
    // Trailing garbage after the expression is a parse error in jinja.
    if ((try parser.lex.peek()) != null) return null;
    return result;
}

const testing = std.testing;

fn varMap(a: Allocator, pairs: []const [2]Value) !Value {
    const v = try Value.newMap(a);
    const m = v.asMap().?;
    for (pairs) |kv| try m.put(a, kv[0].string, kv[1]);
    return v;
}

test "template default expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const home: Value = .{ .string = "/home/u/.ansible" };
    const reject: Value = .{ .list = &.{ .{ .string = ".pyc" }, .{ .string = "~" } } };
    const vars_v = try varMap(a, &.{ .{ .{ .string = "ANSIBLE_HOME" }, home }, .{ .{ .string = "REJECT_EXTS" }, reject } });
    const vars = vars_v.asMap().?;

    // {{ ANSIBLE_HOME ~ "/collections:/usr/share/ansible/collections" }}
    const t1 = try templateDefault(a, .{ .string = "{{ ANSIBLE_HOME ~ \"/collections:/usr/share/ansible/collections\" }}" }, vars);
    try testing.expectEqualStrings("/home/u/.ansible/collections:/usr/share/ansible/collections", t1.?.string);

    // {{ REJECT_EXTS + ['.orig', '.cfg', '.retry'] }}
    const t2 = try templateDefault(a, .{ .string = "{{ REJECT_EXTS + ['.orig', '.cfg', '.retry'] }}" }, vars);
    try testing.expectEqual(@as(usize, 5), t2.?.list.len);
    try testing.expectEqualStrings(".orig", t2.?.list[2].string);

    // no spaces: {{ANSIBLE_HOME}}
    const t3 = try templateDefault(a, .{ .string = "{{ANSIBLE_HOME}}" }, vars);
    try testing.expectEqualStrings("/home/u/.ansible", t3.?.string);

    // parentheses and empty list
    const t4 = try templateDefault(a, .{ .string = "{{ (REJECT_EXTS + []) }}" }, vars);
    try testing.expectEqual(@as(usize, 2), t4.?.list.len);

    // unknown identifier: failure -> null (raw string kept)
    try testing.expect((try templateDefault(a, .{ .string = "{{ NOPE }}" }, vars)) == null);
    // not a template
    try testing.expect((try templateDefault(a, .{ .string = "plain" }, vars)) == null);
    // leading/trailing spaces around the braces
    const t5 = try templateDefault(a, .{ .string = " {{ ANSIBLE_HOME }} " }, vars);
    try testing.expectEqualStrings("/home/u/.ansible", t5.?.string);
}
