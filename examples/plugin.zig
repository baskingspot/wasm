//! A `wasm32-freestanding` plugin that imports one host function
//! (`env.log`) and exports `greet`, `add`, and `spin`.
//!
//! Build with:
//!   zig build-exe examples/plugin.zig -target wasm32-freestanding \
//!       -fno-entry -rdynamic -O ReleaseSmall -femit-bin=/tmp/plugin.wasm
//!
//! The only import is `env.log(ptr: i32, len: i32) -> void`, which the `call`
//! subcommand of `examples/run.zig` binds to a printer.

extern "env" fn log(ptr: [*]const u8, len: u32) void;

const message = "hello from wasm";

/// Log the greeting through the host.
export fn greet() void {
    log(message.ptr, @intCast(message.len));
}

/// Log the greeting, then add two i32s into an i64.
export fn add(a: i32, b: i32) i64 {
    log(message.ptr, @intCast(message.len));
    return @as(i64, a) + @as(i64, b);
}

/// Burn fuel until the host's instruction limit traps.
export fn spin() void {
    while (true) {}
}
