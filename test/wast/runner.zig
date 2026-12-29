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

pub fn fileSkipReason(skips: []const SkipEntry, rel_path: []const u8) ?[]const u8 {
    for (skips) |entry| {
        if (entry.line != null) continue;
        if (std.mem.eql(u8, entry.path, rel_path)) return entry.reason;
    }
    return null;
}

pub fn commandSkipReason(
    skips: []const SkipEntry,
    rel_path: []const u8,
    start_line: u32,
    end_line: u32,
) ?[]const u8 {
    for (skips) |entry| {
        const line = entry.line orelse continue;
        if (line < start_line or line > end_line) continue;
        if (std.mem.eql(u8, entry.path, rel_path)) return entry.reason;
    }
    return null;
}

/// Strips the testsuite prefix from a file path so skip-list entries can use
/// paths relative to `test/testsuite/`.
pub fn skipRelativePath(path: []const u8) []const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (std.mem.startsWith(u8, p, "test/testsuite/")) return p["test/testsuite/".len..];
    const marker = "/test/testsuite/";
    if (std.mem.find(u8, p, marker)) |idx| return p[idx + marker.len ..];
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

pub fn valueMatches(
    actual: wasm.Value,
    expected: script.Value,
    module: ?*const wasm.Module,
) bool {
    return switch (expected) {
        .either => |alts| blk: {
            for (alts) |alt| {
                if (valueMatches(actual, alt, module)) break :blk true;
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
                .index => |index| got != null and got.? == index,
                .name => |name| blk: {
                    if (module) |m| {
                        if (resolveFuncByName(m, name)) |index| {
                            break :blk got != null and got.? == index;
                        }
                    }
                    // Unresolvable name: accept any non-null reference.
                    break :blk !isNullRef(got);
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

pub fn isLinkError(err: anyerror) bool {
    return switch (err) {
        error.UnknownImport,
        error.DuplicateImport,
        error.InvalidImportBinding,
        error.ImportKindMismatch,
        error.ImportTypeMismatch,
        error.MemoryLimitExceeded,
        error.TableLimitExceeded,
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
        .funcref => |r| if (r) |i|
            std.mem.print(buf, "funcref({d})", .{i}) catch "funcref"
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

fn declaredFuncType(module: *const wasm.Module, type_index: u32) ?wasm.FuncType {
    if (type_index >= module.raw.types.len) return null;
    return module.raw.types[type_index];
}

const Handle = struct {
    module: *wasm.Module,
    inst: *wasm.Instance,
};

const Spectest = struct {
    global_i32: wasm.Global,
    global_i64: wasm.Global,
    global_f32: wasm.Global,
    global_f64: wasm.Global,
    memory: wasm.Memory,
    table: wasm.Table,

    fn init(gpa: Allocator) !Spectest {
        var state: Spectest = .{
            .global_i32 = .init(.i32, .constant, .{ .i32 = 666 }),
            .global_i64 = .init(.i64, .constant, .{ .i64 = 666 }),
            .global_f32 = .init(.f32, .constant, .{ .f32 = 666.6 }),
            .global_f64 = .init(.f64, .constant, .{ .f64 = 666.6 }),
            .memory = undefined,
            .table = undefined,
        };
        state.memory = try .init(gpa, 1, 2);
        errdefer state.memory.deinit();
        state.table = try .init(gpa, 10, 20);
        return state;
    }

    fn deinit(self: *Spectest) void {
        self.table.deinit();
        self.memory.deinit();
        self.* = undefined;
    }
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

const no_valtypes: [0]wasm.Valtype = .{};
const i32_valtypes = [_]wasm.Valtype{.i32};
const i64_valtypes = [_]wasm.Valtype{.i64};
const f32_valtypes = [_]wasm.Valtype{.f32};
const f64_valtypes = [_]wasm.Valtype{.f64};
const i32_f32_valtypes = [_]wasm.Valtype{ .i32, .f32 };
const f64_f64_valtypes = [_]wasm.Valtype{ .f64, .f64 };

const SpectestFuncSig = struct {
    name: []const u8,
    params: []const wasm.Valtype,
};

const spectest_func_sigs = [_]SpectestFuncSig{
    .{ .name = "print", .params = &no_valtypes },
    .{ .name = "print_i32", .params = &i32_valtypes },
    .{ .name = "print_i64", .params = &i64_valtypes },
    .{ .name = "print_f32", .params = &f32_valtypes },
    .{ .name = "print_f64", .params = &f64_valtypes },
    .{ .name = "print_i32_f32", .params = &i32_f32_valtypes },
    .{ .name = "print_f64_f64", .params = &f64_f64_valtypes },
};

/// Signature of a `spectest` print function, used to reject imports whose
/// declared type differs from the host function's type.
fn spectestFuncType(name: []const u8) ?wasm.FuncType {
    for (spectest_func_sigs) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return .{ .params = entry.params, .results = &no_valtypes };
        }
    }
    return null;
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
    skips: []const SkipEntry,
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
        var end_line: u32 = 0;
        if (cmd_index < command_roots.len) {
            const node = tree.nodes[command_roots[cmd_index]];
            start_line = lines.lineAt(node.start);
            const end_offset: usize = if (node.end > 0) node.end - 1 else 0;
            end_line = lines.lineAt(end_offset);
        }
        if (commandSkipReason(opts.skips, rel_path, start_line, end_line)) |reason| {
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
    spectest: Spectest,
    handles: std.ArrayList(*Handle) = .empty,
    ids: std.StringHashMapUnmanaged(*Handle) = .empty,
    registrations: std.StringHashMapUnmanaged(*Handle) = .empty,
    current: ?*Handle = null,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,

    fn init(opts: RunOptions, rel_path: []const u8) !Runner {
        return .{
            .gpa = opts.gpa,
            .assembler = opts.assembler,
            .verbose = opts.verbose,
            .rel_path = rel_path,
            .out = opts.out,
            .sink = opts.failure_sink,
            .spectest = try .init(opts.gpa),
        };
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
        self.spectest.deinit();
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

    fn resolveImport(
        self: *Runner,
        module: *const wasm.Module,
        entry: anytype,
    ) !?wasm.Import {
        const module_name = entry.module;
        const name = entry.name;
        if (std.mem.eql(u8, module_name, "spectest")) {
            switch (entry.desc) {
                .func => |type_index| {
                    const declared = declaredFuncType(module, type_index) orelse return null;
                    const expected = spectestFuncType(name) orelse return null;
                    if (!expected.eql(declared)) return null;
                    return .{ .module = module_name, .name = name, .func = &spectestNoop };
                },
                .global => {
                    if (std.mem.eql(u8, name, "global_i32")) {
                        return .{
                            .module = module_name,
                            .name = name,
                            .global = &self.spectest.global_i32,
                        };
                    }
                    if (std.mem.eql(u8, name, "global_i64")) {
                        return .{
                            .module = module_name,
                            .name = name,
                            .global = &self.spectest.global_i64,
                        };
                    }
                    if (std.mem.eql(u8, name, "global_f32")) {
                        return .{
                            .module = module_name,
                            .name = name,
                            .global = &self.spectest.global_f32,
                        };
                    }
                    if (std.mem.eql(u8, name, "global_f64")) {
                        return .{
                            .module = module_name,
                            .name = name,
                            .global = &self.spectest.global_f64,
                        };
                    }
                },
                .memory => {
                    if (std.mem.eql(u8, name, "memory")) {
                        return .{
                            .module = module_name,
                            .name = name,
                            .memory = &self.spectest.memory,
                        };
                    }
                },
                .table => {
                    if (std.mem.eql(u8, name, "table")) {
                        return .{
                            .module = module_name,
                            .name = name,
                            .table = &self.spectest.table,
                        };
                    }
                },
            }
            return null;
        }

        const provider = self.registrations.get(module_name) orelse return null;
        switch (entry.desc) {
            .func => |type_index| {
                const index = provider.inst.funcIndex(name) orelse return null;
                _ = declaredFuncType(module, type_index) orelse return null;
                // A wasm-function binding is linked onto the shared stack;
                // `Instance.spawn` compares the provider's actual signature
                // with the importer's declared type and fails the link with
                // ImportTypeMismatch when they differ.
                return .{
                    .module = module_name,
                    .name = name,
                    .wasm_func = .{
                        .target = @ptrCast(provider.inst.core),
                        .func_index = index,
                    },
                };
            },
            .global => {
                const global = provider.inst.exportGlobal(name) orelse return null;
                return .{ .module = module_name, .name = name, .global = global };
            },
            .memory => {
                const memory = provider.inst.exportMemory(name) orelse return null;
                return .{ .module = module_name, .name = name, .memory = memory };
            },
            .table => {
                const table = provider.inst.exportTable(name) orelse return null;
                return .{ .module = module_name, .name = name, .table = table };
            },
        }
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
            if (try self.resolveImport(module, entry)) |binding| {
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
                    const converted = convertArgument(arg, handle.module) catch |err| {
                        switch (err) {
                            error.UnsupportedArgument => {
                                self.fail(
                                    line,
                                    "invoke \"{s}\": unsupported argument",
                                    .{inv.name},
                                );
                            },
                            error.UnknownFunctionName => {
                                self.fail(
                                    line,
                                    "invoke \"{s}\": cannot resolve funcref name",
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
                const module: ?*const wasm.Module =
                    if (self.resolveInstance(a.action.moduleId())) |h| h.module else null;
                for (actual, a.expected, 0..) |act, exp, i| {
                    if (!valueMatches(act, exp, module)) {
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
            if (isLinkError(err)) return;
            self.fail(line, "assert_unlinkable: expected link error \"{s}\", got {s}", .{
                a.message, @errorName(err),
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
    module: *const wasm.Module,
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
            .index => |index| .{ .funcref = index },
            .name => |name| .{
                .funcref = resolveFuncByName(module, name) orelse return error.UnknownFunctionName,
            },
            .any => error.UnsupportedArgument,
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

test "skip matching: file-level and command line spans" {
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
        commandSkipReason(entries, "other.wast", 8, 12).?,
    );
    try testing.expect(commandSkipReason(entries, "other.wast", 13, 19) == null);
    try testing.expectEqualStrings(
        "line twenty",
        commandSkipReason(entries, "other.wast", 20, 20).?,
    );
    try testing.expect(commandSkipReason(entries, "nope.wast", 0, 100) == null);
}

test "skipRelativePath strips testsuite prefixes" {
    try testing.expectEqualStrings("i32.wast", skipRelativePath("test/testsuite/i32.wast"));
    try testing.expectEqualStrings("i32.wast", skipRelativePath("./test/testsuite/i32.wast"));
    try testing.expectEqualStrings(
        "custom/foo.wast",
        skipRelativePath("/tmp/repo/test/testsuite/custom/foo.wast"),
    );
    try testing.expectEqualStrings("i32.wast", skipRelativePath("i32.wast"));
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

test "value matching: either and funcref" {
    const alts = [_]script.Value{ .{ .i32 = 1 }, .{ .i32 = 2 } };
    try testing.expect(valueMatches(.{ .i32 = 2 }, .{ .either = &alts }, null));
    try testing.expect(!valueMatches(.{ .i32 = 3 }, .{ .either = &alts }, null));

    try testing.expect(valueMatches(.{ .funcref = null }, .funcref_null, null));
    try testing.expect(!valueMatches(.{ .funcref = 0 }, .funcref_null, null));
    try testing.expect(valueMatches(.{ .funcref = 0 }, .{ .funcref_ref = .any }, null));
    try testing.expect(!valueMatches(.{ .funcref = null }, .{ .funcref_ref = .any }, null));
    try testing.expect(valueMatches(.{ .funcref = 3 }, .{ .funcref_ref = .{
        .index = 3,
    } }, null));
    try testing.expect(!valueMatches(.{ .funcref = 3 }, .{ .funcref_ref = .{
        .index = 4,
    } }, null));
    // Unresolvable name: any non-null matches.
    try testing.expect(valueMatches(.{ .funcref = 1 }, .{ .funcref_ref = .{
        .name = "$missing",
    } }, null));
    try testing.expect(!valueMatches(.{ .funcref = null }, .{ .funcref_ref = .{
        .name = "$missing",
    } }, null));
}

test "value matching resolves function names through the name section" {
    const bytes = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x03\x02\x01\x00" ++
        "\x0a\x04\x01\x02\x00\x0b" ++
        "\x00\x0b\x04name\x01\x04\x01\x00\x01f";
    var module = try wasm.Module.compile(testing.allocator, bytes, .{});
    defer module.deinit();
    try testing.expectEqualStrings("f", module.functionName(0).?);
    try testing.expect(valueMatches(.{ .funcref = 0 }, .{ .funcref_ref = .{
        .name = "$f",
    } }, &module));
    try testing.expect(!valueMatches(.{ .funcref = 1 }, .{ .funcref_ref = .{
        .name = "$f",
    } }, &module));
    // Missing name falls back to any non-null.
    try testing.expect(valueMatches(.{ .funcref = 1 }, .{ .funcref_ref = .{
        .name = "$other",
    } }, &module));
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
    try testing.expect(isLinkError(error.UnknownImport));
    try testing.expect(!isLinkError(error.Unreachable));
    try testing.expect(isTrapError(error.Unreachable));
    try testing.expect(!isTrapError(error.UnknownImport));
    try testing.expectEqual(@as(?wasm.Trap, error.Unreachable), trapFromError(error.Unreachable));
    try testing.expectEqual(@as(?wasm.Trap, null), trapFromError(error.UnknownImport));
}

test "spectest function signatures" {
    const print_i32 = spectestFuncType("print_i32").?;
    try testing.expectEqualSlices(wasm.Valtype, &.{.i32}, print_i32.params);
    try testing.expectEqual(@as(usize, 0), print_i32.results.len);
    const print_i32_f32 = spectestFuncType("print_i32_f32").?;
    try testing.expectEqualSlices(wasm.Valtype, &.{ .i32, .f32 }, print_i32_f32.params);
    try testing.expectEqual(@as(usize, 0), print_i32_f32.results.len);
    try testing.expectEqual(@as(usize, 0), spectestFuncType("print").?.params.len);
    try testing.expect(spectestFuncType("not_a_spectest_func") == null);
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
