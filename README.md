# qjs — QuickJS-ng dynamic library wrapper

Thin Zig wrapper around [quickjs-ng](https://github.com/quickjs-ng/quickjs)
(vendored as a git submodule, pinned to v0.15.1) exposing a small C-ABI surface:

```c
// returns 0 ok / 1 js-exception / -1 host-failure.
// result string is written to (*output_ptr, *output_len); free with qjs_free.
int  qjs_eval(const uint8_t *input, size_t input_len, uint8_t **output_ptr, size_t *output_len);
void qjs_free(uint8_t *ptr, size_t len);
```

Each evaluation is isolated and bounded to 16 MiB of QuickJS heap, 512 KiB of
stack and 100 ms of execution time. The interrupt limit prevents a policy bug
such as an infinite loop from blocking its host process.

## Build

```bash
git submodule update --init --recursive   # fetch vendor/quickjs

zig build                 # native libqjs.so -> zig-out/lib
zig build -Dall           # all targets -> ../../artifacts/libs + current.json
zig build test            # build the .so and run JS scripts through it (dlopen)
```

Cross-targets (see ../../comptime/build_utils.zig): x86_64/aarch64 × gnu/musl.
Each artifact is content-addressed by sha256 and recorded in `current.json`.
