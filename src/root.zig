//! WebAssembly in Zig: a core validator and interpreter, and a WASI preview1
//! host.

const std = @import("std");
const testing = std.testing;

const call = @import("Call.zig");
const decoder = @import("Decoder.zig");
const global = @import("Global.zig");
const imports = @import("Import.zig");
const instance = @import("Instance.zig");
const memory = @import("Memory.zig");
const module_file = @import("Module.zig");
const table = @import("Table.zig");
const trap = @import("trap.zig");
const validator = @import("Validator.zig");
const values = @import("Value.zig");

pub const Call = call.Call;
pub const DecodeError = decoder.DecodeError;
pub const Global = global.Global;
pub const HostFn = imports.HostFn;
pub const Import = imports.Import;
pub const Imports = imports.Imports;
pub const SpawnOptions = imports.SpawnOptions;
pub const CallError = instance.CallError;
pub const Instance = instance.Instance;
pub const LinkError = instance.LinkError;
pub const SpawnError = instance.SpawnError;
pub const Memory = memory.Memory;
pub const CompileError = module_file.CompileError;
pub const Module = module_file.Module;
pub const Table = table.Table;
pub const Trap = trap.Trap;
pub const TrapInfo = trap.TrapInfo;
pub const ValidateError = validator.ValidateError;
pub const CompileOptions = values.CompileOptions;
pub const Diagnostics = values.Diagnostics;
pub const FuncRef = values.FuncRef;
pub const FuncType = values.FuncType;
pub const Limits = values.Limits;
pub const Results = values.Results;
pub const Valtype = values.Valtype;
pub const Value = values.Value;

test {
    testing.refAllDecls(@This());
}
