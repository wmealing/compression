//// General purpose block compressors, applied to whole rows or single columns.

import gleam/int

pub type Codec {
  Zlib
  /// zstd at a compression level from 1 (fast) to 22 (smallest).
  Zstd(level: Int)
}

pub fn compress(codec: Codec, data: BitArray) -> BitArray {
  case codec {
    Zlib -> zlib_compress(data)
    Zstd(level) -> zstd_compress(data, level)
  }
}

pub fn name(codec: Codec) -> String {
  case codec {
    Zlib -> "zlib"
    Zstd(level) -> "zstd -" <> int.to_string(level)
  }
}

@external(erlang, "compression_ffi", "zlib_compress")
fn zlib_compress(data: BitArray) -> BitArray

@external(erlang, "compression_ffi", "zstd_compress")
fn zstd_compress(data: BitArray, level: Int) -> BitArray
