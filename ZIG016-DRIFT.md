# shutterpipe — Zig 0.16 port notes (RESOLVED)

The 0.15/0.16 "Writergate" + process-args overhaul broke the pre-0.15 std.io
APIs `src/*.zig` were written against. **This is now fixed** — `zig build` +
`zig build test` are green under Zig 0.16.0. These are the verified idioms that
landed, kept as a reference because the std changed structurally (not just
renames) and the patterns are easy to get wrong.

## The three structural changes

### 1. `main` receives `std.process.Init` (args + io + allocators)
`std.process.argsAlloc`/`argsFree` and `std.os.argv` are gone. In 0.16 the entry
point can take a `std.process.Init` (or the smaller `Init.Minimal`); the runtime
(`std/start.zig`) constructs it and hands you everything:

```zig
pub fn main(init: std.process.Init) !void {
    const io = init.io;                       // std.Io — needed by File reader/writer
    const alloc = init.arena.allocator();     // process-lifetime arena (also init.gpa)
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();                          // argv[0] — iterator yields it first
    const sub = args.next() orelse …;
}
```

### 2. stdout/stdin are `std.Io.File` and their writer/reader need the `io`
`std.io.getStdOut()/getStdIn()` are gone; `std.fs.File` no longer exposes `File`.
Use `std.Io.File.stdout()/stdin()/stderr()`, and `.writer(io, buf)` /
`.reader(io, buf)` take the process `io`. The buffered writer **must** be
flushed:

```zig
var buf: [4096]u8 = undefined;
var fw = std.Io.File.stdout().writer(io, &buf);
const out = &fw.interface;     // the generic std.Io.Writer
try out.print("{s}\n", .{x});
try out.flush();               // REQUIRED — forget it and output is dropped
```

### 3. read-all is `Reader.interface.allocRemaining(alloc, .limited(max))`
The new `Reader` has no `readAllAlloc`:

```zig
var buf: [4096]u8 = undefined;
var fr = std.Io.File.stdin().reader(io, &buf);
const body = try fr.interface.allocRemaining(alloc, .limited(1 << 20));
```

All of the above are wrapped in `src/stdio.zig` (`readAll` / `writeAll` /
`printOut` / `writeErr`) so the subcommands stay readable.

## Other notes
- `r2_curl.zig` needed **no** changes — its libcurl FFI already used
  `callconv(.c)` (0.16 lowercase form) and `[*c]`/`@cImport`, all still valid.
- `std.heap.GeneralPurposeAllocator` → `std.heap.DebugAllocator` (shutterpipe
  uses an ArenaAllocator, so unaffected).
- `std.process.exit(code)` is unchanged.
- EPIPE on a closed stdout pipe surfaces as `error.WriteFailed` from `flush()`;
  harmless for a probe-rs-driven sidecar (probe-rs drains stdout fully).
