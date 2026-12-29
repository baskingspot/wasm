//! WAST conformance runner.
//!
//! Drives `script.zig` commands against the `wasm` library: assembles text
//! modules with `wasm-tools parse`, links `spectest` and registered modules,
//! and checks each assertion. Pure helpers (value matching, trap mapping, skip
//! parsing, line lookup) are unit tested at the bottom.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const wasm = @import("wasm");

const script = @import("script.zig");
const sexpr = @import("sexpr.zig");

/// Built from `spectest.wat`, which describes it.
const spectest_wasm = @embedFile("spectest.wasm");

pub const empty_module_bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 1, 0, 0, 0 };

pub const runner_limits: wasm.Limits = .{
    .fuel = 2_000_000_000,
    .max_pages = 65536,
    .max_call_depth = 512,
    .max_values = 65536,
    .max_table_elements = 65536,
};

// ---------------------------------------------------------------------------
// Skip list
// ---------------------------------------------------------------------------

pub const SkipEntry = struct {
    path: []const u8,
    line: ?u32 = null,
    reason: []const u8 = "",
    /// Set when the entry skips something. A full run rejects unused entries,
    /// so a stale line cannot sit in the list and later hide another command.
    used: bool = false,
};

const SkipPath = struct { path: []const u8, line: ?u32 };

fn allDigits(s: []const u8) bool {
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn splitSkipPath(token: []const u8) SkipPath {
    if (std.mem.findScalarLast(u8, token, ':')) |idx| {
        const suffix = token[idx + 1 ..];
        if (suffix.len > 0 and allDigits(suffix)) {
            if (std.fmt.parseInt(u32, suffix, 10)) |n| {
                return .{ .path = token[0..idx], .line = n };
            } else |_| {}
        }
    }
    return .{ .path = token, .line = null };
}

/// Parses skip-list text. Entries borrow `text`; the returned slice is owned
/// by `gpa`. Lines are `path<TAB>reason` or `path:line<TAB>reason`; blank
/// lines and lines starting with `#` are ignored.
pub fn parseSkipList(gpa: Allocator, text: []const u8) ![]SkipEntry {
    var list: std.ArrayList(SkipEntry) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const tab = std.mem.findScalar(u8, line, '\t');
        const path_token = std.mem.trim(u8, if (tab) |t| line[0..t] else line, " \t");
        const reason = if (tab) |t| std.mem.trimStart(u8, line[t + 1 ..], " \t") else "";
        if (path_token.len == 0) continue;
        const parsed = splitSkipPath(path_token);
        try list.append(gpa, .{ .path = parsed.path, .line = parsed.line, .reason = reason });
    }
    return list.toOwnedSlice(gpa);
}

pub fn fileSkipReason(skips: []SkipEntry, rel_path: []const u8) ?[]const u8 {
    for (skips) |*entry| {
        if (entry.line != null) continue;
        if (!std.mem.eql(u8, entry.path, rel_path)) continue;
        entry.used = true;
        return entry.reason;
    }
    return null;
}

/// A line entry skips only the command that starts on that line.
pub fn commandSkipReason(
    skips: []SkipEntry,
    rel_path: []const u8,
    start_line: u32,
) ?[]const u8 {
    for (skips) |*entry| {
        const line = entry.line orelse continue;
        if (line != start_line) continue;
        if (!std.mem.eql(u8, entry.path, rel_path)) continue;
        entry.used = true;
        return entry.reason;
    }
    return null;
}

/// Names a script the way the skip list and the baseline do: relative to
/// `test/testsuite/` for the vendored suite, and relative to the repository
/// root for the other fixture directories.
pub fn skipRelativePath(path: []const u8) []const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (std.mem.startsWith(u8, p, "test/testsuite/")) return p["test/testsuite/".len..];
    const marker = "/test/testsuite/";
    if (std.mem.find(u8, p, marker)) |idx| return p[idx + marker.len ..];
    for ([_][]const u8{ "/test/spec/", "/test/wast/" }) |root| {
        if (std.mem.find(u8, p, root)) |idx| return p[idx + 1 ..];
    }
    return p;
}

// ---------------------------------------------------------------------------
// Line lookup
// ---------------------------------------------------------------------------

pub const LineIndex = struct {
    starts: []u32,

    pub fn init(gpa: Allocator, source: []const u8) !LineIndex {
        var starts: std.ArrayList(u32) = .empty;
        errdefer starts.deinit(gpa);
        try starts.append(gpa, 0);
        for (source, 0..) |byte, i| {
            if (byte != '\n') continue;
            if (i + 1 > std.math.maxInt(u32)) break;
            try starts.append(gpa, @intCast(i + 1));
        }
        return .{ .starts = try starts.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *LineIndex, gpa: Allocator) void {
        gpa.free(self.starts);
        self.* = undefined;
    }

    /// 1-based line number containing `offset`.
    pub fn lineAt(self: *const LineIndex, offset: usize) u32 {
        const capped: u32 = @intCast(@min(offset, @as(usize, std.math.maxInt(u32))));
        var lo: usize = 0;
        var hi: usize = self.starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.starts[mid] <= capped) lo = mid else hi = mid;
        }
        return @intCast(lo + 1);
    }
};

/// Root node indices for script commands. `script.zig` drops `(meta ...)`
/// roots, so align by skipping those here.
pub fn alignCommandRoots(gpa: Allocator, tree: *const sexpr.Tree) ![]u32 {
    var roots: std.ArrayList(u32) = .empty;
    errdefer roots.deinit(gpa);
    for (tree.roots) |root| {
        if (tree.head(root)) |head| {
            if (std.mem.eql(u8, head, "meta")) continue;
        }
        try roots.append(gpa, root);
    }
    return roots.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Module-form and auto-skip helpers
// ---------------------------------------------------------------------------

pub fn moduleFormAutoSkip(form: script.ModuleForm.Form) ?[]const u8 {
    return switch (form) {
        .quote => "module quote form is not supported",
        else => null,
    };
}

pub fn commandAutoSkip(cmd: script.Command) ?[]const u8 {
    return switch (cmd) {
        .input, .output => "input/output directive is not supported",
        .module => |m| moduleFormAutoSkip(m.form),
        .assert_malformed => |a| switch (a.module.form) {
            .binary => null,
            .text, .quote, .empty => "assert_malformed of text/quoted module",
        },
        .assert_invalid => |a| moduleFormAutoSkip(a.module.form),
        .assert_unlinkable => |a| moduleFormAutoSkip(a.module.form),
        .assert_uninstantiable => |a| moduleFormAutoSkip(a.module.form),
        .assert_trap => |a| switch (a.target) {
            .module => |m| moduleFormAutoSkip(m.form),
            .action => null,
        },
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Value comparison and trap mapping
// ---------------------------------------------------------------------------

pub fn isArithmeticNan32(bits: u32) bool {
    return (bits & 0x7f80_0000) == 0x7f80_0000 and (bits & 0x0040_0000) != 0;
}

pub fn isArithmeticNan64(bits: u64) bool {
    return (bits & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000 and
        (bits & 0x0008_0000_0000_0000) != 0;
}

fn nameWithoutDollar(name: []const u8) []const u8 {
    if (name.len > 0 and name[0] == '$') return name[1..];
    return name;
}

pub fn resolveFuncByName(module: *const wasm.Module, script_name: []const u8) ?u32 {
    const bare = nameWithoutDollar(script_name);
    const raw = module.raw;
    const count: u32 = raw.import_func_count + @as(u32, @intCast(raw.func_type_indices.len));
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const fn_name = module.functionName(i) orelse continue;
        if (std.mem.eql(u8, fn_name, bare) or std.mem.eql(u8, fn_name, script_name)) return i;
    }
    return null;
}

fn isNullRef(ref: ?wasm.FuncRef) bool {
    return ref == null;
}

/// Resolves a script `ref.func` operand to a function of the instance the
/// action ran on. Null when that instance has no such function.
fn resolveRef(handle: ?*const Handle, ref: script.Ref) ?wasm.FuncRef {
    const h = handle orelse return null;
    const index = switch (ref) {
        .any => return null,
        .index => |index| index,
        .name => |name| resolveFuncByName(h.module, name) orelse return null,
    };
    return h.inst.funcRef(index);
}

/// `handle` is the instance that produced `actual`; it gives `ref.func`
/// expectations their owner.
pub fn valueMatches(
    actual: wasm.Value,
    expected: script.Value,
    handle: ?*const Handle,
) bool {
    return switch (expected) {
        .either => |alts| blk: {
            for (alts) |alt| {
                if (valueMatches(actual, alt, handle)) break :blk true;
            }
            break :blk false;
        },
        .i32 => |want| switch (actual) {
            .i32 => |got| got == want,
            else => false,
        },
        .i64 => |want| switch (actual) {
            .i64 => |got| got == want,
            else => false,
        },
        .f32 => |want| switch (actual) {
            .f32 => |got| @as(u32, @bitCast(got)) == want,
            else => false,
        },
        .f64 => |want| switch (actual) {
            .f64 => |got| @as(u64, @bitCast(got)) == want,
            else => false,
        },
        .f32_nan_canonical => switch (actual) {
            .f32 => |got| @as(u32, @bitCast(got)) == 0x7fc0_0000,
            else => false,
        },
        .f64_nan_canonical => switch (actual) {
            .f64 => |got| @as(u64, @bitCast(got)) == 0x7ff8_0000_0000_0000,
            else => false,
        },
        .f32_nan_arithmetic => switch (actual) {
            .f32 => |got| isArithmeticNan32(@bitCast(got)),
            else => false,
        },
        .f64_nan_arithmetic => switch (actual) {
            .f64 => |got| isArithmeticNan64(@bitCast(got)),
            else => false,
        },
        .f32_nan_bits => |want| switch (actual) {
            .f32 => |got| @as(u32, @bitCast(got)) == want,
            else => false,
        },
        .f64_nan_bits => |want| switch (actual) {
            .f64 => |got| @as(u64, @bitCast(got)) == want,
            else => false,
        },
        .funcref_null => switch (actual) {
            .funcref => |got| isNullRef(got),
            else => false,
        },
        .funcref_ref => |want| switch (actual) {
            .funcref => |got| switch (want) {
                .any => !isNullRef(got),
                .index, .name => blk: {
                    const ref = resolveRef(handle, want) orelse break :blk false;
                    break :blk got == ref;
                },
            },
            else => false,
        },
        .externref_null, .externref => false,
    };
}

pub fn isTrapError(err: anyerror) bool {
    return switch (err) {
        error.Unreachable,
        error.MemoryOutOfBounds,
        error.TableOutOfBounds,
        error.IntegerDivideByZero,
        error.IntegerOverflow,
        error.InvalidConversionToInteger,
        error.IndirectCallTypeMismatch,
        error.UndefinedElement,
        error.UninitializedElement,
        error.CallDepthExhausted,
        error.OperandStackExhausted,
        error.FuelExhausted,
        error.HostTrap,
        => true,
        else => false,
    };
}

pub fn trapFromError(err: anyerror) ?wasm.Trap {
    return switch (err) {
        error.Unreachable => error.Unreachable,
        error.MemoryOutOfBounds => error.MemoryOutOfBounds,
        error.TableOutOfBounds => error.TableOutOfBounds,
        error.IntegerDivideByZero => error.IntegerDivideByZero,
        error.IntegerOverflow => error.IntegerOverflow,
        error.InvalidConversionToInteger => error.InvalidConversionToInteger,
        error.IndirectCallTypeMismatch => error.IndirectCallTypeMismatch,
        error.UndefinedElement => error.UndefinedElement,
        error.UninitializedElement => error.UninitializedElement,
        error.CallDepthExhausted => error.CallDepthExhausted,
        error.OperandStackExhausted => error.OperandStackExhausted,
        error.FuelExhausted => error.FuelExhausted,
        error.HostTrap => error.HostTrap,
        else => null,
    };
}

pub fn isValidateError(err: anyerror) bool {
    return switch (err) {
        error.TypeMismatch,
        error.StackUnderflow,
        error.StackNotEmpty,
        error.UnknownType,
        error.UnknownFunc,
        error.UnknownTable,
        error.UnknownMemory,
        error.UnknownGlobal,
        error.UnknownLocal,
        error.UnknownLabel,
        error.UnknownDataSegment,
        error.UnknownElemSegment,
        error.ImmutableGlobal,
        error.BadAlignment,
        error.BadBlockType,
        error.BadConstExpr,
        error.ConstantOutOfRange,
        error.MultipleMemories,
        error.ExternRefUnsupported,
        error.NestingTooDeep,
        error.BadMemoryIndex,
        error.BadTableIndex,
        error.MultiTableUnsupported,
        error.BadOpcode,
        error.BadLeb128,
        error.UnexpectedEnd,
        error.BadValtype,
        error.TooManyLocals,
        error.BadLimits,
        error.SimdUnsupported,
        error.AtomicsUnsupported,
        error.TailCallUnsupported,
        error.GcUnsupported,
        error.ExceptionsUnsupported,
        error.Memory64Unsupported,
        => true,
        else => false,
    };
}

pub fn isDecodeError(err: anyerror) bool {
    return switch (err) {
        error.UnexpectedEnd,
        error.BadMagic,
        error.BadVersion,
        error.ComponentUnsupported,
        error.BadSectionOrder,
        error.DuplicateSection,
        error.SectionTooLarge,
        error.BadLeb128,
        error.BadValtype,
        error.BadFuncType,
        error.BadLimits,
        error.BadRefType,
        error.BadUtf8,
        error.BadElemKind,
        error.BadDataKind,
        error.BadMemArg,
        error.BadOpcode,
        error.BadConstExpr,
        error.CodeSizeMismatch,
        error.TrailingBytes,
        error.TooManyLocals,
        error.SimdUnsupported,
        error.AtomicsUnsupported,
        error.ThreadsUnsupported,
        error.GcUnsupported,
        error.ExceptionsUnsupported,
        error.TailCallUnsupported,
        error.Memory64Unsupported,
        error.UnsupportedExternRef,
        error.DataCountMismatch,
        error.DataCountRequired,
        => true,
        else => false,
    };
}

fn lowerCopy(buf: []u8, message: []const u8) []const u8 {
    const len = @min(buf.len, message.len);
    for (message[0..len], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..len];
}

/// Maps an expected trap message to our `Trap` name. Messages with no mapping
/// accept any trap error.
pub fn trapMatches(message: []const u8, trap: anyerror) bool {
    var buf: [256]u8 = undefined;
    const lower = lowerCopy(&buf, message);
    if (std.mem.find(u8, lower, "unreachable") != null) {
        return trap == error.Unreachable;
    }
    if (std.mem.find(u8, lower, "integer divide by zero") != null) {
        return trap == error.IntegerDivideByZero;
    }
    if (std.mem.find(u8, lower, "integer overflow") != null) {
        return trap == error.IntegerOverflow;
    }
    if (std.mem.find(u8, lower, "invalid conversion to integer") != null) {
        return trap == error.InvalidConversionToInteger;
    }
    if (std.mem.find(u8, lower, "undefined element") != null) {
        return trap == error.UndefinedElement;
    }
    if (std.mem.find(u8, lower, "uninitialized element") != null) {
        return trap == error.UninitializedElement;
    }
    if (std.mem.find(u8, lower, "indirect call type mismatch") != null) {
        return trap == error.IndirectCallTypeMismatch;
    }
    if (std.mem.find(u8, lower, "call stack exhausted") != null or
        std.mem.find(u8, lower, "stack overflow") != null)
    {
        return trap == error.CallDepthExhausted or trap == error.OperandStackExhausted;
    }
    if (std.mem.find(u8, lower, "fuel") != null) {
        return trap == error.FuelExhausted;
    }
    const table_word = std.mem.find(u8, lower, "table") != null;
    const memory_word = std.mem.find(u8, lower, "memory") != null;
    const bounds_word = std.mem.find(u8, lower, "out of bounds") != null;
    if (table_word and bounds_word and !memory_word) return trap == error.TableOutOfBounds;
    if (memory_word and bounds_word and !table_word) return trap == error.MemoryOutOfBounds;
    if (bounds_word or memory_word or table_word) {
        return trap == error.MemoryOutOfBounds or trap == error.TableOutOfBounds;
    }
    return isTrapError(trap);
}

fn describeWasmValue(buf: []u8, value: wasm.Value) []const u8 {
    return switch (value) {
        .i32 => |v| std.mem.print(buf, "i32({d})", .{v}) catch "i32",
        .i64 => |v| std.mem.print(buf, "i64({d})", .{v}) catch "i64",
        .f32 => |v| std.mem.print(buf, "f32(0x{x})", .{@as(u32, @bitCast(v))}) catch "f32",
        .f64 => |v| std.mem.print(buf, "f64(0x{x})", .{@as(u64, @bitCast(v))}) catch "f64",
        .funcref => |r| if (r) |ref|
            std.mem.print(buf, "funcref({d})", .{ref.func_index}) catch "funcref"
        else
            "funcref(null)",
    };
}

fn describeScriptValue(buf: []u8, value: script.Value) []const u8 {
    return switch (value) {
        .i32 => |v| std.mem.print(buf, "i32.const {d}", .{v}) catch "i32.const",
        .i64 => |v| std.mem.print(buf, "i64.const {d}", .{v}) catch "i64.const",
        .f32 => |bits| std.mem.print(buf, "f32.const 0x{x}", .{bits}) catch "f32.const",
        .f64 => |bits| std.mem.print(buf, "f64.const 0x{x}", .{bits}) catch "f64.const",
        .f32_nan_canonical => "f32.const nan:canonical",
        .f64_nan_canonical => "f64.const nan:canonical",
        .f32_nan_arithmetic => "f32.const nan:arithmetic",
        .f64_nan_arithmetic => "f64.const nan:arithmetic",
        .f32_nan_bits => |bits| std.mem.print(buf, "f32.const nan:0x{x}", .{bits}) catch "nan",
        .f64_nan_bits => |bits| std.mem.print(buf, "f64.const nan:0x{x}", .{bits}) catch "nan",
        .funcref_null => "ref.null func",
        .funcref_ref => |ref| switch (ref) {
            .any => "ref.func",
            .index => |index| std.mem.print(buf, "ref.func {d}", .{index}) catch "ref.func",
            .name => |name| std.mem.print(buf, "ref.func {s}", .{name}) catch "ref.func",
        },
        .externref_null => "ref.null extern",
        .externref => |v| std.mem.print(buf, "ref.extern {d}", .{v}) catch "externref",
        .either => "either(...)",
    };
}

// ---------------------------------------------------------------------------
// Text module assembly (`wasm-tools parse`)
// ---------------------------------------------------------------------------

pub const AssembleOutcome = union(enum) {
    ok: []u8,
    failed: []u8,
};

/// wasm-tools 1.264 rejects raw bidirectional-control code points in text
/// modules (`likely-confusing unicode character found`), but the spec tests
/// (`names.wast`) use them in export names. Rewriting each such code point as
/// its `\u{...}` escape decodes to the same string and passes the lint, which
/// only inspects raw source bytes.
const ConfusableEscape = struct { raw: []const u8, escape: []const u8 };

const confusable_escapes = [_]ConfusableEscape{
    .{ .raw = "\xe2\x80\xaa", .escape = "\\u{202a}" }, // LEFT-TO-RIGHT EMBEDDING
    .{ .raw = "\xe2\x80\xab", .escape = "\\u{202b}" }, // RIGHT-TO-LEFT EMBEDDING
    .{ .raw = "\xe2\x80\xad", .escape = "\\u{202d}" }, // LEFT-TO-RIGHT OVERRIDE
    .{ .raw = "\xe2\x80\xae", .escape = "\\u{202e}" }, // RIGHT-TO-LEFT OVERRIDE
    .{ .raw = "\xe2\x81\xa6", .escape = "\\u{2066}" }, // LEFT-TO-RIGHT ISOLATE
    .{ .raw = "\xe2\x81\xa7", .escape = "\\u{2067}" }, // RIGHT-TO-LEFT ISOLATE
    .{ .raw = "\xe2\x81\xa8", .escape = "\\u{2068}" }, // FIRST STRONG ISOLATE
    .{ .raw = "\xe2\x81\xa9", .escape = "\\u{2069}" }, // POP DIRECTIONAL ISOLATE
    .{ .raw = "\xe2\x81\xac", .escape = "\\u{206c}" }, // INHIBIT ARABIC FORM SHAPING
};

/// Returns a copy of `wat` with raw bidi-control code points replaced by
/// `\u{...}` escapes. The result is owned by `gpa`.
pub fn escapeConfusables(gpa: Allocator, wat: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, wat.len);
    var i: usize = 0;
    while (i < wat.len) {
        var matched = false;
        for (confusable_escapes) |entry| {
            if (i + entry.raw.len <= wat.len and
                std.mem.eql(u8, wat[i .. i + entry.raw.len], entry.raw))
            {
                try out.appendSlice(gpa, entry.escape);
                i += entry.raw.len;
                matched = true;
                break;
            }
        }
        if (matched) continue;
        try out.append(gpa, wat[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

pub const Assembler = struct {
    gpa: Allocator,
    io: Io,
    exe: []u8,
    tmp_base: []u8,
    temp_dir: ?[]u8 = null,
    seq: u32 = 0,

    pub fn init(
        gpa: Allocator,
        io: Io,
        environ_map: *const std.process.Environ.Map,
    ) !Assembler {
        const exe_env = environ_map.get("WASM_TOOLS");
        const exe = try gpa.dupe(u8, exe_env orelse "wasm-tools");
        errdefer gpa.free(exe);
        const tmp_env = environ_map.get("TMPDIR");
        const tmp_base = try gpa.dupe(
            u8,
            if (tmp_env) |t| if (t.len > 0) t else ".zig-cache" else ".zig-cache",
        );
        return .{ .gpa = gpa, .io = io, .exe = exe, .tmp_base = tmp_base };
    }

    pub fn deinit(self: *Assembler) void {
        if (self.temp_dir) |dir| {
            Io.Dir.cwd().deleteTree(self.io, dir) catch |err| {
                std.debug.print("wast: could not remove {s}: {s}\n", .{ dir, @errorName(err) });
            };
            self.gpa.free(dir);
        }
        self.gpa.free(self.exe);
        self.gpa.free(self.tmp_base);
        self.* = undefined;
    }

    fn ensureDir(self: *Assembler) ![]const u8 {
        if (self.temp_dir) |dir| return dir;
        const ts = Io.Timestamp.now(self.io, .awake).nanoseconds;
        const dir = try self.gpa.print(
            "{s}/wast-runner-{d}-{d}",
            .{ self.tmp_base, ts, @intFromPtr(self) },
        );
        errdefer self.gpa.free(dir);
        try Io.Dir.cwd().createDirPath(self.io, dir);
        self.temp_dir = dir;
        return dir;
    }

    pub fn assemble(self: *Assembler, wat: []const u8) !AssembleOutcome {
        const dir = try self.ensureDir();
        self.seq += 1;
        const wat_path = try self.gpa.print("{s}/{d}.wat", .{ dir, self.seq });
        defer self.gpa.free(wat_path);
        const wasm_path = try self.gpa.print("{s}/{d}.wasm", .{ dir, self.seq });
        defer self.gpa.free(wasm_path);

        const text = try escapeConfusables(self.gpa, wat);
        defer self.gpa.free(text);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = wat_path, .data = text });
        defer Io.Dir.cwd().deleteFile(self.io, wat_path) catch |err| {
            _ = @errorName(err);
        };
        defer Io.Dir.cwd().deleteFile(self.io, wasm_path) catch |err| {
            _ = @errorName(err);
        };

        const argv = [_][]const u8{ self.exe, "parse", wat_path, "-o", wasm_path };
        const result = std.process.run(self.gpa, self.io, .{
            .argv = &argv,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        }) catch |err| {
            const msg = try self.gpa.print(
                "could not run {s}: {s}",
                .{ self.exe, @errorName(err) },
            );
            return .{ .failed = msg };
        };
        defer self.gpa.free(result.stdout);
        defer self.gpa.free(result.stderr);
        if (!result.term.success()) {
            const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
            const msg = if (detail.len > 0)
                try self.gpa.print("{s}", .{detail})
            else
                try self.gpa.print("wasm-tools parse failed", .{});
            return .{ .failed = msg };
        }
        const bytes = Io.Dir.cwd().readFileAlloc(
            self.io,
            wasm_path,
            self.gpa,
            .limited(256 << 20),
        ) catch |err| {
            const msg = try self.gpa.print(
                "could not read assembled wasm: {s}",
                .{@errorName(err)},
            );
            return .{ .failed = msg };
        };
        return .{ .ok = bytes };
    }
};

// ---------------------------------------------------------------------------
// Runner
// ---------------------------------------------------------------------------

pub const Failure = struct {
    file: []const u8,
    line: u32,
    message: []const u8,
};

pub const FailureSink = struct {
    alloc: Allocator,
    items: std.ArrayList(Failure) = .empty,
    total: usize = 0,
    limit: usize = 100,

    pub fn init(alloc: Allocator) FailureSink {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *FailureSink) void {
        for (self.items.items) |item| {
            self.alloc.free(item.message);
            self.alloc.free(item.file);
        }
        self.items.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn add(
        self: *FailureSink,
        file: []const u8,
        line: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        self.total += 1;
        if (self.items.items.len >= self.limit) return;
        const message = self.alloc.print(fmt, args) catch return;
        const file_copy = self.alloc.dupe(u8, file) catch return;
        self.items.append(self.alloc, .{
            .file = file_copy,
            .line = line,
            .message = message,
        }) catch return;
    }
};

pub const Handle = struct {
    module: *wasm.Module,
    inst: *wasm.Instance,
};

fn spectestNoop(call: *wasm.Call) wasm.Trap!void {
    var i: u32 = 0;
    while (i < call.resultCount()) : (i += 1) {
        call.setResult(i, switch (call.resultType(i)) {
            .i32 => .{ .i32 = 0 },
            .i64 => .{ .i64 = 0 },
            .f32 => .{ .f32 = 0 },
            .f64 => .{ .f64 = 0 },
            .funcref => .{ .funcref = null },
        });
    }
}

const Materialized = struct {
    bytes: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: *Materialized, gpa: Allocator) void {
        if (self.owned) |bytes| gpa.free(bytes);
        self.* = undefined;
    }
};

const ActionOutcome = union(enum) {
    ok: wasm.Results,
    fail_recorded,
    call_err: anyerror,
};

pub const FileOutcome = struct {
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    skip_reason: ?[]const u8 = null,
};

pub const RunOptions = struct {
    gpa: Allocator,
    io: Io,
    assembler: *Assembler,
    verbose: bool,
    skips: []SkipEntry,
    failure_sink: *FailureSink,
    out: *Io.Writer,
};

pub fn runFile(
    opts: RunOptions,
    path: []const u8,
    rel_path: []const u8,
) FileOutcome {
    return runFileFallible(opts, path, rel_path) catch |err| {
        opts.failure_sink.add(rel_path, 0, "runner error: {s}", .{@errorName(err)});
        return .{ .failed = 1 };
    };
}

fn runFileFallible(
    opts: RunOptions,
    path: []const u8,
    rel_path: []const u8,
) !FileOutcome {
    if (fileSkipReason(opts.skips, rel_path)) |reason| {
        return .{ .skipped = 1, .skip_reason = reason };
    }

    const source = Io.Dir.cwd().readFileAlloc(
        opts.io,
        path,
        opts.gpa,
        .limited(64 * 1024 * 1024),
    ) catch |err| {
        opts.failure_sink.add(rel_path, 0, "read failed: {s}", .{@errorName(err)});
        return .{ .failed = 1 };
    };
    defer opts.gpa.free(source);
    if (source.len > std.math.maxInt(u32)) {
        opts.failure_sink.add(rel_path, 0, "source file too large", .{});
        return .{ .failed = 1 };
    }

    var tree = sexpr.parse(opts.gpa, source) catch |err| {
        opts.failure_sink.add(rel_path, 0, "sexpr parse failed: {s}", .{@errorName(err)});
        return .{ .failed = 1 };
    };
    defer tree.deinit();

    var diag: script.Diagnostic = .{};
    var parsed = script.fromTreeWithDiagnostic(opts.gpa, &tree, source, &diag) catch |err| {
        var fail_line: u32 = 0;
        if (diag.offset < source.len) {
            if (LineIndex.init(opts.gpa, source)) |lines_value| {
                var lines = lines_value;
                defer lines.deinit(opts.gpa);
                fail_line = lines.lineAt(diag.offset);
            } else |_| {}
        }
        opts.failure_sink.add(
            rel_path,
            fail_line,
            "script parse failed: {s} ({s})",
            .{ @errorName(err), diag.message },
        );
        return .{ .failed = 1 };
    };
    defer parsed.deinit();

    var lines: LineIndex = try .init(opts.gpa, source);
    defer lines.deinit(opts.gpa);
    const command_roots = try alignCommandRoots(opts.gpa, &tree);
    defer opts.gpa.free(command_roots);

    var state: Runner = try .init(opts, rel_path);
    defer state.deinit();

    for (parsed.slice(), 0..) |cmd, cmd_index| {
        var start_line: u32 = 0;
        if (cmd_index < command_roots.len) {
            const node = tree.nodes[command_roots[cmd_index]];
            start_line = lines.lineAt(node.start);
        }
        if (commandSkipReason(opts.skips, rel_path, start_line)) |reason| {
            state.skipped += 1;
            try state.logSkip(start_line, reason);
            continue;
        }
        if (commandAutoSkip(cmd)) |reason| {
            state.skipped += 1;
            try state.logSkip(start_line, reason);
            continue;
        }
        state.runCommand(cmd, start_line);
    }
    return .{
        .passed = state.passed,
        .failed = state.failed,
        .skipped = state.skipped,
    };
}

const Runner = struct {
    gpa: Allocator,
    assembler: *Assembler,
    verbose: bool,
    rel_path: []const u8,
    out: *Io.Writer,
    sink: *FailureSink,
    handles: std.ArrayList(*Handle) = .empty,
    ids: std.StringHashMapUnmanaged(*Handle) = .empty,
    registrations: std.StringHashMapUnmanaged(*Handle) = .empty,
    current: ?*Handle = null,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,

    fn init(opts: RunOptions, rel_path: []const u8) !Runner {
        var self: Runner = .{
            .gpa = opts.gpa,
            .assembler = opts.assembler,
            .verbose = opts.verbose,
            .rel_path = rel_path,
            .out = opts.out,
            .sink = opts.failure_sink,
        };
        errdefer self.deinit();
        try self.registerSpectest();
        return self;
    }

    /// Links `spectest` as an ordinary registered module. The library then
    /// checks every import from it, and the runner needs no rules of its own.
    fn registerSpectest(self: *Runner) !void {
        const module = try self.gpa.create(wasm.Module);
        module.* = wasm.Module.compile(self.gpa, spectest_wasm, .{}) catch |err| {
            self.gpa.destroy(module);
            return err;
        };
        const inst = self.spawnSpectest(module) catch |err| {
            module.deinit();
            self.gpa.destroy(module);
            return err;
        };
        const handle = try self.addInstance(module, inst);
        try self.registrations.put(self.gpa, "spectest", handle);
    }

    fn spawnSpectest(self: *Runner, module: *const wasm.Module) !wasm.Instance {
        const imports = try self.gpa.alloc(wasm.Import, module.raw.imports.len);
        defer self.gpa.free(imports);
        for (imports, module.raw.imports) |*slot, entry| {
            slot.* = .{ .module = entry.module, .name = entry.name, .func = &spectestNoop };
        }
        return wasm.Instance.spawn(self.gpa, module, .{
            .imports = imports,
            .limits = runner_limits,
        });
    }

    fn deinit(self: *Runner) void {
        for (self.handles.items) |handle| {
            handle.inst.deinit();
            self.gpa.destroy(handle.inst);
            handle.module.deinit();
            self.gpa.destroy(handle.module);
            self.gpa.destroy(handle);
        }
        self.handles.deinit(self.gpa);
        self.ids.deinit(self.gpa);
        self.registrations.deinit(self.gpa);
        self.* = undefined;
    }

    fn fail(self: *Runner, line: u32, comptime fmt: []const u8, args: anytype) void {
        self.sink.add(self.rel_path, line, fmt, args);
    }

    fn logSkip(self: *Runner, line: u32, reason: []const u8) !void {
        if (!self.verbose) return;
        try self.out.print("SKIP {s}:{d}: {s}\n", .{ self.rel_path, line, reason });
    }

    fn failWithDiag(
        self: *Runner,
        line: u32,
        prefix: []const u8,
        err: anyerror,
        diag: *const wasm.Diagnostics,
    ) void {
        if (diag.detail) |detail| {
            self.fail(line, "{s}: {s} ({s} at offset {d})", .{
                prefix, @errorName(err), detail, diag.offset,
            });
        } else {
            self.fail(line, "{s}: {s}", .{ prefix, @errorName(err) });
        }
    }

    fn resolveInstance(self: *Runner, module_id: ?[]const u8) ?*Handle {
        if (module_id) |id| return self.ids.get(id);
        return self.current;
    }

    fn materialize(self: *Runner, form: script.ModuleForm.Form, line: u32) !Materialized {
        switch (form) {
            .empty => return .{ .bytes = &empty_module_bytes },
            .binary => |bytes| return .{ .bytes = bytes },
            .text => |text| {
                const outcome = self.assembler.assemble(text) catch |err| {
                    self.fail(line, "wasm-tools assembly failed: {s}", .{@errorName(err)});
                    return error.CommandFailed;
                };
                switch (outcome) {
                    .ok => |bytes| return .{ .bytes = bytes, .owned = bytes },
                    .failed => |message| {
                        self.fail(line, "wasm-tools parse failed: {s}", .{message});
                        self.gpa.free(message);
                        return error.CommandFailed;
                    },
                }
            },
            .quote => {
                self.fail(line, "module quote form is not supported", .{});
                return error.CommandFailed;
            },
        }
    }

    /// Binds whatever the provider exports under the name, of any kind. Whether
    /// it satisfies the import is the library's decision, so a mismatch must
    /// reach `Instance.spawn` instead of disappearing here.
    fn resolveImport(self: *Runner, module_name: []const u8, name: []const u8) ?wasm.Import {
        const provider = self.registrations.get(module_name) orelse return null;
        const inst = provider.inst;
        var binding: wasm.Import = .{ .module = module_name, .name = name };
        if (inst.exportFunc(name)) |func| {
            binding.wasm_func = func;
        } else if (inst.exportGlobal(name)) |global| {
            binding.global = global;
        } else if (inst.exportMemory(name)) |memory| {
            binding.memory = memory;
        } else if (inst.exportTable(name)) |table| {
            binding.table = table;
        } else return null;
        return binding;
    }

    /// The error the library must report for an unlinkable module, or null when
    /// the script's message is unknown to the runner.
    fn expectedLinkError(
        self: *Runner,
        module: *const wasm.Module,
        message: []const u8,
    ) ?wasm.LinkError {
        if (std.mem.eql(u8, message, "unknown import")) return error.UnknownImport;
        if (!std.mem.eql(u8, message, "incompatible import type")) return null;
        for (module.raw.imports) |entry| {
            const binding = self.resolveImport(entry.module, entry.name) orelse continue;
            const same_kind = switch (entry.desc) {
                .func => binding.wasm_func != null,
                .global => binding.global != null,
                .memory => binding.memory != null,
                .table => binding.table != null,
            };
            if (!same_kind) return error.ImportKindMismatch;
        }
        return error.ImportTypeMismatch;
    }

    fn makeImports(self: *Runner, module: *const wasm.Module) ![]wasm.Import {
        var imports: std.ArrayList(wasm.Import) = .empty;
        errdefer imports.deinit(self.gpa);
        for (module.raw.imports) |entry| {
            var duplicate = false;
            for (imports.items) |existing| {
                if (std.mem.eql(u8, existing.module, entry.module) and
                    std.mem.eql(u8, existing.name, entry.name))
                {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            if (self.resolveImport(entry.module, entry.name)) |binding| {
                try imports.append(self.gpa, binding);
            }
        }
        return imports.toOwnedSlice(self.gpa);
    }

    fn spawnNew(
        self: *Runner,
        module: *const wasm.Module,
        diag: *wasm.Diagnostics,
    ) !wasm.Instance {
        const imports = try self.makeImports(module);
        defer self.gpa.free(imports);
        return wasm.Instance.spawn(self.gpa, module, .{
            .imports = imports,
            .limits = runner_limits,
            .diagnostics = diag,
        });
    }

    fn addInstance(
        self: *Runner,
        module: *wasm.Module,
        inst: wasm.Instance,
    ) !*Handle {
        const inst_ptr = self.gpa.create(wasm.Instance) catch |err| {
            var owned = inst;
            owned.deinit();
            module.deinit();
            self.gpa.destroy(module);
            return err;
        };
        inst_ptr.* = inst;
        const handle = self.gpa.create(Handle) catch |err| {
            inst_ptr.deinit();
            self.gpa.destroy(inst_ptr);
            module.deinit();
            self.gpa.destroy(module);
            return err;
        };
        handle.* = .{ .module = module, .inst = inst_ptr };
        self.handles.append(self.gpa, handle) catch |err| {
            inst_ptr.deinit();
            self.gpa.destroy(inst_ptr);
            module.deinit();
            self.gpa.destroy(module);
            self.gpa.destroy(handle);
            return err;
        };
        return handle;
    }

    fn runCommand(self: *Runner, cmd: script.Command, line: u32) void {
        self.execCommand(cmd, line) catch |err| {
            switch (err) {
                error.CommandFailed => {},
                else => self.fail(line, "internal error: {s}", .{@errorName(err)}),
            }
            self.failed += 1;
            return;
        };
        self.passed += 1;
    }

    fn execCommand(self: *Runner, cmd: script.Command, line: u32) !void {
        switch (cmd) {
            .module => |m| try self.cmdModule(m, line),
            .register => |r| try self.cmdRegister(r, line),
            .invoke => |inv| try self.cmdTopAction(.{ .invoke = inv }, line),
            .get => |g| try self.cmdTopAction(.{ .get = g }, line),
            .assert_return => |a| try self.cmdAssertReturn(a, line),
            .assert_trap => |a| try self.cmdAssertTrap(a, line),
            .assert_exhaustion => |a| try self.cmdAssertExhaustion(a, line),
            .assert_invalid => |a| try self.cmdAssertInvalid(a, line),
            .assert_malformed => |a| try self.cmdAssertMalformed(a, line),
            .assert_unlinkable => |a| try self.cmdAssertUnlinkable(a, line),
            .assert_uninstantiable => |a| try self.cmdAssertUninstantiable(a, line),
            .input, .output => return error.CommandFailed,
        }
    }

    fn cmdModule(self: *Runner, module_form: script.ModuleForm, line: u32) !void {
        var materialized = try self.materialize(module_form.form, line);
        defer materialized.deinit(self.gpa);

        const module_ptr = try self.gpa.create(wasm.Module);
        var diag: wasm.Diagnostics = .empty;
        module_ptr.* = wasm.Module.compile(
            self.gpa,
            materialized.bytes,
            .{ .diagnostics = &diag },
        ) catch |err| {
            self.gpa.destroy(module_ptr);
            self.failWithDiag(line, "module compile failed", err, &diag);
            return error.CommandFailed;
        };
        var spawn_diag: wasm.Diagnostics = .empty;
        const inst = self.spawnNew(module_ptr, &spawn_diag) catch |err| {
            self.failWithDiag(line, "module spawn failed", err, &spawn_diag);
            module_ptr.deinit();
            self.gpa.destroy(module_ptr);
            return error.CommandFailed;
        };
        const handle = try self.addInstance(module_ptr, inst);
        if (module_form.id) |id| {
            try self.ids.put(self.gpa, id, handle);
        }
        // Every spawned instance stays alive for the rest of the script: its
        // functions may still be reachable through shared tables, globals, and
        // registered-module imports. `Runner.deinit` releases them at the end.
        self.current = handle;
    }

    fn cmdRegister(self: *Runner, reg: script.Register, line: u32) !void {
        const handle = self.resolveInstance(reg.module_id) orelse {
            if (reg.module_id) |id| {
                self.fail(line, "register \"{s}\": unknown module id {s}", .{ reg.name, id });
            } else {
                self.fail(line, "register \"{s}\": no current module", .{reg.name});
            }
            return error.CommandFailed;
        };
        try self.registrations.put(self.gpa, reg.name, handle);
    }

    fn execAction(self: *Runner, action: script.Action, line: u32) !ActionOutcome {
        const handle = self.resolveInstance(action.moduleId()) orelse {
            if (action.moduleId()) |id| {
                self.fail(line, "unknown module id {s}", .{id});
            } else {
                self.fail(line, "no current module", .{});
            }
            return .fail_recorded;
        };
        switch (action) {
            .get => |g| {
                const global = handle.inst.exportGlobal(g.name) orelse {
                    self.fail(line, "get \"{s}\": unknown exported global", .{g.name});
                    return .fail_recorded;
                };
                var results: wasm.Results = .empty;
                results.len = 1;
                results.buf[0] = global.getValue();
                return .{ .ok = results };
            },
            .invoke => |inv| {
                var args: std.ArrayList(wasm.Value) = .empty;
                defer args.deinit(self.gpa);
                for (inv.args) |arg| {
                    const converted = convertArgument(arg, handle) catch |err| {
                        switch (err) {
                            error.UnsupportedArgument => {
                                self.fail(
                                    line,
                                    "invoke \"{s}\": unsupported argument",
                                    .{inv.name},
                                );
                            },
                            error.UnknownFunction => {
                                self.fail(
                                    line,
                                    "invoke \"{s}\": no such function for ref.func",
                                    .{inv.name},
                                );
                            },
                        }
                        return .fail_recorded;
                    };
                    try args.append(self.gpa, converted);
                }
                const results = handle.inst.callValues(inv.name, args.items) catch |err| {
                    return .{ .call_err = err };
                };
                return .{ .ok = results };
            },
        }
    }

    fn cmdTopAction(self: *Runner, action: script.Action, line: u32) !void {
        const outcome = try self.execAction(action, line);
        switch (outcome) {
            .ok => {},
            .fail_recorded => return error.CommandFailed,
            .call_err => |err| {
                self.fail(line, "action failed: {s}", .{@errorName(err)});
                return error.CommandFailed;
            },
        }
    }

    fn cmdAssertReturn(self: *Runner, a: script.AssertReturn, line: u32) !void {
        const outcome = try self.execAction(a.action, line);
        switch (outcome) {
            .fail_recorded => return error.CommandFailed,
            .call_err => |err| {
                self.fail(line, "assert_return: expected return, got error {s}", .{
                    @errorName(err),
                });
                return error.CommandFailed;
            },
            .ok => |results| {
                const actual = results.slice();
                if (actual.len != a.expected.len) {
                    self.fail(line, "assert_return: expected {d} result(s), got {d}", .{
                        a.expected.len, actual.len,
                    });
                    return error.CommandFailed;
                }
                const handle = self.resolveInstance(a.action.moduleId());
                for (actual, a.expected, 0..) |act, exp, i| {
                    if (!valueMatches(act, exp, handle)) {
                        var abuf: [64]u8 = undefined;
                        var ebuf: [64]u8 = undefined;
                        self.fail(line, "assert_return result {d}: expected {s}, got {s}", .{
                            i,
                            describeScriptValue(&ebuf, exp),
                            describeWasmValue(&abuf, act),
                        });
                        return error.CommandFailed;
                    }
                }
            },
        }
    }

    fn cmdAssertTrap(self: *Runner, a: script.AssertTrap, line: u32) !void {
        switch (a.target) {
            .action => |action| {
                const outcome = try self.execAction(action, line);
                switch (outcome) {
                    .fail_recorded => return error.CommandFailed,
                    .ok => {
                        self.fail(line, "assert_trap: expected trap \"{s}\", got return", .{
                            a.message,
                        });
                        return error.CommandFailed;
                    },
                    .call_err => |err| {
                        if (!isTrapError(err)) {
                            self.fail(line, "assert_trap: expected trap \"{s}\", got {s}", .{
                                a.message, @errorName(err),
                            });
                            return error.CommandFailed;
                        }
                        if (!trapMatches(a.message, err)) {
                            self.fail(line, "assert_trap: trap {s} does not match \"{s}\"", .{
                                @errorName(err), a.message,
                            });
                            return error.CommandFailed;
                        }
                    },
                }
            },
            .module => |m| try self.expectSpawnTrap(m, a.message, line, "assert_trap"),
        }
    }

    fn expectSpawnTrap(
        self: *Runner,
        module_form: script.ModuleForm,
        message: []const u8,
        line: u32,
        label: []const u8,
    ) !void {
        var materialized = try self.materialize(module_form.form, line);
        defer materialized.deinit(self.gpa);
        var diag: wasm.Diagnostics = .empty;
        const compiled = wasm.Module.compile(
            self.gpa,
            materialized.bytes,
            .{ .diagnostics = &diag },
        );
        var module = compiled catch |err| {
            self.failWithDiag(line, label, err, &diag);
            return error.CommandFailed;
        };
        defer module.deinit();
        var spawn_diag: wasm.Diagnostics = .empty;
        const inst = self.spawnNew(&module, &spawn_diag) catch |err| {
            if (isTrapError(err)) {
                if (trapMatches(message, err)) return;
                self.fail(line, "{s}(module): trap {s} does not match \"{s}\"", .{
                    label, @errorName(err), message,
                });
                return error.CommandFailed;
            }
            self.fail(line, "{s}(module): expected trap \"{s}\", got {s}", .{
                label, message, @errorName(err),
            });
            return error.CommandFailed;
        };
        var spawned = inst;
        spawned.deinit();
        self.fail(line, "{s}(module): expected trap \"{s}\", but instantiated", .{
            label, message,
        });
        return error.CommandFailed;
    }

    fn cmdAssertExhaustion(self: *Runner, a: script.AssertExhaustion, line: u32) !void {
        const outcome = try self.execAction(a.action, line);
        switch (outcome) {
            .fail_recorded => return error.CommandFailed,
            .ok => {
                self.fail(line, "assert_exhaustion: expected exhaustion, got return", .{});
                return error.CommandFailed;
            },
            .call_err => |err| {
                if (err != error.CallDepthExhausted and err != error.OperandStackExhausted) {
                    self.fail(line, "assert_exhaustion: expected exhaustion, got {s} ({s})", .{
                        @errorName(err), a.message,
                    });
                    return error.CommandFailed;
                }
            },
        }
    }

    fn cmdAssertInvalid(self: *Runner, a: script.AssertModule, line: u32) !void {
        var materialized = try self.materialize(a.module.form, line);
        defer materialized.deinit(self.gpa);
        var diag: wasm.Diagnostics = .empty;
        const compiled = wasm.Module.compile(
            self.gpa,
            materialized.bytes,
            .{ .diagnostics = &diag },
        );
        if (compiled) |value| {
            var module = value;
            module.deinit();
            self.fail(line, "assert_invalid: module compiled, expected \"{s}\"", .{
                a.message,
            });
            return error.CommandFailed;
        } else |err| {
            if (!isValidateError(err)) {
                self.fail(line, "assert_invalid: expected validation error \"{s}\", got {s}", .{
                    a.message, @errorName(err),
                });
                return error.CommandFailed;
            }
        }
    }

    fn cmdAssertMalformed(self: *Runner, a: script.AssertMalformed, line: u32) !void {
        switch (a.module.form) {
            .binary => |bytes| {
                var diag: wasm.Diagnostics = .empty;
                const compiled = wasm.Module.compile(
                    self.gpa,
                    bytes,
                    .{ .diagnostics = &diag },
                );
                if (compiled) |value| {
                    var module = value;
                    module.deinit();
                    self.fail(line, "assert_malformed: module compiled, expected \"{s}\"", .{
                        a.message,
                    });
                    return error.CommandFailed;
                } else |err| {
                    if (!isDecodeError(err)) {
                        self.fail(
                            line,
                            "assert_malformed: expected decode error \"{s}\", got {s}",
                            .{ a.message, @errorName(err) },
                        );
                        return error.CommandFailed;
                    }
                }
            },
            else => {
                self.fail(line, "assert_malformed: text module not supported", .{});
                return error.CommandFailed;
            },
        }
    }

    fn cmdAssertUnlinkable(self: *Runner, a: script.AssertModule, line: u32) !void {
        var materialized = try self.materialize(a.module.form, line);
        defer materialized.deinit(self.gpa);
        var diag: wasm.Diagnostics = .empty;
        const compiled = wasm.Module.compile(
            self.gpa,
            materialized.bytes,
            .{ .diagnostics = &diag },
        );
        var module = compiled catch |err| {
            self.failWithDiag(line, "assert_unlinkable: compile failed", err, &diag);
            return error.CommandFailed;
        };
        defer module.deinit();
        var spawn_diag: wasm.Diagnostics = .empty;
        const inst = self.spawnNew(&module, &spawn_diag) catch |err| {
            const expected = self.expectedLinkError(&module, a.message) orelse {
                self.fail(line, "assert_unlinkable: no error is mapped to \"{s}\"", .{a.message});
                return error.CommandFailed;
            };
            if (err == expected) return;
            self.fail(line, "assert_unlinkable: expected {s} for \"{s}\", got {s}", .{
                @errorName(expected), a.message, @errorName(err),
            });
            return error.CommandFailed;
        };
        var spawned = inst;
        spawned.deinit();
        self.fail(line, "assert_unlinkable: expected \"{s}\", but instantiated", .{
            a.message,
        });
        return error.CommandFailed;
    }

    fn cmdAssertUninstantiable(self: *Runner, a: script.AssertModule, line: u32) !void {
        try self.expectSpawnTrap(a.module, a.message, line, "assert_uninstantiable");
    }
};

fn convertArgument(
    value: script.Value,
    handle: *const Handle,
) !wasm.Value {
    return switch (value) {
        .i32 => |v| .{ .i32 = v },
        .i64 => |v| .{ .i64 = v },
        .f32 => |bits| .{ .f32 = @bitCast(bits) },
        .f64 => |bits| .{ .f64 = @bitCast(bits) },
        .f32_nan_bits => |bits| .{ .f32 = @bitCast(bits) },
        .f64_nan_bits => |bits| .{ .f64 = @bitCast(bits) },
        .f32_nan_canonical,
        .f64_nan_canonical,
        .f32_nan_arithmetic,
        .f64_nan_arithmetic,
        => error.UnsupportedArgument,
        .funcref_null => .{ .funcref = null },
        .funcref_ref => |ref| switch (ref) {
            .any => error.UnsupportedArgument,
            .index, .name => .{
                .funcref = resolveRef(handle, ref) orelse return error.UnknownFunction,
            },
        },
        .externref, .externref_null, .either => error.UnsupportedArgument,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "skip list parser handles comments, tabs and path:line" {
    const text =
        "# comment line\n" ++
        "\n" ++
        "i32.wast\tskip whole file\n" ++
        "block.wast:421\tsyntax test\n" ++
        "custom/foo.wast:12\treason with text:12\n" ++
        "no-reason.wast\n";
    const entries = try parseSkipList(testing.allocator, text);
    defer testing.allocator.free(entries);
    try testing.expectEqual(@as(usize, 4), entries.len);
    try testing.expectEqualStrings("i32.wast", entries[0].path);
    try testing.expectEqual(@as(?u32, null), entries[0].line);
    try testing.expectEqualStrings("skip whole file", entries[0].reason);
    try testing.expectEqualStrings("block.wast", entries[1].path);
    try testing.expectEqual(@as(?u32, 421), entries[1].line);
    try testing.expectEqualStrings("custom/foo.wast", entries[2].path);
    try testing.expectEqual(@as(?u32, 12), entries[2].line);
    try testing.expectEqualStrings("reason with text:12", entries[2].reason);
    try testing.expectEqualStrings("no-reason.wast", entries[3].path);
    try testing.expectEqual(@as(?u32, null), entries[3].line);
    try testing.expectEqualStrings("", entries[3].reason);
}

test "skip entries match a file or an exact start line, and record use" {
    const text =
        "file.wast\twhole file\n" ++
        "other.wast:10\tline ten\n" ++
        "other.wast:20\tline twenty\n";
    const entries = try parseSkipList(testing.allocator, text);
    defer testing.allocator.free(entries);
    try testing.expectEqualStrings("whole file", fileSkipReason(entries, "file.wast").?);
    try testing.expect(fileSkipReason(entries, "other.wast") == null);
    try testing.expectEqualStrings(
        "line ten",
        commandSkipReason(entries, "other.wast", 10).?,
    );
    // A command that starts earlier and spans line 20 is not skipped.
    try testing.expect(commandSkipReason(entries, "other.wast", 19) == null);
    try testing.expect(commandSkipReason(entries, "nope.wast", 10) == null);
    try testing.expect(entries[0].used);
    try testing.expect(entries[1].used);
    try testing.expect(!entries[2].used);
}

test "skipRelativePath strips testsuite prefixes" {
    try testing.expectEqualStrings("i32.wast", skipRelativePath("test/testsuite/i32.wast"));
    try testing.expectEqualStrings("i32.wast", skipRelativePath("./test/testsuite/i32.wast"));
    try testing.expectEqualStrings(
        "custom/foo.wast",
        skipRelativePath("/tmp/repo/test/testsuite/custom/foo.wast"),
    );
    try testing.expectEqualStrings("i32.wast", skipRelativePath("i32.wast"));
    try testing.expectEqualStrings(
        "test/spec/wg-1.0/select.wast",
        skipRelativePath("/tmp/repo/test/spec/wg-1.0/select.wast"),
    );
}

test "escapeConfusables rewrites raw bidi controls only" {
    const src = "(export \"\xe2\x80\xae\xe2\x81\xa8\" ok)";
    const out = try escapeConfusables(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("(export \"\\u{202e}\\u{2068}\" ok)", out);

    const plain = "(func (export \"\xc3\xa9\") ";
    const same = try escapeConfusables(testing.allocator, plain);
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(plain, same);

    // An escape already in the source is left alone.
    const escaped = "(export \"\\u{202e}\")";
    const kept = try escapeConfusables(testing.allocator, escaped);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(escaped, kept);
}

test "line index lookup" {
    const source = "one\ntwo\nthree\nfour\n";
    var lines: LineIndex = try .init(testing.allocator, source);
    defer lines.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), lines.lineAt(0));
    try testing.expectEqual(@as(u32, 1), lines.lineAt(2));
    try testing.expectEqual(@as(u32, 2), lines.lineAt(4));
    try testing.expectEqual(@as(u32, 3), lines.lineAt(8));
    try testing.expectEqual(@as(u32, 3), lines.lineAt(13));
    try testing.expectEqual(@as(u32, 4), lines.lineAt(14));
    try testing.expectEqual(@as(u32, 4), lines.lineAt(source.len - 1));
}

test "alignCommandRoots skips meta roots" {
    const src = "(module) (meta \"x\") (invoke \"f\")";
    var tree = try sexpr.parse(testing.allocator, src);
    defer tree.deinit();
    const roots = try alignCommandRoots(testing.allocator, &tree);
    defer testing.allocator.free(roots);
    try testing.expectEqual(@as(usize, 2), roots.len);
    try testing.expectEqualStrings("module", tree.head(roots[0]).?);
    try testing.expectEqualStrings("invoke", tree.head(roots[1]).?);
}

test "value matching: integers and float bits" {
    try testing.expect(valueMatches(.{ .i32 = -1 }, .{ .i32 = -1 }, null));
    try testing.expect(!valueMatches(.{ .i32 = -1 }, .{ .i32 = 1 }, null));
    try testing.expect(valueMatches(.{ .i64 = 42 }, .{ .i64 = 42 }, null));
    try testing.expect(!valueMatches(.{ .i64 = 42 }, .{ .i32 = 42 }, null));
    const one32: wasm.Value = .{ .f32 = @bitCast(@as(u32, 0x3fc0_0000)) };
    try testing.expect(valueMatches(one32, .{ .f32 = 0x3fc0_0000 }, null));
    try testing.expect(!valueMatches(one32, .{ .f32 = 0x3fc0_0001 }, null));
    const one64: wasm.Value = .{ .f64 = @bitCast(@as(u64, 0x3ff8_0000_0000_0000)) };
    try testing.expect(valueMatches(one64, .{ .f64 = 0x3ff8_0000_0000_0000 }, null));
    try testing.expect(!valueMatches(.{ .f64 = 1.0 }, .{ .i32 = 1 }, null));
}

test "value matching: NaNs canonical, arithmetic and exact bits" {
    const canon32: wasm.Value = .{ .f32 = @bitCast(@as(u32, 0x7fc0_0000)) };
    const neg_canon32: wasm.Value = .{ .f32 = @bitCast(@as(u32, 0xffc0_0000)) };
    const quiet_payload32: wasm.Value = .{ .f32 = @bitCast(@as(u32, 0x7fc0_1234)) };
    const signaling32: wasm.Value = .{ .f32 = @bitCast(@as(u32, 0x7f80_1234)) };
    try testing.expect(valueMatches(canon32, .f32_nan_canonical, null));
    try testing.expect(!valueMatches(neg_canon32, .f32_nan_canonical, null));
    try testing.expect(valueMatches(canon32, .f32_nan_arithmetic, null));
    try testing.expect(valueMatches(quiet_payload32, .f32_nan_arithmetic, null));
    try testing.expect(!valueMatches(signaling32, .f32_nan_arithmetic, null));
    try testing.expect(!valueMatches(.{ .f32 = 1.0 }, .f32_nan_arithmetic, null));
    try testing.expect(valueMatches(quiet_payload32, .{ .f32_nan_bits = 0x7fc0_1234 }, null));
    try testing.expect(!valueMatches(quiet_payload32, .{ .f32_nan_bits = 0x7fc0_1235 }, null));

    const canon64: wasm.Value = .{ .f64 = @bitCast(@as(u64, 0x7ff8_0000_0000_0000)) };
    const payload64: wasm.Value = .{ .f64 = @bitCast(@as(u64, 0x7ff8_0000_0000_0001)) };
    try testing.expect(valueMatches(canon64, .f64_nan_canonical, null));
    try testing.expect(valueMatches(payload64, .f64_nan_arithmetic, null));
    try testing.expect(valueMatches(payload64, .{ .f64_nan_bits = 0x7ff8_0000_0000_0001 }, null));
    try testing.expect(!valueMatches(payload64, .f64_nan_canonical, null));
}

test "value matching: either" {
    const alts = [_]script.Value{ .{ .i32 = 1 }, .{ .i32 = 2 } };
    try testing.expect(valueMatches(.{ .i32 = 2 }, .{ .either = &alts }, null));
    try testing.expect(!valueMatches(.{ .i32 = 3 }, .{ .either = &alts }, null));
}

test "funcref matching needs the same function of the same instance" {
    const gpa = testing.allocator;
    // Two `() -> ()` functions, named f and g.
    const bytes = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x03\x03\x02\x00\x00" ++
        "\x0a\x07\x02\x02\x00\x0b\x02\x00\x0b" ++
        "\x00\x0e\x04name\x01\x07\x02\x00\x01f\x01\x01g";
    var module = try wasm.Module.compile(gpa, bytes, .{});
    defer module.deinit();
    var inst = try wasm.Instance.spawn(gpa, &module, .{});
    defer inst.deinit();
    var other = try wasm.Instance.spawn(gpa, &module, .{});
    defer other.deinit();
    const handle: Handle = .{ .module = &module, .inst = &inst };

    const f: wasm.Value = .{ .funcref = inst.funcRef(0).? };
    const none: wasm.Value = .{ .funcref = null };
    const any: script.Value = .{ .funcref_ref = .any };
    const index_0: script.Value = .{ .funcref_ref = .{ .index = 0 } };
    const index_1: script.Value = .{ .funcref_ref = .{ .index = 1 } };
    const name_f: script.Value = .{ .funcref_ref = .{ .name = "$f" } };
    const name_g: script.Value = .{ .funcref_ref = .{ .name = "$g" } };
    const missing: script.Value = .{ .funcref_ref = .{ .name = "$missing" } };

    try testing.expect(valueMatches(none, .funcref_null, &handle));
    try testing.expect(!valueMatches(f, .funcref_null, &handle));
    try testing.expect(valueMatches(f, any, &handle));
    try testing.expect(!valueMatches(none, any, &handle));

    try testing.expect(valueMatches(f, index_0, &handle));
    try testing.expect(valueMatches(f, name_f, &handle));
    try testing.expect(!valueMatches(f, index_1, &handle));
    try testing.expect(!valueMatches(f, name_g, &handle));
    // A name that does not resolve matches nothing, not even null.
    try testing.expect(!valueMatches(f, missing, &handle));
    try testing.expect(!valueMatches(none, missing, &handle));

    // Function 0 of another instance has the same index and is not a match.
    const foreign: wasm.Value = .{ .funcref = other.funcRef(0).? };
    try testing.expect(!valueMatches(foreign, index_0, &handle));
    try testing.expect(!valueMatches(foreign, name_f, &handle));

    const argument = try convertArgument(name_g, &handle);
    try testing.expect(argument.funcref == inst.funcRef(1).?);
    try testing.expectError(error.UnknownFunction, convertArgument(missing, &handle));
}

test "trap message mapping" {
    try testing.expect(trapMatches("unreachable", error.Unreachable));
    try testing.expect(!trapMatches("unreachable", error.MemoryOutOfBounds));
    try testing.expect(trapMatches("out of bounds memory access", error.MemoryOutOfBounds));
    try testing.expect(!trapMatches("out of bounds memory access", error.TableOutOfBounds));
    try testing.expect(trapMatches("out of bounds table access", error.TableOutOfBounds));
    try testing.expect(trapMatches("out of bounds table access", error.TableOutOfBounds));
    try testing.expect(trapMatches("integer divide by zero", error.IntegerDivideByZero));
    try testing.expect(trapMatches("integer overflow", error.IntegerOverflow));
    try testing.expect(trapMatches(
        "invalid conversion to integer",
        error.InvalidConversionToInteger,
    ));
    try testing.expect(trapMatches("undefined element", error.UndefinedElement));
    try testing.expect(trapMatches("uninitialized element", error.UninitializedElement));
    try testing.expect(trapMatches(
        "indirect call type mismatch",
        error.IndirectCallTypeMismatch,
    ));
    try testing.expect(trapMatches("call stack exhausted", error.CallDepthExhausted));
    try testing.expect(trapMatches("call stack exhausted", error.OperandStackExhausted));
    try testing.expect(!trapMatches("call stack exhausted", error.Unreachable));
    try testing.expect(trapMatches("fuel exhausted", error.FuelExhausted));
    // Case-insensitive and fallback: any trap when unmapped.
    try testing.expect(trapMatches("UNREACHABLE", error.Unreachable));
    try testing.expect(trapMatches("something else", error.HostTrap));
    try testing.expect(!trapMatches("something else", error.UnknownExport));
}

test "error category helpers" {
    try testing.expect(isValidateError(error.TypeMismatch));
    try testing.expect(!isValidateError(error.BadMagic));
    try testing.expect(isDecodeError(error.BadMagic));
    try testing.expect(!isDecodeError(error.TypeMismatch));
    try testing.expect(isTrapError(error.Unreachable));
    try testing.expect(!isTrapError(error.UnknownImport));
    try testing.expectEqual(@as(?wasm.Trap, error.Unreachable), trapFromError(error.Unreachable));
    try testing.expectEqual(@as(?wasm.Trap, null), trapFromError(error.UnknownImport));
}

/// `(module (type (func)) (import "spectest" name (func (type 0))))`
fn importFuncModule(comptime name: []const u8) []const u8 {
    const entry = "\x01\x08spectest" ++ [_]u8{name.len} ++ name ++ "\x00\x00";
    const bytes = empty_module_bytes ++ "\x01\x04\x01\x60\x00\x00\x02" ++
        [_]u8{entry.len} ++ entry;
    return bytes;
}

test "assert_unlinkable requires the library's own error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var assembler: Assembler = try .init(gpa, io, &environ);
    defer assembler.deinit();
    var sink: FailureSink = .init(gpa);
    defer sink.deinit();
    var discard_buffer: [64]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&discard_buffer);

    var state: Runner = try .init(.{
        .gpa = gpa,
        .io = io,
        .assembler = &assembler,
        .verbose = false,
        .skips = &.{},
        .failure_sink = &sink,
        .out = &discard.writer,
    }, "unit.wast");
    defer state.deinit();

    const incompatible = "incompatible import type";
    const Case = struct { bytes: []const u8, message: []const u8, passes: bool };
    for ([_]Case{
        // A global, a table, and a memory imported as a function.
        .{ .bytes = importFuncModule("global_i32"), .message = incompatible, .passes = true },
        .{ .bytes = importFuncModule("table"), .message = incompatible, .passes = true },
        .{ .bytes = importFuncModule("memory"), .message = incompatible, .passes = true },
        // A function with another signature.
        .{ .bytes = importFuncModule("print_i32"), .message = incompatible, .passes = true },
        .{ .bytes = importFuncModule("missing"), .message = "unknown import", .passes = true },
        // The wrong link error, a message with no mapping, and a module that links.
        .{ .bytes = importFuncModule("missing"), .message = incompatible, .passes = false },
        .{ .bytes = importFuncModule("table"), .message = "unknown import", .passes = false },
        .{ .bytes = importFuncModule("table"), .message = "something else", .passes = false },
        .{ .bytes = importFuncModule("print"), .message = incompatible, .passes = false },
    }) |case| {
        const passed_before = state.passed;
        state.runCommand(.{ .assert_unlinkable = .{
            .module = .{ .form = .{ .binary = case.bytes } },
            .message = case.message,
        } }, 1);
        try testing.expectEqual(case.passes, state.passed > passed_before);
    }
}

test "command auto-skip: input/output, quote modules, malformed text" {
    const src =
        \\(input "in.txt" (module))
        \\(output "out.txt" (module))
        \\(module quote "(module)")
        \\(module binary "\\00asm\\01\\00\\00\\00")
        \\(assert_malformed (module quote "(func") "unexpected end")
        \\(assert_malformed (module (func)) "unexpected token")
        \\(assert_malformed (module binary "\\00asm") "unexpected end")
        \\(assert_invalid (module quote "(func") "x")
        \\(assert_trap (module quote "(func)") "x")
        \\(invoke "f")
    ;
    var parsed = try script.parse(testing.allocator, src);
    defer parsed.deinit();
    const cmds = parsed.slice();
    try testing.expectEqual(@as(usize, 10), cmds.len);
    try testing.expect(commandAutoSkip(cmds[0]) != null);
    try testing.expect(commandAutoSkip(cmds[1]) != null);
    try testing.expect(commandAutoSkip(cmds[2]) != null);
    try testing.expect(commandAutoSkip(cmds[3]) == null);
    try testing.expect(commandAutoSkip(cmds[4]) != null);
    try testing.expect(commandAutoSkip(cmds[5]) != null);
    try testing.expect(commandAutoSkip(cmds[6]) == null);
    try testing.expect(commandAutoSkip(cmds[7]) != null);
    try testing.expect(commandAutoSkip(cmds[8]) != null);
    try testing.expect(commandAutoSkip(cmds[9]) == null);
}
