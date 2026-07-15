const std = @import("std");

const c_allocator = std.heap.c_allocator;

const c = @cImport({
    @cInclude("quickjs.h");
});

const eval_memory_limit = 16 * 1024 * 1024;
const eval_stack_limit = 512 * 1024;
const eval_timeout_ns = 100 * std.time.ns_per_ms;

const Deadline = struct {
    expires_ns: i128,
};

fn monotonicNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn interruptHandler(_: ?*c.JSRuntime, user_data: ?*anyopaque) callconv(.c) c_int {
    const deadline: *const Deadline = @ptrCast(@alignCast(user_data.?));
    return if (monotonicNs() >= deadline.expires_ns) 1 else 0;
}

/// Signature of a host-provided native function exposed to JS as
/// `globalThis.__host(arg) -> string`. The host receives the UTF-8 argument
/// bytes and must publish its UTF-8 reply through (out_ptr, out_len) allocated
/// with the C allocator (plain `malloc`); the wrapper copies it into a JS
/// string and frees it. A null `out_ptr` yields an empty JS string. The
/// integer return code is advisory and currently ignored by the wrapper.
pub const HostFn = *const fn (
    arg: [*]const u8,
    arg_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;

var g_host_fn: ?HostFn = null;

/// Install (or clear, with `null`) the host callback reachable from JS as
/// `__host`. Process-global; intended for single-runtime embedders.
export fn qjs_set_host_fn(f: ?HostFn) void {
    g_host_fn = f;
}

/// QuickJS C-function bridging `globalThis.__host(arg)` to `g_host_fn`.
fn hostBridge(
    ctx: ?*c.JSContext,
    this_val: c.JSValue,
    argc: c_int,
    argv: [*c]c.JSValue,
) callconv(.c) c.JSValue {
    _ = this_val;
    const host = g_host_fn orelse return c.JS_NewStringLen(ctx, "", 0);
    if (argc < 1) return c.JS_NewStringLen(ctx, "", 0);

    var arg_len: usize = 0;
    const arg = c.JS_ToCStringLen(ctx, &arg_len, argv[0]);
    if (arg == null) return c.JS_NewStringLen(ctx, "", 0);
    defer c.JS_FreeCString(ctx, arg);

    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    _ = host(@ptrCast(arg), arg_len, &out_ptr, &out_len);

    if (out_ptr) |p| {
        defer c_allocator.free(p[0..out_len]);
        return c.JS_NewStringLen(ctx, @ptrCast(p), out_len);
    }
    return c.JS_NewStringLen(ctx, "", 0);
}

/// Expose `globalThis.__host` on a freshly created context.
fn registerHost(ctx: ?*c.JSContext) void {
    const global = c.JS_GetGlobalObject(ctx);
    defer c.JS_FreeValue(ctx, global);
    const fn_val = c.JS_NewCFunction2(ctx, &hostBridge, "__host", 1, c.JS_CFUNC_generic, 0);
    _ = c.JS_SetPropertyStr(ctx, global, "__host", fn_val);
}

/// Duplicate a C string into a heap buffer owned by `c_allocator` and publish
/// it through the (ptr,len) out-params. Caller must release it via `qjs_free`.
fn publishCString(s: [*c]const u8, output_ptr: *?[*]u8, output_len: *usize) bool {
    const span = std.mem.span(s);
    const buf = c_allocator.dupe(u8, span) catch return false;
    output_ptr.* = buf.ptr;
    output_len.* = buf.len;
    return true;
}

/// Evaluate a JavaScript source string and return its result coerced to a
/// string. On success returns 0 and writes the result into (output_ptr,
/// output_len). On a JS exception returns 1 and writes the exception text
/// instead. On a host-side failure (OOM, runtime creation) returns -1.
///
/// The returned buffer is owned by the library and MUST be released with
/// `qjs_free(output_ptr, output_len)`.
export fn qjs_eval(
    input: [*]const u8,
    input_len: usize,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    output_ptr.* = null;
    output_len.* = 0;

    const rt = c.JS_NewRuntime() orelse return -1;
    defer c.JS_FreeRuntime(rt);
    c.JS_SetMemoryLimit(rt, eval_memory_limit);
    c.JS_SetMaxStackSize(rt, eval_stack_limit);
    var deadline = Deadline{ .expires_ns = monotonicNs() + eval_timeout_ns };
    c.JS_SetInterruptHandler(rt, &interruptHandler, &deadline);

    const ctx = c.JS_NewContext(rt) orelse return -1;
    defer c.JS_FreeContext(ctx);

    // Expose the host bridge (`globalThis.__host`) before evaluating so scripts
    // can call back into native code while running.
    registerHost(ctx);

    // quickjs-ng expects a NUL-terminated source buffer.
    const src = c_allocator.dupeZ(u8, input[0..input_len]) catch return -1;
    defer c_allocator.free(src);

    const val = c.JS_Eval(ctx, src.ptr, input_len, "<eval>", c.JS_EVAL_TYPE_GLOBAL);
    defer c.JS_FreeValue(ctx, val);

    if (c.JS_IsException(val)) {
        const exc = c.JS_GetException(ctx);
        defer c.JS_FreeValue(ctx, exc);
        const exc_str = c.JS_ToCString(ctx, exc);
        if (exc_str == null) return -1;
        defer c.JS_FreeCString(ctx, exc_str);
        return if (publishCString(exc_str, output_ptr, output_len)) 1 else -1;
    }

    const result_str = c.JS_ToCString(ctx, val);
    if (result_str == null) return -1;
    defer c.JS_FreeCString(ctx, result_str);

    return if (publishCString(result_str, output_ptr, output_len)) 0 else -1;
}

/// Release a buffer previously returned by `qjs_eval`.
export fn qjs_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| {
        c_allocator.free(p[0..len]);
    }
}
