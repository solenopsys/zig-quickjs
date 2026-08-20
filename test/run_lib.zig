const std = @import("std");

fn monotonicNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

// C-ABI signatures exported by libqjs.so
const QjsEvalFn = *const fn (
    input: [*]const u8,
    input_len: usize,
    output_ptr: *?[*]u8,
    output_len: *usize,
) callconv(.c) c_int;
const QjsFreeFn = *const fn (ptr: ?[*]u8, len: usize) callconv(.c) void;

const Runtime = opaque {};
const QjsRtNewFn = *const fn () callconv(.c) ?*Runtime;
const QjsRtFreeFn = *const fn (handle: ?*Runtime) callconv(.c) void;
const QjsRtSetHostFn = *const fn (
    handle: ?*Runtime,
    f: ?*const fn (
        user: ?*anyopaque,
        arg: [*]const u8,
        arg_len: usize,
        out_ptr: *?[*]u8,
        out_len: *usize,
    ) callconv(.c) c_int,
    user: ?*anyopaque,
) callconv(.c) void;
const QjsRtSetTimeoutFn = *const fn (handle: ?*Runtime, ms: u32) callconv(.c) void;
const QjsRtLoadFn = *const fn (
    handle: ?*Runtime,
    src: [*]const u8,
    src_len: usize,
    filename: [*]const u8,
    filename_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;
const QjsRtCompileFn = QjsRtLoadFn;
const QjsRtLoadBytecodeFn = *const fn (
    handle: ?*Runtime,
    bytecode: [*]const u8,
    bytecode_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;
const QjsRtHasFnFn = *const fn (
    handle: ?*Runtime,
    name: [*]const u8,
    name_len: usize,
) callconv(.c) c_int;
const QjsRtCallFn = *const fn (
    handle: ?*Runtime,
    name: [*]const u8,
    name_len: usize,
    arg: [*]const u8,
    arg_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;

const Lib = struct {
    dl: std.DynLib,
    eval: QjsEvalFn,
    free: QjsFreeFn,
    rt_new: QjsRtNewFn,
    rt_free: QjsRtFreeFn,
    rt_set_host_fn: QjsRtSetHostFn,
    rt_set_timeout_ms: QjsRtSetTimeoutFn,
    rt_load: QjsRtLoadFn,
    rt_compile: QjsRtCompileFn,
    rt_load_bytecode: QjsRtLoadBytecodeFn,
    rt_has_fn: QjsRtHasFnFn,
    rt_call: QjsRtCallFn,

    fn open(path: []const u8) !Lib {
        var dl = try std.DynLib.open(path);
        const eval = dl.lookup(QjsEvalFn, "qjs_eval") orelse return error.SymbolNotFound;
        const free = dl.lookup(QjsFreeFn, "qjs_free") orelse return error.SymbolNotFound;
        return .{
            .dl = dl,
            .eval = eval,
            .free = free,
            .rt_new = dl.lookup(QjsRtNewFn, "qjs_rt_new") orelse return error.SymbolNotFound,
            .rt_free = dl.lookup(QjsRtFreeFn, "qjs_rt_free") orelse return error.SymbolNotFound,
            .rt_set_host_fn = dl.lookup(QjsRtSetHostFn, "qjs_rt_set_host_fn") orelse return error.SymbolNotFound,
            .rt_set_timeout_ms = dl.lookup(QjsRtSetTimeoutFn, "qjs_rt_set_timeout_ms") orelse return error.SymbolNotFound,
            .rt_load = dl.lookup(QjsRtLoadFn, "qjs_rt_load") orelse return error.SymbolNotFound,
            .rt_compile = dl.lookup(QjsRtCompileFn, "qjs_rt_compile") orelse return error.SymbolNotFound,
            .rt_load_bytecode = dl.lookup(QjsRtLoadBytecodeFn, "qjs_rt_load_bytecode") orelse return error.SymbolNotFound,
            .rt_has_fn = dl.lookup(QjsRtHasFnFn, "qjs_rt_has_fn") orelse return error.SymbolNotFound,
            .rt_call = dl.lookup(QjsRtCallFn, "qjs_rt_call") orelse return error.SymbolNotFound,
        };
    }
};

const EvalResult = struct {
    code: c_int,
    text: []const u8,
};

/// Run `script` through the loaded library; copies the result out so the
/// library-owned buffer can be freed immediately.
fn run(lib: *Lib, alloc: std.mem.Allocator, script: []const u8) !EvalResult {
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    const code = lib.eval(script.ptr, script.len, &out_ptr, &out_len);
    defer lib.free(out_ptr, out_len);

    const text = if (out_ptr) |p| try alloc.dupe(u8, p[0..out_len]) else try alloc.dupe(u8, "");
    return .{ .code = code, .text = text };
}

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    // The runner is launched from the build root, so the freshly installed
    // library lives here.
    const lib_path = "zig-out/lib/libqjs.so";

    var lib = Lib.open(lib_path) catch |err| {
        std.debug.print("FAIL: cannot open {s}\n", .{lib_path});
        return err;
    };
    defer lib.dl.close();

    const Case = struct { script: []const u8, expect_code: c_int, expect: []const u8 };
    const cases = [_]Case{
        .{ .script = "40 + 2", .expect_code = 0, .expect = "42" },
        .{ .script = "[1,2,3].map(x => x * x).join('-')", .expect_code = 0, .expect = "1-4-9" },
        .{ .script = "JSON.stringify({a:1,b:[true,null]})", .expect_code = 0, .expect = "{\"a\":1,\"b\":[true,null]}" },
        .{ .script = "'qjs-ng ' + (typeof globalThis)", .expect_code = 0, .expect = "qjs-ng object" },
        .{ .script = "throw new Error('boom')", .expect_code = 1, .expect = "Error: boom" },
    };

    var failed: usize = 0;
    for (cases) |case| {
        const res = try run(&lib, alloc, case.script);
        defer alloc.free(res.text);

        const ok = res.code == case.expect_code and std.mem.eql(u8, res.text, case.expect);
        std.debug.print("{s} [{s}] => (code={d}) {s}\n", .{
            if (ok) "ok  " else "FAIL",
            case.script,
            res.code,
            res.text,
        });
        if (!ok) failed += 1;
    }

    if (failed != 0) {
        std.debug.print("\n{d} case(s) failed\n", .{failed});
        return error.TestFailed;
    }

    const started = monotonicNs();
    const interrupted = try run(&lib, alloc, "while (true) {}");
    defer alloc.free(interrupted.text);
    const elapsed_ms = @divTrunc(monotonicNs() - started, std.time.ns_per_ms);
    if (interrupted.code != 1 or elapsed_ms > 1000) {
        std.debug.print("FAIL [execution timeout] => (code={d}, {d}ms) {s}\n", .{ interrupted.code, elapsed_ms, interrupted.text });
        return error.TestFailed;
    }
    std.debug.print("ok   [execution timeout] => {d}ms\n", .{elapsed_ms});

    try runtimeCases(&lib, alloc);
    std.debug.print("\nall cases passed\n", .{});
}

// ---- persistent runtime -----------------------------------------------------

const RtResult = struct {
    code: c_int,
    text: []const u8,
};

fn rtCall(lib: *Lib, alloc: std.mem.Allocator, rt: ?*Runtime, name: []const u8, arg: []const u8) !RtResult {
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    const code = lib.rt_call(rt, name.ptr, name.len, arg.ptr, arg.len, &out_ptr, &out_len);
    defer lib.free(out_ptr, out_len);
    const text = if (out_ptr) |p| try alloc.dupe(u8, p[0..out_len]) else try alloc.dupe(u8, "");
    return .{ .code = code, .text = text };
}

fn rtLoad(lib: *Lib, alloc: std.mem.Allocator, rt: ?*Runtime, src: []const u8) !RtResult {
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    const name = "<test>";
    const code = lib.rt_load(rt, src.ptr, src.len, name.ptr, name.len, &out_ptr, &out_len);
    defer lib.free(out_ptr, out_len);
    const text = if (out_ptr) |p| try alloc.dupe(u8, p[0..out_len]) else try alloc.dupe(u8, "");
    return .{ .code = code, .text = text };
}

/// Host callback under test: echoes back the tag it was registered with, so a
/// wrong dispatch between runtimes is visible in the result rather than silent.
fn hostEcho(
    user: ?*anyopaque,
    arg: [*]const u8,
    arg_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    const tag: *const []const u8 = @ptrCast(@alignCast(user.?));
    const reply = std.fmt.allocPrint(std.heap.c_allocator, "{s}:{s}", .{ tag.*, arg[0..arg_len] }) catch return -1;
    out_ptr.* = reply.ptr;
    out_len.* = reply.len;
    return 0;
}

fn expectRt(label: []const u8, got: RtResult, want_code: c_int, want: []const u8, failed: *usize) void {
    const ok = got.code == want_code and std.mem.eql(u8, got.text, want);
    std.debug.print("{s} [{s}] => (code={d}) {s}\n", .{ if (ok) "ok  " else "FAIL", label, got.code, got.text });
    if (!ok) failed.* += 1;
}

fn runtimeCases(lib: *Lib, alloc: std.mem.Allocator) !void {
    std.debug.print("\n-- persistent runtime --\n", .{});
    var failed: usize = 0;

    const rt = lib.rt_new() orelse {
        std.debug.print("FAIL: qjs_rt_new returned null\n", .{});
        return error.TestFailed;
    };
    defer lib.rt_free(rt);

    // State defined at load time must survive across calls — this is the whole
    // point of a persistent runtime versus qjs_eval.
    const module =
        \\var seen = 0;
        \\function bump(payload) { seen += 1; return JSON.stringify({ n: seen, got: payload }); }
        \\function boom() { throw new Error("kaboom"); }
        \\function spin() { while (true) {} }
        \\function echo(a) { return __host(a); }
    ;
    const loaded = try rtLoad(lib, alloc, rt, module);
    defer alloc.free(loaded.text);
    if (loaded.code != 0) {
        std.debug.print("FAIL [rt_load] => (code={d}) {s}\n", .{ loaded.code, loaded.text });
        return error.TestFailed;
    }
    std.debug.print("ok   [rt_load]\n", .{});

    inline for (.{ 1, 2, 3 }) |n| {
        const r = try rtCall(lib, alloc, rt, "bump", "x");
        defer alloc.free(r.text);
        const want = std.fmt.comptimePrint("{{\"n\":{d},\"got\":\"x\"}}", .{n});
        expectRt("bump keeps state", r, 0, want, &failed);
    }

    {
        const r = try rtCall(lib, alloc, rt, "boom", "");
        defer alloc.free(r.text);
        expectRt("exception surfaces", r, 1, "Error: kaboom", &failed);
    }

    {
        const r = try rtCall(lib, alloc, rt, "nope", "");
        defer alloc.free(r.text);
        expectRt("missing fn", r, 1, "TypeError: globalThis.nope is not a function", &failed);
    }

    {
        const has = lib.rt_has_fn(rt, "bump", 4);
        const hasnt = lib.rt_has_fn(rt, "nope", 4);
        const ok = has == 1 and hasnt == 0;
        std.debug.print("{s} [rt_has_fn] => bump={d} nope={d}\n", .{ if (ok) "ok  " else "FAIL", has, hasnt });
        if (!ok) failed += 1;
    }

    // An interrupted call must leave the runtime usable: a persistent runtime
    // that dies on one runaway script would be worse than the one-shot eval.
    {
        lib.rt_set_timeout_ms(rt, 50);
        const started = monotonicNs();
        const r = try rtCall(lib, alloc, rt, "spin", "");
        defer alloc.free(r.text);
        const ms = @divTrunc(monotonicNs() - started, std.time.ns_per_ms);
        lib.rt_set_timeout_ms(rt, 0);
        const survived = try rtCall(lib, alloc, rt, "bump", "after");
        defer alloc.free(survived.text);
        const ok = r.code == 1 and ms < 1000 and survived.code == 0;
        std.debug.print("{s} [timeout then reuse] => (code={d}, {d}ms) then bump code={d} {s}\n", .{
            if (ok) "ok  " else "FAIL", r.code, ms, survived.code, survived.text,
        });
        if (!ok) failed += 1;
    }

    // Per-runtime host callbacks with distinct user pointers, plus global
    // isolation: two runtimes must not see each other's state.
    {
        const rt2 = lib.rt_new() orelse return error.TestFailed;
        defer lib.rt_free(rt2);
        const l2 = try rtLoad(lib, alloc, rt2, module);
        defer alloc.free(l2.text);

        var tag_a: []const u8 = "A";
        var tag_b: []const u8 = "B";
        lib.rt_set_host_fn(rt, hostEcho, @ptrCast(&tag_a));
        lib.rt_set_host_fn(rt2, hostEcho, @ptrCast(&tag_b));

        const a = try rtCall(lib, alloc, rt, "echo", "ping");
        defer alloc.free(a.text);
        const b = try rtCall(lib, alloc, rt2, "echo", "ping");
        defer alloc.free(b.text);
        expectRt("host fn is per-runtime (A)", a, 0, "A:ping", &failed);
        expectRt("host fn is per-runtime (B)", b, 0, "B:ping", &failed);

        // rt has been bumped 5 times by now; a fresh runtime starts at 1.
        const fresh = try rtCall(lib, alloc, rt2, "bump", "x");
        defer alloc.free(fresh.text);
        expectRt("runtimes are isolated", fresh, 0, "{\"n\":1,\"got\":\"x\"}", &failed);

        lib.rt_set_host_fn(rt, null, null);
    }

    // Bytecode compiled by one runtime must load into another: this is what
    // lets an embedder compile a descriptor once and hand it to every worker.
    {
        var bc_ptr: ?[*]u8 = null;
        var bc_len: usize = 0;
        const name = "<bc>";
        const compile_code = lib.rt_compile(rt, module.ptr, module.len, name.ptr, name.len, &bc_ptr, &bc_len);
        defer lib.free(bc_ptr, bc_len);
        if (compile_code != 0 or bc_ptr == null) {
            std.debug.print("FAIL [rt_compile] => code={d}\n", .{compile_code});
            failed += 1;
        } else {
            const rt3 = lib.rt_new() orelse return error.TestFailed;
            defer lib.rt_free(rt3);
            var out_ptr: ?[*]u8 = null;
            var out_len: usize = 0;
            const load_code = lib.rt_load_bytecode(rt3, bc_ptr.?, bc_len, &out_ptr, &out_len);
            lib.free(out_ptr, out_len);
            const r = try rtCall(lib, alloc, rt3, "bump", "bc");
            defer alloc.free(r.text);
            const ok = load_code == 0 and r.code == 0 and std.mem.eql(u8, r.text, "{\"n\":1,\"got\":\"bc\"}");
            std.debug.print("{s} [bytecode roundtrip] => {d} bytes, load={d}, call={s}\n", .{
                if (ok) "ok  " else "FAIL", bc_len, load_code, r.text,
            });
            if (!ok) failed += 1;
        }
    }

    if (failed != 0) {
        std.debug.print("\n{d} runtime case(s) failed\n", .{failed});
        return error.TestFailed;
    }

    try benchmark(lib, alloc, rt);
}

/// Stage-3 groundwork: the per-call cost the plan says must be measured before
/// moving anything hot into JS.
///
/// Measured against the raw ABI, not through `rtCall`: the helper copies every
/// result through the runner's DebugAllocator, which costs more than the call
/// under test and would inflate the number an embedder actually pays.
/// The three cases separate transport cost from payload cost.
fn benchmark(lib: *Lib, alloc: std.mem.Allocator, rt: ?*Runtime) !void {
    const decoder =
        \\function nop(a) { return ""; }
        \\function passthrough(a) { return a; }
        \\function decodeEvent(raw) {
        \\  const ev = JSON.parse(raw);
        \\  if (ev.type === "response.output_text.delta") {
        \\    return JSON.stringify({ type: "text.delta", text: ev.delta });
        \\  }
        \\  return "";
        \\}
    ;
    const loaded = try rtLoad(lib, alloc, rt, decoder);
    defer alloc.free(loaded.text);
    if (loaded.code != 0) return error.TestFailed;

    const sample =
        \\{"type":"response.output_text.delta","response_id":"resp_abc123","item_id":"item_1","output_index":0,"content_index":0,"delta":"Hello"}
    ;

    std.debug.print("\n-- per-call cost (one thread) --\n", .{});
    try timeCase(lib, "empty call        ", rt, "nop", sample);
    try timeCase(lib, "echo argument     ", rt, "passthrough", sample);
    try timeCase(lib, "parse + re-encode ", rt, "decodeEvent", sample);
}

fn timeCase(lib: *Lib, label: []const u8, rt: ?*Runtime, name: []const u8, arg: []const u8) !void {
    const iterations = 200_000;

    var warm: usize = 0;
    while (warm < 2000) : (warm += 1) {
        var p: ?[*]u8 = null;
        var l: usize = 0;
        _ = lib.rt_call(rt, name.ptr, name.len, arg.ptr, arg.len, &p, &l);
        lib.free(p, l);
    }

    const started = monotonicNs();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var p: ?[*]u8 = null;
        var l: usize = 0;
        if (lib.rt_call(rt, name.ptr, name.len, arg.ptr, arg.len, &p, &l) != 0) return error.TestFailed;
        lib.free(p, l);
    }
    const total_ns = monotonicNs() - started;
    const per_call_ns = @divTrunc(total_ns, iterations);
    const per_sec = @divTrunc(@as(i128, std.time.ns_per_s), per_call_ns);

    std.debug.print("{s} {d} ns/call => {d} calls/s\n", .{ label, per_call_ns, per_sec });
}
