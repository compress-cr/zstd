# zstd

Crystal bindings and high-throughput thread-safe pooled `CCtx` / `DCtx` / `DDict` wrapper for **Zstandard (`libzstd`)**.

Provides one-shot allocating methods, zero-allocation slice and raw-pointer APIs, scoped reusable contexts (`with_cctx` / `with_dctx`), dictionary decompression (`Zstd::DDict`), and automatic frame content-size discovery (with streaming fallback for frames without a declared content size).

## Installation

Install `libzstd` on your system (e.g., `brew install zstd` on macOS, `apt-get install libzstd-dev pkg-config` on Debian/Ubuntu), then add this to your application's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: compress-cr/zstd
```

Requires Crystal `>= 1.22.0` and has zero third-party Crystal shard dependencies.

## Usage

### Allocating Convenience API

```crystal
require "zstd"

data = ("hello zstd world! " * 200).to_slice

compressed = Zstd.compress(data, level: 3)
size = Zstd.decompressed_size(compressed) # => 3600_u64

# Automatically reads the frame content size (or streams if unknown)
restored = Zstd.decompress(compressed)

# Or pass an explicit expected_size when already known from metadata
restored_known = Zstd.decompress(compressed, expected_size: data.size)
```

> **Memory note:** Allocating compression methods (`compress`, `compress_with_ctx`, and `compress_using_dict`) allocate a `Zstd.compress_bound(input.size)` buffer and return a zero-copy subslice `dst[0, written]` backed by that allocation. If you retain compressed slices long-term and want to release excess trailing capacity, call `.dup` or use `compress_into` with a reusable scratch buffer.

### Zero-Allocation Buffer API

Use `compress_into` and `decompress_into` (which also offer raw `Pointer(UInt8)` overloads) to write directly into caller-managed buffers:

```crystal
require "zstd"

data = ("hello zstd world! " * 200).to_slice

comp_buf = Bytes.new(Zstd.compress_bound(data.size))
comp_len = Zstd.compress_into(data, comp_buf, level: 1)

out_buf = Bytes.new(data.size)
out_len = Zstd.decompress_into(comp_buf[0, comp_len], out_buf)
```

### Scoped Reusable Contexts (`with_cctx` / `with_dctx`)

Prefer `with_cctx` and `with_dctx` over manual `acquire_cctx`/`release_cctx` and `acquire_dctx`/`release_dctx` to guarantee contexts are returned to the pool even on exceptions and to amortize pool acquisition across tight loops:

```crystal
require "zstd"

data = ("hello zstd world! " * 200).to_slice
comp_buf = Bytes.new(Zstd.compress_bound(data.size))
out_buf = Bytes.new(data.size)

# Zero-allocation with explicit pooled contexts
Zstd.with_cctx do |cctx|
  Zstd.with_dctx do |dctx|
    clen = Zstd.compress_into_with_ctx(cctx, data, comp_buf, level: 1)
    dlen = Zstd.decompress_into_with_ctx(dctx, comp_buf[0, clen], out_buf)
  end
end

# Allocating variants with explicit contexts
Zstd.with_cctx do |cctx|
  compressed = Zstd.compress_with_ctx(cctx, data, level: 3)
  Zstd.with_dctx do |dctx|
    restored = Zstd.decompress_with_ctx(dctx, compressed)
  end
end
```

For advanced lifecycles that cannot be scoped to a block (such as storing a context on a worker struct), manual `acquire_cctx` / `release_cctx` and `acquire_dctx` / `release_dctx` are also provided.

### Dictionary Compression & Decompression (`Zstd::DDict`)

A pre-digested `Zstd::DDict` can be safely shared across concurrent decompression calls:

```crystal
require "zstd"

data = ("common dictionary prefix payload " * 40).to_slice
dict_bytes = ("common dictionary prefix " * 50).to_slice

ddict = Zstd::DDict.new(dict_bytes)
begin
  dict_comp = Zstd.compress_using_dict(data, dict_bytes, level: 3)

  # Allocating dictionary decompression
  restored = Zstd.decompress_using_ddict(dict_comp, ddict, data.size)

  # Zero-allocation dictionary decompression (slice or raw pointer)
  out_buf = Bytes.new(data.size)
  written = Zstd.decompress_using_ddict_into(dict_comp, ddict, out_buf)

  # Zero-allocation dictionary decompression with an explicit DCtx
  Zstd.with_dctx do |dctx|
    written = Zstd.decompress_using_ddict_into_with_ctx(dctx, dict_comp, ddict, out_buf)
  end
ensure
  ddict.close
end
```

## Development

```bash
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal build --release --no-debug -Dexecution_context bench/benchmark.cr -o /tmp/zstd-bench
/tmp/zstd-bench --quick
/tmp/zstd-bench --quick --json
```

## License

MIT — see [LICENSE](LICENSE).
