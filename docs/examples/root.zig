//! Examples for the guide, compiled as a consumer of the wasm package.

const std = @import("std");
const testing = std.testing;

const wasm = @import("wasm");
const wasi = @import("wasm-wasi");

// (module (func (export "add") (param i32 i32) (result i32)
//   local.get 0 local.get 1 i32.add))
const add_module = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
    0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
    0x0b,
};

// (module (import "env" "double" (func (param i32) (result i32)))
//   (func (export "run") (param i32) (result i32)
//     local.get 0 call 0))
const host_module = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x02, 0x0e, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x06,
    0x64, 0x6f, 0x75, 0x62, 0x6c, 0x65, 0x00, 0x00,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    0x72, 0x75, 0x6e, 0x00, 0x01, 0x0a, 0x08, 0x01,
    0x06, 0x00, 0x20, 0x00, 0x10, 0x00, 0x0b,
};

// (module (memory (export "memory") 1 2))
const memory_module = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x05, 0x04, 0x01, 0x01, 0x01, 0x02, 0x07, 0x0a,
    0x01, 0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79,
    0x02, 0x00,
};

test "compile allocates, owns its input, and spawn retains the module" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        wasm.Module.compile(failing.allocator(), &add_module, .{}),
    );

    var bytes = add_module;
    var module: wasm.Module = try .compile(testing.allocator, &bytes, .{});
    @memset(bytes[0..], 0);

    var inst: wasm.Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();
    module.deinit();

    const results = try inst.call("add", .{ 2, 3 });
    try testing.expectEqual(@as(i32, 5), results.single().i32);

    const add = inst.exportFunc("add").?;
    const args = [_]wasm.Value{ .{ .i32 = 2 }, .{ .i32 = 3 } };
    const from_ref = try inst.callRef(add, &args);
    try testing.expectEqual(@as(i32, 5), from_ref.single().i32);
}

test "a host function reads arguments and writes a result" {
    var module: wasm.Module = try .compile(testing.allocator, &host_module, .{});
    defer module.deinit();

    var multiplier: i32 = 3;
    const imports = [_]wasm.Import{.{
        .module = "env",
        .name = "double",
        .func = &double,
        .context = @ptrCast(&multiplier),
        .func_type = .{ .params = &.{.i32}, .results = &.{.i32} },
    }};
    var inst: wasm.Instance = try .spawn(testing.allocator, &module, .{
        .imports = &imports,
    });
    defer inst.deinit();

    const results = try inst.call("run", .{7});
    try testing.expectEqual(@as(i32, 21), results.single().i32);
}

fn double(call: *wasm.Call) wasm.Trap!void {
    const multiplier = call.context(i32);
    call.setResult(0, .{ .i32 = call.arg(0).i32 *% multiplier.* });
}

test "func_type rejects a mismatched host signature at spawn" {
    var module: wasm.Module = try .compile(testing.allocator, &host_module, .{});
    defer module.deinit();

    const imports = [_]wasm.Import{.{
        .module = "env",
        .name = "double",
        .func = &double,
        .func_type = .{ .params = &.{.i64}, .results = &.{.i32} },
    }};
    try testing.expectError(
        error.ImportTypeMismatch,
        wasm.Instance.spawn(testing.allocator, &module, .{ .imports = &imports }),
    );
}

test "wasm_func links an export from another instance" {
    var module: wasm.Module = try .compile(testing.allocator, &host_module, .{});
    defer module.deinit();

    var multiplier: i32 = 3;
    const provider_imports = [_]wasm.Import{.{
        .module = "env",
        .name = "double",
        .func = &double,
        .context = @ptrCast(&multiplier),
        .func_type = .{ .params = &.{.i32}, .results = &.{.i32} },
    }};
    var provider: wasm.Instance = try .spawn(testing.allocator, &module, .{
        .imports = &provider_imports,
    });
    defer provider.deinit();

    const consumer_imports = [_]wasm.Import{.{
        .module = "env",
        .name = "double",
        .wasm_func = provider.exportFunc("run"),
    }};
    var consumer: wasm.Instance = try .spawn(testing.allocator, &module, .{
        .imports = &consumer_imports,
    });
    defer consumer.deinit();

    const results = try consumer.call("run", .{7});
    try testing.expectEqual(@as(i32, 21), results.single().i32);
}

test "a reentrant call fails without disturbing the running call" {
    var module: wasm.Module = try .compile(testing.allocator, &host_module, .{});
    defer module.deinit();

    var inst: wasm.Instance = undefined;
    const imports = [_]wasm.Import{.{
        .module = "env",
        .name = "double",
        .func = &reenter,
        .context = @ptrCast(&inst),
        .func_type = .{ .params = &.{.i32}, .results = &.{.i32} },
    }};
    inst = try .spawn(testing.allocator, &module, .{ .imports = &imports });
    defer inst.deinit();

    const results = try inst.call("run", .{7});
    try testing.expectEqual(@as(i32, 7), results.single().i32);
}

fn reenter(call: *wasm.Call) wasm.Trap!void {
    const inst = call.context(wasm.Instance);
    const nested = inst.call("run", .{1});
    if (nested) |_| {
        return error.HostTrap;
    } else |err| {
        if (err != error.ReentrantCall) return error.HostTrap;
    }
    call.setResult(0, .{ .i32 = call.arg(0).i32 });
}

test "a host function reads guest memory with wasm address bits" {
    var memory: wasm.Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    try memory.write(0, "wasm");

    const params = [_]wasm.Valtype{ .i32, .i32 };
    const results = [_]wasm.Valtype{.i32};
    const func_type: wasm.FuncType = .{ .params = &params, .results = &results };
    const args = [_]wasm.Value{ .{ .i32 = 0 }, .{ .i32 = 4 } };
    var call: wasm.Call = .init(&func_type, &args, &memory, null, null);

    try firstByte(&call);
    try testing.expectEqual(@as(i32, 'w'), call.results()[0].i32);
}

fn firstByte(call: *wasm.Call) wasm.Trap!void {
    const memory = call.memory() orelse return error.HostTrap;
    const ptr: u32 = @bitCast(call.arg(0).i32);
    const len: u32 = @bitCast(call.arg(1).i32);
    const text = try memory.read(ptr, len);
    if (text.len == 0) return error.HostTrap;
    call.setResult(0, .{ .i32 = text[0] });
}

test "memory reads and writes stay bounded across growth" {
    var module: wasm.Module = try .compile(testing.allocator, &memory_module, .{});
    defer module.deinit();

    var inst: wasm.Instance = try .spawn(testing.allocator, &module, .{
        .limits = .{ .max_pages = 2 },
    });
    defer inst.deinit();

    const memory = inst.memory().?;
    try memory.write(0, "wasm");
    try testing.expectEqualStrings("wasm", try memory.read(0, 4));
    try testing.expectError(error.MemoryOutOfBounds, memory.read(65_534, 3));

    try testing.expectEqual(@as(i32, 1), memory.grow(1));
    try testing.expectEqualStrings("wasm", try memory.read(0, 4));
    try testing.expectEqual(@as(i32, -1), memory.grow(1));
}

test "fuel belongs to the instance" {
    var module: wasm.Module = try .compile(testing.allocator, &add_module, .{});
    defer module.deinit();

    var inst: wasm.Instance = try .spawn(testing.allocator, &module, .{
        .limits = .{ .fuel = 1 },
    });
    defer inst.deinit();

    try testing.expectError(error.FuelExhausted, inst.call("add", .{ 2, 3 }));
    try testing.expectEqual(@as(u64, 0), inst.fuel());
    try testing.expectEqual(inst.id(), inst.trap().instance);
    try testing.expectEqual(@as(u32, 0), inst.trap().function);
}

test "WASI capabilities build all preview1 imports" {
    var caps: wasi.Capabilities = try .initIo(testing.allocator, testing.io);
    defer caps.deinit();

    try caps.setArgs(&.{ "tool", "--flag" });
    try caps.setEnv(&.{"MODE=test"});
    caps.setRandomSeed(42);
    caps.setClock(123);

    var preview: wasi.Preview1 = .init(&caps);
    const imports = preview.imports();
    try testing.expectEqual(@as(usize, 45), imports.len);
    try testing.expectEqualStrings("wasi_snapshot_preview1", imports[0].module);
    try testing.expectEqualStrings("args_get", imports[0].name);
    try testing.expectEqual(@as(usize, 2), imports[0].func_type.?.params.len);
    try testing.expectEqual(@as(usize, 1), imports[0].func_type.?.results.len);
}
