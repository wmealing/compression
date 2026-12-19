import birl
import blah/address
import blah/internet
import blah/name
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/string

pub type Person {
  Person(
    id: String,
    name: String,
    username: String,
    last_signin: birl.Time,
    suburb: String,
    postcode: Int,
  )
}

/// Hands out MongoDB style ObjectIds the way a small cluster would: a 4 byte
/// creation time, a 5 byte value fixed per machine, and a 3 byte counter per
/// machine. Sign ups arrive in order, so ids increase over time.
pub opaque type Generator {
  Generator(created: Int, now: Int, machines: Dict(Int, Machine))
}

type Machine {
  Machine(id: BitArray, counter: Int)
}

const machine_count = 8

const counter_limit = 16_777_216

/// Average gap between sign ups is a minute, starting eight years ago.
const max_signup_gap = 120

pub fn new_generator() -> Generator {
  let now = birl.to_unix(birl.now())
  let machines =
    list.repeat(Nil, machine_count)
    |> list.index_map(fn(_, index) {
      let id = <<{ int.random(1_099_511_627_776) }:40>>
      #(index, Machine(id, int.random(counter_limit)))
    })
    |> dict.from_list

  Generator(created: now - 8 * 365 * 86_400, now: now, machines: machines)
}

pub fn generate(generator: Generator) -> #(Person, Generator) {
  let created = generator.created + int.random(max_signup_gap)
  let machine_index = int.random(machine_count)
  let assert Ok(machine) = dict.get(generator.machines, machine_index)
  let counter = { machine.counter + 1 } % counter_limit
  let id =
    <<created:32, machine.id:bits, counter:24>>
    |> bit_array.base16_encode
    |> string.lowercase

  let name = name.first_name()
  let sign_in =
    birl.from_unix(created + int.random(int.max(generator.now - created, 1)))
  let suburb = address.city()

  let person =
    Person(
      id: id,
      name: name,
      username: internet.username(name),
      last_signin: sign_in,
      suburb: suburb,
      postcode: postcode_for(suburb),
    )
  let machines =
    dict.insert(generator.machines, machine_index, Machine(..machine, counter:))
  #(person, Generator(..generator, created:, machines:))
}

/// Each suburb always has the same four digit postcode, as in real life.
fn postcode_for(suburb: String) -> Int {
  let hash =
    string.to_utf_codepoints(suburb)
    |> list.fold(7, fn(hash, codepoint) {
      { hash * 31 + string.utf_codepoint_to_int(codepoint) } % 1_000_003
    })
  1000 + hash % 9000
}

pub fn generate_many(count: Int) -> List(Person) {
  generate_many_loop(new_generator(), count, [])
}

fn generate_many_loop(
  generator: Generator,
  count: Int,
  acc: List(Person),
) -> List(Person) {
  case count {
    0 -> list.reverse(acc)
    _ -> {
      let #(person, generator) = generate(generator)
      generate_many_loop(generator, count - 1, [person, ..acc])
    }
  }
}

/// Generate people until their CSV export is at least `target` bytes.
pub fn generate_csv_bytes(target: Int) -> List(Person) {
  generate_csv_bytes_loop(
    new_generator(),
    target,
    bit_array.byte_size(<<csv_header:utf8>>),
    [],
  )
}

fn generate_csv_bytes_loop(
  generator: Generator,
  target: Int,
  size: Int,
  acc: List(Person),
) -> List(Person) {
  case size >= target {
    True -> list.reverse(acc)
    False -> {
      let #(person, generator) = generate(generator)
      // Each row is preceded by a newline in `to_csv`.
      let size =
        size
        + bit_array.byte_size(bit_array.from_string(to_csv_row(person)))
        + 1
      generate_csv_bytes_loop(generator, target, size, [person, ..acc])
    }
  }
}

pub const csv_header = "id,name,username,last_signin,suburb,postcode"

/// One row of the uncompressed, row-oriented baseline.
pub fn to_csv_row(person: Person) -> String {
  [
    person.id,
    person.name,
    person.username,
    birl.to_iso8601(person.last_signin),
    person.suburb,
    int.to_string(person.postcode),
  ]
  |> string.join(",")
}

pub fn to_csv(people: List(Person)) -> String {
  [csv_header, ..list.map(people, to_csv_row)]
  |> string.join("\n")
}
