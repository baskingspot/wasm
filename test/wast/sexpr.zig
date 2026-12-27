//! S-expression parser for WAST files.
//!
//! The grammar is the textual surface of WebAssembly test scripts:
//!
//! - lists: `( ... )`
//! - atoms: a run of bytes that are not whitespace, parentheses, or `"`;
//!   an atom also ends before a `;;` line-comment marker, so `module;;x` is
//!   the atom `module` followed by a comment; atoms borrow their slice of the
//!   source
//! - strings: `"..."` with WAT escapes, decoded into freshly allocated UTF-8
//!   bytes
//! - line comments: `;;` through the end of the line
//! - block comments: `(; ... ;)`, arbitrarily nested
//! - whitespace: space, tab, newline, carriage return
//!
//! Lists may nest at most `max_depth` levels deep; deeper input fails with
//! `error.NestingTooDeep` instead of recursing until the stack overflows.
//!
//! Every node records the byte range `[start, end)` it spans in the source.
//! Nodes are stored in post-order: a list node appears after all of its
//! descendants, and `Node.kind.list` holds the child indices in source order.
//! All allocations go through the allocator passed to `parse`; callers that
//! pass an arena allocator can let `Tree.deinit` be a no-op (arena `free` is a
//! no-op), while a general-purpose allocator sees every allocation released.

const std = @import("std");

pub const Node = struct {
    kind: union(enum) {
        /// Indices into `Tree.nodes`, in source order.
        list: []const u32,
        /// Slice of the original source. Borrowed, never owned.
        atom: []const u8,
        /// Decoded bytes. Owned by the tree.
        string: []const u8,
    },
    /// Byte offset of the first byte of the node in the source.
    start: u32,
    /// Byte offset one past the last byte of the node in the source.
    end: u32,
};

pub const Error = error{
    UnexpectedEnd,
    UnexpectedParen,
    UnterminatedString,
    UnterminatedComment,
    InvalidEscape,
    InvalidUtf8,
    NestingTooDeep,
    OutOfMemory,
};

/// Maximum number of nested lists the recursive-descent parser accepts.
pub const max_depth: u32 = 1024;

pub const Tree = struct {
    nodes: []const Node,
    roots: []const u32,
    allocator: std.mem.Allocator,

    /// Releases every allocation owned by the tree. Safe to call on an
    /// allocator whose `free` is a no-op (such as an arena).
    pub fn deinit(self: *Tree) void {
        const gpa = self.allocator;
        freeNodes(gpa, self.nodes);
        gpa.free(self.nodes);
        gpa.free(self.roots);
        self.* = undefined;
    }

    /// Returns the node at index `i`.
    pub fn node(self: *const Tree, i: u32) Node {
        return self.nodes[i];
    }

    /// Returns the leading atom of node `i`: for a list, the atom of its first
    /// child; for an atom, the atom itself. Returns null for strings and for
    /// lists whose first child is missing or is not an atom.
    pub fn head(self: *const Tree, i: u32) ?[]const u8 {
        switch (self.nodes[i].kind) {
            .atom => |a| return a,
            .list => |children| {
                if (children.len == 0) return null;
                return switch (self.nodes[children[0]].kind) {
                    .atom => |a| a,
                    else => null,
                };
            },
            .string => return null,
        }
    }
};

/// Parses `source` into a tree of s-expression nodes.
///
/// Atoms borrow `source`, which must outlive the returned tree. Strings are
/// copied. Decoded strings are not validated as UTF-8: `\xx` escapes may
/// produce arbitrary bytes, and raw source bytes pass through unchanged.
/// `source.len` must fit in a `u32` so byte offsets can be recorded.
pub fn parse(gpa: std.mem.Allocator, source: []const u8) Error!Tree {
    var p: Parser = .{ .gpa = gpa, .source = source };
    errdefer {
        freeNodes(gpa, p.nodes.items);
        p.nodes.deinit(gpa);
        p.roots.deinit(gpa);
    }

    while (true) {
        try p.skipTrivia();
        if (p.pos >= source.len) break;
        const idx = try p.parseExpr();
        try p.roots.append(gpa, idx);
    }

    const nodes = try p.nodes.toOwnedSlice(gpa);
    errdefer {
        freeNodes(gpa, nodes);
        gpa.free(nodes);
    }
    const roots = try p.roots.toOwnedSlice(gpa);
    return .{ .nodes = nodes, .roots = roots, .allocator = gpa };
}

fn freeNodes(gpa: std.mem.Allocator, nodes: []const Node) void {
    for (nodes) |n| switch (n.kind) {
        .list => |children| gpa.free(children),
        .atom => {},
        .string => |s| gpa.free(s),
    };
}

const Parser = struct {
    gpa: std.mem.Allocator,
    source: []const u8,
    pos: usize = 0,
    /// Number of lists currently open; bounds the parseList/parseExpr
    /// recursion.
    depth: u32 = 0,
    nodes: std.ArrayList(Node) = .empty,
    roots: std.ArrayList(u32) = .empty,

    fn pushNode(p: *Parser, node: Node) Error!u32 {
        const idx: u32 = @intCast(p.nodes.items.len);
        try p.nodes.append(p.gpa, node);
        return idx;
    }

    fn skipTrivia(p: *Parser) Error!void {
        while (p.pos < p.source.len) {
            const c = p.source[p.pos];
            if (isWhitespace(c)) {
                p.pos += 1;
            } else if (c == ';' and p.pos + 1 < p.source.len and p.source[p.pos + 1] == ';') {
                // Line comment: runs through the end of the line.
                p.pos += 2;
                while (p.pos < p.source.len and p.source[p.pos] != '\n') p.pos += 1;
            } else if (c == '(' and p.pos + 1 < p.source.len and p.source[p.pos + 1] == ';') {
                try p.skipBlockComment();
            } else {
                break;
            }
        }
    }

    fn skipBlockComment(p: *Parser) Error!void {
        p.pos += 2; // consume "(;"
        var depth: usize = 1;
        while (depth > 0) {
            if (p.pos + 1 >= p.source.len) return error.UnterminatedComment;
            if (p.source[p.pos] == '(' and p.source[p.pos + 1] == ';') {
                depth += 1;
                p.pos += 2;
            } else if (p.source[p.pos] == ';' and p.source[p.pos + 1] == ')') {
                depth -= 1;
                p.pos += 2;
            } else {
                p.pos += 1;
            }
        }
    }

    fn parseExpr(p: *Parser) Error!u32 {
        const c = p.source[p.pos];
        switch (c) {
            '(' => return p.parseList(),
            ')' => return error.UnexpectedParen,
            '"' => return p.parseString(),
            else => return p.parseAtom(),
        }
    }

    fn parseList(p: *Parser) Error!u32 {
        if (p.depth >= max_depth) return error.NestingTooDeep;
        p.depth += 1;
        defer p.depth -= 1;
        const start = p.pos;
        p.pos += 1; // consume "("
        var children: std.ArrayList(u32) = .empty;
        defer children.deinit(p.gpa);
        while (true) {
            try p.skipTrivia();
            if (p.pos >= p.source.len) return error.UnexpectedEnd;
            if (p.source[p.pos] == ')') {
                p.pos += 1;
                break;
            }
            const child = try p.parseExpr();
            try children.append(p.gpa, child);
        }
        const list = try children.toOwnedSlice(p.gpa);
        errdefer p.gpa.free(list);
        return p.pushNode(.{
            .kind = .{ .list = list },
            .start = @intCast(start),
            .end = @intCast(p.pos),
        });
    }

    fn parseAtom(p: *Parser) Error!u32 {
        const start = p.pos;
        while (p.pos < p.source.len and isAtomChar(p.source[p.pos])) {
            // A line comment may start in the middle of an atom-shaped run:
            // `module;;comment` is `module` followed by a comment.
            if (p.source[p.pos] == ';' and
                p.pos + 1 < p.source.len and p.source[p.pos + 1] == ';') break;
            p.pos += 1;
        }
        return p.pushNode(.{
            .kind = .{ .atom = p.source[start..p.pos] },
            .start = @intCast(start),
            .end = @intCast(p.pos),
        });
    }

    fn parseString(p: *Parser) Error!u32 {
        const start = p.pos;
        p.pos += 1; // consume opening quote
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(p.gpa);
        while (true) {
            if (p.pos >= p.source.len) return error.UnterminatedString;
            const c = p.source[p.pos];
            if (c == '"') {
                p.pos += 1;
                break;
            }
            if (c == '\\') {
                try p.parseEscape(&buf);
            } else {
                try buf.append(p.gpa, c);
                p.pos += 1;
            }
        }
        const s = try buf.toOwnedSlice(p.gpa);
        errdefer p.gpa.free(s);
        return p.pushNode(.{
            .kind = .{ .string = s },
            .start = @intCast(start),
            .end = @intCast(p.pos),
        });
    }

    fn parseEscape(p: *Parser, buf: *std.ArrayList(u8)) Error!void {
        // p.source[p.pos] == '\\'
        p.pos += 1;
        if (p.pos >= p.source.len) return error.UnterminatedString;
        const c = p.source[p.pos];
        switch (c) {
            '\\' => try p.appendByte(buf, '\\'),
            '"' => try p.appendByte(buf, '"'),
            '\'' => try p.appendByte(buf, '\''),
            'n' => try p.appendByte(buf, '\n'),
            't' => try p.appendByte(buf, '\t'),
            'r' => try p.appendByte(buf, '\r'),
            'u' => try p.parseUnicodeEscape(buf),
            else => {
                // \xx: exactly two hex digits denoting one raw byte.
                const hi = hexDigit(c) orelse return error.InvalidEscape;
                p.pos += 1;
                if (p.pos >= p.source.len) return error.UnterminatedString;
                const lo = hexDigit(p.source[p.pos]) orelse return error.InvalidEscape;
                p.pos += 1;
                try buf.append(p.gpa, (hi << 4) | lo);
            },
        }
    }

    fn appendByte(p: *Parser, buf: *std.ArrayList(u8), byte: u8) Error!void {
        try buf.append(p.gpa, byte);
        p.pos += 1;
    }

    fn parseUnicodeEscape(p: *Parser, buf: *std.ArrayList(u8)) Error!void {
        // p.source[p.pos] == 'u'
        p.pos += 1;
        if (p.pos >= p.source.len) return error.UnterminatedString;
        if (p.source[p.pos] != '{') return error.InvalidEscape;
        p.pos += 1;

        var cp: u32 = 0;
        var digits: usize = 0;
        while (true) {
            if (p.pos >= p.source.len) return error.UnterminatedString;
            const c = p.source[p.pos];
            if (c == '}') {
                p.pos += 1;
                break;
            }
            if (c == '_') {
                // WAT permits underscores between hex digits: `\u{1_F600}`.
                if (digits == 0) return error.InvalidEscape;
                if (p.pos + 1 >= p.source.len) return error.UnterminatedString;
                if (hexDigit(p.source[p.pos + 1]) == null) return error.InvalidEscape;
                p.pos += 1;
                continue;
            }
            const d = hexDigit(c) orelse return error.InvalidEscape;
            // Saturate once the value cannot possibly be a scalar value, so
            // long digit runs cannot overflow.
            if (cp <= 0x10FFFF) cp = cp * 16 + d;
            digits += 1;
            p.pos += 1;
        }
        if (digits == 0) return error.InvalidEscape;
        if (cp > 0x10FFFF) return error.InvalidUtf8;

        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &enc) catch return error.InvalidUtf8;
        try buf.appendSlice(p.gpa, enc[0..n]);
    }
};

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isAtomChar(c: u8) bool {
    return !isWhitespace(c) and c != '(' and c != ')' and c != '"';
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectAtom(tree: *const Tree, i: u32, expected: []const u8) !void {
    const n = tree.node(i);
    try testing.expectEqualStrings(expected, n.kind.atom);
}

fn expectString(tree: *const Tree, i: u32, expected: []const u8) !void {
    const n = tree.node(i);
    try testing.expectEqualStrings(expected, n.kind.string);
}

fn expectList(tree: *const Tree, i: u32, expected: []const u32) !void {
    const n = tree.node(i);
    try testing.expectEqualSlices(u32, expected, n.kind.list);
}

fn expectSpan(tree: *const Tree, i: u32, start: u32, end: u32) !void {
    const n = tree.node(i);
    try testing.expectEqual(start, n.start);
    try testing.expectEqual(end, n.end);
}

fn checkInvariants(tree: *const Tree, source: []const u8) !void {
    for (tree.nodes, 0..) |n, idx| {
        try testing.expect(n.start < n.end);
        try testing.expect(n.end <= source.len);
        switch (n.kind) {
            .list => |children| {
                try testing.expectEqual(@as(u8, '('), source[n.start]);
                try testing.expectEqual(@as(u8, ')'), source[n.end - 1]);
                var prev_end: u32 = n.start + 1;
                for (children) |child_idx| {
                    try testing.expect(child_idx < idx);
                    const child = tree.nodes[child_idx];
                    try testing.expect(child.start >= prev_end);
                    try testing.expect(child.end < n.end);
                    prev_end = child.end;
                }
            },
            .atom => |a| {
                try testing.expect(a.len > 0);
                try testing.expectEqualStrings(a, source[n.start..n.end]);
                for (a) |c| try testing.expect(isAtomChar(c));
                // A line-comment marker ends the atom; it never contains one.
                try testing.expect(std.mem.find(u8, a, ";;") == null);
                try testing.expect(tree.head(@intCast(idx)) != null);
            },
            .string => {
                try testing.expectEqual(@as(u8, '"'), source[n.start]);
                try testing.expectEqual(@as(u8, '"'), source[n.end - 1]);
                try testing.expect(tree.head(@intCast(idx)) == null);
            },
        }
    }
    for (tree.roots) |root_idx| {
        try testing.expect(root_idx < tree.nodes.len);
    }
}

test "empty input" {
    var tree = try parse(testing.allocator, "");
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 0), tree.nodes.len);
    try testing.expectEqual(@as(usize, 0), tree.roots.len);
}

test "whitespace and comments only" {
    const cases = [_][]const u8{
        "   \t\r\n  ",
        ";; just a comment",
        ";; no trailing newline",
        "(; block ;)",
        "(; nested (; block ;) comment ;)",
        ";; line\n(; block (; inner ;) ;)\n  ;; another\n",
    };
    for (cases) |src| {
        var tree = try parse(testing.allocator, src);
        defer tree.deinit();
        try testing.expectEqual(@as(usize, 0), tree.nodes.len);
        try testing.expectEqual(@as(usize, 0), tree.roots.len);
    }
}

test "atoms and offsets" {
    const src = "$foo 0x1f -3.14\tnan:0x400000";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    const expected = [_][]const u8{ "$foo", "0x1f", "-3.14", "nan:0x400000" };
    try testing.expectEqual(expected.len, tree.roots.len);
    var cursor: u32 = 0;
    for (expected, 0..) |text, j| {
        const idx = tree.roots[j];
        try testing.expectEqual(@as(u32, @intCast(j)), idx);
        try expectAtom(&tree, idx, text);
        try expectSpan(&tree, idx, cursor, cursor + @as(u32, @intCast(text.len)));
        try testing.expectEqualStrings(text, src[cursor .. cursor + text.len]);
        try testing.expectEqualStrings(text, tree.head(idx).?);
        cursor += @as(u32, @intCast(text.len)) + 1;
    }
    try checkInvariants(&tree, src);
}

test "nested lists with exact layout" {
    const src = "(a (b))";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 4), tree.nodes.len);
    try testing.expectEqualSlices(u32, &[_]u32{3}, tree.roots);

    // Nodes are stored in post-order: children before their parent.
    try expectAtom(&tree, 0, "a");
    try expectSpan(&tree, 0, 1, 2);

    try expectAtom(&tree, 1, "b");
    try expectSpan(&tree, 1, 4, 5);

    try expectList(&tree, 2, &[_]u32{1});
    try expectSpan(&tree, 2, 3, 6);

    try expectList(&tree, 3, &[_]u32{ 0, 2 });
    try expectSpan(&tree, 3, 0, 7);

    try testing.expectEqualStrings("a", tree.head(3).?);
    try testing.expectEqualStrings("b", tree.head(2).?);
    try testing.expectEqualStrings("b", tree.head(1).?);
    try checkInvariants(&tree, src);
}

test "deeply nested and empty lists" {
    const src = "(module (func (param i32 i32) (result i32) " ++
        "(i32.add (local.get 0) (local.get 1))) ())";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    const root = tree.roots[0];
    try testing.expectEqualStrings("module", tree.head(root).?);

    const root_children = tree.node(root).kind.list;
    try testing.expectEqual(@as(usize, 3), root_children.len);

    const func_idx = root_children[1];
    try testing.expectEqualStrings("func", tree.head(func_idx).?);
    const func_children = tree.node(func_idx).kind.list;
    try testing.expectEqual(@as(usize, 4), func_children.len);

    // The head atom is child 0 of every list.
    try expectAtom(&tree, func_children[0], "func");

    const param_idx = func_children[1];
    try testing.expectEqual(@as(usize, 3), tree.node(param_idx).kind.list.len);
    try testing.expectEqualStrings("param", tree.head(param_idx).?);
    try expectAtom(&tree, tree.node(param_idx).kind.list[1], "i32");
    try expectAtom(&tree, tree.node(param_idx).kind.list[2], "i32");

    const result_idx = func_children[2];
    try testing.expectEqualStrings("result", tree.head(result_idx).?);
    try testing.expectEqual(@as(usize, 2), tree.node(result_idx).kind.list.len);

    const add_idx = func_children[3];
    try testing.expectEqualStrings("i32.add", tree.head(add_idx).?);
    const add_children = tree.node(add_idx).kind.list;
    try testing.expectEqual(@as(usize, 3), add_children.len);
    try testing.expectEqualStrings("local.get", tree.head(add_children[1]).?);
    try testing.expectEqualStrings("local.get", tree.head(add_children[2]).?);

    const empty_idx = root_children[2];
    try expectList(&tree, empty_idx, &[_]u32{});
    try testing.expect(tree.head(empty_idx) == null);
    try checkInvariants(&tree, src);
}

test "list head returns null when first child is not an atom" {
    const src = "(() (\"a\" b) 42)";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    const root = tree.roots[0];
    try testing.expect(tree.head(root) == null);
    const children = tree.node(root).kind.list;
    try testing.expectEqual(@as(usize, 3), children.len);
    // (() ...) starts with a list
    try testing.expect(tree.head(children[0]) == null);
    // ("a" b) starts with a string
    try testing.expect(tree.head(children[1]) == null);
    // bare atom
    try testing.expectEqualStrings("42", tree.head(children[2]).?);
    try checkInvariants(&tree, src);
}

test "atom stops at string quote" {
    const src = "(a\"b\")";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 3), tree.nodes.len);
    try expectAtom(&tree, 0, "a");
    try expectSpan(&tree, 0, 1, 2);
    try expectString(&tree, 1, "b");
    try expectSpan(&tree, 1, 2, 5);
    try expectList(&tree, 2, &[_]u32{ 0, 1 });
    try expectSpan(&tree, 2, 0, 6);
    try checkInvariants(&tree, src);
}

test "line comments and nested block comments" {
    const src = ";; leading\n(; outer (; inner ;) still outer ;) (a ;; trailing\n b) (c) ;; end";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 2), tree.roots.len);

    const first = tree.roots[0];
    const first_children = tree.node(first).kind.list;
    try testing.expectEqual(@as(usize, 2), first_children.len);
    try expectAtom(&tree, first_children[0], "a");
    try expectAtom(&tree, first_children[1], "b");
    const first_node = tree.node(first);
    try testing.expectEqualStrings("(a ;; trailing\n b)", src[first_node.start..first_node.end]);
    const second = tree.roots[1];
    try expectAtom(&tree, tree.node(second).kind.list[0], "c");
    const second_node = tree.node(second);
    try testing.expectEqualStrings("(c)", src[second_node.start..second_node.end]);
    try checkInvariants(&tree, src);
}

test "comments adjacent to atoms and parens" {
    const src = "(a(;c;)b)";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 3), tree.nodes.len);
    try expectAtom(&tree, 0, "a");
    try expectSpan(&tree, 0, 1, 2);
    try expectAtom(&tree, 1, "b");
    try expectSpan(&tree, 1, 7, 8);
    try expectList(&tree, 2, &[_]u32{ 0, 1 });
    try expectSpan(&tree, 2, 0, 9);
    try checkInvariants(&tree, src);
}

test "line comment marker ends an atom" {
    // `module;;comment` (comments.wast) is the atom `module`, then a comment.
    const src = "( ;;comment\nmodule;;comment\n);;comment";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    const root = tree.roots[0];
    try testing.expectEqualStrings("module", tree.head(root).?);
    const children = tree.node(root).kind.list;
    try testing.expectEqual(@as(usize, 1), children.len);
    try expectAtom(&tree, children[0], "module");
    try expectSpan(&tree, children[0], 12, 18);
    try checkInvariants(&tree, src);

    // A single semicolon stays part of the atom.
    var single = try parse(testing.allocator, "(a;b;;c\n)");
    defer single.deinit();
    try testing.expectEqual(@as(usize, 2), single.nodes.len);
    try expectAtom(&single, 0, "a;b");
    try expectList(&single, 1, &[_]u32{0});
}

test "comment forms from comments.wast" {
    const src =
        \\;;)
        \\;;;)
        \\;; ;)
        \\;; (;
        \\(;;)
        \\(;comment;)
        \\(;;comment;)
        \\(;;;comment;)
        \\(;(((((((((( ;)
        \\(;)))))))))));)
        \\(;comment";)
        \\(;comment""";)
        \\(;comment;;comment;)
        \\(;comment(;nested;)comment;)
        \\(;comment;)((;comment;)
        \\(;comment;)module(;comment;)
        \\(;comment;))(;comment;)
    ;
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    // The comment forms produce no roots of their own. The tail
    // `(;comment;)((;comment;)` .. `(;comment;))` is one list containing the
    // atom `module`, i.e. the module form written across three lines.
    try testing.expectEqual(@as(usize, 2), tree.nodes.len);
    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    const root = tree.roots[0];
    try testing.expectEqualStrings("module", tree.head(root).?);
    const kids = tree.node(root).kind.list;
    try testing.expectEqual(@as(usize, 1), kids.len);
    try expectAtom(&tree, kids[0], "module");
    try checkInvariants(&tree, src);
}

test "unicode escape underscores separate hex digits" {
    const src = "\"\\u{1_F600}\" \"\\u{41}\" \"\\u{0_0_41}\"";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 3), tree.roots.len);
    try expectString(&tree, tree.roots[0], "\xf0\x9f\x98\x80");
    try expectString(&tree, tree.roots[1], "A");
    try expectString(&tree, tree.roots[2], "A");
    try checkInvariants(&tree, src);
}

test "comment contents are not interpreted" {
    const src = "(; \"unterminated (; ;) ;) (x)";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    try testing.expectEqualStrings("x", tree.head(tree.roots[0]).?);
    try checkInvariants(&tree, src);

    // A line-comment marker inside a block comment does not end the block;
    // only the matching ";)" does.
    var second = try parse(testing.allocator, "(; ;; still in block ;) (y)");
    defer second.deinit();
    try testing.expectEqual(@as(usize, 1), second.roots.len);
    try testing.expectEqualStrings("y", second.head(second.roots[0]).?);
}

test "line comment at end of input without newline" {
    const src = "(a) ;; no newline";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    const first_node = tree.node(tree.roots[0]);
    try testing.expectEqualStrings("(a)", src[first_node.start..first_node.end]);
    try checkInvariants(&tree, src);
}

test "string escapes: all forms" {
    const src = "\"" ++
        "\\\"" ++ // \"
        "\\\\" ++ // \\
        "\\'" ++ // \'
        "\\n" ++ // \n
        "\\t" ++ // \t
        "\\r" ++ // \r
        "\\41" ++ // \41 hex byte
        "\\u{41}" ++ // \u{...} ASCII
        "\\u{1F600}" ++ // \u{...} non-BMP
        "\\u{0}" ++ // \u{...} NUL
        "\\ff" ++ // \ff raw byte
        "xyz\xc3\xa9" ++ // raw bytes pass through
        "\"";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.nodes.len);
    try testing.expectEqualSlices(u32, &[_]u32{0}, tree.roots);

    const expected = "\"\\'\n\t\rAA\xf0\x9f\x98\x80\x00\xffxyz\xc3\xa9";
    try expectString(&tree, 0, expected);
    try expectSpan(&tree, 0, 0, @intCast(src.len));
    try testing.expect(tree.head(0) == null);
    try checkInvariants(&tree, src);
}

test "string escape boundary codepoints" {
    const src = "\"\\u{0}\\u{7f}\\u{80}\\u{7ff}\\u{800}" ++
        "\\u{ffff}\\u{10000}\\u{10ffff}\"";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    const expected = "\x00\x7f\xc2\x80\xdf\xbf\xe0\xa0\x80" ++
        "\xef\xbf\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf";
    try expectString(&tree, 0, expected);
    try checkInvariants(&tree, src);
}

test "raw invalid UTF-8 bytes pass through and hex escapes yield raw bytes" {
    const src = "\"\\ff\\00\xfe\"";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try expectString(&tree, 0, "\xff\x00\xfe");
    try checkInvariants(&tree, src);
}

test "empty string" {
    var tree = try parse(testing.allocator, "\"\"");
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.nodes.len);
    try expectString(&tree, 0, "");
    try expectSpan(&tree, 0, 0, 2);
}

test "string contents are not interpreted" {
    const src = "\"a (b) ;; c ;) \n \\41\"";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    try expectString(&tree, tree.roots[0], "a (b) ;; c ;) \n A");
    try checkInvariants(&tree, src);
}

test "multiple roots" {
    const src = "(module $m) (assert_return (invoke \"f\" (i32.const 1)) (i32.const 2))";
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 2), tree.roots.len);
    try testing.expectEqualStrings("module", tree.head(tree.roots[0]).?);
    try testing.expectEqualStrings("assert_return", tree.head(tree.roots[1]).?);

    const first = tree.node(tree.roots[0]);
    try testing.expectEqualStrings("(module $m)", src[first.start..first.end]);

    const second = tree.node(tree.roots[1]);
    try testing.expectEqualStrings(
        "(assert_return (invoke \"f\" (i32.const 1)) (i32.const 2))",
        src[second.start..second.end],
    );
    try testing.expectEqual(@as(usize, 3), second.kind.list.len);

    const invoke_idx = second.kind.list[1];
    try testing.expectEqualStrings("invoke", tree.head(invoke_idx).?);
    const invoke = tree.node(invoke_idx);
    try testing.expectEqual(@as(usize, 3), invoke.kind.list.len);
    try expectString(&tree, invoke.kind.list[1], "f");
    try checkInvariants(&tree, src);
}

test "document-style input covers offsets for every node" {
    const src =
        \\(module
        \\  (func $add (param $a i32) (param $b i32) (result i32)
        \\    (; add the two parameters ;)
        \\    (i32.add (local.get $a) (local.get $b)))
        \\  (export "add" (func $add)))
    ;
    var tree = try parse(testing.allocator, src);
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    try testing.expectEqualStrings("module", tree.head(tree.roots[0]).?);
    try checkInvariants(&tree, src);

    // The doc comment sits between the result clause and the i32.add form; the
    // list offsets must still bracket exactly the parens.
    const root = tree.node(tree.roots[0]);
    try testing.expectEqual(@as(u8, '('), src[root.start]);
    try testing.expectEqual(@as(u8, ')'), src[root.end - 1]);
    try testing.expectEqualStrings("(module", src[root.start .. root.start + 7]);
}

test "malformed: unexpected end" {
    const cases = [_][]const u8{
        "(",
        "(a b",
        "((a)",
        "(module (func",
        "(a (b) (",
    };
    for (cases) |src| {
        try testing.expectError(error.UnexpectedEnd, parse(testing.allocator, src));
    }
}

test "malformed: unexpected paren" {
    const cases = [_][]const u8{
        ")",
        "a)",
        "(a))",
        "() )",
    };
    for (cases) |src| {
        try testing.expectError(error.UnexpectedParen, parse(testing.allocator, src));
    }
}

test "malformed: unterminated string" {
    const cases = [_][]const u8{
        "\"",
        "\"abc",
        "(module \"abc)",
        "\"abc\\",
        "\"abc\\4",
        "\"abc\\u{41",
        "\"abc\\u{",
    };
    for (cases) |src| {
        try testing.expectError(error.UnterminatedString, parse(testing.allocator, src));
    }
}

test "malformed: unterminated comment" {
    const cases = [_][]const u8{
        "(;",
        "(; foo",
        "(; (; ;)",
        "(;)",
        "(; outer (; inner ;)",
        "(; outer ;; line\n not a terminator",
    };
    for (cases) |src| {
        try testing.expectError(error.UnterminatedComment, parse(testing.allocator, src));
    }
}

test "malformed: invalid escape" {
    const cases = [_][]const u8{
        "\"\\q\"",
        "\"\\x\"",
        "\"\\4z\"",
        "\"\\u\"",
        "\"\\u{\"",
        "\"\\u{}\"",
        "\"\\u{zz}\"",
        "\"\\u{41\"",
        "\"\\u{-1}\"",
        "\"\\u{ 41}\"",
        "\"\\u{_41}\"",
        "\"\\u{41_}\"",
        "\"\\u{1__2}\"",
        "\"\\u{1_}\"",
    };
    for (cases) |src| {
        try testing.expectError(error.InvalidEscape, parse(testing.allocator, src));
    }
}

test "malformed: invalid utf8 codepoint" {
    const cases = [_][]const u8{
        "\"\\u{d800}\"",
        "\"\\u{dfff}\"",
        "\"\\u{110000}\"",
        "\"\\u{ffffffff}\"",
        "\"\\u{ffffffffffffffffffff}\"",
    };
    for (cases) |src| {
        try testing.expectError(error.InvalidUtf8, parse(testing.allocator, src));
    }
}

test "nesting at the depth cap parses and one level deeper fails" {
    var ok_buf: std.ArrayList(u8) = .empty;
    defer ok_buf.deinit(testing.allocator);
    try ok_buf.appendNTimes(testing.allocator, '(', max_depth);
    try ok_buf.appendNTimes(testing.allocator, ')', max_depth);
    var ok_tree = try parse(testing.allocator, ok_buf.items);
    defer ok_tree.deinit();
    try testing.expectEqual(@as(usize, 1), ok_tree.roots.len);
    try testing.expectEqual(@as(usize, max_depth), ok_tree.nodes.len);
    for (ok_tree.nodes, 0..) |n, i| {
        // The innermost node is the empty list; every other list wraps one
        // child.
        const expected_children: usize = if (i == 0) 0 else 1;
        try testing.expectEqual(expected_children, n.kind.list.len);
    }

    var deep_buf: std.ArrayList(u8) = .empty;
    defer deep_buf.deinit(testing.allocator);
    try deep_buf.appendNTimes(testing.allocator, '(', max_depth + 1);
    try deep_buf.appendNTimes(testing.allocator, ')', max_depth + 1);
    try testing.expectError(error.NestingTooDeep, parse(testing.allocator, deep_buf.items));
}

test "hostile nesting fails cleanly instead of overflowing the stack" {
    // 2000 nested parens used to recurse until SIGABRT; partial allocations
    // must still be released (the testing allocator reports leaks).
    const count = 2000;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendNTimes(testing.allocator, '(', count);
    try buf.appendSlice(testing.allocator, "leaf");
    try buf.appendNTimes(testing.allocator, ')', count);
    try testing.expectError(error.NestingTooDeep, parse(testing.allocator, buf.items));

    // Unbalanced input trips the cap before it can report UnexpectedEnd.
    var open_only: std.ArrayList(u8) = .empty;
    defer open_only.deinit(testing.allocator);
    try open_only.appendNTimes(testing.allocator, '(', count);
    try testing.expectError(error.NestingTooDeep, parse(testing.allocator, open_only.items));
}

test "errors after allocations release memory" {
    // Each of these allocates nodes and decoded strings before failing; the
    // testing allocator reports a leak if parse does not clean up.
    try testing.expectError(error.InvalidEscape, parse(testing.allocator, "(a \"ok\" \"\\q\")"));
    try testing.expectError(error.UnexpectedEnd, parse(testing.allocator, "(a \"ok\" (b \"more\""));
    try testing.expectError(
        error.UnterminatedComment,
        parse(testing.allocator, "(a \"ok\" (; comment"),
    );
    try testing.expectError(error.UnexpectedParen, parse(testing.allocator, "(a \"ok\"))"));
    try testing.expectError(error.UnterminatedString, parse(testing.allocator, "(a \"ok"));
}

test "out of memory is reported and partial work is freed" {
    const src = "(module (func $f (param i32) (result i32) " ++
        "(i32.add (local.get 0) (i32.const 1))))";
    var reached_success = false;
    for (0..64) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{
            .fail_index = fail_index,
        });
        const gpa = failing.allocator();
        if (parse(gpa, src)) |tree_value| {
            var tree = tree_value;
            try testing.expectEqual(@as(usize, 1), tree.roots.len);
            tree.deinit();
            reached_success = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(reached_success);
}

test "parse with caller-provided arena" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var tree = try parse(arena.allocator(), "(module (func \"name\"))");
    defer tree.deinit();

    try testing.expectEqual(@as(usize, 1), tree.roots.len);
    try testing.expectEqualStrings("module", tree.head(tree.roots[0]).?);
}
