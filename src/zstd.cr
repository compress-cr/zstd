require "sync"

# :nodoc:
@[Link("zstd", pkg_config: "libzstd")]
lib LibZstd
  alias CCtx = Void*
  alias DCtx = Void*
  alias DDict = Void*

  CONTENTSIZE_UNKNOWN = UInt64::MAX
  CONTENTSIZE_ERROR   = UInt64::MAX - 1_u64

  struct InBuffer
    src : Void*
    size : LibC::SizeT
    pos : LibC::SizeT
  end

  struct OutBuffer
    dst : Void*
    size : LibC::SizeT
    pos : LibC::SizeT
  end

  fun version_number = ZSTD_versionNumber : LibC::UInt

  fun create_cctx = ZSTD_createCCtx : CCtx
  fun free_cctx = ZSTD_freeCCtx(cctx : CCtx) : LibC::SizeT
  fun compress_cctx = ZSTD_compressCCtx(
    cctx : CCtx,
    dst : Void*,
    dst_capacity : LibC::SizeT,
    src : Void*,
    src_size : LibC::SizeT,
    compression_level : LibC::Int,
  ) : LibC::SizeT
  fun compress_using_dict = ZSTD_compress_usingDict(
    cctx : CCtx,
    dst : Void*,
    dst_capacity : LibC::SizeT,
    src : Void*,
    src_size : LibC::SizeT,
    dict : Void*,
    dict_size : LibC::SizeT,
    compression_level : LibC::Int,
  ) : LibC::SizeT
  fun compress = ZSTD_compress(
    dst : Void*,
    dst_capacity : LibC::SizeT,
    src : Void*,
    src_size : LibC::SizeT,
    compression_level : LibC::Int,
  ) : LibC::SizeT

  fun create_dctx = ZSTD_createDCtx : DCtx
  fun free_dctx = ZSTD_freeDCtx(dctx : DCtx) : LibC::SizeT
  fun decompress_dctx = ZSTD_decompressDCtx(
    dctx : DCtx,
    dst : Void*,
    dst_capacity : LibC::SizeT,
    src : Void*,
    src_size : LibC::SizeT,
  ) : LibC::SizeT
  fun decompress_stream = ZSTD_decompressStream(
    dctx : DCtx,
    output : OutBuffer*,
    input : InBuffer*,
  ) : LibC::SizeT
  fun decompress = ZSTD_decompress(
    dst : Void*,
    dst_capacity : LibC::SizeT,
    src : Void*,
    src_size : LibC::SizeT,
  ) : LibC::SizeT

  fun create_ddict = ZSTD_createDDict(dict_buffer : Void*, dict_size : LibC::SizeT) : DDict
  fun free_ddict = ZSTD_freeDDict(ddict : DDict) : LibC::SizeT
  fun decompress_using_ddict = ZSTD_decompress_usingDDict(
    dctx : DCtx,
    dst : Void*,
    dst_capacity : LibC::SizeT,
    src : Void*,
    src_size : LibC::SizeT,
    ddict : DDict,
  ) : LibC::SizeT

  fun compress_bound = ZSTD_compressBound(src_size : LibC::SizeT) : LibC::SizeT
  fun get_frame_content_size = ZSTD_getFrameContentSize(src : Void*, src_size : LibC::SizeT) : UInt64
  fun is_error = ZSTD_isError(code : LibC::SizeT) : LibC::UInt
  fun get_error_name = ZSTD_getErrorName(code : LibC::SizeT) : LibC::Char*
end

# High-throughput Zstandard (`libzstd`) wrapper with thread-safe pooled
# `CCtx` / `DCtx` handles, digested decompression dictionaries (`DDict`),
# and zero-allocation slice & raw-pointer compression/decompression APIs.
#
# ```
# require "zstd"
#
# data = ("hello zstd! " * 200).to_slice
# compressed = Zstd.compress(data, level: 3)
# restored = Zstd.decompress(compressed)
# restored == data # => true
# ```
module Zstd
  # Shard version string.
  VERSION = "0.1.0"

  # Default Zstandard compression level used when `level` is omitted.
  DEFAULT_LEVEL = 3

  # Maximum number of `CCtx` and `DCtx` handles retained in each internal pool.
  MAX_POOLED_CTX = 32

  # Raised when any `libzstd` operation fails or encounters invalid/corrupt frames.
  class Error < Exception
  end

  # Digested Zstandard decompression dictionary (`ZSTD_DDict`) that can be
  # safely shared across concurrent decompression calls.
  #
  # Always call `#close` (typically in an `ensure` block) when the dictionary
  # is no longer needed to promptly free native memory.
  #
  # ```
  # dict = ("common prefix " * 64).to_slice
  # ddict = Zstd::DDict.new(dict)
  # begin
  #   data = ("common prefix value" * 10).to_slice
  #   compressed = Zstd.compress_using_dict(data, dict)
  #   restored = Zstd.decompress_using_ddict(compressed, ddict, data.size)
  # ensure
  #   ddict.close
  # end
  # ```
  class DDict
    @handle : LibZstd::DDict

    # Returns `true` if this dictionary has been closed and its native handle freed.
    getter? closed : Bool = false

    # Creates a new digested decompression dictionary from raw `dict` bytes.
    #
    # Raises `Zstd::Error` if `libzstd` fails to allocate the dictionary.
    def initialize(dict : Bytes)
      handle = LibZstd.create_ddict(dict.to_unsafe.as(Void*), LibC::SizeT.new(dict.size))
      raise Error.new("Failed to create ZSTD_DDict") if handle.null?
      @handle = handle
    end

    # Returns the underlying `ZSTD_DDict` pointer.
    #
    # Raises `Zstd::Error` if the dictionary has already been closed.
    def to_unsafe : LibZstd::DDict
      raise Error.new("Zstd::DDict is closed") if @closed
      @handle
    end

    # Frees the underlying native `ZSTD_DDict` handle. Idempotent.
    def close : Nil
      return if @closed
      @closed = true
      LibZstd.free_ddict(@handle) unless @handle.null?
      @handle = Pointer(Void).null
    end

    # Releases the native `ZSTD_DDict` handle upon garbage collection if not
    # already closed.
    def finalize : Nil
      close
    end
  end

  @@cctx_mutex = Sync::Mutex.new
  @@cctx_pool = [] of LibZstd::CCtx
  @@dctx_mutex = Sync::Mutex.new
  @@dctx_pool = [] of LibZstd::DCtx

  extend self

  # Returns the worst-case compressed size in bytes for an input of `src_size` bytes.
  #
  # Raises `ArgumentError` if `src_size` is negative, or `Zstd::Error` if
  # `libzstd` reports an error.
  #
  # ```
  # dst = Bytes.new(Zstd.compress_bound(4096))
  # ```
  @[AlwaysInline]
  def compress_bound(src_size : Int32 | UInt64) : Int32
    raise ArgumentError.new("src_size must be non-negative, got #{src_size}") if src_size < 0
    bound = LibZstd.compress_bound(LibC::SizeT.new(src_size))
    if LibZstd.is_error(bound) != 0_u32
      raise Error.new("ZSTD_compressBound failed: #{error_name(bound)}")
    end
    bound.to_i32
  end

  # Inspects a Zstd frame header and returns its exact uncompressed byte length,
  # or `nil` if the frame has an unknown content size or invalid header.
  #
  # ```
  # compressed = Zstd.compress("hello world".to_slice)
  # Zstd.decompressed_size(compressed) # => 11_u64
  # ```
  @[AlwaysInline]
  def decompressed_size(input : Bytes) : UInt64?
    return nil if input.empty?
    size = LibZstd.get_frame_content_size(input.to_unsafe.as(Void*), LibC::SizeT.new(input.size))
    return nil if size == LibZstd::CONTENTSIZE_UNKNOWN || size == LibZstd::CONTENTSIZE_ERROR
    size
  end

  # Acquires a compression context from the pool (or allocates a new one).
  #
  # Callers must return it via `release_cctx`. Prefer `with_cctx` when the
  # context lifetime can be scoped to a block.
  def acquire_cctx : LibZstd::CCtx
    ctx = @@cctx_mutex.synchronize { @@cctx_pool.pop? }
    return ctx if ctx
    created = LibZstd.create_cctx
    raise Error.new("Failed to create ZSTD_CCtx") if created.null?
    created
  end

  # Returns a compression context to the pool, or frees it if the pool is at
  # `MAX_POOLED_CTX`.
  def release_cctx(cctx : LibZstd::CCtx) : Nil
    return if cctx.null?
    kept = @@cctx_mutex.synchronize do
      if @@cctx_pool.size < MAX_POOLED_CTX
        @@cctx_pool << cctx
        true
      else
        false
      end
    end
    LibZstd.free_cctx(cctx) unless kept
  end

  # Acquires a decompression context from the pool (or allocates a new one).
  #
  # Callers must return it via `release_dctx`. Prefer `with_dctx` when the
  # context lifetime can be scoped to a block.
  def acquire_dctx : LibZstd::DCtx
    ctx = @@dctx_mutex.synchronize { @@dctx_pool.pop? }
    return ctx if ctx
    created = LibZstd.create_dctx
    raise Error.new("Failed to create ZSTD_DCtx") if created.null?
    created
  end

  # Returns a decompression context to the pool, or frees it if the pool is at
  # `MAX_POOLED_CTX`.
  def release_dctx(dctx : LibZstd::DCtx) : Nil
    return if dctx.null?
    kept = @@dctx_mutex.synchronize do
      if @@dctx_pool.size < MAX_POOLED_CTX
        @@dctx_pool << dctx
        true
      else
        false
      end
    end
    LibZstd.free_dctx(dctx) unless kept
  end

  # Borrows a pooled compression context for the duration of the block and
  # guarantees its return via `release_cctx`.
  #
  # ```
  # dst = Bytes.new(Zstd.compress_bound(1024))
  # Zstd.with_cctx do |cctx|
  #   n = Zstd.compress_into_with_ctx(cctx, "payload".to_slice, dst, level: 1)
  #   dst[0, n]
  # end
  # ```
  def with_cctx(& : LibZstd::CCtx -> T) : T forall T
    cctx = acquire_cctx
    begin
      yield cctx
    ensure
      release_cctx(cctx)
    end
  end

  # Borrows a pooled decompression context for the duration of the block and
  # guarantees its return via `release_dctx`.
  #
  # ```
  # compressed = Zstd.compress("payload".to_slice)
  # out_buf = Bytes.new(7)
  # Zstd.with_dctx do |dctx|
  #   n = Zstd.decompress_into_with_ctx(dctx, compressed, out_buf)
  #   out_buf[0, n]
  # end
  # ```
  def with_dctx(& : LibZstd::DCtx -> T) : T forall T
    dctx = acquire_dctx
    begin
      yield dctx
    ensure
      release_dctx(dctx)
    end
  end

  # Compresses `input` into a newly allocated `Bytes` slice.
  #
  # NOTE: Allocates a buffer of `compress_bound(input.size)` bytes and returns
  # a zero-copy subslice `dst[0, written]` backed by that allocation. Call `.dup`
  # if retaining the result long-term and minimizing memory usage matters.
  #
  # ```
  # compressed = Zstd.compress("hello zstd!".to_slice, level: 3)
  # ```
  def compress(input : Bytes, level : Int32 = DEFAULT_LEVEL) : Bytes
    bound = compress_bound(input.size)
    dst = Bytes.new(bound)
    written = compress_into(input, dst, level)
    dst[0, written]
  end

  # Compresses `src` using an explicit compression context into a newly
  # allocated `Bytes` slice.
  #
  # NOTE: Returns a zero-copy subslice `dst[0, written]` backed by a
  # `compress_bound(src.size)`-sized allocation.
  #
  # ```
  # Zstd.with_cctx do |cctx|
  #   compressed = Zstd.compress_with_ctx(cctx, "hello zstd!".to_slice, level: 1)
  # end
  # ```
  def compress_with_ctx(ctx : LibZstd::CCtx, src : Bytes, level : Int32 = DEFAULT_LEVEL) : Bytes
    bound = compress_bound(src.size)
    dst = Bytes.new(bound)
    written = compress_into_with_ctx(ctx, src.to_unsafe, src.size, dst.to_unsafe, dst.size, level)
    dst[0, written]
  end

  # Compresses `src` directly into `dst` using an explicit compression context
  # without allocating. Returns the number of compressed bytes written.
  #
  # ```
  # data = "hello zstd!".to_slice
  # dst = Bytes.new(Zstd.compress_bound(data.size))
  # written = Zstd.with_cctx { |cctx| Zstd.compress_into_with_ctx(cctx, data, dst) }
  # ```
  def compress_into_with_ctx(
    ctx : LibZstd::CCtx,
    src : Bytes,
    dst : Bytes,
    level : Int32 = DEFAULT_LEVEL,
  ) : Int32
    compress_into_with_ctx(ctx, src.to_unsafe, src.size, dst.to_unsafe, dst.size, level)
  end

  # Compresses `src_len` bytes from `src` directly into `dst` (capacity `dst_cap`)
  # using an explicit compression context. Returns the number of compressed bytes written.
  def compress_into_with_ctx(
    ctx : LibZstd::CCtx,
    src : Pointer(UInt8),
    src_len : Int32,
    dst : Pointer(UInt8),
    dst_cap : Int32,
    level : Int32 = DEFAULT_LEVEL,
  ) : Int32
    raise Error.new("Null ZSTD_CCtx") if ctx.null?
    raise Error.new("Negative src_len: #{src_len}") if src_len < 0
    raise Error.new("Negative dst_cap: #{dst_cap}") if dst_cap < 0
    res = LibZstd.compress_cctx(
      ctx,
      dst.as(Void*),
      LibC::SizeT.new(dst_cap),
      src.as(Void*),
      LibC::SizeT.new(src_len),
      level,
    )
    check_error!(res, "Zstd compression failed")
    res.to_i32
  end

  # Compresses `input` using a raw dictionary `dict` into a newly allocated `Bytes` slice.
  #
  # NOTE: Returns a zero-copy subslice `dst[0, written]` backed by a
  # `compress_bound(input.size)`-sized allocation.
  #
  # ```
  # dict = ("common prefix " * 50).to_slice
  # compressed = Zstd.compress_using_dict("common prefix item".to_slice, dict)
  # ```
  def compress_using_dict(input : Bytes, dict : Bytes, level : Int32 = DEFAULT_LEVEL) : Bytes
    bound = compress_bound(input.size)
    dst = Bytes.new(bound)
    with_cctx do |cctx|
      res = LibZstd.compress_using_dict(
        cctx,
        dst.to_unsafe.as(Void*),
        LibC::SizeT.new(dst.size),
        input.to_unsafe.as(Void*),
        LibC::SizeT.new(input.size),
        dict.to_unsafe.as(Void*),
        LibC::SizeT.new(dict.size),
        level,
      )
      check_error!(res, "Zstd dictionary compression failed")
      dst[0, res.to_i32]
    end
  end

  # Compresses `input` directly into `dst` without allocating a result buffer.
  # Returns the number of compressed bytes written.
  #
  # ```
  # data = "hello zstd!".to_slice
  # dst = Bytes.new(Zstd.compress_bound(data.size))
  # written = Zstd.compress_into(data, dst, level: 1)
  # compressed = dst[0, written]
  # ```
  def compress_into(input : Bytes, dst : Bytes, level : Int32 = DEFAULT_LEVEL) : Int32
    compress_into(input.to_unsafe, input.size, dst.to_unsafe, dst.size, level)
  end

  # Compresses `src_len` bytes from `src` directly into `dst` (capacity `dst_cap`).
  # Returns the number of compressed bytes written.
  def compress_into(
    src : Pointer(UInt8),
    src_len : Int32,
    dst : Pointer(UInt8),
    dst_cap : Int32,
    level : Int32 = DEFAULT_LEVEL,
  ) : Int32
    raise Error.new("Negative src_len: #{src_len}") if src_len < 0
    raise Error.new("Negative dst_cap: #{dst_cap}") if dst_cap < 0
    with_cctx do |cctx|
      compress_into_with_ctx(cctx, src, src_len, dst, dst_cap, level)
    end
  end

  # Decompresses a Zstd frame into a newly allocated `Bytes` slice.
  #
  # When `expected_size` is `nil`, reads the frame content size header (falling
  # back to streaming decompression for frames without a declared content size).
  # Pass `expected_size` when the uncompressed length is already known to skip
  # header inspection and size the output buffer directly.
  #
  # ```
  # compressed = Zstd.compress("hello zstd!".to_slice)
  # restored = Zstd.decompress(compressed)
  # restored_known = Zstd.decompress(compressed, expected_size: 11)
  # ```
  def decompress(input : Bytes, expected_size : Int32? = nil) : Bytes
    if exp = expected_size
      raise Error.new("Negative expected_size: #{exp}") if exp < 0
      return Bytes.empty if exp == 0 && input.empty?
      dst = Bytes.new(exp)
      written = decompress_into(input, dst)
      return dst[0, written]
    end

    return Bytes.empty if input.empty?
    content_size = LibZstd.get_frame_content_size(input.to_unsafe.as(Void*), LibC::SizeT.new(input.size))
    if content_size == LibZstd::CONTENTSIZE_ERROR
      raise Error.new("Zstd decompression failed: invalid frame header")
    elsif content_size == LibZstd::CONTENTSIZE_UNKNOWN
      return with_dctx { |dctx| decompress_stream_unknown_size(dctx, input) }
    elsif content_size > Int32::MAX.to_u64
      raise Error.new("Zstd decompressed size exceeds Int32::MAX: #{content_size}")
    end

    ulen = content_size.to_i32
    dst = Bytes.new(ulen)
    written = decompress_into(input, dst)
    dst[0, written]
  end

  # Decompresses a Zstd frame using an explicit decompression context into a
  # newly allocated `Bytes` slice.
  #
  # When `expected_size` is `nil`, reads the frame content size header (falling
  # back to streaming decompression for frames without a declared content size).
  #
  # ```
  # compressed = Zstd.compress("hello zstd!".to_slice)
  # restored = Zstd.with_dctx { |dctx| Zstd.decompress_with_ctx(dctx, compressed) }
  # ```
  def decompress_with_ctx(ctx : LibZstd::DCtx, src : Bytes, expected_size : Int32? = nil) : Bytes
    raise Error.new("Null ZSTD_DCtx") if ctx.null?
    if exp = expected_size
      raise Error.new("Negative expected_size: #{exp}") if exp < 0
      return Bytes.empty if exp == 0 && src.empty?
      dst = Bytes.new(exp)
      written = decompress_into_with_ctx(ctx, src.to_unsafe, src.size, dst.to_unsafe, dst.size)
      return dst[0, written]
    end

    return Bytes.empty if src.empty?
    content_size = LibZstd.get_frame_content_size(src.to_unsafe.as(Void*), LibC::SizeT.new(src.size))
    if content_size == LibZstd::CONTENTSIZE_ERROR
      raise Error.new("Zstd decompression failed: invalid frame header")
    elsif content_size == LibZstd::CONTENTSIZE_UNKNOWN
      return decompress_stream_unknown_size(ctx, src)
    elsif content_size > Int32::MAX.to_u64
      raise Error.new("Zstd decompressed size exceeds Int32::MAX: #{content_size}")
    end

    ulen = content_size.to_i32
    dst = Bytes.new(ulen)
    written = decompress_into_with_ctx(ctx, src.to_unsafe, src.size, dst.to_unsafe, dst.size)
    dst[0, written]
  end

  # Decompresses `src` directly into `dst` using an explicit decompression
  # context without allocating. Returns the exact number of uncompressed bytes written.
  #
  # ```
  # compressed = Zstd.compress("hello zstd!".to_slice)
  # out_buf = Bytes.new(11)
  # written = Zstd.with_dctx { |dctx| Zstd.decompress_into_with_ctx(dctx, compressed, out_buf) }
  # ```
  def decompress_into_with_ctx(ctx : LibZstd::DCtx, src : Bytes, dst : Bytes) : Int32
    decompress_into_with_ctx(ctx, src.to_unsafe, src.size, dst.to_unsafe, dst.size)
  end

  # Decompresses `src_len` bytes from `src` directly into `dst` (capacity `dst_cap`)
  # using an explicit decompression context. Returns the exact number of uncompressed bytes written.
  def decompress_into_with_ctx(
    ctx : LibZstd::DCtx,
    src : Pointer(UInt8),
    src_len : Int32,
    dst : Pointer(UInt8),
    dst_cap : Int32,
  ) : Int32
    raise Error.new("Null ZSTD_DCtx") if ctx.null?
    raise Error.new("Negative src_len: #{src_len}") if src_len < 0
    raise Error.new("Negative dst_cap: #{dst_cap}") if dst_cap < 0
    return 0 if src_len == 0 && dst_cap == 0
    res = LibZstd.decompress_dctx(
      ctx,
      dst.as(Void*),
      LibC::SizeT.new(dst_cap),
      src.as(Void*),
      LibC::SizeT.new(src_len),
    )
    check_error!(res, "Zstd decompression failed")
    res.to_i32
  end

  # Decompresses `input` directly into `dst` without allocating.
  # Returns the exact number of uncompressed bytes written.
  #
  # ```
  # compressed = Zstd.compress("hello zstd!".to_slice)
  # out_buf = Bytes.new(11)
  # written = Zstd.decompress_into(compressed, out_buf)
  # ```
  def decompress_into(input : Bytes, dst : Bytes) : Int32
    decompress_into(input.to_unsafe, input.size, dst.to_unsafe, dst.size)
  end

  # Decompresses `src_len` bytes from `src` directly into `dst` (capacity `dst_cap`).
  # Returns the exact number of uncompressed bytes written.
  def decompress_into(
    src : Pointer(UInt8),
    src_len : Int32,
    dst : Pointer(UInt8),
    dst_cap : Int32,
  ) : Int32
    raise Error.new("Negative src_len: #{src_len}") if src_len < 0
    raise Error.new("Negative dst_cap: #{dst_cap}") if dst_cap < 0
    return 0 if src_len == 0 && dst_cap == 0
    with_dctx do |dctx|
      decompress_into_with_ctx(dctx, src, src_len, dst, dst_cap)
    end
  end

  # Decompresses `input` using a pre-digested `DDict` into a newly allocated `Bytes` slice.
  #
  # ```
  # dict = ("common prefix " * 50).to_slice
  # ddict = Zstd::DDict.new(dict)
  # begin
  #   data = "common prefix value".to_slice
  #   comp = Zstd.compress_using_dict(data, dict)
  #   restored = Zstd.decompress_using_ddict(comp, ddict, data.size)
  # ensure
  #   ddict.close
  # end
  # ```
  def decompress_using_ddict(input : Bytes, ddict : DDict, expected_size : Int32) : Bytes
    raise Error.new("Negative expected_size: #{expected_size}") if expected_size < 0
    return Bytes.empty if expected_size == 0 && input.empty?
    dst = Bytes.new(expected_size)
    written = decompress_using_ddict_into(input, ddict, dst.to_unsafe, dst.size)
    dst[0, written]
  end

  # Decompresses `input` using a pre-digested `DDict` directly into `dst`.
  # Returns the exact number of uncompressed bytes written.
  #
  # ```
  # out_buf = Bytes.new(expected_size)
  # written = Zstd.decompress_using_ddict_into(compressed, ddict, out_buf)
  # ```
  def decompress_using_ddict_into(input : Bytes, ddict : DDict, dst : Bytes) : Int32
    decompress_using_ddict_into(input, ddict, dst.to_unsafe, dst.size)
  end

  # Decompresses `input` using a pre-digested `DDict` directly into `dst` (capacity `dst_cap`).
  # Returns the exact number of uncompressed bytes written.
  def decompress_using_ddict_into(
    input : Bytes,
    ddict : DDict,
    dst : Pointer(UInt8),
    dst_cap : Int32,
  ) : Int32
    with_dctx do |dctx|
      decompress_using_ddict_into_with_ctx(dctx, input, ddict, dst, dst_cap)
    end
  end

  # Decompresses `input` using an explicit decompression context and
  # pre-digested `DDict` directly into `dst`. Returns the exact number of
  # uncompressed bytes written.
  #
  # ```
  # out_buf = Bytes.new(expected_size)
  # written = Zstd.with_dctx do |dctx|
  #   Zstd.decompress_using_ddict_into_with_ctx(dctx, compressed, ddict, out_buf)
  # end
  # ```
  def decompress_using_ddict_into_with_ctx(
    ctx : LibZstd::DCtx,
    input : Bytes,
    ddict : DDict,
    dst : Bytes,
  ) : Int32
    decompress_using_ddict_into_with_ctx(ctx, input, ddict, dst.to_unsafe, dst.size)
  end

  # Decompresses `input` using an explicit decompression context and
  # pre-digested `DDict` directly into `dst` (capacity `dst_cap`).
  # Returns the exact number of uncompressed bytes written.
  def decompress_using_ddict_into_with_ctx(
    ctx : LibZstd::DCtx,
    input : Bytes,
    ddict : DDict,
    dst : Pointer(UInt8),
    dst_cap : Int32,
  ) : Int32
    raise Error.new("Null ZSTD_DCtx") if ctx.null?
    raise Error.new("Negative dst_cap: #{dst_cap}") if dst_cap < 0
    dd_handle = ddict.to_unsafe
    return 0 if input.empty? && dst_cap == 0
    res = LibZstd.decompress_using_ddict(
      ctx,
      dst.as(Void*),
      LibC::SizeT.new(dst_cap),
      input.to_unsafe.as(Void*),
      LibC::SizeT.new(input.size),
      dd_handle,
    )
    check_error!(res, "Zstd dictionary decompression failed")
    res.to_i32
  end

  private def decompress_stream_unknown_size(dctx : LibZstd::DCtx, input : Bytes) : Bytes
    in_buf = LibZstd::InBuffer.new(
      src: input.to_unsafe.as(Void*),
      size: LibC::SizeT.new(input.size),
      pos: LibC::SizeT.new(0),
    )
    chunk = Bytes.new(Math.max(16_384, input.size * 2))
    io = IO::Memory.new(chunk.size)
    last_ret = LibC::SizeT.new(1)
    while in_buf.pos < in_buf.size
      out_buf = LibZstd::OutBuffer.new(
        dst: chunk.to_unsafe.as(Void*),
        size: LibC::SizeT.new(chunk.size),
        pos: LibC::SizeT.new(0),
      )
      ret = LibZstd.decompress_stream(dctx, pointerof(out_buf), pointerof(in_buf))
      check_error!(ret, "Zstd streaming decompression failed")
      io.write(chunk[0, out_buf.pos.to_i32]) if out_buf.pos > 0
      last_ret = ret
    end
    if last_ret != 0
      raise Error.new("Truncated Zstd frame (expected #{last_ret} more bytes)")
    end
    io.to_slice
  end

  @[AlwaysInline]
  private def error_name(code : LibC::SizeT) : String
    String.new(LibZstd.get_error_name(code))
  end

  @[AlwaysInline]
  private def check_error!(code : LibC::SizeT, prefix : String) : Nil
    if LibZstd.is_error(code) != 0_u32
      raise Error.new("#{prefix}: #{error_name(code)}")
    end
  end
end
