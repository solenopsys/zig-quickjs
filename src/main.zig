const std = @import("std");

const c_allocator = std.heap.c_allocator;

const c = @cImport({
    @cInclude("quickjs.h");
});

const eval_memory_limit = 16 * 1024 * 1024;
const eval_stack_limit = 512 * 1024;
const eval_timeout_ns = 100 * std.time.ns_per_ms;

/// Armed before every JS entry point and disarmed after it. The interrupt
/// handler reads it through a stable pointer, so it must live in an allocation
/// that outlives the call — a persistent runtime keeps it in its own struct.
const Deadline = struct {
    expires_ns: i128,
};

/// Far enough ahead that a disarmed runtime never trips the handler, without
/// special-casing "no deadline" on the hot path.
const deadline_disarmed = std.math.maxInt(i128);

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

/// Per-runtime host callback. Same contract as `HostFn` plus the opaque `user`
/// pointer registered alongside it, so one process can serve several runtimes
/// without routing through a global.
pub const RuntimeHostFn = *const fn (
    user: ?*anyopaque,
    arg: [*]const u8,
    arg_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;

var g_host_fn: ?HostFn = null;

/// Install (or clear, with `null`) the host callback used by `qjs_eval`.
/// Process-global by construction; persistent runtimes take their own through
/// `qjs_rt_set_host_fn` instead.
export fn qjs_set_host_fn(f: ?HostFn) void {
    g_host_fn = f;
}

// ---- persistent runtime -----------------------------------------------------

/// One JSRuntime + JSContext kept alive across calls.
///
/// QuickJS runtimes are not thread-safe and this wrapper adds no locking: one
/// thread at a time may be inside a handle. Which thread that is may change
/// between calls — an embedder pooling a few handles behind a mutex and leasing
/// them per call is a supported shape, and the common one.
///
/// What moving between threads costs is the stack base. `JS_NewRuntime` records
/// the creating thread's stack top, and QuickJS measures recursion depth against
/// it; on any other thread that distance is meaningless and the first call fails
/// with "Maximum call stack size exceeded" long before real recursion. So every
/// entry point below re-anchors with `JS_UpdateStackTop` before running JS.
///
/// The context opaque points back here, which is how the shared `__host` bridge
/// tells a persistent runtime (per-runtime callback) from a `qjs_eval` call
/// (process-global callback).
const Runtime = struct {
    rt: *c.JSRuntime,
    ctx: *c.JSContext,
    deadline: Deadline = .{ .expires_ns = deadline_disarmed },
    timeout_ns: i128 = eval_timeout_ns,
    host_fn: ?RuntimeHostFn = null,
    host_user: ?*anyopaque = null,
    owner_thread: std.Thread.Id,

    fn arm(self: *Runtime) void {
        self.deadline.expires_ns = monotonicNs() + self.timeout_ns;
    }

    fn disarm(self: *Runtime) void {
        self.deadline.expires_ns = deadline_disarmed;
    }

    /// Take this runtime for the current thread: re-anchor QuickJS's stack base
    /// so recursion is measured from this thread's stack, not the creating
    /// thread's. Cheap — a single store — and required on every entry, since the
    /// wrapper cannot tell a re-entry from a handover.
    fn enter(self: *Runtime) void {
        c.JS_UpdateStackTop(self.rt);
        self.owner_thread = std.Thread.getCurrentId();
    }
};

/// Create an isolated runtime. Returns null on allocation failure. The handle
/// must be released with `qjs_rt_free` from the thread that created it.
export fn qjs_rt_new() ?*Runtime {
    const self = c_allocator.create(Runtime) catch return null;
    errdefer c_allocator.destroy(self);

    const rt = c.JS_NewRuntime() orelse {
        c_allocator.destroy(self);
        return null;
    };
    c.JS_SetMemoryLimit(rt, eval_memory_limit);
    c.JS_SetMaxStackSize(rt, eval_stack_limit);

    const ctx = c.JS_NewContext(rt) orelse {
        c.JS_FreeRuntime(rt);
        c_allocator.destroy(self);
        return null;
    };

    self.* = .{
        .rt = rt,
        .ctx = ctx,
        .owner_thread = std.Thread.getCurrentId(),
    };

    // The handler reads `self.deadline` through a stable heap address, so it
    // must be installed after the struct is in its final location.
    c.JS_SetInterruptHandler(rt, &interruptHandler, &self.deadline);
    c.JS_SetContextOpaque(ctx, self);
    registerHost(ctx);
    return self;
}

export fn qjs_rt_free(handle: ?*Runtime) void {
    const self = handle orelse return;
    c.JS_FreeContext(self.ctx);
    c.JS_FreeRuntime(self.rt);
    c_allocator.destroy(self);
}

/// Install (or clear) this runtime's `__host` callback and its opaque argument.
export fn qjs_rt_set_host_fn(handle: ?*Runtime, f: ?RuntimeHostFn, user: ?*anyopaque) void {
    const self = handle orelse return;
    self.host_fn = f;
    self.host_user = user;
}

/// Override the per-call execution budget. `0` restores the default (100 ms).
/// The budget is armed on entry to every load/compile/call and covers only that
/// call, so a long-lived runtime never accumulates elapsed time.
export fn qjs_rt_set_timeout_ms(handle: ?*Runtime, ms: u32) void {
    const self = handle orelse return;
    self.timeout_ns = if (ms == 0) eval_timeout_ns else @as(i128, ms) * std.time.ns_per_ms;
}

/// Evaluate source in the runtime's global scope, keeping every definition it
/// installs. This is the "load the module once" entry point: the result value
/// is discarded, only its side effects on `globalThis` persist.
///
/// Returns 0 on success, 1 on a JS exception (text in the out-params), -1 on a
/// host-side failure.
export fn qjs_rt_load(
    handle: ?*Runtime,
    src: [*]const u8,
    src_len: usize,
    filename: [*]const u8,
    filename_len: usize,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    output_ptr.* = null;
    output_len.* = 0;
    const self = handle orelse return -1;
    self.enter();

    const source = c_allocator.dupeZ(u8, src[0..src_len]) catch return -1;
    defer c_allocator.free(source);
    const name = c_allocator.dupeZ(u8, filename[0..filename_len]) catch return -1;
    defer c_allocator.free(name);

    self.arm();
    defer self.disarm();

    const val = c.JS_Eval(self.ctx, source.ptr, src_len, name.ptr, c.JS_EVAL_TYPE_GLOBAL);
    defer c.JS_FreeValue(self.ctx, val);
    if (c.JS_IsException(val)) return publishException(self.ctx, output_ptr, output_len);
    return 0;
}

/// Compile source to QuickJS bytecode without running it. The bytecode is
/// published through the out-params and released with `qjs_free`.
///
/// The format is tied to this exact QuickJS build: bytecode produced by one
/// version must never be fed to another. Treat it as a build artifact next to
/// the .so, not as something to cache across upgrades.
export fn qjs_rt_compile(
    handle: ?*Runtime,
    src: [*]const u8,
    src_len: usize,
    filename: [*]const u8,
    filename_len: usize,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    output_ptr.* = null;
    output_len.* = 0;
    const self = handle orelse return -1;
    self.enter();

    const source = c_allocator.dupeZ(u8, src[0..src_len]) catch return -1;
    defer c_allocator.free(source);
    const name = c_allocator.dupeZ(u8, filename[0..filename_len]) catch return -1;
    defer c_allocator.free(name);

    self.arm();
    defer self.disarm();

    const fun = c.JS_Eval(
        self.ctx,
        source.ptr,
        src_len,
        name.ptr,
        c.JS_EVAL_TYPE_GLOBAL | c.JS_EVAL_FLAG_COMPILE_ONLY,
    );
    defer c.JS_FreeValue(self.ctx, fun);
    if (c.JS_IsException(fun)) return publishException(self.ctx, output_ptr, output_len);

    var size: usize = 0;
    const buf = c.JS_WriteObject(self.ctx, &size, fun, c.JS_WRITE_OBJ_BYTECODE);
    if (buf == null) return -1;
    defer c.js_free(self.ctx, buf);

    // The buffer belongs to the QuickJS allocator; the ABI hands everything back
    // through `qjs_free`, so copy it across allocators here.
    const owned = c_allocator.dupe(u8, buf[0..size]) catch return -1;
    output_ptr.* = owned.ptr;
    output_len.* = owned.len;
    return 0;
}

/// Load bytecode produced by `qjs_rt_compile` and run it, installing its
/// definitions exactly as `qjs_rt_load` would.
export fn qjs_rt_load_bytecode(
    handle: ?*Runtime,
    bytecode: [*]const u8,
    bytecode_len: usize,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    output_ptr.* = null;
    output_len.* = 0;
    const self = handle orelse return -1;
    self.enter();

    self.arm();
    defer self.disarm();

    const fun = c.JS_ReadObject(self.ctx, bytecode, bytecode_len, c.JS_READ_OBJ_BYTECODE);
    if (c.JS_IsException(fun)) {
        c.JS_FreeValue(self.ctx, fun);
        return publishException(self.ctx, output_ptr, output_len);
    }
    // JS_EvalFunction consumes `fun`; it must not be freed separately.
    const val = c.JS_EvalFunction(self.ctx, fun);
    defer c.JS_FreeValue(self.ctx, val);
    if (c.JS_IsException(val)) return publishException(self.ctx, output_ptr, output_len);
    return 0;
}

/// Report whether `globalThis[name]` is callable. Lets an embedder validate a
/// loaded module's shape at load time rather than discovering a missing hook on
/// the first event. Returns 1 (callable), 0 (absent or not a function), or -1.
export fn qjs_rt_has_fn(
    handle: ?*Runtime,
    name: [*]const u8,
    name_len: usize,
) c_int {
    const self = handle orelse return -1;
    self.enter();

    const fn_name = c_allocator.dupeZ(u8, name[0..name_len]) catch return -1;
    defer c_allocator.free(fn_name);

    const global = c.JS_GetGlobalObject(self.ctx);
    defer c.JS_FreeValue(self.ctx, global);
    const fn_val = c.JS_GetPropertyStr(self.ctx, global, fn_name.ptr);
    defer c.JS_FreeValue(self.ctx, fn_val);
    if (c.JS_IsException(fn_val)) {
        c.JS_FreeValue(self.ctx, c.JS_GetException(self.ctx));
        return -1;
    }
    return if (c.JS_IsFunction(self.ctx, fn_val)) 1 else 0;
}

/// Call `globalThis[name](arg)` and return the result coerced to a string.
///
/// The argument and the result are opaque UTF-8 byte strings: the ABI does no
/// JSON handling, so a script that wants structured data does its own
/// `JSON.parse`/`JSON.stringify`. This keeps one obvious contract instead of
/// two half-typed ones, and leaves the encoding choice with the script.
///
/// Returns 0 on success, 1 on a JS exception (text in the out-params), -1 on a
/// host-side failure.
export fn qjs_rt_call(
    handle: ?*Runtime,
    name: [*]const u8,
    name_len: usize,
    arg: [*]const u8,
    arg_len: usize,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    output_ptr.* = null;
    output_len.* = 0;
    const self = handle orelse return -1;
    self.enter();

    const fn_name = c_allocator.dupeZ(u8, name[0..name_len]) catch return -1;
    defer c_allocator.free(fn_name);

    const global = c.JS_GetGlobalObject(self.ctx);
    defer c.JS_FreeValue(self.ctx, global);
    const fn_val = c.JS_GetPropertyStr(self.ctx, global, fn_name.ptr);
    defer c.JS_FreeValue(self.ctx, fn_val);
    if (c.JS_IsException(fn_val)) return publishException(self.ctx, output_ptr, output_len);
    if (!c.JS_IsFunction(self.ctx, fn_val)) {
        const message = std.fmt.allocPrint(
            c_allocator,
            "TypeError: globalThis.{s} is not a function",
            .{fn_name},
        ) catch return -1;
        output_ptr.* = message.ptr;
        output_len.* = message.len;
        return 1;
    }

    var argv = [_]c.JSValue{c.JS_NewStringLen(self.ctx, arg, arg_len)};
    defer c.JS_FreeValue(self.ctx, argv[0]);
    if (c.JS_IsException(argv[0])) return publishException(self.ctx, output_ptr, output_len);

    self.arm();
    defer self.disarm();

    // `this` is the global object: these are plain global functions, and
    // binding them to the global matches how they would be called from JS.
    const val = c.JS_Call(self.ctx, fn_val, global, 1, &argv);
    defer c.JS_FreeValue(self.ctx, val);
    if (c.JS_IsException(val)) return publishException(self.ctx, output_ptr, output_len);

    return publishValue(self.ctx, val, output_ptr, output_len);
}

// ---- shared helpers ---------------------------------------------------------

/// QuickJS C-function bridging `globalThis.__host(arg)`.
///
/// A persistent runtime stores itself in the context opaque and is dispatched to
/// its own callback; a `qjs_eval` context has no opaque and falls back to the
/// process-global one.
fn hostBridge(
    ctx: ?*c.JSContext,
    this_val: c.JSValue,
    argc: c_int,
    argv: [*c]c.JSValue,
) callconv(.c) c.JSValue {
    _ = this_val;
    if (argc < 1) return c.JS_NewStringLen(ctx, "", 0);

    var arg_len: usize = 0;
    const arg = c.JS_ToCStringLen(ctx, &arg_len, argv[0]);
    if (arg == null) return c.JS_NewStringLen(ctx, "", 0);
    defer c.JS_FreeCString(ctx, arg);

    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;

    if (@as(?*Runtime, @ptrCast(@alignCast(c.JS_GetContextOpaque(ctx))))) |self| {
        const host = self.host_fn orelse return c.JS_NewStringLen(ctx, "", 0);
        _ = host(self.host_user, @ptrCast(arg), arg_len, &out_ptr, &out_len);
    } else {
        const host = g_host_fn orelse return c.JS_NewStringLen(ctx, "", 0);
        _ = host(@ptrCast(arg), arg_len, &out_ptr, &out_len);
    }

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

/// Publish a JS value coerced to a string. `JS_ToCStringLen` keeps the exact
/// length instead of stopping at the first NUL, so payloads survive verbatim.
fn publishValue(
    ctx: ?*c.JSContext,
    val: c.JSValue,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    var len: usize = 0;
    const text = c.JS_ToCStringLen(ctx, &len, val);
    if (text == null) return -1;
    defer c.JS_FreeCString(ctx, text);

    const owned = c_allocator.dupe(u8, @as([*]const u8, @ptrCast(text))[0..len]) catch return -1;
    output_ptr.* = owned.ptr;
    output_len.* = owned.len;
    return 0;
}

/// Take the pending exception and publish its text. Always returns 1 (JS-level
/// failure) unless the host itself could not allocate.
fn publishException(
    ctx: ?*c.JSContext,
    output_ptr: *?[*]u8,
    output_len: *usize,
) c_int {
    const exc = c.JS_GetException(ctx);
    defer c.JS_FreeValue(ctx, exc);
    return if (publishValue(ctx, exc, output_ptr, output_len) == 0) 1 else -1;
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

// ---- one-shot eval ----------------------------------------------------------

/// Evaluate a JavaScript source string in a throwaway runtime and return its
/// result coerced to a string. On success returns 0 and writes the result into
/// (output_ptr, output_len). On a JS exception returns 1 and writes the
/// exception text instead. On a host-side failure (OOM, runtime creation)
/// returns -1.
///
/// Every call builds and tears down a runtime, so this suits one-shot decisions
/// (a call policy evaluated once per call) and nothing hotter. Repeated
/// invocation of the same script belongs on a persistent runtime: `qjs_rt_new`
/// once, then `qjs_rt_load` + `qjs_rt_call` per event.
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

/// Release a buffer previously returned by any of the entry points above.
export fn qjs_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| {
        c_allocator.free(p[0..len]);
    }
}
