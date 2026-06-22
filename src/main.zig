const std = @import("std");

const c_allocator = std.heap.c_allocator;

const c = @cImport({
    @cInclude("quickjs.h");
});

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

    const ctx = c.JS_NewContext(rt) orelse return -1;
    defer c.JS_FreeContext(ctx);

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
