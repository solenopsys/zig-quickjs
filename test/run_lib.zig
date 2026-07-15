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

const Lib = struct {
    dl: std.DynLib,
    eval: QjsEvalFn,
    free: QjsFreeFn,

    fn open(path: []const u8) !Lib {
        var dl = try std.DynLib.open(path);
        const eval = dl.lookup(QjsEvalFn, "qjs_eval") orelse return error.SymbolNotFound;
        const free = dl.lookup(QjsFreeFn, "qjs_free") orelse return error.SymbolNotFound;
        return .{ .dl = dl, .eval = eval, .free = free };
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
    std.debug.print("\nall cases passed\n", .{});
}
