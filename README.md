# zstd

Crystal bindings (`LibZstd`) and high-throughput thread-safe pooled `CCtx` / `DCtx` / `DDict` wrapper for **Zstandard (`libzstd`)**.

Provides one-shot allocating methods, zero-allocation slice and raw-pointer APIs, dictionary decompression (`Zstd::DDict`), and automatic frame content-size discovery.

## Installation

Install `libzstd` on your system (e.g., `brew install zstd` on macOS, `apt-get install libzstd-dev pkg-config` on Debian/Ubuntu), then add this to your application's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: compress-cr/zstd
```

Requires Crystal `>= 1.22.0` and has zero third-party Crystal shard dependencies.

## Usage

```crystal
require "zstd"

data = ("hello zstd world! " * 200).to_slice

# Allocating convenience API
compressed = Zstd.compress(data, level: 3)
size = Zstd.decompressed_size(compressed) # => 3600_u64
restored = Zstd.decompress(compressed)

# Zero-allocation buffer API
comp_buf = Bytes.new(Zstd.compress_bound(data.size))
comp_len = Zstd.compress_into(data, comp_buf, level: 1)

out_buf = Bytes.new(data.size)
out_len = Zstd.decompress_into(comp_buf[0, comp_len], out_buf)

# Explicit reusable context API (amortizes pool acquire/release across tight loops)
cctx = Zstd.acquire_cctx
dctx = Zstd.acquire_dctx
begin
  clen = Zstd.compress_into_with_ctx(cctx, data, comp_buf, level: 1)
  dlen = Zstd.decompress_into_with_ctx(dctx, comp_buf[0, clen], out_buf)
ensure
  Zstd.release_cctx(cctx)
  Zstd.release_dctx(dctx)
end

# Dictionary decompression
dict_bytes = ("common dictionary prefix " * 50).to_slice
ddict = Zstd::DDict.new(dict_bytes)
begin
  dict_comp = Zstd.compress_using_dict(data, dict_bytes)
  Zstd.decompress_using_ddict(dict_comp, ddict, data.size)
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
