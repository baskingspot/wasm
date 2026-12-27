//! A `wasm32-freestanding` plugin module with zero imports.
//!
//! Build with:
//!   zig build-exe test/acceptance/src/freestanding.zig \
//!       -target wasm32-freestanding -fno-entry -rdynamic -O ReleaseSmall \
//!       -femit-bin=/tmp/wasm-accept/freestanding.wasm
//!
//! Exports `add`, `hash`, `memory`, and (because of `-rdynamic`) Zig's
//! `__stack_pointer` mutable global. No imports.

/// Wrapping 32-bit addition.
export fn add(a: i32, b: i32) i32 {
    return a +% b;
}

/// Deterministic 32-bit integer hash (lowbias32).
export fn hash(x: u32) u32 {
    var h: u32 = x;
    h ^= h >> 16;
    h *%= 0x7feb352d;
    h ^= h >> 15;
    h *%= 0x846ca68b;
    h ^= h >> 16;
    return h;
}
