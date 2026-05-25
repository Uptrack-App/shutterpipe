# shutterpipe

Uptrack probe-node sidecar — visual regression diff + Cloudflare R2 artifact pipeline, in Zig.

## What it does

`shutterpipe` runs alongside the Playwright Node sidecar on Uptrack probe nodes (`browser-eu-1+`) and handles two jobs the Elixir BEAM scheduler delegates per browser check:

| Subcommand | Job |
|---|---|
| `shutterpipe diff` | Perceptual diff between two screenshots — SSIM, perceptual hash, region map, optional diff overlay PNG. Used for visual regression alerts. |
| `shutterpipe upload` | Batch-compress per-check artifacts (PNG→WebP, HAR/DOM→zstd) and upload as a single tarball to Cloudflare R2. Cuts R2 object ops ~10× vs naive per-artifact PUTs. |

Both subcommands read a JSON request from stdin and write a JSON response to stdout, so the Elixir worker can drive them via `Port.open/2`.

## Why a separate sidecar (and not just Node)

- **Visual diff in Node** uses pixelmatch / sharp — fine for small images but allocates heavily and blocks the event loop on large screenshots. Zig + Zignal: streaming pixel ops, no GC pauses, ~10× faster on full-page screenshots.
- **R2 uploads in Node** use the AWS SDK (or aws4 fetch) — adds Node startup overhead per batch + significant memory for buffering. Zig + z3: minimal-overhead PUTs, batched tarballs, fewer R2 ops billed.

## Why Zig (not Rust)

For the workloads shutterpipe handles — image bytes in/out, tarball assembly, S3-protocol HTTPS — the Zig ecosystem in 2026 is sufficient:

- [Zignal](https://github.com/bfactory-ai/zignal) (MIT) — production-grade image processing (in production at Ameli)
- [z3](https://codeberg.org/fellowtraveler/z3) (MIT) — pure-Zig S3 client tested against Cloudflare R2
- Smaller binary (~2 MB vs ~5 MB Rust equivalent), faster compile, no async runtime tax

A Rust sidecar would also work; Zig is chosen for binary size + compile speed and because the project's wider [stack is Elixir + Node + Zig](../uptrack-spec/openspec/changes/add-synthetic-browser-checks/) — no Rust elsewhere in the worker plane.

## Build

```bash
zig build           # build the binary into zig-out/bin/shutterpipe
zig build run -- diff   # runs with `diff` subcommand for local testing
zig build test      # run unit tests
```

Targets stable Zig 0.16+.

## Subcommand contracts

### `diff`

Request (stdin):
```json
{
  "baseline_path": "/tmp/run-123/step_03/screenshot.png",
  "new_path":      "/tmp/run-456/step_03/screenshot.png",
  "ignore_regions": [{ "x": 0, "y": 0, "w": 300, "h": 40 }],
  "threshold_ssim": 0.97
}
```

Response (stdout):
```json
{
  "ssim":           0.9923,
  "perceptual_hash":"e3a1b…",
  "diff_count":     12,
  "passed":         true,
  "diff_image_path":"/tmp/run-456/step_03/diff.png"
}
```

### `upload`

Request (stdin):
```json
{
  "monitor_id":   "mon_abc",
  "check_run_id": "run_xyz",
  "r2_bucket":    "uptrack-browser-artifacts-prod",
  "r2_prefix":    "mon_abc/run_xyz/",
  "expires_at":   "2026-06-23T00:00:00Z",
  "steps": [
    { "index": 0, "screenshot": "/tmp/.../shot.png", "console": "…", "har": "…", "dom": "…" }
  ]
}
```

Response (stdout):
```json
{
  "uploaded":    true,
  "tarball_key": "mon_abc/run_xyz/artifacts.tar.zst",
  "summary_key": "mon_abc/run_xyz/summary.json",
  "bytes":       214592,
  "duration_ms": 182
}
```

## Deploy

`shutterpipe` is installed on probe nodes (starting with `browser-eu-1`) via the NixOS module in `flake.nix`. The Elixir worker (`uptrack-worker`) expects the binary at `/run/current-system/sw/bin/shutterpipe`.

## License

Apache-2.0 — see `LICENSE`.

## Status

v0.1.0 — scaffolding only. Implementations of `diff` and `upload` are stubbed (return `not_implemented`). Tracking in [`add-synthetic-browser-checks`](../uptrack-spec/openspec/changes/add-synthetic-browser-checks/).
