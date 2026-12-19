//// Human readable byte sizes, in decimal units (1 MB = 1,000,000 bytes).

import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string

const units = [
  #("TB", 1_000_000_000_000),
  #("GB", 1_000_000_000),
  #("MB", 1_000_000),
  #("KB", 1000),
]

// Longest first, so "TB" matches before "B".
const suffixes = [
  #("TB", 1_000_000_000_000),
  #("GB", 1_000_000_000),
  #("MB", 1_000_000),
  #("KB", 1000),
  #("T", 1_000_000_000_000),
  #("G", 1_000_000_000),
  #("M", 1_000_000),
  #("K", 1000),
  #("B", 1),
]

/// Parse sizes like `500MB`, `1.5gb` or `3TB`. A bare number is megabytes.
pub fn parse(input: String) -> Result(Int, Nil) {
  let input =
    input
    |> string.trim
    |> string.uppercase
    |> string.replace("_", "")

  let #(number, multiplier) =
    suffixes
    |> list.find(fn(unit) { string.ends_with(input, unit.0) })
    |> result.map(fn(unit) {
      #(string.drop_end(input, string.length(unit.0)), unit.1)
    })
    |> result.unwrap(#(input, 1_000_000))

  use value <- result.try(parse_number(string.trim(number)))
  case value >. 0.0 {
    True -> Ok(float.round(value *. int.to_float(multiplier)))
    False -> Error(Nil)
  }
}

fn parse_number(input: String) -> Result(Float, Nil) {
  case int.parse(input) {
    Ok(value) -> Ok(int.to_float(value))
    Error(Nil) -> float.parse(input)
  }
}

pub fn format(bytes: Int) -> String {
  case list.find(units, fn(unit) { bytes >= unit.1 }) {
    Ok(#(name, multiplier)) -> {
      let value = int.to_float(bytes) /. int.to_float(multiplier)
      float.to_string(float.to_precision(value, 2)) <> " " <> name
    }
    Error(Nil) -> int.to_string(bytes) <> " B"
  }
}
