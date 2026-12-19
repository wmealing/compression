//// A small Parquet / ClickHouse style columnar layout.
////
//// Each field of `Person` is stored as its own column, with an encoding
//// picked for the shape of that data. `Options` switches individual
//// techniques on so their effect can be measured one at a time.
////
//// Every column starts with a varint row count so it decodes on its own.

import birl
import compression/person.{type Person, Person}
import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string

pub type Column {
  Column(name: String, data: BitArray)
}

pub type TimestampEncoding {
  /// Difference from the previous row.
  Delta
  /// Difference of differences, like ClickHouse's `DoubleDelta` codec. Pays
  /// off when rows arrive at a steady rate.
  DoubleDelta
}

pub type Options {
  Options(
    /// Store an ObjectId as separate time, machine and counter columns
    /// instead of 12 opaque bytes.
    split_object_id: Bool,
    /// Store suburb and postcode as one dictionary of pairs, so a postcode
    /// that always goes with its suburb costs nothing per row.
    location_dictionary: Bool,
    /// Pack dictionary indices at their exact bit width instead of varints.
    bit_pack: Bool,
    timestamps: TimestampEncoding,
    /// Seconds per stored sign in tick. Anything above 1 is lossy.
    signin_precision: Int,
  )
}

/// The layout from before any of the tuning steps.
pub const baseline = Options(
  split_object_id: False,
  location_dictionary: False,
  bit_pack: False,
  timestamps: Delta,
  signin_precision: 1,
)

pub type SortKey {
  /// ClickHouse `ORDER BY (suburb, last_signin)`.
  BySuburbSignin
  /// ClickHouse `ORDER BY (suburb, id)`, ids increase with sign up time.
  BySuburbId
  /// ClickHouse `ORDER BY (suburb, name)`.
  BySuburbName
  /// Leave rows in insertion (id) order.
  ByInsertion
}

pub fn sort_key_name(key: SortKey) -> String {
  case key {
    BySuburbSignin -> "(suburb, last_signin)"
    BySuburbId -> "(suburb, id)"
    BySuburbName -> "(suburb, name)"
    ByInsertion -> "insertion order"
  }
}

pub fn sort(people: List(Person), key: SortKey) -> List(Person) {
  case key {
    ByInsertion -> people
    BySuburbSignin ->
      list.sort(people, fn(a, b) {
        string.compare(a.suburb, b.suburb)
        |> order.break_tie(birl.compare(a.last_signin, b.last_signin))
      })
    BySuburbId ->
      list.sort(people, fn(a, b) {
        string.compare(a.suburb, b.suburb)
        |> order.break_tie(string.compare(a.id, b.id))
      })
    BySuburbName ->
      list.sort(people, fn(a, b) {
        string.compare(a.suburb, b.suburb)
        |> order.lazy_break_tie(fn() { string.compare(a.name, b.name) })
        |> order.lazy_break_tie(fn() { string.compare(a.id, b.id) })
      })
  }
}

/// What `decode` gives back: sign in times rounded down to the precision.
pub fn truncate(people: List(Person), options: Options) -> List(Person) {
  case options.signin_precision {
    1 -> people
    precision ->
      list.map(people, fn(p) {
        let unix = birl.to_unix(p.last_signin)
        Person(..p, last_signin: birl.from_unix(unix - unix % precision))
      })
  }
}

pub fn encode(people: List(Person), options: Options) -> List(Column) {
  let id_columns = case options.split_object_id {
    False -> [
      Column("id", encode_plain(list.map(people, fn(p) { encode_id(p.id) }))),
    ]
    True -> {
      let parts = list.map(people, fn(p) { split_object_id(p.id) })
      [
        Column("id.time", encode_ints(list.map(parts, fn(p) { p.0 }), Delta)),
        Column(
          "id.machine",
          encode_dictionary(
            list.map(parts, fn(p) { p.1 }),
            fn(machine) { machine },
            options.bit_pack,
          ),
        ),
        Column("id.counter", encode_ints(list.map(parts, fn(p) { p.2 }), Delta)),
      ]
    }
  }

  let location_columns = case options.location_dictionary {
    False -> [
      Column(
        "suburb",
        encode_dictionary(
          list.map(people, fn(p) { p.suburb }),
          encode_string,
          options.bit_pack,
        ),
      ),
      Column(
        "postcode",
        encode_ints(list.map(people, fn(p) { p.postcode }), Delta),
      ),
    ]
    True -> [
      Column(
        "suburb+postcode",
        encode_dictionary(
          list.map(people, fn(p) { #(p.suburb, p.postcode) }),
          fn(location) {
            bit_array.append(
              encode_string(location.0),
              encode_varint(location.1),
            )
          },
          options.bit_pack,
        ),
      ),
    ]
  }

  list.flatten([
    id_columns,
    [
      Column(
        "name",
        encode_dictionary(
          list.map(people, fn(p) { p.name }),
          encode_string,
          options.bit_pack,
        ),
      ),
      Column(
        "username",
        encode_plain(list.map(people, fn(p) { encode_string(p.username) })),
      ),
      Column(
        "last_signin",
        encode_ints(
          list.map(people, fn(p) {
            birl.to_unix(p.last_signin) / options.signin_precision
          }),
          options.timestamps,
        ),
      ),
    ],
    location_columns,
  ])
}

pub fn decode(
  columns: List(Column),
  options: Options,
) -> Result(List(Person), Nil) {
  let bit_pack = options.bit_pack

  use ids <- result.try(case options.split_object_id {
    False -> decode_column(columns, "id", decode_plain(_, decode_id))
    True -> {
      use times <- result.try(
        decode_column(columns, "id.time", decode_ints(_, Delta)),
      )
      use machines <- result.try(
        decode_column(columns, "id.machine", decode_dictionary(
          _,
          decode_machine,
          bit_pack,
        )),
      )
      use counters <- result.try(
        decode_column(columns, "id.counter", decode_ints(_, Delta)),
      )
      join_object_ids(times, machines, counters, [])
    }
  })
  use names <- result.try(
    decode_column(columns, "name", decode_dictionary(_, decode_string, bit_pack)),
  )
  use usernames <- result.try(
    decode_column(columns, "username", decode_plain(_, decode_string)),
  )
  use signins <- result.try(
    decode_column(columns, "last_signin", decode_ints(_, options.timestamps)),
  )
  let signins = list.map(signins, fn(t) { t * options.signin_precision })
  use #(suburbs, postcodes) <- result.try(case options.location_dictionary {
    False -> {
      use suburbs <- result.try(
        decode_column(columns, "suburb", decode_dictionary(
          _,
          decode_string,
          bit_pack,
        )),
      )
      use postcodes <- result.try(
        decode_column(columns, "postcode", decode_ints(_, Delta)),
      )
      Ok(#(suburbs, postcodes))
    }
    True ->
      decode_column(columns, "suburb+postcode", decode_dictionary(
        _,
        decode_location,
        bit_pack,
      ))
      |> result.map(list.unzip)
  })

  assemble(ids, names, usernames, signins, suburbs, postcodes, [])
}

/// Find a column by name and run its decoder.
fn decode_column(
  columns: List(Column),
  name: String,
  decoder: fn(BitArray) -> Result(a, Nil),
) -> Result(a, Nil) {
  list.find(columns, fn(c) { c.name == name })
  |> result.try(fn(c) { decoder(c.data) })
}

pub fn byte_size(columns: List(Column)) -> Int {
  list.fold(columns, 0, fn(total, column) {
    total + bit_array.byte_size(column.data)
  })
}

fn assemble(ids, names, usernames, signins, suburbs, postcodes, acc) {
  case ids, names, usernames, signins, suburbs, postcodes {
    [id, ..ids],
      [n, ..names],
      [u, ..usernames],
      [t, ..signins],
      [s, ..suburbs],
      [p, ..postcodes]
    -> {
      let person = Person(id, n, u, birl.from_unix(t), s, p)
      assemble(ids, names, usernames, signins, suburbs, postcodes, [
        person,
        ..acc
      ])
    }
    [], [], [], [], [], [] -> Ok(list.reverse(acc))
    _, _, _, _, _, _ -> Error(Nil)
  }
}

// --- column encodings -------------------------------------------------------

fn encode_plain(values: List(BitArray)) -> BitArray {
  bit_array.concat([encode_varint(list.length(values)), ..values])
}

fn decode_plain(
  bits: BitArray,
  decoder: fn(BitArray) -> Result(#(a, BitArray), Nil),
) -> Result(List(a), Nil) {
  use #(count, rest) <- result.try(decode_varint(bits))
  use #(values, rest) <- result.try(decode_repeated(rest, count, decoder, []))
  case rest {
    <<>> -> Ok(values)
    _ -> Error(Nil)
  }
}

/// Distinct values once, then each row as an index into them.
fn encode_dictionary(
  values: List(a),
  encode_entry: fn(a) -> BitArray,
  bit_pack: Bool,
) -> BitArray {
  let #(lookup, entries, indices) =
    list.fold(values, #(dict.new(), [], []), fn(state, value) {
      let #(lookup, entries, indices) = state
      case dict.get(lookup, value) {
        Ok(index) -> #(lookup, entries, [index, ..indices])
        Error(Nil) -> {
          let index = dict.size(lookup)
          #(dict.insert(lookup, value, index), [value, ..entries], [
            index,
            ..indices
          ])
        }
      }
    })
  let indices = list.reverse(indices)
  let encoded_indices = case bit_pack {
    False -> list.map(indices, encode_varint)
    True -> {
      let width = bit_width(dict.size(lookup) - 1)
      [
        bit_array.concat(list.map(indices, fn(index) { <<index:size(width)>> }))
        |> bit_array.pad_to_bytes,
      ]
    }
  }

  bit_array.concat([
    encode_varint(list.length(values)),
    encode_varint(dict.size(lookup)),
    ..list.append(
      list.map(list.reverse(entries), encode_entry),
      encoded_indices,
    )
  ])
}

fn decode_dictionary(
  bits: BitArray,
  decode_entry: fn(BitArray) -> Result(#(a, BitArray), Nil),
  bit_pack: Bool,
) -> Result(List(a), Nil) {
  use #(count, rest) <- result.try(decode_varint(bits))
  use #(size, rest) <- result.try(decode_varint(rest))
  use #(entries, rest) <- result.try(
    decode_repeated(rest, size, decode_entry, []),
  )
  let decode_index = case bit_pack {
    False -> decode_varint
    True -> {
      let width = bit_width(size - 1)
      fn(bits) {
        case bits {
          <<index:size(width), rest:bits>> -> Ok(#(index, rest))
          _ -> Error(Nil)
        }
      }
    }
  }
  use #(indices, rest) <- result.try(
    decode_repeated(rest, count, decode_index, []),
  )
  // Bit packed indices may leave up to 7 bits of padding.
  case bit_array.bit_size(rest) < 8 {
    True -> {
      let lookup =
        list.index_map(entries, fn(entry, index) { #(index, entry) })
        |> dict.from_list
      list.try_map(indices, dict.get(lookup, _))
    }
    False -> Error(Nil)
  }
}

fn encode_ints(values: List(Int), encoding: TimestampEncoding) -> BitArray {
  let differences = case encoding {
    Delta -> deltas(values)
    DoubleDelta -> deltas(deltas(values))
  }
  encode_plain(list.map(differences, fn(d) { encode_varint(zigzag(d)) }))
}

fn decode_ints(
  bits: BitArray,
  encoding: TimestampEncoding,
) -> Result(List(Int), Nil) {
  use differences <- result.map(decode_plain(bits, decode_varint))
  let differences = list.map(differences, unzigzag)
  case encoding {
    Delta -> running_sum(differences)
    DoubleDelta -> running_sum(running_sum(differences))
  }
}

fn deltas(values: List(Int)) -> List(Int) {
  let #(_, deltas) =
    list.fold(values, #(0, []), fn(state, value) {
      let #(previous, deltas) = state
      #(value, [value - previous, ..deltas])
    })
  list.reverse(deltas)
}

fn running_sum(deltas: List(Int)) -> List(Int) {
  let #(_, values) =
    list.fold(deltas, #(0, []), fn(state, delta) {
      let #(previous, values) = state
      #(previous + delta, [previous + delta, ..values])
    })
  list.reverse(values)
}

// --- value encodings --------------------------------------------------------

fn encode_id(id: String) -> BitArray {
  let assert Ok(raw) = bit_array.base16_decode(id)
  raw
}

fn decode_id(bits: BitArray) -> Result(#(String, BitArray), Nil) {
  case bits {
    <<raw:bytes-size(12), rest:bits>> ->
      Ok(#(string.lowercase(bit_array.base16_encode(raw)), rest))
    _ -> Error(Nil)
  }
}

fn split_object_id(id: String) -> #(Int, BitArray, Int) {
  let assert Ok(<<time:32, machine:bytes-size(5), counter:24>>) =
    bit_array.base16_decode(id)
  #(time, machine, counter)
}

fn join_object_ids(
  times: List(Int),
  machines: List(BitArray),
  counters: List(Int),
  acc: List(String),
) -> Result(List(String), Nil) {
  case times, machines, counters {
    [time, ..times], [machine, ..machines], [counter, ..counters] -> {
      let id =
        <<time:32, machine:bits, counter:24>>
        |> bit_array.base16_encode
        |> string.lowercase
      join_object_ids(times, machines, counters, [id, ..acc])
    }
    [], [], [] -> Ok(list.reverse(acc))
    _, _, _ -> Error(Nil)
  }
}

fn decode_machine(bits: BitArray) -> Result(#(BitArray, BitArray), Nil) {
  case bits {
    <<machine:bytes-size(5), rest:bits>> -> Ok(#(machine, rest))
    _ -> Error(Nil)
  }
}

fn decode_location(bits: BitArray) -> Result(#(#(String, Int), BitArray), Nil) {
  use #(suburb, rest) <- result.try(decode_string(bits))
  use #(postcode, rest) <- result.map(decode_varint(rest))
  #(#(suburb, postcode), rest)
}

fn encode_string(value: String) -> BitArray {
  let bytes = bit_array.from_string(value)
  bit_array.append(encode_varint(bit_array.byte_size(bytes)), bytes)
}

fn decode_string(bits: BitArray) -> Result(#(String, BitArray), Nil) {
  use #(length, rest) <- result.try(decode_varint(bits))
  case rest {
    <<bytes:bytes-size(length), rest:bits>> -> {
      use value <- result.map(bit_array.to_string(bytes))
      #(value, rest)
    }
    _ -> Error(Nil)
  }
}

fn decode_repeated(
  bits: BitArray,
  count: Int,
  decoder: fn(BitArray) -> Result(#(a, BitArray), Nil),
  acc: List(a),
) -> Result(#(List(a), BitArray), Nil) {
  case count {
    0 -> Ok(#(list.reverse(acc), bits))
    _ -> {
      use #(value, rest) <- result.try(decoder(bits))
      decode_repeated(rest, count - 1, decoder, [value, ..acc])
    }
  }
}

/// Bits needed to store any value from 0 up to `max`.
pub fn bit_width(max: Int) -> Int {
  case max < 2 {
    True -> 1
    False -> 1 + bit_width(max / 2)
  }
}

/// Unsigned LEB128: 7 bits per byte, high bit set while more bytes follow.
pub fn encode_varint(value: Int) -> BitArray {
  case value < 128 {
    True -> <<value:8>>
    False -> {
      let low = int.bitwise_and(value, 127)
      let rest = encode_varint(int.bitwise_shift_right(value, 7))
      <<1:1, low:7, rest:bits>>
    }
  }
}

pub fn decode_varint(bits: BitArray) -> Result(#(Int, BitArray), Nil) {
  decode_varint_loop(bits, 0, 0)
}

fn decode_varint_loop(
  bits: BitArray,
  shift: Int,
  acc: Int,
) -> Result(#(Int, BitArray), Nil) {
  case bits {
    <<1:1, low:7, rest:bits>> ->
      decode_varint_loop(
        rest,
        shift + 7,
        acc + int.bitwise_shift_left(low, shift),
      )
    <<0:1, low:7, rest:bits>> ->
      Ok(#(acc + int.bitwise_shift_left(low, shift), rest))
    _ -> Error(Nil)
  }
}

pub fn zigzag(value: Int) -> Int {
  case value < 0 {
    True -> -2 * value - 1
    False -> 2 * value
  }
}

pub fn unzigzag(value: Int) -> Int {
  case value % 2 {
    0 -> value / 2
    _ -> -{ value + 1 } / 2
  }
}
