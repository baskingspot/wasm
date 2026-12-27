//! Stack machine over a linked `Instance`: executes validated instructions,
//! charges one fuel unit per instruction, and reports traps with the trapping
//! instruction's function and absolute module byte offset.
//!
//! The value stack is untyped `u64` slots; types come from validation. i32 and
//! f32 occupy the low 32 bits zero-extended; funcref slots hold `Funcref`
//! handles (0 null, non-zero owned or relative handles).
//!
//! `Instance.run` executes frames on the root instance's shared stack, while
//! each frame resolves functions, memory, tables, and globals through the
//! `Core` of the instance that owns the frame. That lets a function owned by
//! another instance run correctly after a cross-instance `call_indirect`.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const Call = @import("Call.zig");
const Funcref = @import("Funcref.zig");
const Import = @import("Import.zig");
const Instance = @import("Instance.zig");
const Core = Instance.Core;
const Frame = Instance.Frame;
const InstrModule = @import("Instr.zig");
const Imm = InstrModule.Imm;
const Instr = InstrModule.Instr;
const MemArg = InstrModule.MemArg;
const Op = InstrModule.Op;
const Memory = @import("Memory.zig");
const numeric = @import("numeric.zig");
const RawModule = @import("RawModule.zig");
const Trap = @import("Trap.zig").Trap;
const Validated = @import("Validated.zig");
const Target = Validated.Target;
const ValidatedFn = Validated.ValidatedFn;
const value_mod = @import("Value.zig");

/// Executes frames until the frame stack empties or a host call sets
/// `exit_code`. Results stay on `inst.values` for the caller to collect.
pub fn run(inst: *Instance) Trap!void {
    while (inst.fp > 0 and inst.exit_code == null) {
        const frame = &inst.frames[inst.fp - 1];
        const owner = frame.inst;
        const vfn = bodyOf(owner, frame.func);
        if (frame.pc >= vfn.code.len) {
            returnFromFrame(inst, frame, vfn);
            continue;
        }
        const instr = vfn.code[frame.pc];
        if (inst.fuel_remaining == 0) {
            inst.trap_info = .{ .function = frame.func, .offset = instr.offset };
            return error.FuelExhausted;
        }
        inst.fuel_remaining -= 1;
        frame.pc += 1;
        execute(inst, frame, vfn, instr) catch |trap| {
            inst.trap_info = .{ .function = frame.func, .offset = instr.offset };
            return trap;
        };
    }
}

fn bodyOf(owner: *const Core, func_index: u32) *const ValidatedFn {
    // Frames are only pushed for the ultimate wasm owner, so `.foreign` and
    // `.host` entries never reach here.
    const fn_index = switch (owner.funcs[func_index]) {
        .wasm => |index| index,
        .host, .foreign => unreachable,
    };
    return &owner.module.validated.funcs[fn_index];
}

fn execute(inst: *Instance, frame: *Frame, vfn: *const ValidatedFn, instr: Instr) Trap!void {
    const owner = frame.inst;
    switch (instr.op) {
        .unreachable_ => return error.Unreachable,
        .nop, .block, .loop, .end => {},
        .if_x => {
            const cond = popI32(inst);
            if (cond == 0) frame.pc = vfn.targets[instr.imm.target].pc;
        },
        .else_x => frame.pc = vfn.targets[instr.imm.target].pc,
        .br => branchTo(inst, frame, vfn.targets[instr.imm.target]),
        .br_if => {
            const cond = popI32(inst);
            if (cond != 0) branchTo(inst, frame, vfn.targets[instr.imm.target]);
        },
        .br_table => {
            const arm = popI32(inst);
            const selector = instr.imm.br_table;
            const target_index = if (arm < selector.count)
                vfn.br_table[selector.start + arm]
            else
                selector.default;
            branchTo(inst, frame, vfn.targets[target_index]);
        },
        .return_x => returnFromFrame(inst, frame, vfn),
        .call => try inst.enterCallIn(owner, instr.imm.idx),
        .call_indirect => try callIndirect(inst, frame, instr.imm.call_indirect),
        .drop => inst.sp -= 1,
        .select, .select_t => select(inst),
        .local_get => push(inst, inst.values[frame.base + instr.imm.idx]),
        .local_set => inst.values[frame.base + instr.imm.idx] = pop(inst),
        .local_tee => inst.values[frame.base + instr.imm.idx] = inst.values[inst.sp - 1],
        .ref_null => push(inst, 0),
        .ref_func => push(inst, owner.funcRefHandle(instr.imm.idx) orelse unreachable),
        .ref_is_null => push(inst, @intFromBool(pop(inst) == 0)),
        .global_get => push(inst, owner.globals[instr.imm.idx].getSlot()),
        .global_set => owner.globals[instr.imm.idx].setSlot(pop(inst)),
        .table_get,
        .table_set,
        .table_init,
        .elem_drop,
        .table_copy,
        .table_grow,
        .table_size,
        .table_fill,
        => try tableOp(inst, frame, instr),
        .i32_load,
        .i64_load,
        .f32_load,
        .f64_load,
        .i32_load8_s,
        .i32_load8_u,
        .i32_load16_s,
        .i32_load16_u,
        .i64_load8_s,
        .i64_load8_u,
        .i64_load16_s,
        .i64_load16_u,
        .i64_load32_s,
        .i64_load32_u,
        .i32_store,
        .i64_store,
        .f32_store,
        .f64_store,
        .i32_store8,
        .i32_store16,
        .i64_store8,
        .i64_store16,
        .i64_store32,
        .memory_size,
        .memory_grow,
        .memory_init,
        .data_drop,
        .memory_copy,
        .memory_fill,
        => try memoryOp(inst, frame, instr),
        else => try arithmetic(inst, instr),
    }
}

fn returnFromFrame(inst: *Instance, frame: *Frame, vfn: *const ValidatedFn) void {
    const arity = vfn.result_count;
    const src = inst.sp - arity;
    if (arity > 0 and frame.base != src) {
        const dest = inst.values[frame.base .. frame.base + arity];
        @memmove(dest, inst.values[src .. src + arity]);
    }
    inst.sp = frame.base + arity;
    inst.fp -= 1;
}

fn branchTo(inst: *Instance, frame: *Frame, target: Target) void {
    const dest = frame.base + frame.local_count + target.height;
    const src = inst.sp - target.arity;
    if (target.arity > 0 and dest != src) {
        const copied = inst.values[src .. src + target.arity];
        @memmove(inst.values[dest .. dest + target.arity], copied);
    }
    inst.sp = dest + target.arity;
    frame.pc = target.pc;
}

fn select(inst: *Instance) void {
    const cond = popI32(inst);
    const rhs = pop(inst);
    const lhs = pop(inst);
    push(inst, if (cond != 0) lhs else rhs);
}

fn callIndirect(inst: *Instance, frame: *Frame, imm: @FieldType(Imm, "call_indirect")) Trap!void {
    const caller = frame.inst;
    const table_index: usize = imm.table_index;
    if (table_index >= caller.tables.len) return error.UndefinedElement;
    const table = caller.tables[table_index];
    const element = popI32(inst);
    const handle = table.get(element) catch return error.UndefinedElement;
    if (Funcref.isNull(handle)) return error.UninitializedElement;

    var owner: *Core = caller;
    var func_index: u32 = undefined;
    if (Funcref.obj(handle)) |object| {
        owner = @ptrCast(@alignCast(object.instance));
        func_index = object.func_index;
    } else {
        func_index = Funcref.index(handle) orelse return error.UninitializedElement;
    }
    if (func_index >= owner.funcs.len) return error.IndirectCallTypeMismatch;

    const resolved = owner.resolveFunc(func_index) orelse
        return error.IndirectCallTypeMismatch;
    const declared = caller.module.raw.types[imm.type_index];
    const actual = switch (resolved) {
        .host => |h| h.func_type,
        .wasm => |w| w.func_type,
    };
    if (!actual.eql(declared)) return error.IndirectCallTypeMismatch;
    return inst.enterCallResolved(resolved);
}

// ---- Table and bulk-table operations ----

fn tableOp(inst: *Instance, frame: *Frame, instr: Instr) Trap!void {
    const owner = frame.inst;
    switch (instr.op) {
        .table_get => {
            const table = owner.tables[tableIndexOf(instr.imm)];
            const index = popI32(inst);
            const slot = table.get(index) catch return error.TableOutOfBounds;
            push(inst, slot);
        },
        .table_set => {
            const table = owner.tables[tableIndexOf(instr.imm)];
            const slot = pop(inst);
            const index = popI32(inst);
            table.set(index, slot) catch return error.TableOutOfBounds;
        },
        .table_size => push(inst, owner.tables[tableIndexOf(instr.imm)].size()),
        .table_grow => {
            const table = owner.tables[tableIndexOf(instr.imm)];
            const delta = popI32(inst);
            const init = pop(inst);
            const previous = table.grow(delta);
            if (previous >= 0 and init != 0) {
                // `Table.grow` fills new entries with null; wasm fills them
                // with the init operand instead.
                const start: u32 = @intCast(previous);
                table.fill(start, init, delta) catch return error.TableOutOfBounds;
            }
            pushI32(inst, @bitCast(previous));
        },
        .table_fill => {
            const table = owner.tables[tableIndexOf(instr.imm)];
            const length = popI32(inst);
            const slot = pop(inst);
            const dest = popI32(inst);
            table.fill(dest, slot, length) catch return error.TableOutOfBounds;
        },
        .elem_drop => owner.elem_dropped[tableIndexOf(instr.imm)] = true,
        .table_init => try tableInit(inst, frame, instr.imm),
        .table_copy => try tableCopy(inst, frame, instr.imm),
        else => unreachable,
    }
}

fn tableInit(inst: *Instance, frame: *Frame, imm: Imm) Trap!void {
    const owner = frame.inst;
    // The validator emits `misc.a = elem segment, misc.b = table`.
    const pair = indexPair(imm);
    const table = owner.tables[pair.b];
    const segment = pair.a;
    const length = popI32(inst);
    const src = popI32(inst);
    const dest = popI32(inst);
    const exprs = owner.module.validated.elem_inits[segment];
    const available: u64 = if (owner.elem_dropped[segment]) 0 else exprs.len;
    const table_size: u64 = table.size();
    if (@as(u64, src) + length > available) return error.TableOutOfBounds;
    if (@as(u64, dest) + length > table_size) return error.TableOutOfBounds;
    const base: usize = src;
    for (0..length) |i| {
        const expr = exprs[base + i];
        const offset = dest + @as(u32, @intCast(i));
        table.set(offset, owner.elemSlot(expr)) catch return error.TableOutOfBounds;
    }
}

fn tableCopy(inst: *Instance, frame: *Frame, imm: Imm) Trap!void {
    // `misc.a` is the destination table, `misc.b` the source.
    const owner = frame.inst;
    const pair = indexPair(imm);
    const dest_table = owner.tables[pair.a];
    const src_table = owner.tables[pair.b];
    const length = popI32(inst);
    const src = popI32(inst);
    const dest = popI32(inst);
    if (dest_table == src_table) {
        dest_table.copy(dest, src, length) catch return error.TableOutOfBounds;
        return;
    }
    const src_size: u64 = src_table.size();
    const dest_size: u64 = dest_table.size();
    if (@as(u64, src) + length > src_size) return error.TableOutOfBounds;
    if (@as(u64, dest) + length > dest_size) return error.TableOutOfBounds;
    if (length == 0) return;
    const from: usize = src;
    const to: usize = dest;
    const count: usize = length;
    // Distinct tables never alias, so the copy cannot overlap.
    @memcpy(
        dest_table.entries[to .. to + count],
        src_table.entries[from .. from + count],
    );
}

// ---- Memory operations ----

const MemoryRange = struct { memory: *Memory, start: usize };

fn memoryOp(inst: *Instance, frame: *Frame, instr: Instr) Trap!void {
    const owner = frame.inst;
    const memarg = switch (instr.imm) {
        .memarg => |value| value,
        else => MemArg{ .offset = 0, .alignment = 0 },
    };
    switch (instr.op) {
        .i32_load,
        .i64_load,
        .f32_load,
        .f64_load,
        .i32_load8_s,
        .i32_load8_u,
        .i32_load16_s,
        .i32_load16_u,
        .i64_load8_s,
        .i64_load8_u,
        .i64_load16_s,
        .i64_load16_u,
        .i64_load32_s,
        .i64_load32_u,
        => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            switch (instr.op) {
                .i32_load => push(inst, try loadLe(inst, memory, u32, memarg)),
                .i64_load => push(inst, try loadLe(inst, memory, u64, memarg)),
                .f32_load => push(inst, try loadLe(inst, memory, u32, memarg)),
                .f64_load => push(inst, try loadLe(inst, memory, u64, memarg)),
                .i32_load8_s => push(
                    inst,
                    signExtendI32(i8, @bitCast(try loadLe(inst, memory, u8, memarg))),
                ),
                .i32_load8_u => push(inst, try loadLe(inst, memory, u8, memarg)),
                .i32_load16_s => push(
                    inst,
                    signExtendI32(i16, @bitCast(try loadLe(inst, memory, u16, memarg))),
                ),
                .i32_load16_u => push(inst, try loadLe(inst, memory, u16, memarg)),
                .i64_load8_s => push(
                    inst,
                    signExtendI64(i8, @bitCast(try loadLe(inst, memory, u8, memarg))),
                ),
                .i64_load8_u => push(inst, try loadLe(inst, memory, u8, memarg)),
                .i64_load16_s => push(
                    inst,
                    signExtendI64(i16, @bitCast(try loadLe(inst, memory, u16, memarg))),
                ),
                .i64_load16_u => push(inst, try loadLe(inst, memory, u16, memarg)),
                .i64_load32_s => push(
                    inst,
                    signExtendI64(i32, @bitCast(try loadLe(inst, memory, u32, memarg))),
                ),
                .i64_load32_u => push(inst, try loadLe(inst, memory, u32, memarg)),
                else => unreachable,
            }
        },
        .i32_store, .f32_store => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            const value = popI32(inst);
            try storeLe(inst, memory, memarg, u32, value);
        },
        .i64_store, .f64_store => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            const value = pop(inst);
            try storeLe(inst, memory, memarg, u64, value);
        },
        .i32_store8 => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            try storeLe(inst, memory, memarg, u8, @truncate(popI32(inst)));
        },
        .i32_store16 => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            try storeLe(inst, memory, memarg, u16, @truncate(popI32(inst)));
        },
        .i64_store8 => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            try storeLe(inst, memory, memarg, u8, @truncate(pop(inst)));
        },
        .i64_store16 => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            try storeLe(inst, memory, memarg, u16, @truncate(pop(inst)));
        },
        .i64_store32 => {
            const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
            try storeLe(inst, memory, memarg, u32, @truncate(pop(inst)));
        },
        .memory_size => push(inst, if (owner.memory_ptr) |memory| memory.sizePages() else 0),
        .memory_grow => {
            const delta = popI32(inst);
            const previous: i32 = if (owner.memory_ptr) |memory| memory.grow(delta) else -1;
            pushI32(inst, @bitCast(previous));
        },
        .memory_init => try memoryInit(inst, owner, instr.imm),
        .data_drop => owner.data_dropped[tableIndexOf(instr.imm)] = true,
        .memory_copy => try memoryCopy(inst, owner),
        .memory_fill => try memoryFill(inst, owner),
        else => unreachable,
    }
}

fn memRange(inst: *Instance, memory: *Memory, memarg: MemArg, size: u64) Trap!MemoryRange {
    const address: u64 = @as(u64, popI32(inst)) + memarg.offset;
    const capacity: u64 = memory.bytes.len;
    if (address + size > capacity) return error.MemoryOutOfBounds;
    return .{ .memory = memory, .start = @intCast(address) };
}

fn loadLe(inst: *Instance, memory: *Memory, comptime T: type, memarg: MemArg) Trap!T {
    const range = try memRange(inst, memory, memarg, @sizeOf(T));
    return mem.readInt(T, range.memory.bytes[range.start..][0..@sizeOf(T)], .little);
}

fn storeLe(
    inst: *Instance,
    memory: *Memory,
    memarg: MemArg,
    comptime T: type,
    value: T,
) Trap!void {
    const range = try memRange(inst, memory, memarg, @sizeOf(T));
    mem.writeInt(T, range.memory.bytes[range.start..][0..@sizeOf(T)], value, .little);
}

fn memoryInit(inst: *Instance, owner: *const Core, imm: Imm) Trap!void {
    const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
    const segment = tableIndexOf(imm);
    const length = popI32(inst);
    const src = popI32(inst);
    const dest = popI32(inst);
    const bytes = owner.module.raw.data[segment].bytes;
    const available: u64 = if (owner.data_dropped[segment]) 0 else bytes.len;
    const capacity: u64 = memory.bytes.len;
    if (@as(u64, src) + length > available) return error.MemoryOutOfBounds;
    if (@as(u64, dest) + length > capacity) return error.MemoryOutOfBounds;
    if (length == 0) return;
    const from: usize = src;
    const to: usize = dest;
    @memcpy(memory.bytes[to .. to + length], bytes[from .. from + length]);
}

fn memoryCopy(inst: *Instance, owner: *const Core) Trap!void {
    const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
    const length = popI32(inst);
    const src = popI32(inst);
    const dest = popI32(inst);
    const capacity: u64 = memory.bytes.len;
    if (@as(u64, src) + length > capacity) return error.MemoryOutOfBounds;
    if (@as(u64, dest) + length > capacity) return error.MemoryOutOfBounds;
    if (length == 0) return;
    const from: usize = src;
    const to: usize = dest;
    @memmove(memory.bytes[to .. to + length], memory.bytes[from .. from + length]);
}

fn memoryFill(inst: *Instance, owner: *const Core) Trap!void {
    const memory = owner.memory_ptr orelse return error.MemoryOutOfBounds;
    const length = popI32(inst);
    const value = popI32(inst);
    const dest = popI32(inst);
    const capacity: u64 = memory.bytes.len;
    if (@as(u64, dest) + length > capacity) return error.MemoryOutOfBounds;
    if (length == 0) return;
    const to: usize = dest;
    @memset(memory.bytes[to .. to + length], @truncate(value));
}

// ---- Numeric and constant operations ----

fn arithmetic(inst: *Instance, instr: Instr) Trap!void {
    const op = instr.op;
    switch (op) {
        .i32_const => push(inst, @as(u32, @bitCast(instr.imm.i32))),
        .i64_const => push(inst, @as(u64, @bitCast(instr.imm.i64))),
        .f32_const => push(inst, instr.imm.f32),
        .f64_const => push(inst, instr.imm.f64),
        .i32_eqz => push(inst, @intFromBool(numeric.i32Eqz(popI32(inst)))),
        .i32_eq,
        .i32_ne,
        .i32_lt_s,
        .i32_lt_u,
        .i32_gt_s,
        .i32_gt_u,
        .i32_le_s,
        .i32_le_u,
        .i32_ge_s,
        .i32_ge_u,
        => i32Compare(inst, op),

        .i64_eqz => push(inst, @intFromBool(numeric.i64Eqz(pop(inst)))),
        .i64_eq,
        .i64_ne,
        .i64_lt_s,
        .i64_lt_u,
        .i64_gt_s,
        .i64_gt_u,
        .i64_le_s,
        .i64_le_u,
        .i64_ge_s,
        .i64_ge_u,
        => i64Compare(inst, op),

        .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge => f32Compare(inst, op),
        .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => f64Compare(inst, op),

        .i32_clz, .i32_ctz, .i32_popcnt, .i32_extend8_s, .i32_extend16_s => i32Unary(inst, op),
        .i32_add,
        .i32_sub,
        .i32_mul,
        .i32_div_s,
        .i32_div_u,
        .i32_rem_s,
        .i32_rem_u,
        .i32_and,
        .i32_or,
        .i32_xor,
        .i32_shl,
        .i32_shr_s,
        .i32_shr_u,
        .i32_rotl,
        .i32_rotr,
        => try i32Binary(inst, op),

        .i64_clz,
        .i64_ctz,
        .i64_popcnt,
        .i64_extend8_s,
        .i64_extend16_s,
        .i64_extend32_s,
        => i64Unary(inst, op),
        .i64_add,
        .i64_sub,
        .i64_mul,
        .i64_div_s,
        .i64_div_u,
        .i64_rem_s,
        .i64_rem_u,
        .i64_and,
        .i64_or,
        .i64_xor,
        .i64_shl,
        .i64_shr_s,
        .i64_shr_u,
        .i64_rotl,
        .i64_rotr,
        => try i64Binary(inst, op),

        .f32_abs,
        .f32_neg,
        .f32_ceil,
        .f32_floor,
        .f32_trunc,
        .f32_nearest,
        .f32_sqrt,
        => f32Unary(inst, op),
        .f32_add,
        .f32_sub,
        .f32_mul,
        .f32_div,
        .f32_min,
        .f32_max,
        .f32_copysign,
        => f32Binary(inst, op),

        .f64_abs,
        .f64_neg,
        .f64_ceil,
        .f64_floor,
        .f64_trunc,
        .f64_nearest,
        .f64_sqrt,
        => f64Unary(inst, op),
        .f64_add,
        .f64_sub,
        .f64_mul,
        .f64_div,
        .f64_min,
        .f64_max,
        .f64_copysign,
        => f64Binary(inst, op),

        else => try convert(inst, op),
    }
}

fn i32Compare(inst: *Instance, op: Op) void {
    const b = popI32(inst);
    const a = popI32(inst);
    const result = switch (op) {
        .i32_eq => numeric.i32Eq(a, b),
        .i32_ne => numeric.i32Ne(a, b),
        .i32_lt_s => numeric.i32LtS(a, b),
        .i32_lt_u => numeric.i32LtU(a, b),
        .i32_gt_s => numeric.i32GtS(a, b),
        .i32_gt_u => numeric.i32GtU(a, b),
        .i32_le_s => numeric.i32LeS(a, b),
        .i32_le_u => numeric.i32LeU(a, b),
        .i32_ge_s => numeric.i32GeS(a, b),
        .i32_ge_u => numeric.i32GeU(a, b),
        else => unreachable,
    };
    push(inst, @intFromBool(result));
}

fn i64Compare(inst: *Instance, op: Op) void {
    const b = pop(inst);
    const a = pop(inst);
    const result = switch (op) {
        .i64_eq => numeric.i64Eq(a, b),
        .i64_ne => numeric.i64Ne(a, b),
        .i64_lt_s => numeric.i64LtS(a, b),
        .i64_lt_u => numeric.i64LtU(a, b),
        .i64_gt_s => numeric.i64GtS(a, b),
        .i64_gt_u => numeric.i64GtU(a, b),
        .i64_le_s => numeric.i64LeS(a, b),
        .i64_le_u => numeric.i64LeU(a, b),
        .i64_ge_s => numeric.i64GeS(a, b),
        .i64_ge_u => numeric.i64GeU(a, b),
        else => unreachable,
    };
    push(inst, @intFromBool(result));
}

fn f32Compare(inst: *Instance, op: Op) void {
    const b = popI32(inst);
    const a = popI32(inst);
    const result = switch (op) {
        .f32_eq => numeric.f32Eq(a, b),
        .f32_ne => numeric.f32Ne(a, b),
        .f32_lt => numeric.f32Lt(a, b),
        .f32_gt => numeric.f32Gt(a, b),
        .f32_le => numeric.f32Le(a, b),
        .f32_ge => numeric.f32Ge(a, b),
        else => unreachable,
    };
    push(inst, @intFromBool(result));
}

fn f64Compare(inst: *Instance, op: Op) void {
    const b = pop(inst);
    const a = pop(inst);
    const result = switch (op) {
        .f64_eq => numeric.f64Eq(a, b),
        .f64_ne => numeric.f64Ne(a, b),
        .f64_lt => numeric.f64Lt(a, b),
        .f64_gt => numeric.f64Gt(a, b),
        .f64_le => numeric.f64Le(a, b),
        .f64_ge => numeric.f64Ge(a, b),
        else => unreachable,
    };
    push(inst, @intFromBool(result));
}

fn i32Unary(inst: *Instance, op: Op) void {
    const a = popI32(inst);
    const result: u32 = switch (op) {
        .i32_clz => numeric.i32Clz(a),
        .i32_ctz => numeric.i32Ctz(a),
        .i32_popcnt => numeric.i32Popcnt(a),
        .i32_extend8_s => numeric.i32Extend8S(a),
        .i32_extend16_s => numeric.i32Extend16S(a),
        else => unreachable,
    };
    push(inst, result);
}

fn i64Unary(inst: *Instance, op: Op) void {
    const a = pop(inst);
    const result: u64 = switch (op) {
        .i64_clz => numeric.i64Clz(a),
        .i64_ctz => numeric.i64Ctz(a),
        .i64_popcnt => numeric.i64Popcnt(a),
        .i64_extend8_s => numeric.i64Extend8S(a),
        .i64_extend16_s => numeric.i64Extend16S(a),
        .i64_extend32_s => numeric.i64Extend32S(a),
        else => unreachable,
    };
    push(inst, result);
}

fn f32Unary(inst: *Instance, op: Op) void {
    const a = popI32(inst);
    const result: u32 = switch (op) {
        .f32_abs => numeric.f32Abs(a),
        .f32_neg => numeric.f32Neg(a),
        .f32_ceil => numeric.f32Ceil(a),
        .f32_floor => numeric.f32Floor(a),
        .f32_trunc => numeric.f32Trunc(a),
        .f32_nearest => numeric.f32Nearest(a),
        .f32_sqrt => numeric.f32Sqrt(a),
        else => unreachable,
    };
    push(inst, result);
}

fn f64Unary(inst: *Instance, op: Op) void {
    const a = pop(inst);
    const result: u64 = switch (op) {
        .f64_abs => numeric.f64Abs(a),
        .f64_neg => numeric.f64Neg(a),
        .f64_ceil => numeric.f64Ceil(a),
        .f64_floor => numeric.f64Floor(a),
        .f64_trunc => numeric.f64Trunc(a),
        .f64_nearest => numeric.f64Nearest(a),
        .f64_sqrt => numeric.f64Sqrt(a),
        else => unreachable,
    };
    push(inst, result);
}

fn i32Binary(inst: *Instance, op: Op) Trap!void {
    const b = popI32(inst);
    const a = popI32(inst);
    const result: u32 = switch (op) {
        .i32_add => numeric.i32Add(a, b),
        .i32_sub => numeric.i32Sub(a, b),
        .i32_mul => numeric.i32Mul(a, b),
        .i32_div_s => try numeric.i32DivS(a, b),
        .i32_div_u => try numeric.i32DivU(a, b),
        .i32_rem_s => try numeric.i32RemS(a, b),
        .i32_rem_u => try numeric.i32RemU(a, b),
        .i32_and => numeric.i32And(a, b),
        .i32_or => numeric.i32Or(a, b),
        .i32_xor => numeric.i32Xor(a, b),
        .i32_shl => numeric.i32Shl(a, b),
        .i32_shr_s => numeric.i32ShrS(a, b),
        .i32_shr_u => numeric.i32ShrU(a, b),
        .i32_rotl => numeric.i32Rotl(a, b),
        .i32_rotr => numeric.i32Rotr(a, b),
        else => unreachable,
    };
    push(inst, result);
}

fn i64Binary(inst: *Instance, op: Op) Trap!void {
    const b = pop(inst);
    const a = pop(inst);
    const result: u64 = switch (op) {
        .i64_add => numeric.i64Add(a, b),
        .i64_sub => numeric.i64Sub(a, b),
        .i64_mul => numeric.i64Mul(a, b),
        .i64_div_s => try numeric.i64DivS(a, b),
        .i64_div_u => try numeric.i64DivU(a, b),
        .i64_rem_s => try numeric.i64RemS(a, b),
        .i64_rem_u => try numeric.i64RemU(a, b),
        .i64_and => numeric.i64And(a, b),
        .i64_or => numeric.i64Or(a, b),
        .i64_xor => numeric.i64Xor(a, b),
        .i64_shl => numeric.i64Shl(a, b),
        .i64_shr_s => numeric.i64ShrS(a, b),
        .i64_shr_u => numeric.i64ShrU(a, b),
        .i64_rotl => numeric.i64Rotl(a, b),
        .i64_rotr => numeric.i64Rotr(a, b),
        else => unreachable,
    };
    push(inst, result);
}

fn f32Binary(inst: *Instance, op: Op) void {
    const b = popI32(inst);
    const a = popI32(inst);
    const result: u32 = switch (op) {
        .f32_add => numeric.f32Add(a, b),
        .f32_sub => numeric.f32Sub(a, b),
        .f32_mul => numeric.f32Mul(a, b),
        .f32_div => numeric.f32Div(a, b),
        .f32_min => numeric.f32Min(a, b),
        .f32_max => numeric.f32Max(a, b),
        .f32_copysign => numeric.f32Copysign(a, b),
        else => unreachable,
    };
    push(inst, result);
}

fn f64Binary(inst: *Instance, op: Op) void {
    const b = pop(inst);
    const a = pop(inst);
    const result: u64 = switch (op) {
        .f64_add => numeric.f64Add(a, b),
        .f64_sub => numeric.f64Sub(a, b),
        .f64_mul => numeric.f64Mul(a, b),
        .f64_div => numeric.f64Div(a, b),
        .f64_min => numeric.f64Min(a, b),
        .f64_max => numeric.f64Max(a, b),
        .f64_copysign => numeric.f64Copysign(a, b),
        else => unreachable,
    };
    push(inst, result);
}

fn convert(inst: *Instance, op: Op) Trap!void {
    const result: u64 = switch (op) {
        .i32_wrap_i64 => numeric.i32WrapI64(pop(inst)),
        .i32_trunc_f32_s => try numeric.i32TruncF32S(popI32(inst)),
        .i32_trunc_f32_u => try numeric.i32TruncF32U(popI32(inst)),
        .i32_trunc_f64_s => try numeric.i32TruncF64S(pop(inst)),
        .i32_trunc_f64_u => try numeric.i32TruncF64U(pop(inst)),
        .i64_extend_i32_s => numeric.i64ExtendI32S(popI32(inst)),
        .i64_extend_i32_u => numeric.i64ExtendI32U(popI32(inst)),
        .i64_trunc_f32_s => try numeric.i64TruncF32S(popI32(inst)),
        .i64_trunc_f32_u => try numeric.i64TruncF32U(popI32(inst)),
        .i64_trunc_f64_s => try numeric.i64TruncF64S(pop(inst)),
        .i64_trunc_f64_u => try numeric.i64TruncF64U(pop(inst)),
        .f32_convert_i32_s => numeric.f32ConvertI32S(popI32(inst)),
        .f32_convert_i32_u => numeric.f32ConvertI32U(popI32(inst)),
        .f32_convert_i64_s => numeric.f32ConvertI64S(pop(inst)),
        .f32_convert_i64_u => numeric.f32ConvertI64U(pop(inst)),
        .f32_demote_f64 => numeric.f32DemoteF64(pop(inst)),
        .f64_convert_i32_s => numeric.f64ConvertI32S(popI32(inst)),
        .f64_convert_i32_u => numeric.f64ConvertI32U(popI32(inst)),
        .f64_convert_i64_s => numeric.f64ConvertI64S(pop(inst)),
        .f64_convert_i64_u => numeric.f64ConvertI64U(pop(inst)),
        .f64_promote_f32 => numeric.f64PromoteF32(popI32(inst)),
        .i32_reinterpret_f32 => numeric.i32ReinterpretF32(popI32(inst)),
        .i64_reinterpret_f64 => numeric.i64ReinterpretF64(pop(inst)),
        .f32_reinterpret_i32 => numeric.f32ReinterpretI32(popI32(inst)),
        .f64_reinterpret_i64 => numeric.f64ReinterpretI64(pop(inst)),
        .i32_trunc_sat_f32_s => numeric.i32TruncSatF32S(popI32(inst)),
        .i32_trunc_sat_f32_u => numeric.i32TruncSatF32U(popI32(inst)),
        .i32_trunc_sat_f64_s => numeric.i32TruncSatF64S(pop(inst)),
        .i32_trunc_sat_f64_u => numeric.i32TruncSatF64U(pop(inst)),
        .i64_trunc_sat_f32_s => numeric.i64TruncSatF32S(popI32(inst)),
        .i64_trunc_sat_f32_u => numeric.i64TruncSatF32U(popI32(inst)),
        .i64_trunc_sat_f64_s => numeric.i64TruncSatF64S(pop(inst)),
        .i64_trunc_sat_f64_u => numeric.i64TruncSatF64U(pop(inst)),
        else => unreachable,
    };
    push(inst, result);
}

// ---- Stack and immediate helpers ----

fn push(inst: *Instance, slot: u64) void {
    inst.values[inst.sp] = slot;
    inst.sp += 1;
}

fn pushI32(inst: *Instance, value: u32) void {
    push(inst, value);
}

fn pop(inst: *Instance) u64 {
    inst.sp -= 1;
    return inst.values[inst.sp];
}

fn popI32(inst: *Instance) u32 {
    return @truncate(pop(inst));
}

fn signExtendI32(comptime T: type, value: T) u64 {
    const wide: i32 = @intCast(value);
    return @as(u32, @bitCast(wide));
}

fn signExtendI64(comptime T: type, value: T) u64 {
    const wide: i64 = @intCast(value);
    return @bitCast(wide);
}

/// Single index immediate: the validator emits it in `idx` for table and
/// memory ops, or in `misc.a` for the bulk-prefixed ones.
fn tableIndexOf(imm: Imm) u32 {
    return switch (imm) {
        .idx => |index| index,
        .misc => |misc| misc.a,
        else => unreachable,
    };
}

/// Immediate pair of a two-index bulk op: `a` is the first index in the wasm
/// encoding, `b` the second (see the validator's ``miscInstr``).
fn indexPair(imm: Imm) struct { a: u32, b: u32 } {
    return switch (imm) {
        .misc => |misc| .{ .a = misc.a, .b = misc.b },
        else => unreachable,
    };
}

// ---- Tests ----

const InstanceModule = Instance;
const TestHarness = Instance.TestHarness;
const FuncType = value_mod.FuncType;
const Value = value_mod.Value;

fn ins(op: Op, offset: u32, imm: Imm) Instr {
    return .{ .op = op, .offset = offset, .imm = imm };
}

fn bare(op: Op, offset: u32) Instr {
    return .{ .op = op, .offset = offset, .imm = .none };
}

fn makeFn(
    code: []const Instr,
    targets: []const Target,
    local_count: u32,
    param_count: u32,
    result_count: u32,
) ValidatedFn {
    return .{
        .code = code,
        .targets = targets,
        .br_table = &.{},
        .local_count = local_count,
        .max_stack = 16,
        .body_offset = 0,
        .param_count = param_count,
        .result_count = result_count,
    };
}

/// Single-function module exporting function 0 as `run`.
fn runHarness(funcs: []const ValidatedFn, func_types: []const FuncType) InstanceModule.TestHarness {
    return .{
        .raw = .{
            .bytes = &.{},
            .types = &.{},
            .imports = &.{},
            .func_type_indices = &.{0},
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{.{ .name = "run", .kind = .func, .index = 0, .offset = 0 }},
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = funcs,
        .func_types = func_types,
    };
}

test "i32 add loop: block, loop, br_if, br, local.get/set and fuel" {
    const i32_result: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const targets = [_]Target{
        .{ .pc = 18, .height = 0, .arity = 0 },
        .{ .pc = 4, .height = 0, .arity = 0 },
    };
    const code = [_]Instr{
        ins(.i32_const, 1, .{ .i32 = 0 }), // 0
        ins(.local_set, 2, .{ .idx = 1 }), // 1
        bare(.block, 3), // 2
        bare(.loop, 4), // 3
        ins(.local_get, 5, .{ .idx = 0 }), // 4
        bare(.i32_eqz, 6), // 5
        ins(.br_if, 7, .{ .target = 0 }), // 6 -> block exit (pc 18)
        ins(.local_get, 8, .{ .idx = 1 }), // 7
        ins(.local_get, 9, .{ .idx = 0 }), // 8
        bare(.i32_add, 10), // 9
        ins(.local_set, 11, .{ .idx = 1 }), // 10
        ins(.local_get, 12, .{ .idx = 0 }), // 11
        ins(.i32_const, 13, .{ .i32 = 1 }), // 12
        bare(.i32_sub, 14), // 13
        ins(.local_set, 15, .{ .idx = 0 }), // 14
        ins(.br, 16, .{ .target = 1 }), // 15 -> loop body (pc 4)
        bare(.end, 17), // 16
        bare(.end, 18), // 17
        ins(.local_get, 19, .{ .idx = 1 }), // 18
        bare(.end, 20), // 19
    };
    const funcs = [_]ValidatedFn{makeFn(&code, &targets, 2, 1, 1)};
    var module = runHarness(&funcs, &.{i32_result}).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    const results = try inst.callFunc(0, &.{.{ .i32 = 10 }});
    try testing.expectEqual(@as(i32, 55), results.single().i32);

    // 4 setup instructions, 12 per iteration for 10 iterations, 5 to finish.
    try testing.expectEqual(@as(u64, 10_000_000 - (4 + 12 * 10 + 5)), inst.fuel());
}

test "fuel exhaustion traps at the current instruction" {
    const i32_result: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const targets = [_]Target{.{ .pc = 0, .height = 0, .arity = 0 }};
    const code = [_]Instr{
        bare(.loop, 10), // 0
        ins(.br, 11, .{ .target = 0 }), // 1 -> loop body pc 0
        bare(.end, 12), // 2
        ins(.i32_const, 13, .{ .i32 = 1 }), // 3
        bare(.end, 14), // 4
    };
    const funcs = [_]ValidatedFn{makeFn(&code, &targets, 0, 0, 1)};
    var module = runHarness(&funcs, &.{i32_result}).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{
        .limits = .{ .fuel = 5 },
    });
    defer inst.deinit();

    try testing.expectError(error.FuelExhausted, inst.callFunc(0, &.{}));
    try testing.expectEqual(@as(u64, 0), inst.fuel());
    // Five instructions execute: loop, br, loop, br, loop; the next fetch is
    // the br at code[1], offset 11.
    try testing.expectEqual(@as(u32, 0), inst.trap().function);
    try testing.expectEqual(@as(u32, 11), inst.trap().offset);
}

test "if and else jump to the false target and past the end" {
    const i32_result: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    // pick(x): if x == 0 then 10 else 20.
    const targets = [_]Target{
        .{ .pc = 5, .height = 0, .arity = 0 }, // if false -> else body
        .{ .pc = 7, .height = 0, .arity = 0 }, // else -> after end
    };
    const code = [_]Instr{
        ins(.local_get, 1, .{ .idx = 0 }), // 0
        bare(.i32_eqz, 2), // 1
        ins(.if_x, 3, .{ .target = 0 }), // 2
        ins(.i32_const, 4, .{ .i32 = 10 }), // 3
        ins(.else_x, 5, .{ .target = 1 }), // 4
        ins(.i32_const, 6, .{ .i32 = 20 }), // 5
        bare(.end, 7), // 6
        bare(.end, 8), // 7
    };
    const funcs = [_]ValidatedFn{makeFn(&code, &targets, 1, 1, 1)};
    var module = runHarness(&funcs, &.{i32_result}).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    try testing.expectEqual(@as(i32, 10), (try inst.call("run", .{0})).single().i32);
    try testing.expectEqual(@as(i32, 20), (try inst.call("run", .{1})).single().i32);
}

test "br_table selects an arm or the default target" {
    const i32_result: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    // dispatch(i): 0 -> 100, 1 -> 200, default -> 300, held in local 1.
    const targets = [_]Target{
        .{ .pc = 7, .height = 0, .arity = 0 }, // arm 0: inner block end
        .{ .pc = 12, .height = 0, .arity = 0 }, // arm 1: middle block end
        .{ .pc = 16, .height = 0, .arity = 0 }, // default: outer block end
        .{ .pc = 20, .height = 0, .arity = 0 }, // br out of the wrapper
        .{ .pc = 20, .height = 0, .arity = 0 }, // second br out of the wrapper
    };
    const arms = [_]u32{ 0, 1 };
    const code = [_]Instr{
        bare(.block, 1), // 0 wrapper
        bare(.block, 2), // 1 outer
        bare(.block, 3), // 2 middle
        bare(.block, 4), // 3 inner
        ins(.local_get, 5, .{ .idx = 0 }), // 4
        ins(.br_table, 6, .{ .br_table = .{ .start = 0, .count = 2, .default = 2 } }), // 5
        bare(.end, 7), // 6
        ins(.i32_const, 8, .{ .i32 = 100 }), // 7
        ins(.local_set, 9, .{ .idx = 1 }), // 8
        ins(.br, 10, .{ .target = 3 }), // 9
        bare(.nop, 11), // 10
        bare(.end, 12), // 11
        ins(.i32_const, 13, .{ .i32 = 200 }), // 12
        ins(.local_set, 14, .{ .idx = 1 }), // 13
        ins(.br, 15, .{ .target = 4 }), // 14
        bare(.end, 16), // 15
        ins(.i32_const, 17, .{ .i32 = 300 }), // 16
        ins(.local_set, 18, .{ .idx = 1 }), // 17
        bare(.nop, 19), // 18
        bare(.end, 20), // 19
        ins(.local_get, 21, .{ .idx = 1 }), // 20
        bare(.end, 22), // 21
    };
    var func = makeFn(&code, &targets, 2, 1, 1);
    func.br_table = &arms;
    const funcs = [_]ValidatedFn{func};
    var module = runHarness(&funcs, &.{i32_result}).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    try testing.expectEqual(@as(i32, 100), (try inst.call("run", .{0})).single().i32);
    try testing.expectEqual(@as(i32, 200), (try inst.call("run", .{1})).single().i32);
    try testing.expectEqual(@as(i32, 300), (try inst.call("run", .{7})).single().i32);
}

test "call and return copy results down to the caller frame" {
    const add_type: FuncType = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} };
    const i32_result: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const func_types = [_]FuncType{ add_type, i32_result };

    const add_code = [_]Instr{
        ins(.local_get, 1, .{ .idx = 0 }),
        ins(.local_get, 2, .{ .idx = 1 }),
        bare(.i32_add, 3),
        bare(.end, 4),
    };
    const caller_code = [_]Instr{
        ins(.i32_const, 5, .{ .i32 = 30 }),
        ins(.i32_const, 6, .{ .i32 = 12 }),
        ins(.call, 7, .{ .idx = 0 }),
        bare(.end, 8),
    };
    const funcs = [_]ValidatedFn{
        makeFn(&add_code, &.{}, 2, 2, 1),
        makeFn(&caller_code, &.{}, 0, 0, 1),
    };
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{},
            .imports = &.{},
            .func_type_indices = &.{ 0, 1 },
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{.{ .name = "run", .kind = .func, .index = 1, .offset = 0 }},
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &func_types,
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    const results = try inst.call("run", .{});
    try testing.expectEqual(@as(i32, 42), results.single().i32);
}

test "call depth exhaustion traps at the calling instruction" {
    const void_type: FuncType = .{ .params = &.{}, .results = &.{} };
    const targets = [_]Target{.{ .pc = 0, .height = 0, .arity = 0 }};
    const code = [_]Instr{
        ins(.call, 21, .{ .idx = 0 }), // 0: recurse forever
        bare(.end, 22),
    };
    const funcs = [_]ValidatedFn{makeFn(&code, &targets, 0, 0, 0)};
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{},
            .imports = &.{},
            .func_type_indices = &.{0},
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{},
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &.{void_type},
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{
        .limits = .{ .max_call_depth = 4 },
    });
    defer inst.deinit();

    try testing.expectError(error.CallDepthExhausted, inst.callFunc(0, &.{}));
    try testing.expectEqual(@as(u32, 21), inst.trap().offset);
}

test "call_indirect resolves through the table and checks the type" {
    const add_type: FuncType = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} };
    const i32_result: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const func_types = [_]FuncType{ add_type, i32_result };
    const table_type = [_]value_mod.TableType{.{
        .elem = .funcref,
        .limits = .{ .min = 3, .max = 3 },
    }};
    const targets = [_]Target{.{ .pc = 5, .height = 0, .arity = 0 }};
    const add_code = [_]Instr{
        ins(.local_get, 1, .{ .idx = 0 }),
        ins(.local_get, 2, .{ .idx = 1 }),
        bare(.i32_add, 3),
        bare(.end, 4),
    };
    const caller_code = [_]Instr{
        ins(.i32_const, 10, .{ .i32 = 20 }),
        ins(.i32_const, 11, .{ .i32 = 22 }),
        ins(.i32_const, 12, .{ .i32 = 0 }),
        ins(.call_indirect, 13, .{ .call_indirect = .{ .type_index = 0, .table_index = 0 } }),
        bare(.end, 14),
    };
    const funcs = [_]ValidatedFn{
        makeFn(&add_code, &.{}, 2, 2, 1),
        makeFn(&caller_code, &targets, 0, 0, 1),
    };
    const elem_init = [_]Validated.ElemExpr{.{ .func = 0 }};
    const elem_offsets = [_]?[]const Validated.ConstOp{&.{.{ .i32 = 0 }}};
    const elem_inits = [_][]const Validated.ElemExpr{&elem_init};
    const raw_elem = [_]RawModule.ElemSegment{.{
        .mode = .active,
        .table_index = 0,
        .offset = null,
        .elem_type = .funcref,
        .init = .{ .funcs = &.{0} },
    }};
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &func_types,
            .imports = &.{},
            .func_type_indices = &.{ 0, 1 },
            .tables = &table_type,
            .memories = &.{},
            .globals = &.{},
            .exports = &.{.{ .name = "run", .kind = .func, .index = 1, .offset = 0 }},
            .start = null,
            .elements = &raw_elem,
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &func_types,
        .elem_offsets = &elem_offsets,
        .elem_inits = &elem_inits,
        .table_types = &table_type,
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    try testing.expectEqual(@as(i32, 42), (try inst.call("run", .{})).single().i32);
}

test "traps carry the trapping function and instruction offset" {
    const div_type: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const code = [_]Instr{
        ins(.i32_const, 30, .{ .i32 = 1 }),
        ins(.i32_const, 31, .{ .i32 = 0 }),
        bare(.i32_div_s, 32),
        bare(.end, 33),
    };
    const funcs = [_]ValidatedFn{makeFn(&code, &.{}, 0, 0, 1)};
    var module = runHarness(&funcs, &.{div_type}).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    try testing.expectError(error.IntegerDivideByZero, inst.call("run", .{}));
    try testing.expectEqual(@as(u32, 0), inst.trap().function);
    try testing.expectEqual(@as(u32, 32), inst.trap().offset);
}

test "memory load, store, size, grow and bounds traps" {
    const store_load_type: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const grow_type: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const func_types = [_]FuncType{ store_load_type, grow_type, grow_type };
    const memory = [_]value_mod.MemoryType{.{ .limits = .{ .min = 1, .max = 2 } }};

    // store_load(value): store at [0]; load8_u at [0]; load16_u at [0]?
    const round_trip = [_]Instr{
        ins(.i32_const, 1, .{ .i32 = 0 }),
        ins(.local_get, 2, .{ .idx = 0 }),
        ins(.i32_store, 3, .{ .memarg = .{ .offset = 0, .alignment = 2 } }),
        ins(.i32_const, 4, .{ .i32 = 0 }),
        ins(.i32_load8_s, 5, .{ .memarg = .{ .offset = 0, .alignment = 0 } }),
        bare(.end, 6),
    };
    const grow = [_]Instr{
        ins(.i32_const, 10, .{ .i32 = 1 }),
        bare(.memory_grow, 11),
        ins(.memory_size, 12, .{ .idx = 0 }),
        bare(.i32_add, 13),
        bare(.end, 14),
    };
    // OOB path: load at 0x20000 (past the 2-page cap reached by `grow`).
    const oob = [_]Instr{
        ins(.i32_const, 20, .{ .i32 = 0x2_0000 }),
        ins(.i32_load, 21, .{ .memarg = .{ .offset = 0, .alignment = 2 } }),
        bare(.end, 22),
    };
    const funcs = [_]ValidatedFn{
        makeFn(&round_trip, &.{}, 1, 1, 1),
        makeFn(&grow, &.{}, 0, 0, 1),
        makeFn(&oob, &.{}, 0, 0, 1),
    };
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{},
            .imports = &.{},
            .func_type_indices = &.{ 0, 1, 2 },
            .tables = &.{},
            .memories = &memory,
            .globals = &.{},
            .exports = &.{
                .{ .name = "round_trip", .kind = .func, .index = 0, .offset = 0 },
                .{ .name = "grow", .kind = .func, .index = 1, .offset = 0 },
                .{ .name = "oob", .kind = .func, .index = 2, .offset = 0 },
                .{ .name = "mem", .kind = .memory, .index = 0, .offset = 0 },
            },
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &func_types,
        .memory_types = &memory,
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    try testing.expect(inst.exportMemory("mem") != null);
    try testing.expect(inst.memory() != null);

    // Little-endian store of -1: all bytes 0xFF, so load8_s sign-extends to -1.
    const stored = try inst.call("round_trip", .{-1});
    try testing.expectEqual(@as(i32, -1), stored.single().i32);
    const bytes = try inst.memory().?.read(0, 4);
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF }, bytes);

    // grow returns the previous size (1); size becomes 2, so 1 + 2 == 3.
    const grown = try inst.call("grow", .{});
    try testing.expectEqual(@as(i32, 3), grown.single().i32);
    try testing.expectEqual(@as(u32, 2), inst.memory().?.sizePages());

    try testing.expectError(error.MemoryOutOfBounds, inst.call("oob", .{}));
    try testing.expectEqual(@as(u32, 21), inst.trap().offset);
}

test "table get, set, grow, fill, init, copy and drop" {
    const size_type: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const table_type = [_]value_mod.TableType{.{
        .elem = .funcref,
        .limits = .{ .min = 2, .max = 8 },
    }};
    // size(): table.set(0, func 0); table.get(0) -> ref_is_null; grow(2, null)
    const probe = [_]Instr{
        ins(.i32_const, 1, .{ .i32 = 0 }),
        ins(.ref_func, 2, .{ .idx = 0 }),
        ins(.table_set, 3, .{ .idx = 0 }),
        ins(.i32_const, 4, .{ .i32 = 0 }),
        ins(.table_get, 5, .{ .idx = 0 }),
        bare(.ref_is_null, 6),
        ins(.ref_null, 7, .none),
        ins(.i32_const, 8, .{ .i32 = 2 }),
        ins(.table_grow, 9, .{ .misc = .{ .a = 0, .b = 0 } }),
        bare(.i32_add, 10),
        ins(.i32_const, 11, .{ .i32 = 0 }),
        ins(.ref_func, 12, .{ .idx = 0 }),
        ins(.i32_const, 13, .{ .i32 = 4 }),
        ins(.table_fill, 14, .{ .misc = .{ .a = 0, .b = 0 } }),
        ins(.table_size, 15, .{ .idx = 0 }),
        bare(.i32_add, 16),
        bare(.end, 17),
    };
    const funcs = [_]ValidatedFn{makeFn(&probe, &.{}, 0, 0, 1)};
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{},
            .imports = &.{},
            .func_type_indices = &.{0},
            .tables = &table_type,
            .memories = &.{},
            .globals = &.{},
            .exports = &.{.{ .name = "probe", .kind = .func, .index = 0, .offset = 0 }},
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &.{size_type},
        .table_types = &table_type,
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    // ref_is_null -> 0; grow returns old size 2; size is 4 -> 6.
    const result = try inst.call("probe", .{});
    try testing.expectEqual(@as(i32, 6), result.single().i32);
    try testing.expectEqual(@as(u32, 4), inst.tables[0].size());
    // Entries hold owned handles: non-zero, and resolving to function 0.
    const handle = try inst.tables[0].get(0);
    try testing.expect(handle != 0);
    try testing.expect(Funcref.obj(handle) != null);
    try testing.expectEqual(@as(?u32, 0), Funcref.index(handle));
    try testing.expectEqual(handle, try inst.tables[0].get(3));
}

test "host call passes arguments, writes results and can request exit" {
    const log_type: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const exit_type: FuncType = .{ .params = &.{}, .results = &.{} };
    const wrapper_type: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const wrapper_code = [_]Instr{
        ins(.i32_const, 40, .{ .i32 = 7 }),
        ins(.call, 41, .{ .idx = 0 }),
        bare(.end, 42),
    };
    const func_types = [_]FuncType{ log_type, exit_type, wrapper_type };
    const funcs = [_]ValidatedFn{makeFn(&wrapper_code, &.{}, 0, 0, 1)};
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &func_types,
            .imports = &.{
                .{ .module = "env", .name = "double", .desc = .{ .func = 0 }, .offset = 0 },
                .{ .module = "env", .name = "quit", .desc = .{ .func = 1 }, .offset = 0 },
            },
            .func_type_indices = &.{2},
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{
                .{ .name = "run", .kind = .func, .index = 2, .offset = 0 },
                .{ .name = "quit", .kind = .func, .index = 1, .offset = 0 },
            },
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 2,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &func_types,
    }).module();

    var counter: u32 = 0;
    const bindings = [_]Import{
        .{ .module = "env", .name = "double", .func = &hostDouble, .context = &counter },
        .{ .module = "env", .name = "quit", .func = &hostQuit, .context = &counter },
    };
    var inst: Instance = try .spawn(testing.allocator, &module, .{ .imports = &bindings });
    defer inst.deinit();

    const result = try inst.call("run", .{});
    try testing.expectEqual(@as(i32, 14), result.single().i32);
    try testing.expectEqual(@as(u32, 1), counter);

    try testing.expectError(error.Exit, inst.call("quit", .{}));
    try testing.expectEqual(@as(?u32, 9), inst.exitCode());

    // State is cleared for the next call.
    const again = try inst.call("run", .{});
    try testing.expectEqual(@as(i32, 14), again.single().i32);
    try testing.expectEqual(@as(?u32, null), inst.exitCode());
}

fn hostDouble(call: *Call) Trap!void {
    const value = call.arg(0).i32;
    const counter = call.context(u32);
    counter.* += 1;
    call.setResult(0, .{ .i32 = value * 2 });
}

fn hostQuit(call: *Call) Trap!void {
    call.requestExit(9);
}

fn hostTrap(call: *Call) Trap!void {
    _ = call;
    return error.HostTrap;
}

test "host trap reports the calling instruction and clears trap info per call" {
    const empty_type: FuncType = .{ .params = &.{}, .results = &.{} };
    const wrapper = [_]Instr{
        ins(.call, 55, .{ .idx = 0 }),
        bare(.end, 56),
    };
    const funcs = [_]ValidatedFn{makeFn(&wrapper, &.{}, 0, 0, 0)};
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{empty_type},
            .imports = &.{.{
                .module = "env",
                .name = "boom",
                .desc = .{ .func = 0 },
                .offset = 0,
            }},
            .func_type_indices = &.{0},
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{.{ .name = "run", .kind = .func, .index = 1, .offset = 0 }},
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 1,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &.{ empty_type, empty_type },
    }).module();
    const bindings = [_]Import{.{ .module = "env", .name = "boom", .func = &hostTrap }};
    var inst: Instance = try .spawn(testing.allocator, &module, .{ .imports = &bindings });
    defer inst.deinit();

    try testing.expectError(error.HostTrap, inst.call("run", .{}));
    try testing.expectEqual(@as(u32, 1), inst.trap().function);
    try testing.expectEqual(@as(u32, 55), inst.trap().offset);
}

test "trap info is cleared at the start of each call" {
    const div_type: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const code = [_]Instr{
        ins(.i32_const, 30, .{ .i32 = 1 }),
        ins(.i32_const, 31, .{ .i32 = 0 }),
        bare(.i32_div_s, 32),
        bare(.end, 33),
    };
    const ok_code = [_]Instr{ ins(.i32_const, 40, .{ .i32 = 5 }), bare(.end, 41) };
    const funcs = [_]ValidatedFn{
        makeFn(&code, &.{}, 0, 0, 1),
        makeFn(&ok_code, &.{}, 0, 0, 1),
    };
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{},
            .imports = &.{},
            .func_type_indices = &.{ 0, 1 },
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{
                .{ .name = "div", .kind = .func, .index = 0, .offset = 0 },
                .{ .name = "ok", .kind = .func, .index = 1, .offset = 0 },
            },
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &funcs,
        .func_types = &.{ div_type, div_type },
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{ .limits = .{ .fuel = 100 } });
    defer inst.deinit();

    try testing.expectError(error.IntegerDivideByZero, inst.call("div", .{}));
    try testing.expectEqual(@as(u32, 32), inst.trap().offset);
    const fresh = try inst.call("ok", .{});
    try testing.expectEqual(@as(i32, 5), fresh.single().i32);
    try testing.expectEqual(@as(u32, 0), inst.trap().offset);
    try testing.expectEqual(@as(u32, 0), inst.trap().function);
}
