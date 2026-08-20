# qjs — QuickJS-ng dynamic library wrapper

Thin Zig wrapper around [quickjs-ng](https://github.com/quickjs-ng/quickjs)
(vendored as a git submodule, pinned to v0.15.1) exposing a small C-ABI surface:

All entry points return `0` (ok), `1` (JS exception, text in the out-params) or
`-1` (host failure), and publish their result through `(*output_ptr,
*output_len)`, which the caller releases with `qjs_free`.

Every runtime is bounded to 16 MiB of QuickJS heap, 512 KiB of stack and — per
call — 100 ms of execution time. The interrupt limit prevents a script bug such
as an infinite loop from blocking its host process.

## One-shot evaluation

```c
int  qjs_eval(const uint8_t *input, size_t input_len, uint8_t **output_ptr, size_t *output_len);
void qjs_free(uint8_t *ptr, size_t len);
void qjs_set_host_fn(qjs_host_fn f);   // process-global `globalThis.__host`
```

`qjs_eval` builds and tears down a whole runtime per call. That suits a one-shot
decision — a call policy evaluated once per call — and nothing hotter.

## Persistent runtime

For a script that is called repeatedly, load it once and call its functions:

```c
typedef struct qjs_rt qjs_rt_t;

qjs_rt_t *qjs_rt_new(void);
void      qjs_rt_free(qjs_rt_t *rt);

// `globalThis.__host` for this runtime only, with an opaque user pointer.
void qjs_rt_set_host_fn(qjs_rt_t *rt, qjs_rt_host_fn f, void *user);
// Per-call budget in ms; 0 restores the 100 ms default.
void qjs_rt_set_timeout_ms(qjs_rt_t *rt, uint32_t ms);

// Evaluate source once, keeping every definition it installs on globalThis.
int qjs_rt_load(qjs_rt_t *rt, const uint8_t *src, size_t src_len,
                const char *filename, size_t filename_len,
                uint8_t **out_ptr, size_t *out_len);

// Compile to bytecode without running; load it into any runtime of this build.
int qjs_rt_compile(qjs_rt_t *rt, const uint8_t *src, size_t src_len,
                   const char *filename, size_t filename_len,
                   uint8_t **out_ptr, size_t *out_len);
int qjs_rt_load_bytecode(qjs_rt_t *rt, const uint8_t *bc, size_t bc_len,
                         uint8_t **out_ptr, size_t *out_len);

// 1 = callable, 0 = absent or not a function, -1 = host failure.
int qjs_rt_has_fn(qjs_rt_t *rt, const char *name, size_t name_len);

// Call globalThis[name](arg); both argument and result are opaque UTF-8.
int qjs_rt_call(qjs_rt_t *rt, const char *name, size_t name_len,
                const uint8_t *arg, size_t arg_len,
                uint8_t **out_ptr, size_t *out_len);
```

`qjs_rt_call` does no JSON handling in either direction: a script that wants
structured data does its own `JSON.parse` / `JSON.stringify`. One obvious
contract beats two half-typed ones, and the encoding choice stays with the
script.

### Thread affinity

**A runtime belongs to one thread for its whole life.** QuickJS runtimes are not
thread-safe and the wrapper adds no locking. Concurrency comes from creating one
runtime per worker thread: they share nothing, so nothing serializes. Debug
builds check the calling thread and fail the call; release builds trust the
contract. Bytecode is the intended way to share a loaded script — compile once,
`qjs_rt_load_bytecode` into each worker.

### Bytecode compatibility

The bytecode format is tied to this exact QuickJS build. Bytecode from one
version must never be fed to another; treat it as a build artifact next to the
.so, not as a cache that survives upgrades.

### Measured per-call cost

`zig build test` reports this on the host it runs on. From one run on
x86_64/ReleaseFast:

| Case | ns/call | calls/s (one thread) |
| --- | --- | --- |
| empty call | 79 | 12.7 M |
| echo the argument | 94 | 10.6 M |
| `JSON.parse` + `JSON.stringify` of a ~130-byte event | 2108 | 474 K |

The third row is the realistic shape of a streaming-event decoder: the ABI
crossing is ~80 ns and the rest is payload work inside JS.

## Build

```bash
git submodule update --init --recursive   # fetch vendor/quickjs

zig build                 # native libqjs.so -> zig-out/lib
zig build -Dall           # all targets -> ../../artifacts/libs + current.json
zig build test            # build the .so and run JS scripts through it (dlopen)
```

Cross-targets (see ../../comptime/build_utils.zig): x86_64/aarch64 × gnu/musl.
Each artifact is content-addressed by sha256 and recorded in `current.json`.
