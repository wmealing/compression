import compression/codec.{type Codec, Zlib, Zstd}
import compression/columnar.{type Options, type SortKey, Options}
import compression/person.{type Person}
import compression/size
import gleam/bit_array
import gleam/bool
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/string

/// Uncompressed CSV size to aim for when no size is given.
const default_target = 1_000_000

/// Largest sample actually generated in memory; bigger targets are projected
/// from the ratios measured on a sample this size.
const sample_limit = 100_000_000

/// Everything that decides how the columnar output is laid out.
type Config {
  Config(options: Options, sort: SortKey, codec: Codec)
}

/// One idea to try on top of the best configuration found so far.
type Step {
  Step(label: String, apply: fn(Config) -> Config)
}

type ColumnSize {
  ColumnSize(name: String, encoded: Int, compressed: Int)
}

/// Usage: `gleam run -- [size]`, e.g. `500MB` or `3TB`. Defaults to 1 MB.
pub fn main() -> Nil {
  let target = case args() {
    [input, ..] -> {
      let assert Ok(target) = size.parse(input)
      target
    }
    [] -> default_target
  }
  let projecting = target > sample_limit

  let people = person.generate_csv_bytes(int.min(target, sample_limit))
  let people_count = list.length(people)
  let csv = bit_array.from_string(person.to_csv(people))
  let original = bit_array.byte_size(csv)

  // Scale measured sample sizes up to the target when projecting.
  let total = case projecting {
    True -> target
    False -> original
  }
  let scale = fn(bytes) { bytes * total / original }

  case projecting {
    True ->
      io.println(
        "Measured on a "
        <> size.format(original)
        <> " sample ("
        <> int.to_string(people_count)
        <> " people), projected to "
        <> size.format(target)
        <> " (~"
        <> int.to_string(scale(people_count))
        <> " people)\n",
      )
    False ->
      io.println(
        "Compressing "
        <> size.format(original)
        <> " of CSV ("
        <> int.to_string(people_count)
        <> " people)\n",
      )
  }

  print_header("row format")
  print_row(total, "CSV (original)", total, "")
  print_row(total, "CSV + zlib", scale(compressed_size(Zlib, csv)), "")
  print_row(total, "CSV + zstd -3", scale(compressed_size(Zstd(3), csv)), "")
  print_row(total, "CSV + zstd -19", scale(compressed_size(Zstd(19), csv)), "")

  // Try each idea on top of the best so far, keeping it only if it helps.
  io.println("")
  print_header("columnar, step by step")
  let start = Config(columnar.baseline, columnar.BySuburbSignin, Zstd(3))
  let start_sizes = measure(people, start)
  print_row(total, "baseline (previous best)", scale(sum(start_sizes)), "")

  let #(best, best_sizes) = climb(people, start, start_sizes, 1, scale, total)

  let lossy =
    Config(..best, options: Options(..best.options, signin_precision: 60))
  print_row(
    total,
    "minute precision sign-ins",
    scale(sum(measure(people, lossy))),
    "lossy",
  )

  io.println(
    "\nBest lossless: sorted by "
    <> columnar.sort_key_name(best.sort)
    <> ", "
    <> codec.name(best.codec)
    <> "\n",
  )
  print_columns(best_sizes, scale)
}

/// Greedy hill climb: try every step on top of the best so far, keeping it
/// only if it helps. Whether a step helps can depend on later ones (sort
/// order especially), so repeat passes until one changes nothing.
fn climb(
  people: List(Person),
  best: Config,
  best_sizes: List(ColumnSize),
  pass: Int,
  scale: fn(Int) -> Int,
  total: Int,
) -> #(Config, List(ColumnSize)) {
  let #(next, next_sizes) =
    list.fold(tuning_steps(), #(best, best_sizes), fn(state, step) {
      let #(current, current_sizes) = state
      let candidate = step.apply(current)
      // Already part of the current configuration.
      use <- bool.guard(candidate == current, state)
      let label = "pass " <> int.to_string(pass) <> ": " <> step.label
      let sizes = measure(people, candidate)
      case sum(sizes) < sum(current_sizes) {
        True -> {
          print_row(total, label, scale(sum(sizes)), "kept")
          #(candidate, sizes)
        }
        False -> {
          print_row(total, label, scale(sum(sizes)), "dropped")
          state
        }
      }
    })

  case next == best {
    True -> #(best, best_sizes)
    False -> climb(people, next, next_sizes, pass + 1, scale, total)
  }
}

fn tuning_steps() -> List(Step) {
  let option = fn(label, update: fn(Options) -> Options) {
    Step(label, fn(config: Config) {
      Config(..config, options: update(config.options))
    })
  }
  let sort = fn(key) {
    Step("sort by " <> columnar.sort_key_name(key), fn(config: Config) {
      Config(..config, sort: key)
    })
  }

  [
    option("split ObjectId", fn(o) { Options(..o, split_object_id: True) }),
    option("suburb+postcode dictionary", fn(o) {
      Options(..o, location_dictionary: True)
    }),
    option("bit-packed dictionary indices", fn(o) {
      Options(..o, bit_pack: True)
    }),
    option("double-delta sign-ins", fn(o) {
      Options(..o, timestamps: columnar.DoubleDelta)
    }),
    Step("zstd -19", fn(config) { Config(..config, codec: Zstd(19)) }),
    sort(columnar.BySuburbId),
    sort(columnar.BySuburbName),
    sort(columnar.ByInsertion),
  ]
}

/// Encode, prove the layout decodes back to the same people, then compress
/// each column on its own like a Parquet column chunk.
fn measure(people: List(Person), config: Config) -> List(ColumnSize) {
  let rows = columnar.sort(people, config.sort)
  let columns = columnar.encode(rows, config.options)
  let assert Ok(decoded) = columnar.decode(columns, config.options)
  let assert True = decoded == columnar.truncate(rows, config.options)

  list.map(columns, fn(column) {
    ColumnSize(
      name: column.name,
      encoded: bit_array.byte_size(column.data),
      compressed: compressed_size(config.codec, column.data),
    )
  })
}

fn sum(sizes: List(ColumnSize)) -> Int {
  list.fold(sizes, 0, fn(total, size) { total + size.compressed })
}

@external(erlang, "compression_ffi", "args")
fn args() -> List(String)

fn compressed_size(codec: Codec, data: BitArray) -> Int {
  bit_array.byte_size(codec.compress(codec, data))
}

fn print_header(title: String) -> Nil {
  io.println(
    string.pad_end(title, 40, " ")
    <> string.pad_start("size", 12, " ")
    <> string.pad_start("ratio", 9, " "),
  )
}

fn print_row(original: Int, label: String, bytes: Int, note: String) -> Nil {
  io.println(
    string.pad_end(label, 40, " ")
    <> string.pad_start(size.format(bytes), 12, " ")
    <> string.pad_start(ratio(original, bytes), 9, " ")
    <> "  "
    <> note,
  )
}

fn print_columns(sizes: List(ColumnSize), scale: fn(Int) -> Int) -> Nil {
  io.println(
    string.pad_end("column", 18, " ")
    <> string.pad_start("encoded", 12, " ")
    <> string.pad_start("compressed", 12, " "),
  )
  list.each(sizes, fn(column) {
    io.println(
      string.pad_end(column.name, 18, " ")
      <> string.pad_start(size.format(scale(column.encoded)), 12, " ")
      <> string.pad_start(size.format(scale(column.compressed)), 12, " "),
    )
  })
}

fn ratio(original: Int, size: Int) -> String {
  let value = int.to_float(original) /. int.to_float(size)
  float.to_string(float.to_precision(value, 2)) <> "x"
}
