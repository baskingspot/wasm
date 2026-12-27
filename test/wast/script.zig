//! Typed parser for WAST script commands.
//!
//! Sits on top of `sexpr.zig`: takes a parsed `sexpr.Tree` (plus the source
//! text it was parsed from) and produces a `Script` of typed `Command`
//! values. Standalone: it does not import the `wasm` library, so it can be
//! unit-tested on its own and shared with any runner.
//!
//! Identifiers (`$m`, `$f`, ...) are stored raw, including the leading `$`.
//! The runner resolves them against the modules it has seen, in order.
//! Text modules keep the raw source slice so the runner can compile them;
//! binary modules keep the decoded bytes; quoted modules keep the decoded
//! text.

const std = @import("std");

const sexpr = @import("sexpr.zig");

pub const Error = sexpr.Error || error{
    UnexpectedToken,
    UnknownCommand,
    InvalidLiteral,
    Unsupported,
};

/// Human-readable error detail. `message` is a static string and `offset` is
/// the byte offset in the source of the nearest node (0 when unknown).
pub const Diagnostic = struct {
    message: []const u8 = "",
    offset: u32 = 0,
};

/// A `ref.func` operand. `any` is the bare `(ref.func)` form used in expected
/// results to match any non-null function reference.
pub const Ref = union(enum) {
    any,
    index: u32,
    name: []const u8,
};

/// A literal value in an action argument or an expected result. Float values
/// carry raw IEEE bits; `*_nan_bits` hold the full bit pattern (sign,
/// exponent, payload), while `*_nan_canonical`/`*_nan_arithmetic` are the
/// pattern-matching forms used in expected results.
pub const Value = union(enum) {
    i32: i32,
    i64: i64,
    f32: u32,
    f64: u64,
    f32_nan_canonical,
    f64_nan_canonical,
    f32_nan_arithmetic,
    f64_nan_arithmetic,
    f32_nan_bits: u32,
    f64_nan_bits: u64,
    funcref_null,
    funcref_ref: Ref,
    externref_null,
    externref: u64,
    either: []const Value,
};

pub const Expected = Value;

pub const ModuleForm = struct {
    /// Raw module id, including the leading `$`, when the module is named.
    id: ?[]const u8 = null,
    form: Form,

    pub const Form = union(enum) {
        /// Raw source text of a text module `(module ...)`.
        text: []const u8,
        /// Concatenated decoded bytes of `(module binary "..." "...")`.
        binary: []const u8,
        /// Concatenated decoded text of `(module quote "..." "...")`.
        quote: []const u8,
        /// A bodyless module: `(module)` or `(module $id)`.
        empty: void,
    };
};

pub const Register = struct {
    /// Name registered in the script's module namespace.
    name: []const u8,
    /// Optional raw module id (`$M`).
    module_id: ?[]const u8 = null,
};

pub const Invoke = struct {
    module_id: ?[]const u8 = null,
    name: []const u8,
    args: []const Value,
};

pub const Get = struct {
    module_id: ?[]const u8 = null,
    name: []const u8,
};

pub const Action = union(enum) {
    invoke: Invoke,
    get: Get,

    pub fn moduleId(self: Action) ?[]const u8 {
        return switch (self) {
            .invoke => |inv| inv.module_id,
            .get => |g| g.module_id,
        };
    }

    pub fn name(self: Action) []const u8 {
        return switch (self) {
            .invoke => |inv| inv.name,
            .get => |g| g.name,
        };
    }

    pub fn args(self: Action) []const Value {
        return switch (self) {
            .invoke => |inv| inv.args,
            .get => &.{},
        };
    }
};

pub const AssertReturn = struct {
    action: Action,
    expected: []const Value,
};

pub const TrapTarget = union(enum) {
    action: Action,
    module: ModuleForm,
};

pub const AssertTrap = struct {
    target: TrapTarget,
    message: []const u8,
    line: ?u32 = null,
};

pub const AssertExhaustion = struct {
    action: Action,
    message: []const u8,
};

pub const AssertModule = struct {
    module: ModuleForm,
    message: []const u8,
};

pub const MalformedKind = enum {
    text,
    binary,
    quote,
};

pub const AssertMalformed = struct {
    module: ModuleForm,
    message: []const u8,
    kind: MalformedKind,
};

/// `(input ...)` and `(output ...)` are preserved as raw source text so a
/// runner can skip or later interpret them. `(meta ...)` is skipped entirely.
pub const RawDirective = struct {
    raw: []const u8,
};

pub const Command = union(enum) {
    module: ModuleForm,
    register: Register,
    invoke: Invoke,
    get: Get,
    assert_return: AssertReturn,
    assert_trap: AssertTrap,
    assert_exhaustion: AssertExhaustion,
    assert_invalid: AssertModule,
    assert_malformed: AssertMalformed,
    assert_unlinkable: AssertModule,
    assert_uninstantiable: AssertModule,
    input: RawDirective,
    output: RawDirective,

    /// Returns the action carried inline by this command, if any.
    pub fn action(self: Command) ?Action {
        return switch (self) {
            .invoke => |inv| Action{ .invoke = inv },
            .get => |g| Action{ .get = g },
            .assert_return => |a| a.action,
            .assert_trap => |a| switch (a.target) {
                .action => |act| act,
                .module => null,
            },
            .assert_exhaustion => |a| a.action,
            else => null,
        };
    }
};

pub const Script = struct {
    arena: std.heap.ArenaAllocator,
    commands: []const Command,

    pub fn deinit(self: *Script) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn slice(self: *const Script) []const Command {
        return self.commands;
    }

    pub fn iterator(self: *const Script) Iterator {
        return .{ .items = self.commands };
    }

    pub const Iterator = struct {
        items: []const Command,
        index: usize = 0,

        pub fn next(self: *Iterator) ?Command {
            if (self.index >= self.items.len) return null;
            defer self.index += 1;
            return self.items[self.index];
        }
    };
};

/// Parses `source` into a `Script`, running `sexpr.parse` internally.
pub fn parse(gpa: std.mem.Allocator, source: []const u8) Error!Script {
    return parseInternal(gpa, source, null);
}

/// Like `parse`, filling `diagnostic` on error.
pub fn parseWithDiagnostic(
    gpa: std.mem.Allocator,
    source: []const u8,
    diagnostic: *Diagnostic,
) Error!Script {
    return parseInternal(gpa, source, diagnostic);
}

fn parseInternal(
    gpa: std.mem.Allocator,
    source: []const u8,
    diagnostic: ?*Diagnostic,
) Error!Script {
    if (diagnostic) |d| d.* = .{};
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const tree = sexpr.parse(alloc, source) catch |err| {
        if (diagnostic) |d| d.* = .{ .message = @errorName(err), .offset = 0 };
        return err;
    };
    const commands = try build(alloc, &tree, source, diagnostic);
    return .{ .arena = arena, .commands = commands };
}

/// Parses a pre-built `Tree`. `source` must be the exact source text the tree
/// was parsed from; text module commands slice their raw text from it.
pub fn fromTree(
    gpa: std.mem.Allocator,
    tree: *const sexpr.Tree,
    source: []const u8,
) Error!Script {
    return fromTreeInternal(gpa, tree, source, null);
}

/// Like `fromTree`, filling `diagnostic` on error.
pub fn fromTreeWithDiagnostic(
    gpa: std.mem.Allocator,
    tree: *const sexpr.Tree,
    source: []const u8,
    diagnostic: *Diagnostic,
) Error!Script {
    return fromTreeInternal(gpa, tree, source, diagnostic);
}

fn fromTreeInternal(
    gpa: std.mem.Allocator,
    tree: *const sexpr.Tree,
    source: []const u8,
    diagnostic: ?*Diagnostic,
) Error!Script {
    if (diagnostic) |d| d.* = .{};
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const commands = try build(alloc, tree, source, diagnostic);
    return .{ .arena = arena, .commands = commands };
}

fn build(
    alloc: std.mem.Allocator,
    tree: *const sexpr.Tree,
    source: []const u8,
    diagnostic: ?*Diagnostic,
) Error![]const Command {
    var parser: Parser = .{
        .alloc = alloc,
        .tree = tree,
        .source = source,
        .diagnostic = diagnostic,
    };
    var commands: std.ArrayList(Command) = .empty;
    errdefer commands.deinit(alloc);
    for (tree.roots) |root| {
        const command = try parser.parseCommand(root) orelse continue;
        try commands.append(alloc, command);
    }
    const owned = try commands.toOwnedSlice(alloc);
    return owned;
}

const Parser = struct {
    alloc: std.mem.Allocator,
    tree: *const sexpr.Tree,
    source: []const u8,
    diagnostic: ?*Diagnostic,

    fn fail(self: *Parser, err: Error, idx: u32, message: []const u8) Error {
        if (self.diagnostic) |d| {
            d.message = message;
            d.offset = self.tree.nodes[idx].start;
        }
        return err;
    }

    fn dup(self: *Parser, bytes: []const u8) Error![]const u8 {
        const copy = try self.alloc.dupe(u8, bytes);
        return copy;
    }

    fn dupSpan(self: *Parser, idx: u32) Error![]const u8 {
        const n = self.tree.nodes[idx];
        const span = self.source[@as(usize, n.start)..@as(usize, n.end)];
        const copy = try self.dup(span);
        return copy;
    }

    fn list(self: *Parser, idx: u32) Error![]const u32 {
        switch (self.tree.nodes[idx].kind) {
            .list => |items| return items,
            else => return self.fail(error.UnexpectedToken, idx, "expected a list"),
        }
    }

    fn atomAt(self: *Parser, idx: u32, message: []const u8) Error![]const u8 {
        switch (self.tree.nodes[idx].kind) {
            .atom => |a| return a,
            else => return self.fail(error.UnexpectedToken, idx, message),
        }
    }

    fn stringAt(self: *Parser, idx: u32, message: []const u8) Error![]const u8 {
        switch (self.tree.nodes[idx].kind) {
            .string => |s| return s,
            else => return self.fail(error.UnexpectedToken, idx, message),
        }
    }

    fn optionalId(self: *Parser, kids: []const u32, i: *usize) Error!?[]const u8 {
        if (i.* >= kids.len) return null;
        const n = self.tree.nodes[kids[i.*]];
        switch (n.kind) {
            .atom => |a| {
                if (a.len > 0 and a[0] == '$') {
                    i.* += 1;
                    return try self.dup(a);
                }
            },
            else => {},
        }
        return null;
    }

    fn intBits(
        self: *Parser,
        comptime U: type,
        token: []const u8,
        idx: u32,
        message: []const u8,
    ) Error!U {
        return parseIntBits(U, token) catch |err| return self.fail(err, idx, message);
    }

    fn parseCommand(self: *Parser, idx: u32) Error!?Command {
        switch (self.tree.nodes[idx].kind) {
            .list => {},
            else => return self.fail(error.UnexpectedToken, idx, "expected a command list"),
        }
        const head = self.tree.head(idx) orelse {
            return self.fail(error.UnexpectedToken, idx, "missing command name");
        };
        if (std.mem.eql(u8, head, "module")) return .{ .module = try self.parseModule(idx) };
        if (std.mem.eql(u8, head, "register")) return .{ .register = try self.parseRegister(idx) };
        if (std.mem.eql(u8, head, "invoke")) return .{ .invoke = try self.parseInvoke(idx) };
        if (std.mem.eql(u8, head, "get")) return .{ .get = try self.parseGet(idx) };
        if (std.mem.eql(u8, head, "assert_return")) {
            return .{ .assert_return = try self.parseAssertReturn(idx) };
        }
        if (std.mem.eql(u8, head, "assert_trap")) {
            return .{ .assert_trap = try self.parseAssertTrap(idx) };
        }
        if (std.mem.eql(u8, head, "assert_exhaustion")) {
            return .{ .assert_exhaustion = try self.parseAssertExhaustion(idx) };
        }
        if (std.mem.eql(u8, head, "assert_invalid")) {
            return .{ .assert_invalid = try self.parseAssertModule(idx) };
        }
        if (std.mem.eql(u8, head, "assert_malformed")) {
            return .{ .assert_malformed = try self.parseAssertMalformed(idx) };
        }
        if (std.mem.eql(u8, head, "assert_unlinkable")) {
            return .{ .assert_unlinkable = try self.parseAssertModule(idx) };
        }
        if (std.mem.eql(u8, head, "assert_uninstantiable")) {
            return .{ .assert_uninstantiable = try self.parseAssertModule(idx) };
        }
        if (std.mem.eql(u8, head, "input")) {
            return .{ .input = .{ .raw = try self.dupSpan(idx) } };
        }
        if (std.mem.eql(u8, head, "output")) {
            return .{ .output = .{ .raw = try self.dupSpan(idx) } };
        }
        if (std.mem.eql(u8, head, "meta")) return null;
        return self.fail(error.UnknownCommand, idx, "unknown command");
    }

    fn concatStrings(self: *Parser, items: []const u32) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        for (items) |child| {
            switch (self.tree.nodes[child].kind) {
                .string => |s| try buf.appendSlice(self.alloc, s),
                else => return self.fail(error.UnexpectedToken, child, "expected a string"),
            }
        }
        const owned = try buf.toOwnedSlice(self.alloc);
        return owned;
    }

    fn parseModule(self: *Parser, idx: u32) Error!ModuleForm {
        const kids = try self.list(idx);
        var i: usize = 1;
        const id = try self.optionalId(kids, &i);
        if (i >= kids.len) return .{ .id = id, .form = .empty };
        const first = kids[i];
        switch (self.tree.nodes[first].kind) {
            .atom => |kw| {
                if (std.mem.eql(u8, kw, "binary")) {
                    const bytes = try self.concatStrings(kids[i + 1 ..]);
                    return .{ .id = id, .form = .{ .binary = bytes } };
                }
                if (std.mem.eql(u8, kw, "quote")) {
                    const text = try self.concatStrings(kids[i + 1 ..]);
                    return .{ .id = id, .form = .{ .quote = text } };
                }
                if (std.mem.eql(u8, kw, "definition")) {
                    // 3.0 `(module definition ...)`: the module body follows
                    // the keyword. The raw source is kept so the runner can
                    // hand it to wasm-tools; the runner line-skips these
                    // forms when wasm-tools rejects the keyword.
                    i += 1;
                    if (i >= kids.len) return .{ .id = id, .form = .empty };
                    const body = kids[i];
                    return switch (self.tree.nodes[body].kind) {
                        .list => .{ .id = id, .form = .{ .text = try self.dupSpan(idx) } },
                        else => self.fail(error.UnexpectedToken, body, "expected module form"),
                    };
                }
                return self.fail(error.UnexpectedToken, first, "expected module form");
            },
            .list => return .{ .id = id, .form = .{ .text = try self.dupSpan(idx) } },
            .string => {
                return self.fail(error.UnexpectedToken, first, "unexpected string in module");
            },
        }
    }

    fn requireModule(self: *Parser, idx: u32, message: []const u8) Error!ModuleForm {
        const head = self.tree.head(idx) orelse {
            return self.fail(error.UnexpectedToken, idx, message);
        };
        if (!std.mem.eql(u8, head, "module")) {
            return self.fail(error.UnexpectedToken, idx, message);
        }
        const module = try self.parseModule(idx);
        return module;
    }

    fn parseRegister(self: *Parser, idx: u32) Error!Register {
        const kids = try self.list(idx);
        if (kids.len < 2 or kids.len > 3) {
            return self.fail(error.UnexpectedToken, idx, "register takes a name and optional id");
        }
        const raw_name = try self.stringAt(kids[1], "register name must be a string");
        const name = try self.dup(raw_name);
        var module_id: ?[]const u8 = null;
        if (kids.len == 3) {
            const tok = try self.atomAt(kids[2], "register module id must be an atom");
            if (tok.len == 0 or tok[0] != '$') {
                return self.fail(
                    error.UnexpectedToken,
                    kids[2],
                    "register module id must start with $",
                );
            }
            module_id = try self.dup(tok);
        }
        return .{ .name = name, .module_id = module_id };
    }

    fn parseInvoke(self: *Parser, idx: u32) Error!Invoke {
        const kids = try self.list(idx);
        var i: usize = 1;
        const module_id = try self.optionalId(kids, &i);
        if (i >= kids.len) return self.fail(error.UnexpectedToken, idx, "invoke needs a name");
        const raw_name = try self.stringAt(kids[i], "invoke name must be a string");
        const name = try self.dup(raw_name);
        i += 1;
        var args: std.ArrayList(Value) = .empty;
        errdefer args.deinit(self.alloc);
        while (i < kids.len) : (i += 1) {
            try args.append(self.alloc, try self.parseValue(kids[i]));
        }
        return .{ .module_id = module_id, .name = name, .args = try args.toOwnedSlice(self.alloc) };
    }

    fn parseGet(self: *Parser, idx: u32) Error!Get {
        const kids = try self.list(idx);
        var i: usize = 1;
        const module_id = try self.optionalId(kids, &i);
        if (i >= kids.len) return self.fail(error.UnexpectedToken, idx, "get needs a name");
        const raw_name = try self.stringAt(kids[i], "get name must be a string");
        const name = try self.dup(raw_name);
        i += 1;
        if (i != kids.len) {
            return self.fail(error.UnexpectedToken, kids[i], "unexpected token after get name");
        }
        return .{ .module_id = module_id, .name = name };
    }

    fn parseAction(self: *Parser, idx: u32) Error!Action {
        const head = self.tree.head(idx) orelse {
            return self.fail(error.UnexpectedToken, idx, "expected an action");
        };
        if (std.mem.eql(u8, head, "invoke")) return .{ .invoke = try self.parseInvoke(idx) };
        if (std.mem.eql(u8, head, "get")) return .{ .get = try self.parseGet(idx) };
        return self.fail(error.UnexpectedToken, idx, "expected invoke or get");
    }

    fn parseAssertReturn(self: *Parser, idx: u32) Error!AssertReturn {
        const kids = try self.list(idx);
        if (kids.len < 2) {
            return self.fail(error.UnexpectedToken, idx, "assert_return needs an action");
        }
        const action = try self.parseAction(kids[1]);
        var expected: std.ArrayList(Value) = .empty;
        errdefer expected.deinit(self.alloc);
        var i: usize = 2;
        while (i < kids.len) : (i += 1) {
            try expected.append(self.alloc, try self.parseValue(kids[i]));
        }
        return .{ .action = action, .expected = try expected.toOwnedSlice(self.alloc) };
    }

    fn parseAssertTrap(self: *Parser, idx: u32) Error!AssertTrap {
        const kids = try self.list(idx);
        if (kids.len < 3) {
            return self.fail(
                error.UnexpectedToken,
                idx,
                "assert_trap needs a target and a message",
            );
        }
        var target: TrapTarget = undefined;
        if (self.tree.head(kids[1])) |head| {
            if (std.mem.eql(u8, head, "module")) {
                target = .{ .module = try self.parseModule(kids[1]) };
            } else {
                target = .{ .action = try self.parseAction(kids[1]) };
            }
        } else {
            target = .{ .action = try self.parseAction(kids[1]) };
        }
        const raw_message = try self.stringAt(kids[2], "assert_trap message must be a string");
        const message = try self.dup(raw_message);
        var line: ?u32 = null;
        if (kids.len > 3) {
            const tok = try self.atomAt(kids[3], "assert_trap line must be an integer");
            line = try self.intBits(u32, tok, kids[3], "invalid line number");
            if (kids.len > 4) {
                return self.fail(error.UnexpectedToken, kids[4], "unexpected token");
            }
        }
        return .{ .target = target, .message = message, .line = line };
    }

    fn parseAssertExhaustion(self: *Parser, idx: u32) Error!AssertExhaustion {
        const kids = try self.list(idx);
        if (kids.len != 3) {
            return self.fail(
                error.UnexpectedToken,
                idx,
                "assert_exhaustion needs an action and message",
            );
        }
        const action = try self.parseAction(kids[1]);
        const raw_message = try self.stringAt(
            kids[2],
            "assert_exhaustion message must be a string",
        );
        const message = try self.dup(raw_message);
        return .{ .action = action, .message = message };
    }

    fn parseAssertModule(self: *Parser, idx: u32) Error!AssertModule {
        const kids = try self.list(idx);
        if (kids.len != 3) {
            return self.fail(error.UnexpectedToken, idx, "assertion needs a module and a message");
        }
        const module = try self.requireModule(kids[1], "expected a module");
        const raw_message = try self.stringAt(kids[2], "assertion message must be a string");
        const message = try self.dup(raw_message);
        return .{ .module = module, .message = message };
    }

    fn parseAssertMalformed(self: *Parser, idx: u32) Error!AssertMalformed {
        const kids = try self.list(idx);
        if (kids.len != 3) {
            return self.fail(
                error.UnexpectedToken,
                idx,
                "assert_malformed needs a module and message",
            );
        }
        const module = try self.requireModule(kids[1], "expected a module");
        const raw_message = try self.stringAt(kids[2], "assert_malformed message must be a string");
        const message = try self.dup(raw_message);
        const kind: MalformedKind = switch (module.form) {
            .binary => .binary,
            .quote => .quote,
            .text, .empty => .text,
        };
        return .{ .module = module, .message = message, .kind = kind };
    }

    fn parseValue(self: *Parser, idx: u32) Error!Value {
        const n = self.tree.nodes[idx];
        if (n.kind != .list) {
            return self.fail(error.UnexpectedToken, idx, "expected a constant form");
        }
        const kids = n.kind.list;
        if (kids.len == 0) return self.fail(error.UnexpectedToken, idx, "empty constant form");
        const head = self.tree.head(idx) orelse {
            return self.fail(error.UnexpectedToken, idx, "expected a constant name");
        };
        if (std.mem.eql(u8, head, "i32.const")) {
            if (kids.len != 2) {
                return self.fail(error.UnexpectedToken, idx, "i32.const takes one value");
            }
            const tok = try self.atomAt(kids[1], "i32.const value must be an atom");
            const bits = try self.intBits(u32, tok, kids[1], "invalid i32 literal");
            return .{ .i32 = @bitCast(bits) };
        }
        if (std.mem.eql(u8, head, "i64.const")) {
            if (kids.len != 2) {
                return self.fail(error.UnexpectedToken, idx, "i64.const takes one value");
            }
            const tok = try self.atomAt(kids[1], "i64.const value must be an atom");
            const bits = try self.intBits(u64, tok, kids[1], "invalid i64 literal");
            return .{ .i64 = @bitCast(bits) };
        }
        if (std.mem.eql(u8, head, "f32.const")) {
            if (kids.len != 2) {
                return self.fail(error.UnexpectedToken, idx, "f32.const takes one value");
            }
            const tok = try self.atomAt(kids[1], "f32.const value must be an atom");
            const value = try self.parseFloatLiteral(f32, tok, kids[1]);
            return value;
        }
        if (std.mem.eql(u8, head, "f64.const")) {
            if (kids.len != 2) {
                return self.fail(error.UnexpectedToken, idx, "f64.const takes one value");
            }
            const tok = try self.atomAt(kids[1], "f64.const value must be an atom");
            const value = try self.parseFloatLiteral(f64, tok, kids[1]);
            return value;
        }
        if (std.mem.eql(u8, head, "ref.null")) {
            if (kids.len == 1) return .funcref_null;
            if (kids.len != 2) {
                return self.fail(
                    error.UnexpectedToken,
                    idx,
                    "ref.null takes at most one heap type",
                );
            }
            const ht = try self.atomAt(kids[1], "ref.null heap type must be an atom");
            if (std.mem.eql(u8, ht, "func")) return .funcref_null;
            if (std.mem.eql(u8, ht, "extern")) return .externref_null;
            return self.fail(error.Unsupported, kids[1], "unsupported ref.null heap type");
        }
        if (std.mem.eql(u8, head, "ref.func")) {
            if (kids.len == 1) return .{ .funcref_ref = .any };
            if (kids.len != 2) {
                return self.fail(error.UnexpectedToken, idx, "ref.func takes at most one operand");
            }
            const tok = try self.atomAt(kids[1], "ref.func operand must be an atom");
            if (tok.len > 0 and tok[0] == '$') {
                return .{ .funcref_ref = .{ .name = try self.dup(tok) } };
            }
            const id = try self.intBits(u32, tok, kids[1], "invalid ref.func index");
            return .{ .funcref_ref = .{ .index = id } };
        }
        if (std.mem.eql(u8, head, "ref.extern")) {
            if (kids.len != 2) {
                return self.fail(error.UnexpectedToken, idx, "ref.extern takes one operand");
            }
            const tok = try self.atomAt(kids[1], "ref.extern operand must be an atom");
            const value = try self.intBits(u64, tok, kids[1], "invalid ref.extern value");
            return .{ .externref = value };
        }
        if (std.mem.eql(u8, head, "either")) {
            if (kids.len < 2) {
                return self.fail(error.UnexpectedToken, idx, "either needs an alternative");
            }
            var alts: std.ArrayList(Value) = .empty;
            errdefer alts.deinit(self.alloc);
            var i: usize = 1;
            while (i < kids.len) : (i += 1) {
                try alts.append(self.alloc, try self.parseValue(kids[i]));
            }
            return .{ .either = try alts.toOwnedSlice(self.alloc) };
        }
        return self.fail(error.Unsupported, idx, "unsupported constant form");
    }

    fn parseFloatLiteral(
        self: *Parser,
        comptime T: type,
        token: []const u8,
        idx: u32,
    ) Error!Value {
        if (token.len == 0) return self.fail(error.InvalidLiteral, idx, "empty float literal");
        const U = if (T == f32) u32 else u64;
        const sign_bit: U = @as(U, 1) << (@bitSizeOf(U) - 1);
        const exp_mask: U = if (T == f32) 0x7f800000 else 0x7ff0000000000000;
        const payload_mask: U = if (T == f32) 0x007fffff else 0x000fffffffffffff;
        const canonical: U = if (T == f32) 0x7fc00000 else 0x7ff8000000000000;

        var rest = token;
        var negative = false;
        if (rest[0] == '+' or rest[0] == '-') {
            negative = rest[0] == '-';
            rest = rest[1..];
        }
        if (rest.len == 0) return self.fail(error.InvalidLiteral, idx, "invalid float literal");

        const sign_bits: U = if (negative) sign_bit else 0;
        if (std.mem.eql(u8, rest, "nan")) return floatValue(T, canonical | sign_bits);
        if (std.mem.eql(u8, rest, "nan:canonical")) {
            return if (T == f32) .f32_nan_canonical else .f64_nan_canonical;
        }
        if (std.mem.eql(u8, rest, "nan:arithmetic")) {
            return if (T == f32) .f32_nan_arithmetic else .f64_nan_arithmetic;
        }
        if (std.mem.startsWith(u8, rest, "nan:0x") or std.mem.startsWith(u8, rest, "nan:0X")) {
            const payload = parseIntBits(U, rest[4..]) catch |err| {
                return self.fail(err, idx, "invalid NaN payload");
            };
            if (payload == 0 or payload > payload_mask) {
                return self.fail(error.InvalidLiteral, idx, "NaN payload out of range");
            }
            return nanBitsValue(T, sign_bits | exp_mask | payload);
        }
        if (std.mem.eql(u8, rest, "inf")) return floatValue(T, exp_mask | sign_bits);

        const clean = try self.cleanFloatToken(token, idx);
        const parsed = std.fmt.parseFloat(T, clean) catch {
            return self.fail(error.InvalidLiteral, idx, "invalid float literal");
        };
        const bits: U = @bitCast(parsed);
        return floatValue(T, bits);
    }

    /// Validates `_` placement and returns `token` with underscores removed.
    /// One left-to-right pass: the exponent-part state flips at most once, so
    /// each byte is visited a constant number of times regardless of how many
    /// underscores the literal contains.
    fn cleanFloatToken(self: *Parser, token: []const u8, idx: u32) Error![]const u8 {
        var start: usize = 0;
        if (token[0] == '+' or token[0] == '-') start = 1;
        const hex = token.len >= start + 2 and token[start] == '0' and
            (token[start + 1] == 'x' or token[start + 1] == 'X');
        var has_underscore = false;
        var in_exp = false;
        var i: usize = start;
        while (i < token.len) : (i += 1) {
            const c = token[i];
            if ((hex and (c == 'p' or c == 'P')) or (!hex and (c == 'e' or c == 'E'))) {
                in_exp = true;
                continue;
            }
            if (c != '_') continue;
            has_underscore = true;
            if (i == 0 or i + 1 >= token.len) {
                return self.fail(
                    error.InvalidLiteral,
                    idx,
                    "misplaced underscore in float literal",
                );
            }
            const prev_ok = floatDigitOk(token[i - 1], hex, in_exp);
            const next_ok = floatDigitOk(token[i + 1], hex, in_exp);
            if (!prev_ok or !next_ok) {
                return self.fail(
                    error.InvalidLiteral,
                    idx,
                    "misplaced underscore in float literal",
                );
            }
        }
        if (!has_underscore) return token;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        for (token) |c| {
            if (c != '_') try buf.append(self.alloc, c);
        }
        const owned = try buf.toOwnedSlice(self.alloc);
        return owned;
    }
};

fn floatValue(comptime T: type, bits: u64) Value {
    return if (T == f32) .{ .f32 = @as(u32, @truncate(bits)) } else .{ .f64 = bits };
}

fn nanBitsValue(comptime T: type, bits: u64) Value {
    return if (T == f32)
        .{ .f32_nan_bits = @as(u32, @truncate(bits)) }
    else
        .{ .f64_nan_bits = bits };
}

fn parseIntBits(comptime U: type, token: []const u8) Error!U {
    if (token.len == 0) return error.InvalidLiteral;
    var i: usize = 0;
    var negative = false;
    if (token[0] == '+' or token[0] == '-') {
        negative = token[0] == '-';
        i = 1;
    }
    if (i >= token.len) return error.InvalidLiteral;
    var hex = false;
    if (i + 1 < token.len and token[i] == '0' and (token[i + 1] == 'x' or token[i + 1] == 'X')) {
        hex = true;
        i += 2;
    }
    const base: U = if (hex) 16 else 10;
    var acc: U = 0;
    var digits: usize = 0;
    while (i < token.len) : (i += 1) {
        const c = token[i];
        if (c == '_') {
            if (i == 0 or i + 1 >= token.len) return error.InvalidLiteral;
            if (!intDigitOk(token[i - 1], hex) or !intDigitOk(token[i + 1], hex)) {
                return error.InvalidLiteral;
            }
            continue;
        }
        const d = if (hex) hexDigitValue(c) else decimalDigitValue(c);
        const value = d orelse return error.InvalidLiteral;
        acc = acc *% base +% @as(U, value);
        digits += 1;
    }
    if (digits == 0) return error.InvalidLiteral;
    if (negative) acc = 0 -% acc;
    return acc;
}

fn intDigitOk(c: u8, hex: bool) bool {
    if (isDigit(c)) return true;
    return hex and isHexDigit(c);
}

fn floatDigitOk(c: u8, hex: bool, in_exp: bool) bool {
    if (isDigit(c)) return true;
    return hex and !in_exp and isHexDigit(c);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHexDigit(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn decimalDigitValue(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    return null;
}

fn hexDigitValue(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testParse(source: []const u8) !Script {
    return parse(testing.allocator, source);
}

fn expectInvokeAction(action: Action, mod: ?[]const u8, name: []const u8) !void {
    const invoke = switch (action) {
        .invoke => |inv| inv,
        .get => return error.UnexpectedGet,
    };
    try testing.expectEqualStrings(name, invoke.name);
    if (mod) |m| {
        try testing.expectEqualStrings(m, invoke.module_id.?);
    } else {
        try testing.expect(invoke.module_id == null);
    }
}

test "module forms: empty, text, binary, quote, named" {
    const src =
        \\(module)
        \\(module $m)
        \\(module $t (func (export "f") (result i32) (i32.const 1)))
        \\(module binary "\00asm" "\01\00\00\00")
        \\(module $M binary "\00asm\01\00\00\00" "\00")
        \\(module quote "(func)" "(export \"x\" (func))")
        \\(module $q quote "(module)")
    ;
    var script = try testParse(src);
    defer script.deinit();
    const cmds = script.slice();
    try testing.expectEqual(@as(usize, 7), cmds.len);

    try testing.expectEqual(@as(?[]const u8, null), cmds[0].module.id);
    try testing.expect(cmds[0].module.form == .empty);

    try testing.expectEqualStrings("$m", cmds[1].module.id.?);
    try testing.expect(cmds[1].module.form == .empty);

    try testing.expectEqualStrings("$t", cmds[2].module.id.?);
    try testing.expectEqualStrings(
        "(module $t (func (export \"f\") (result i32) (i32.const 1)))",
        cmds[2].module.form.text,
    );

    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 },
        cmds[3].module.form.binary,
    );

    try testing.expectEqualStrings("$M", cmds[4].module.id.?);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x00 },
        cmds[4].module.form.binary,
    );

    try testing.expectEqualStrings("(func)(export \"x\" (func))", cmds[5].module.form.quote);

    try testing.expectEqualStrings("$q", cmds[6].module.id.?);
    try testing.expectEqualStrings("(module)", cmds[6].module.form.quote);
}

test "module definition form keeps raw source" {
    const src =
        \\ (module definition (memory 65536))
        \\ (module $M definition (table 0xffff_ffff funcref))
        \\ (module definition)
    ;
    var parsed = try testParse(src);
    defer parsed.deinit();
    const cmds = parsed.slice();
    try testing.expectEqual(@as(usize, 3), cmds.len);
    try testing.expect(cmds[0].module.form == .text);
    try testing.expectEqualStrings(
        "(module definition (memory 65536))",
        cmds[0].module.form.text,
    );
    try testing.expectEqualStrings("$M", cmds[1].module.id.?);
    try testing.expect(cmds[1].module.form == .text);
    try testing.expectEqualStrings(
        "(module $M definition (table 0xffff_ffff funcref))",
        cmds[1].module.form.text,
    );
    try testing.expect(cmds[2].module.form == .empty);
}

test "comment-spliced module forms and underscore unicode escapes" {
    const src =
        \\ ( ;;comment
        \\ module;;comment
        \\ );;comment
        \\ (;comment;)((;comment;)
        \\ (;comment;)module(;comment;)
        \\ (;comment;))(;comment;)
        \\ (module (func (export "\u{1_F600}") (result i32) (i32.const 1)))
        \\ (assert_return (invoke "\u{1_F600}") (i32.const 1))
    ;
    var parsed = try testParse(src);
    defer parsed.deinit();
    const cmds = parsed.slice();
    try testing.expectEqual(@as(usize, 4), cmds.len);
    try testing.expect(cmds[0].module.form == .empty);
    try testing.expect(cmds[1].module.form == .empty);
    try testing.expect(cmds[2].module.form == .text);
    try testing.expectEqualStrings("\xf0\x9f\x98\x80", cmds[3].action().?.name());
}

test "register, invoke, get and input/output/meta" {
    const src =
        \\(register "foo")
        \\(register "bar" $M)
        \\(invoke "f")
        \\(invoke $M "g" (i32.const 1) (i64.const 2))
        \\(get "glob")
        \\(get $M "glob")
        \\(input "in.txt" (module))
        \\(output "out.txt" (module))
        \\(meta "ignored")
        \\(register "after")
    ;
    var script = try testParse(src);
    defer script.deinit();
    var it = script.iterator();
    const first = it.next().?;
    try testing.expectEqualStrings("foo", first.register.name);
    try testing.expect(first.register.module_id == null);

    const second = it.next().?;
    try testing.expectEqualStrings("bar", second.register.name);
    try testing.expectEqualStrings("$M", second.register.module_id.?);

    const third = it.next().?;
    try expectInvokeAction(third.action().?, null, "f");
    try testing.expectEqual(@as(usize, 0), third.action().?.args().len);

    const fourth = it.next().?;
    try expectInvokeAction(fourth.action().?, "$M", "g");
    try testing.expectEqual(@as(usize, 2), fourth.action().?.args().len);
    try testing.expectEqual(@as(i32, 1), fourth.action().?.args()[0].i32);
    try testing.expectEqual(@as(i64, 2), fourth.action().?.args()[1].i64);

    const fifth = it.next().?;
    try testing.expectEqualStrings("glob", fifth.get.name);
    try testing.expect(fifth.get.module_id == null);

    const sixth = it.next().?;
    try testing.expectEqualStrings("glob", sixth.get.name);
    try testing.expectEqualStrings("$M", sixth.get.module_id.?);

    const seventh = it.next().?;
    try testing.expectEqualStrings("(input \"in.txt\" (module))", seventh.input.raw);

    const eighth = it.next().?;
    try testing.expectEqualStrings("(output \"out.txt\" (module))", eighth.output.raw);

    const ninth = it.next().?;
    try testing.expectEqualStrings("after", ninth.register.name);
    try testing.expect(it.next() == null);
}

test "integer literals: decimal, hex, underscores, wrapping" {
    const src =
        \\(assert_return (invoke "f"
        \\  (i32.const 0) (i32.const -1) (i32.const 4294967295)
        \\  (i32.const 0x7fffffff) (i32.const 0x80000000)
        \\  (i32.const -0x80000000) (i32.const 0xffff_ffff)
        \\  (i32.const 0_123_456_789) (i32.const +42)
        \\  (i64.const 0xffffffffffffffff)
        \\  (i64.const -0x8000000000000000)
        \\  (i64.const 9223372036854775807))
        \\  (i32.const 1))
    ;
    var script = try testParse(src);
    defer script.deinit();
    const ret = script.slice()[0].assert_return;
    const args = ret.action.invoke.args;
    try testing.expectEqual(@as(usize, 12), args.len);
    try testing.expectEqual(@as(i32, 0), args[0].i32);
    try testing.expectEqual(@as(i32, -1), args[1].i32);
    try testing.expectEqual(@as(i32, -1), args[2].i32);
    try testing.expectEqual(@as(i32, 0x7fffffff), args[3].i32);
    try testing.expectEqual(@as(i32, -0x80000000), args[4].i32);
    try testing.expectEqual(@as(i32, -0x80000000), args[5].i32);
    try testing.expectEqual(@as(i32, -1), args[6].i32);
    try testing.expectEqual(@as(i32, 123456789), args[7].i32);
    try testing.expectEqual(@as(i32, 42), args[8].i32);
    try testing.expectEqual(@as(i64, -1), args[9].i64);
    try testing.expectEqual(@as(i64, -0x8000000000000000), args[10].i64);
    try testing.expectEqual(@as(i64, 0x7fffffffffffffff), args[11].i64);
    try testing.expectEqual(@as(i32, 1), ret.expected[0].i32);
}

test "float literals: decimal, exponent, hex, inf, underscores" {
    const src =
        \\(assert_return (invoke "f"
        \\  (f32.const 0.0) (f32.const -0.0) (f32.const 1.1)
        \\  (f32.const 1e20) (f32.const 0x1.921fb6p+2)
        \\  (f32.const 0x1p-149) (f32.const 0x1.fffffep127)
        \\  (f32.const inf) (f32.const -inf)
        \\  (f32.const 0x0123456789ABCDEF))
        \\  (f64.const 3.141592653589793)
        \\  (f64.const 0x1.921fb54442d18p+1)
        \\  (f64.const 1e-300)
        \\  (f64.const -0x0.0000000000001p-1022)
        \\  (f64.const +0.0e0)
        \\  (f64.const 0_1_2_3.4_5e+0_1)
        \\  (f64.const inf))
    ;
    var script = try testParse(src);
    defer script.deinit();
    const ret = script.slice()[0].assert_return;
    const args = ret.action.invoke.args;
    try testing.expectEqual(@as(usize, 10), args.len);
    try testing.expectEqual(@as(u32, 0x00000000), args[0].f32);
    try testing.expectEqual(@as(u32, 0x80000000), args[1].f32);
    try testing.expectEqual(@as(u32, 0x3f8ccccd), args[2].f32);
    try testing.expectEqual(@as(u32, @bitCast(@as(f32, 1e20))), args[3].f32);
    try testing.expectEqual(@as(u32, 0x40c90fdb), args[4].f32);
    try testing.expectEqual(@as(u32, 0x00000001), args[5].f32);
    try testing.expectEqual(@as(u32, 0x7f7fffff), args[6].f32);
    try testing.expectEqual(@as(u32, 0x7f800000), args[7].f32);
    try testing.expectEqual(@as(u32, 0xff800000), args[8].f32);
    try testing.expectEqual(@as(u32, 0x5b91a2b4), args[9].f32);

    try testing.expectEqual(@as(u64, 0x400921fb54442d18), ret.expected[0].f64);
    try testing.expectEqual(@as(u64, 0x400921fb54442d18), ret.expected[1].f64);
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 1e-300))), ret.expected[2].f64);
    try testing.expectEqual(@as(u64, 0x8000000000000001), ret.expected[3].f64);
    try testing.expectEqual(@as(u64, 0), ret.expected[4].f64);
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 123.45e1))), ret.expected[5].f64);
    try testing.expectEqual(@as(u64, 0x7ff0000000000000), ret.expected[6].f64);
}

test "long float token with underscores validates in a single pass" {
    const gpa = testing.allocator;
    const pairs: usize = 50_000;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "(invoke \"f\" (f64.const 0");
    for (0..pairs) |_| try src.appendSlice(gpa, "_0");
    try src.appendSlice(gpa, ".0))");
    try testing.expect(src.items.len > 100_000);

    var parsed = try testParse(src.items);
    defer parsed.deinit();
    const value = parsed.slice()[0].invoke.args[0];
    try testing.expectEqual(@as(u64, 0), value.f64);

    // A long token that fails at the final underscore still scans linearly.
    var bad: std.ArrayList(u8) = .empty;
    defer bad.deinit(gpa);
    try bad.appendSlice(gpa, "(invoke \"f\" (f64.const 1e1");
    for (0..pairs) |_| try bad.appendSlice(gpa, "_0");
    try bad.appendSlice(gpa, "_))");
    try testing.expectError(error.InvalidLiteral, testParse(bad.items));

    // Underscores in the exponent still require digits on both sides.
    var exp_ok = try testParse("(invoke \"f\" (f64.const 0x1_fp1_0) (f64.const 1e1_0))");
    defer exp_ok.deinit();
    try testing.expectEqual(
        @as(u64, @bitCast(@as(f64, 31744.0))),
        exp_ok.slice()[0].invoke.args[0].f64,
    );
    try testing.expectEqual(
        @as(u64, @bitCast(@as(f64, 1e10))),
        exp_ok.slice()[0].invoke.args[1].f64,
    );
    try testing.expectError(
        error.InvalidLiteral,
        testParse("(invoke \"f\" (f64.const 1e_10))"),
    );
    try testing.expectError(
        error.InvalidLiteral,
        testParse("(invoke \"f\" (f64.const 0x1p1_e2))"),
    );
}

test "NaN literals and expected patterns" {
    const src =
        \\(assert_return (invoke "f"
        \\  (f32.const nan) (f32.const -nan)
        \\  (f32.const nan:0x200000) (f32.const -nan:0x200000)
        \\  (f64.const nan) (f64.const -nan)
        \\  (f64.const nan:0x4000000000000))
        \\  (f32.const nan:canonical)
        \\  (f32.const nan:arithmetic)
        \\  (f32.const nan:0x0f1e2)
        \\  (f32.const -nan:0x7f_ffff)
        \\  (f64.const nan:canonical)
        \\  (f64.const nan:arithmetic)
        \\  (f64.const nan:0x0123456789abc))
    ;
    var script = try testParse(src);
    defer script.deinit();
    const ret = script.slice()[0].assert_return;
    const args = ret.action.invoke.args;
    try testing.expectEqual(@as(u32, 0x7fc00000), args[0].f32);
    try testing.expectEqual(@as(u32, 0xffc00000), args[1].f32);
    try testing.expectEqual(@as(u32, 0x7fa00000), args[2].f32_nan_bits);
    try testing.expectEqual(@as(u32, 0xffa00000), args[3].f32_nan_bits);
    try testing.expectEqual(@as(u64, 0x7ff8000000000000), args[4].f64);
    try testing.expectEqual(@as(u64, 0xfff8000000000000), args[5].f64);
    try testing.expectEqual(@as(u64, 0x7ff4000000000000), args[6].f64_nan_bits);

    try testing.expect(ret.expected[0] == .f32_nan_canonical);
    try testing.expect(ret.expected[1] == .f32_nan_arithmetic);
    try testing.expectEqual(@as(u32, 0x7f80f1e2), ret.expected[2].f32_nan_bits);
    try testing.expectEqual(@as(u32, 0xffff_ffff), ret.expected[3].f32_nan_bits);
    try testing.expect(ret.expected[4] == .f64_nan_canonical);
    try testing.expect(ret.expected[5] == .f64_nan_arithmetic);
    try testing.expectEqual(
        @as(u64, 0x7ff0123456789abc),
        ret.expected[6].f64_nan_bits,
    );
}

test "reference literals" {
    const src =
        \\(assert_return (invoke "f"
        \\  (ref.null func) (ref.func $f) (ref.func 3) (ref.extern 42))
        \\  (ref.null func)
        \\  (ref.func $g)
        \\  (ref.func)
        \\  (ref.null extern)
        \\  (ref.extern 7))
    ;
    var script = try testParse(src);
    defer script.deinit();
    const ret = script.slice()[0].assert_return;
    const args = ret.action.invoke.args;
    try testing.expect(args[0] == .funcref_null);
    try testing.expectEqualStrings("$f", args[1].funcref_ref.name);
    try testing.expectEqual(@as(u32, 3), args[2].funcref_ref.index);
    try testing.expectEqual(@as(u64, 42), args[3].externref);

    try testing.expect(ret.expected[0] == .funcref_null);
    try testing.expectEqualStrings("$g", ret.expected[1].funcref_ref.name);
    try testing.expect(ret.expected[2].funcref_ref == .any);
    try testing.expect(ret.expected[3] == .externref_null);
    try testing.expectEqual(@as(u64, 7), ret.expected[4].externref);
}

test "multi-value results and either" {
    const src =
        \\(assert_return (invoke "pair" (i32.const 1))
        \\  (i32.const 2) (i64.const 3) (f32.const 4.0))
        \\(assert_return (invoke "grow")
        \\  (either (i32.const -1) (i32.const 1)))
    ;
    var script = try testParse(src);
    defer script.deinit();
    const first = script.slice()[0].assert_return;
    try testing.expectEqual(@as(usize, 3), first.expected.len);
    try testing.expectEqual(@as(i32, 2), first.expected[0].i32);
    try testing.expectEqual(@as(i64, 3), first.expected[1].i64);
    try testing.expectEqual(@as(u32, 0x40800000), first.expected[2].f32);

    const second = script.slice()[1].assert_return;
    try testing.expectEqual(@as(usize, 1), second.expected.len);
    const alts = second.expected[0].either;
    try testing.expectEqual(@as(usize, 2), alts.len);
    try testing.expectEqual(@as(i32, -1), alts[0].i32);
    try testing.expectEqual(@as(i32, 1), alts[1].i32);
}

test "assert_return on get, assert_trap with line and module, assert_exhaustion" {
    const src =
        \\(assert_return (get "e") (i32.const 42))
        \\(assert_return (get $M "e") (i32.const 43))
        \\(assert_trap (invoke "div" (i32.const 1) (i32.const 0)) "integer divide by zero")
        \\(assert_trap (invoke "div" (i32.const 1) (i32.const 0)) "integer divide by zero" 17)
        \\(assert_trap (module (memory 0) (data (i32.const 0) "a")) "out of bounds memory access")
        \\(assert_exhaustion (invoke "runaway") "call stack exhausted")
    ;
    var script = try testParse(src);
    defer script.deinit();
    const cmds = script.slice();
    try testing.expectEqual(@as(usize, 6), cmds.len);

    const get1 = cmds[0].assert_return;
    try testing.expectEqualStrings("e", get1.action.get.name);
    try testing.expect(get1.action.get.module_id == null);
    try testing.expectEqual(@as(i32, 42), get1.expected[0].i32);

    const get2 = cmds[1].assert_return;
    try testing.expectEqualStrings("$M", get2.action.get.module_id.?);
    try testing.expectEqualStrings("e", get2.action.get.name);

    const trap1 = cmds[2].assert_trap;
    try expectInvokeAction(trap1.target.action, null, "div");
    try testing.expectEqualStrings("integer divide by zero", trap1.message);
    try testing.expect(trap1.line == null);

    const trap2 = cmds[3].assert_trap;
    try testing.expectEqual(@as(?u32, 17), trap2.line);

    const trap3 = cmds[4].assert_trap;
    try testing.expect(trap3.target == .module);
    try testing.expect(trap3.target.module.form == .text);
    try testing.expectEqualStrings(
        "out of bounds memory access",
        trap3.message,
    );

    const exh = cmds[5].assert_exhaustion;
    try expectInvokeAction(exh.action, null, "runaway");
    try testing.expectEqualStrings("call stack exhausted", exh.message);
}

test "assert_invalid, assert_malformed, assert_unlinkable, assert_uninstantiable" {
    const src =
        \\(assert_invalid (module (func (result i32))) "type mismatch")
        \\(assert_malformed (module quote "(func") "unexpected end")
        \\(assert_malformed (module binary "\00asm") "unexpected end")
        \\(assert_malformed (module (func)) "unexpected token")
        \\(assert_unlinkable (module (import "a" "b" (func))) "unknown import")
        \\(assert_uninstantiable (module (func (unreachable)) (start 0)) "unreachable")
    ;
    var script = try testParse(src);
    defer script.deinit();
    const cmds = script.slice();
    try testing.expectEqual(@as(usize, 6), cmds.len);

    const invalid = cmds[0].assert_invalid;
    try testing.expect(invalid.module.form == .text);
    try testing.expectEqualStrings("type mismatch", invalid.message);

    const malformed_quote = cmds[1].assert_malformed;
    try testing.expectEqual(MalformedKind.quote, malformed_quote.kind);
    try testing.expectEqualStrings("(func", malformed_quote.module.form.quote);
    try testing.expectEqualStrings("unexpected end", malformed_quote.message);

    const malformed_binary = cmds[2].assert_malformed;
    try testing.expectEqual(MalformedKind.binary, malformed_binary.kind);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x61, 0x73, 0x6d },
        malformed_binary.module.form.binary,
    );

    const malformed_text = cmds[3].assert_malformed;
    try testing.expectEqual(MalformedKind.text, malformed_text.kind);

    try testing.expectEqualStrings("unknown import", cmds[4].assert_unlinkable.message);
    try testing.expectEqualStrings("unreachable", cmds[5].assert_uninstantiable.message);
}

test "action helper and inline field access" {
    const src =
        \\(invoke $m "f" (i32.const 1))
        \\(get "g")
        \\(assert_return (invoke "h") (i32.const 0))
        \\(assert_trap (module) "trap")
        \\(module)
    ;
    var script = try testParse(src);
    defer script.deinit();
    const cmds = script.slice();
    const action0 = cmds[0].action().?;
    try testing.expectEqualStrings("$m", action0.moduleId().?);
    try testing.expectEqualStrings("f", action0.name());
    try testing.expectEqual(@as(usize, 1), action0.args().len);

    const action1 = cmds[1].action().?;
    try testing.expect(action1.moduleId() == null);
    try testing.expectEqualStrings("g", action1.name());
    try testing.expectEqual(@as(usize, 0), action1.args().len);

    try testing.expectEqualStrings("h", cmds[2].action().?.name());
    try testing.expect(cmds[3].action() == null);
    try testing.expect(cmds[4].action() == null);
}

test "parse from an existing sexpr tree" {
    const src = "(module $M) (invoke \"f\" (i32.const 7))";
    var tree = try sexpr.parse(testing.allocator, src);
    defer tree.deinit();
    var script = try fromTree(testing.allocator, &tree, src);
    defer script.deinit();
    try testing.expectEqual(@as(usize, 2), script.commands.len);
    try testing.expectEqualStrings("$M", script.commands[0].module.id.?);
    try testing.expectEqual(@as(i32, 7), script.commands[1].invoke.args[0].i32);
}

test "diagnostics and errors" {
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.UnknownCommand,
        parseWithDiagnostic(testing.allocator, "(bogus)", &diag),
    );
    try testing.expectEqualStrings("unknown command", diag.message);
    try testing.expectEqual(@as(u32, 0), diag.offset);

    try testing.expectError(
        error.InvalidLiteral,
        parseWithDiagnostic(testing.allocator, "(invoke \"f\" (i32.const 0x))", &diag),
    );
    try testing.expectEqualStrings("invalid i32 literal", diag.message);
    try testing.expectEqual(@as(u32, 23), diag.offset);

    try testing.expectError(
        error.InvalidLiteral,
        parseWithDiagnostic(testing.allocator, "(invoke \"f\" (f32.const 1__0))", &diag),
    );
    try testing.expectEqualStrings("misplaced underscore in float literal", diag.message);

    try testing.expectError(
        error.InvalidLiteral,
        parseWithDiagnostic(testing.allocator, "(invoke \"f\" (f32.const nan:0x0))", &diag),
    );
    try testing.expectEqualStrings("NaN payload out of range", diag.message);

    try testing.expectError(
        error.Unsupported,
        parseWithDiagnostic(testing.allocator, "(invoke \"f\" (v128.const i32x4 0 0 0 0))", &diag),
    );
    try testing.expectEqualStrings("unsupported constant form", diag.message);

    try testing.expectError(
        error.UnexpectedToken,
        parseWithDiagnostic(testing.allocator, "(invoke \"f\" (i32.const))", &diag),
    );

    // sexpr errors propagate and fill the diagnostic.
    try testing.expectError(
        error.UnexpectedEnd,
        parseWithDiagnostic(testing.allocator, "(module", &diag),
    );
    try testing.expectEqualStrings("UnexpectedEnd", diag.message);
}

fn readCorpusFile(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    const prefixes = [_][]const u8{ "test/testsuite/", "testsuite/", "../testsuite/" };
    for (prefixes) |prefix| {
        const path = try alloc.alloc(u8, prefix.len + name.len);
        defer alloc.free(path);
        @memcpy(path[0..prefix.len], prefix);
        @memcpy(path[prefix.len..], name);
        const data = std.Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            alloc,
            .limited(1 << 20),
        ) catch |err| {
            if (err == error.FileNotFound) continue;
            return err;
        };
        return data;
    }
    return error.FileNotFound;
}

test "real testsuite files: i32.wast, br_table.wast, binary.wast" {
    const i32_src = try readCorpusFile(testing.allocator, "i32.wast");
    defer testing.allocator.free(i32_src);
    var i32_script = try testParse(i32_src);
    defer i32_script.deinit();
    var counts: [5]usize = .{ 0, 0, 0, 0, 0 };
    for (i32_script.slice()) |cmd| switch (cmd) {
        .module => counts[0] += 1,
        .assert_return => counts[1] += 1,
        .assert_trap => counts[2] += 1,
        .assert_invalid => counts[3] += 1,
        .assert_malformed => counts[4] += 1,
        else => return error.UnexpectedCommand,
    };
    try testing.expectEqual(@as(usize, 1), counts[0]);
    try testing.expectEqual(@as(usize, 364), counts[1]);
    try testing.expectEqual(@as(usize, 10), counts[2]);
    try testing.expectEqual(@as(usize, 83), counts[3]);
    try testing.expectEqual(@as(usize, 2), counts[4]);

    const br_src = try readCorpusFile(testing.allocator, "br_table.wast");
    defer testing.allocator.free(br_src);
    var br_script = try testParse(br_src);
    defer br_script.deinit();
    var br_counts: [4]usize = .{ 0, 0, 0, 0 };
    for (br_script.slice()) |cmd| switch (cmd) {
        .module => br_counts[0] += 1,
        .assert_return => br_counts[1] += 1,
        .assert_invalid => br_counts[2] += 1,
        .assert_malformed => br_counts[3] += 1,
        else => return error.UnexpectedCommand,
    };
    try testing.expectEqual(@as(usize, 1), br_counts[0]);
    try testing.expectEqual(@as(usize, 161), br_counts[1]);
    try testing.expectEqual(@as(usize, 24), br_counts[2]);
    try testing.expectEqual(@as(usize, 2), br_counts[3]);

    const bin_src = try readCorpusFile(testing.allocator, "binary.wast");
    defer testing.allocator.free(bin_src);
    var bin_script = try testParse(bin_src);
    defer bin_script.deinit();
    var bin_counts: [3]usize = .{ 0, 0, 0 };
    for (bin_script.slice()) |cmd| switch (cmd) {
        .module => bin_counts[0] += 1,
        .assert_malformed => bin_counts[1] += 1,
        .assert_invalid => bin_counts[2] += 1,
        else => return error.UnexpectedCommand,
    };
    try testing.expectEqual(@as(usize, 20), bin_counts[0]);
    try testing.expectEqual(@as(usize, 108), bin_counts[1]);
    try testing.expectEqual(@as(usize, 1), bin_counts[2]);
    // The first top-level module is the 8-byte wasm header.
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 },
        bin_script.commands[0].module.form.binary,
    );
}
