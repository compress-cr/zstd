require "./spec_helper"

private def lcg_bytes(size : Int32, seed : UInt64 = 0x5555_AAAA_1111_9999_u64) : Bytes
  state = seed
  Bytes.new(size) do
    state = state &* 6364136223846793005_u64 &+ 1442695040888963407_u64
    ((state >> 33) & 0xFF_u64).to_u8
  end
end

describe Zstd do
  describe ".compress_bound and .decompressed_size" do
    it "returns positive bounds for Int32 and UInt64 inputs" do
      Zstd.compress_bound(0).should be > 0
      Zstd.compress_bound(1024).should be >= 1024
      Zstd.compress_bound(65_536_u64).should be >= 65_536
      expect_raises(ArgumentError) { Zstd.compress_bound(-1) }
    end

    it "extracts exact frame content size and returns nil on empty/invalid frames" do
      data = ("zstd frame header content size test " * 100).to_slice
      compressed = Zstd.compress(data)
      Zstd.decompressed_size(compressed).should eq(data.size.to_u64)

      Zstd.decompressed_size(Bytes.empty).should be_nil
      Zstd.decompressed_size(Bytes[0x00_u8, 0x01_u8, 0x02_u8, 0x03_u8]).should be_nil
    end
  end

  describe "round-trip compression and decompression" do
    it "handles empty, tiny, incompressible, repetitive, and 1MB+ payloads" do
      payloads = [
        Bytes.empty,
        Bytes[0x7F_u8],
        "hello zstd!".to_slice,
        lcg_bytes(65_536),
        Bytes.new(100_000, 0x42_u8),
        ("{\"ts\":1711234567,\"msg\":\"event-payload\"}\n" * 30_000).to_slice,
      ]

      payloads.each do |data|
        compressed = Zstd.compress(data)
        Zstd.decompressed_size(compressed).should eq(data.size.to_u64)
        Zstd.decompress(compressed).should eq(data)
        Zstd.decompress(compressed, expected_size: data.size).should eq(data)
      end
    end

    it "supports configurable compression levels" do
      data = ("The quick brown fox jumps over the lazy dog. " * 2_000).to_slice
      c1 = Zstd.compress(data, level: 1)
      c3 = Zstd.compress(data, level: 3)
      c9 = Zstd.compress(data, level: 9)

      c9.size.should be <= c1.size
      [c1, c3, c9].each do |c|
        Zstd.decompress(c).should eq(data)
      end
    end

    it "supports zero-alloc slice and raw-pointer compress_into / decompress_into" do
      data = ("pointer-overload-zstd-payload-0123456789 " * 500).to_slice
      comp_buf = Bytes.new(Zstd.compress_bound(data.size))
      out_buf = Bytes.new(data.size)

      clen = Zstd.compress_into(data, comp_buf, level: 1)
      dlen = Zstd.decompress_into(comp_buf[0, clen], out_buf)
      dlen.should eq(data.size)
      out_buf[0, dlen].should eq(data)

      clen2 = Zstd.compress_into(data.to_unsafe, data.size, comp_buf.to_unsafe, comp_buf.size, level: 3)
      dlen2 = Zstd.decompress_into(comp_buf.to_unsafe, clen2, out_buf.to_unsafe, out_buf.size)
      dlen2.should eq(data.size)
      out_buf[0, dlen2].should eq(data)
    end
  end

  describe "DDict dictionary decompression" do
    it "compresses with a raw dictionary and decompresses via Zstd::DDict" do
      dict = (
        %({"service":"checkout","region":"us-east-1","status":"ok","currency":"USD","version":"v2"}) * 32
      ).to_slice
      sample = %({"service":"checkout","region":"us-east-1","status":"ok","order_id":987654321,"currency":"USD","version":"v2"}).to_slice

      compressed_with_dict = Zstd.compress_using_dict(sample, dict, level: 3)
      compressed_no_dict = Zstd.compress(sample, level: 3)
      compressed_with_dict.size.should be < compressed_no_dict.size

      ddict = Zstd::DDict.new(dict)
      begin
        restored = Zstd.decompress_using_ddict(compressed_with_dict, ddict, sample.size)
        restored.should eq(sample)

        out_buf = Bytes.new(sample.size)
        written = Zstd.decompress_using_ddict_into(compressed_with_dict, ddict, out_buf.to_unsafe, out_buf.size)
        written.should eq(sample.size)
        out_buf[0, written].should eq(sample)
      ensure
        ddict.close
      end

      ddict.closed?.should be_true
      ddict.close # idempotent
      expect_raises(Zstd::Error, /closed/i) do
        Zstd.decompress_using_ddict(compressed_with_dict, ddict, sample.size)
      end
    end
  end

  describe "context pooling & error handling" do
    it "exposes with_cctx and with_dctx yielding non-null contexts" do
      Zstd.with_cctx { |cctx| cctx.null?.should be_false }
      Zstd.with_dctx { |dctx| dctx.null?.should be_false }
    end

    it "supports explicit acquire/release and *_with_ctx APIs (slice & raw pointer)" do
      data = ("explicit-zstd-context-reuse-payload-0123456789 " * 400).to_slice
      dict = ("explicit-zstd-context-reuse-payload-0123456789 " * 32).to_slice
      ddict = Zstd::DDict.new(dict)
      cctx = Zstd.acquire_cctx
      dctx = Zstd.acquire_dctx

      begin
        # Allocating compress_with_ctx / decompress_with_ctx (with & without expected_size)
        compressed = Zstd.compress_with_ctx(cctx, data, level: 1)
        Zstd.decompress_with_ctx(dctx, compressed, data.size).should eq(data)
        Zstd.decompress_with_ctx(dctx, compressed).should eq(data)

        # Empty payload handling
        empty_comp = Zstd.compress_with_ctx(cctx, Bytes.empty)
        Zstd.decompress_with_ctx(dctx, empty_comp, 0).should eq(Bytes.empty)
        Zstd.decompress_with_ctx(dctx, Bytes.empty, 0).should eq(Bytes.empty)
        Zstd.decompress_with_ctx(dctx, Bytes.empty).should eq(Bytes.empty)

        # Zero-alloc Bytes overloads
        comp_buf = Bytes.new(Zstd.compress_bound(data.size))
        out_buf = Bytes.new(data.size)
        clen = Zstd.compress_into_with_ctx(cctx, data, comp_buf, level: 3)
        dlen = Zstd.decompress_into_with_ctx(dctx, comp_buf[0, clen], out_buf)
        dlen.should eq(data.size)
        out_buf[0, dlen].should eq(data)

        # Zero-alloc raw-pointer overloads
        clen2 = Zstd.compress_into_with_ctx(cctx, data.to_unsafe, data.size, comp_buf.to_unsafe, comp_buf.size, level: 1)
        dlen2 = Zstd.decompress_into_with_ctx(dctx, comp_buf.to_unsafe, clen2, out_buf.to_unsafe, out_buf.size)
        dlen2.should eq(data.size)
        out_buf[0, dlen2].should eq(data)

        # DDict with explicit dctx
        dcomp = Zstd.compress_using_dict(data, dict, level: 1)
        dd_len = Zstd.decompress_using_ddict_into_with_ctx(dctx, dcomp, ddict, out_buf)
        dd_len.should eq(data.size)
        out_buf[0, dd_len].should eq(data)

        dd_len2 = Zstd.decompress_using_ddict_into_with_ctx(dctx, dcomp, ddict, out_buf.to_unsafe, out_buf.size)
        dd_len2.should eq(data.size)
        out_buf[0, dd_len2].should eq(data)

        # Null context checks
        null_ctx = Pointer(Void).null
        expect_raises(Zstd::Error, /Null ZSTD_CCtx/) { Zstd.compress_with_ctx(null_ctx, data) }
        expect_raises(Zstd::Error, /Null ZSTD_CCtx/) { Zstd.compress_into_with_ctx(null_ctx, data, comp_buf) }
        expect_raises(Zstd::Error, /Null ZSTD_DCtx/) { Zstd.decompress_with_ctx(null_ctx, compressed, data.size) }
        expect_raises(Zstd::Error, /Null ZSTD_DCtx/) { Zstd.decompress_into_with_ctx(null_ctx, compressed, out_buf) }
        expect_raises(Zstd::Error, /Null ZSTD_DCtx/) { Zstd.decompress_using_ddict_into_with_ctx(null_ctx, dcomp, ddict, out_buf) }
      ensure
        Zstd.release_cctx(cctx)
        Zstd.release_dctx(dctx)
        ddict.close
      end
    end

    it "raises Zstd::Error on corrupt frames and undersized destination buffers" do
      data = ("zstd error check payload " * 200).to_slice
      compressed = Zstd.compress(data)

      expect_raises(Zstd::Error) { Zstd.decompress(Bytes[0xDE_u8, 0xAD_u8, 0xBE_u8, 0xEF_u8]) }
      expect_raises(Zstd::Error) { Zstd.decompress(compressed[0, compressed.size // 2]) }
      expect_raises(Zstd::Error) { Zstd.compress_into(data, Bytes.new(4)) }
      expect_raises(Zstd::Error) { Zstd.decompress_into(compressed, Bytes.new(8)) }
    end
  end

  describe "concurrency" do
    it "is thread/fiber-safe under parallel compression, decompression, and shared DDict" do
      dict = ("shared-zstd-dictionary-token-abcdef0123456789 " * 64).to_slice
      ddict = Zstd::DDict.new(dict)
      fibers = 12
      ch = Channel(Bool).new(fibers)

      begin
        fibers.times do |idx|
          spawn do
            payload = ("shared-zstd-dictionary-token-abcdef0123456789 fiber=#{idx}\n" * 200).to_slice
            comp_buf = Bytes.new(Zstd.compress_bound(payload.size))
            out_buf = Bytes.new(payload.size)
            ok = true
            15.times do
              clen = Zstd.compress_into(payload, comp_buf, level: 1)
              dlen = Zstd.decompress_into(comp_buf[0, clen], out_buf)
              if dlen != payload.size || out_buf[0, dlen] != payload
                ok = false
                break
              end
              dcomp = Zstd.compress_using_dict(payload, dict, level: 1)
              if Zstd.decompress_using_ddict(dcomp, ddict, payload.size) != payload
                ok = false
                break
              end
            end
            ch.send(ok)
          end
        end
        fibers.times { ch.receive.should be_true }
      ensure
        ddict.close
      end
    end
  end
end
