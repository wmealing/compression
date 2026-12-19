# compression

So i got nerdnsiped by this tweet: https://x.com/WadeMealing/status/2134256178805002622

Dean anderson talked about the size of a the data stole in the woolworths ( https://www.woolworths.com.au/ ) hack.  I figured that no attacker worth their salt would be compressing the data before dropping it out across the network, so like a good little idiot i decided to think how it could be done.

I figured that i shoudl be using columnar compressioni, which works by transposing a table from row-major to column-major layout before compressing, so each codec sees homogeneous values instead of mixed per-row records.

A benchmark of row-oriented versus columnar storage for a synthetic user table, written in Gleam on the Erlang VM.

It is an experiment to show how far a Parquet / ClickHouse style columnar layout can reduce storage compared with the same data exported as CSV, and which encoding techniques contribute to the reduction.

## Usage

```sh
gleam run              # 1 MB of CSV
gleam run -- 50MB      # measured directly
gleam run -- 3TB       # measured on a 100 MB sample, projected to 3 TB
gleam test
```

The argument is the size of the uncompressed CSV, not a record count. Units are decimal (1 MB = 1,000,000 bytes) and a bare number is read as MB. Unit suffixes are `B`, `KB`, `MB`, `GB`, `TB`.

This demo uses Erlang/OTP 28 or later, which provides the `zstd` module.

## Data model

```gleam
pub type Person {
  Person(
    id: String,           // MongoDB ObjectId, 24 hex characters
    name: String,
    username: String,
    last_signin: birl.Time,
    suburb: String,
    postcode: Int,
  )
}
```
Records are generated with the `blah` data library, with two changes to make the data closer to a production table:

- `id` is built like a real ObjectId: a 4 byte creation timestamp, a 5 byte
  value fixed per machine (8 machines), and a 3 byte counter per machine.
  Records are in order, roughly one per minute, starting ~8 years ago.  This likely isnt  accurate 
  because in the real world stores are open only during business hours.

- `postcode` is a deterministic function of `suburb`, so each suburb has exactly one postcode.

- `last_signin` is uniformly random between the record's creation time and now.

The uncompressed baseline is a CSV export with an ISO 8601 timestamp, averaging
about 88 bytes per row.

## Methodology

### Row baselines

The CSV is compressed as a single stream with zlib (level 6), zstd level 3 and zstd level 19.  Unsurprisingly, the higher compression level compresses better but it takes longer.

### Columnar layout

Each field is stored as a separate column. Each column is prefixed with a varint row count and is compressed independently, in the same way as a Parquet column chunk. The encodings are:

|----------------------|---------------------------------------------------------------------------------------------------|
| Column               | Encoding                                                                                          |
|----------------------|---------------------------------------------------------------------------------------------------|
| `id`                 | 12 raw bytes, or split into `id.time` (delta), `id.machine` (dictionary) and `id.counter` (delta) |
| `name`               | Dictionary of distinct values plus one index per row                                              |
| `username`           | Length-prefixed UTF-8 strings                                                                     |
| `last_signin`        | Unix seconds, delta or delta-of-delta, zigzag varint                                              |
| `suburb`, `postcode` | Separate dictionary and delta columns, or one dictionary of `(suburb, postcode)` pairs            |
|----------------------|---------------------------------------------------------------------------------------------------|


Integers use unsigned LEB128 varints. Signed deltas are zigzag encoded first.


The one lossy option, storing `last_signin` at minute precision, is applied to the final configuration and reported separately.

### Projection

Targets above 100 MB are not generated, primarily because I dont have the hard disk space. The program measures a 100 MB sample chunk (about 1.13 million rows) and scales each size linearly to the target. I think that this is a rasonabl approximation because Parquet row groups and ClickHouse parts are compressed in independent blocks of a similar size.

## Results

### Previous benchmark (random data)

The first version generated `id` as 24 random hex characters and `postcode` as a random integer from 1000 to 9999. The layout was fixed: raw 12 byte ids, separate suburb and postcode columns, varint dictionary indices, zstd level 3 per column, rows sorted by `(suburb, last_signin)`.

| Size                   | CSV + zstd -3 | Columnar sorted + zstd -3 |
|------------------------|---------------|---------------------------|
| 10,000 rows (0.88 MB)  | 2.20x         | 2.98x                     |
| 1,000,000 rows (88 MB) | 2.24x         | 3.45x                     |
| 3 TB (projected)       | 2.24x         | 3.46x (868 GB)            |

`id` and `postcode` were uniformly random and accounted for 475 GB of the
868 GB projection.

### Current benchmark, 1 MB (11,316 rows)

| Format                                             | Size    | Ratio |
|----------------------------------------------------|---------|-------|
| CSV                                                | 1.00 MB | 1.00x |
| CSV + zlib                                         | 385 KB  | 2.60x |
| CSV + zstd -3                                      | 335 KB  | 2.98x |
| CSV + zstd -19                                     | 288 KB  | 3.48x |
| Columnar, previous layout                          | 252 KB  | 3.96x |
| Columnar, best lossless                            | 217 KB  | 4.62x |
| Columnar, best + minute precision sign-ins (lossy) | 208 KB  | 4.81x |

Search steps, each relative to the best configuration at that point:

| Pass | Change                        | Size      | Ratio | Result  |
|------|-------------------------------|-----------|-------|---------|
|      | Previous layout               | 252.29 KB | 3.96x |         |
| 1    | Split ObjectId                | 252.38 KB | 3.96x | dropped |
| 1    | Suburb + postcode dictionary  | 251.14 KB | 3.98x | kept    |
| 1    | Bit-packed dictionary indices | 250.17 KB | 4.00x | kept    |
| 1    | Delta-of-delta sign-ins       | 251.20 KB | 3.98x | dropped |
| 1    | zstd -19                      | 229.14 KB | 4.36x | kept    |
| 1    | Sort by `(suburb, id)`        | 231.37 KB | 4.32x | dropped |
| 1    | Sort by `(suburb, name)`      | 232.06 KB | 4.31x | dropped |
| 1    | Insertion order               | 228.47 KB | 4.38x | kept    |
| 2    | Split ObjectId                | 216.64 KB | 4.62x | kept    |
| 2    | Delta-of-delta sign-ins       | 217.88 KB | 4.59x | dropped |
| 2    | Sort by `(suburb, id)`        | 231.67 KB | 4.32x | dropped |
| 2    | Sort by `(suburb, name)`      | 236.99 KB | 4.22x | dropped |

Pass 3 kept nothing. Best lossless configuration: insertion order, split
ObjectId, suburb + postcode dictionary, bit-packed indices, zstd level 19.

Per column, best lossless configuration:

| Column            | Encoded   | Compressed | Share |
|-------------------|-----------|------------|-------|
| `id.time`         | 16.69 KB  | 11.86 KB   | 5%    |
| `id.machine`      | 4.29 KB   | 4.30 KB    | 2%    |
| `id.counter`      | 39.03 KB  | 20.12 KB   | 9%    |
| `name`            | 37.41 KB  | 28.92 KB   | 13%   |
| `username`        | 183.18 KB | 83.47 KB   | 39%   |
| `last_signin`     | 47.74 KB  | 45.64 KB   | 21%   |
| `suburb+postcode` | 25.48 KB  | 22.32 KB   | 10%   |

### Current benchmark, 3 TB (projected from 100 MB)

Sample: 100 MB of CSV, 1,132,067 rows. Projected row count at 3 TB: approximately 34 billion. Run time: 26 minutes 48 seconds.

| Format                                             | Size      | Ratio |
|----------------------------------------------------|-----------|-------|
| CSV                                                | 3.00 TB   | 1.00x |
| CSV + zlib                                         | 1.15 TB   | 2.60x |
| CSV + zstd -3                                      | 980.12 GB | 3.06x |
| CSV + zstd -19                                     | 775.90 GB | 3.87x |
| Columnar, previous layout                          | 662.70 GB | 4.53x |
| Columnar, best lossless                            | 540.23 GB | 5.55x |
| Columnar, best + minute precision sign-ins (lossy) | 513.52 GB | 5.84x |
|                                                    |           |       |

Search steps, each relative to the best configuration at that point:

| Pass | Change                        | Size      | Ratio | Result  |
|------|-------------------------------|-----------|-------|---------|
| 1    | Split ObjectId                | 659.89 GB | 4.55x | kept    |
| 1    | Suburb + postcode dictionary  | 659.79 GB | 4.55x | kept    |
| 1    | Bit-packed dictionary indices | 650.69 GB | 4.61x | kept    |
| 1    | Delta-of-delta sign-ins       | 652.81 GB | 4.60x | dropped |
| 1    | zstd -19                      | 607.98 GB | 4.93x | kept    |
| 1    | Sort by `(suburb, id)`        | 571.12 GB | 5.25x | kept    |
| 1    | Sort by `(suburb, name)`      | 628.72 GB | 4.77x | dropped |
| 1    | Insertion order               | 540.23 GB | 5.55x | kept    |
| 2    | Delta-of-delta sign-ins       | 543.85 GB | 5.52x | dropped |
| 2    | Sort by `(suburb, id)`        | 571.12 GB | 5.25x | dropped |
| 2    | Sort by `(suburb, name)`      | 628.72 GB | 4.77x | dropped |

Pass 2 kept nothing. The best lossless configuration is the same as at 1 MB:
insertion order, split ObjectId, suburb + postcode dictionary, bit-packed
indices, zstd level 19. It averages 15.9 bytes per row, compared with 88.3
bytes per row for CSV.

Per column, best lossless configuration:

| Column            | Encoded   | Compressed | Share | Bytes per row |
|-------------------|-----------|------------|-------|---------------|
| `id.time`         | 49.82 GB  | 34.69 GB   | 6%    | 1.02          |
| `id.machine`      | 12.74 GB  | 12.74 GB   | 2%    | 0.38          |
| `id.counter`      | 121.00 GB | 57.20 GB   | 11%   | 1.68          |
| `name`            | 51.57 GB  | 51.30 GB   | 9%    | 1.51          |
| `username`        | 548.46 GB | 205.88 GB  | 38%   | 6.06          |
| `last_signin`     | 140.55 GB | 135.73 GB  | 25%   | 4.00          |
| `suburb+postcode` | 42.79 GB  | 42.70 GB   | 8%    | 1.26          |

### Summary across benchmarks

| Benchmark                             | CSV + zstd -19 | Columnar, best lossless |
|---------------------------------------|----------------|-------------------------|
| Previous, random data, 3 TB projected | not measured   | 3.46x (868 GB)          |
| Current, 1 MB                         | 3.48x          | 4.62x                   |
| Current, 3 TB projected               | 3.87x (776 GB) | 5.55x (540 GB)          |

At 3 TB the current best lossless layout is 328 GB (38%) smaller than the
previous benchmark's result and 236 GB (30%) smaller than CSV compressed with
zstd level 19.

## Findings

Percentages are reductions in total compressed size relative to the previous
step. Where the two runs differ, both are given.

1. **Data realism has the largest effect.** With the layout unchanged,
   replacing random ids and postcodes with structured ones raised the ratio
   from 3.46x to 4.53x at 3 TB, and from 2.98x to 3.96x at 1 MB. CSV with
   zstd level 3 also improved, from 2.24x to 3.06x at 3 TB. Benchmarks on
   uniformly random fields understate what any format achieves on production
   data.

2. **The ratio increases with sample size.** The best lossless configuration
   reaches 4.62x at 1 MB and 5.55x on the 100 MB sample. The likely causes are
   fixed costs, such as dictionary entries, being spread over more rows, and
   zstd finding more repeated content within each column. The 1 MB run is
   therefore not a reliable predictor of the large scale result.

3. **zstd level 19 is the largest gain from a single setting**: 8.4% at 1 MB
   and 6.6% at 3 TB. It applies equally to the row baseline, where it raises
   CSV from 3.06x to 3.87x at 3 TB, so it does not account for the gap between
   row and columnar storage.

4. **Sort order is the largest gain from the layout.** At 3 TB, sorting by
   `(suburb, id)` instead of `(suburb, last_signin)` saved 6.1%, and insertion
   order saved a further 5.4%. At 1 MB, `(suburb, id)` made the output larger
   and only insertion order helped. Insertion order was the best sort key in
   both runs. Grouping by suburb reduces the suburb column almost to zero, but
   it scatters ids and creation times. With realistic ObjectIds, preserving
   their order is worth more than clustering a low-cardinality column.

5. **Sort key and column encoding interact.** Splitting the ObjectId saved
   0.4% at 3 TB while rows were sorted by suburb, and was dropped at 1 MB
   under the same sort key. At 1 MB, after the change to insertion order,
   splitting saved 5.2%, because adjacent ids then share a timestamp prefix
   and counter sequence. A greedy search with a single pass misses this, which
   is why the search repeats until a pass keeps nothing.

6. **Delta-of-delta made the output larger in both runs** (0.4% at 1 MB, 0.6%
   at 3 TB). It is effective for timestamps that arrive at a regular interval,
   such as metrics. Sign-in times here are random within each account's
   lifetime, so second-order differences are larger than first-order ones.

7. **Bit-packing and the composite dictionary gave small gains.** Bit-packing
   saved 0.4% at 1 MB and 1.4% at 3 TB. The suburb + postcode dictionary saved
   0.5% at 1 MB and 0.02% at 3 TB. In insertion order the `name` and
   `suburb+postcode` index columns are close to random, so zstd reduces them
   by less than 1%, and the bit-packed indices are already close to the
   minimum size for that data.

8. **Minute precision for `last_signin` saves 4.1% at 1 MB and 4.9% at
   3 TB.** This is lossy and only appropriate if second precision is not
   required.   Lets be honest, they probably didnt use in the woolworths data
   because its not required.

## Project layout

| Path                             | Purpose                                                   |
|----------------------------------|-----------------------------------------------------------|
| `src/compression.gleam`          | Entry point, search and report                            |
| `src/compression/person.gleam`   | `Person` type, data generator, CSV export                 |
| `src/compression/columnar.gleam` | Column encoders and decoders, `Options`, sort keys        |
| `src/compression/codec.gleam`    | zlib and zstd wrappers                                    |
| `src/compression/size.gleam`     | Parsing and formatting of byte sizes                      |
| `src/compression_ffi.erl`        | Erlang bindings for zlib, zstd and command line arguments |
| `test/compression_test.gleam`    | Round trip, encoding and generator tests                  |
