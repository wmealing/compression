# compression

So I got nerd-sniped by this tweet: https://x.com/WadeMealing/status/2134256178805002622

Dean Anderson talked about the size of the data stolen in the Woolworths (https://www.woolworths.com.au/) hack. I figured that any attacker worth their salt would compress the data before sending it out across the network, so like a good little idiot I decided to think about how it could be done.

I figured that I should be using [columnar](#columnar-storage) compression, which works by transposing a table from row-major to column-major layout before compressing, so each codec sees homogeneous values instead of mixed per-row records.

This repository is a benchmark of row-oriented versus [columnar](#columnar-storage) storage for a [synthetic](#synthetic-data) user table, written in [Gleam](https://gleam.run/) on the [Erlang](https://www.erlang.org/) VM. It is an experiment to show how far a [Parquet](#parquet) / [ClickHouse](#clickhouse) style columnar layout can reduce storage compared with the same data exported as [CSV](#csv), and which encoding techniques contribute to the reduction.

> **What this is not.** This is a storage benchmark on made-up data. It is not an analysis of the actual Woolworths breach, it says nothing about what was really taken, and it is not a tool for anyone to run on real stolen data.

## Contents

- [Short answer](#short-answer): the headline numbers
- [How it works, in plain English](#how-it-works-in-plain-english): the six ideas, no jargon
- [Caveats](#caveats): what the numbers do and do not mean
- [Usage](#usage): how to run it
- [Data model](#data-model): the table being compressed
- [Method](#method): baselines, layout, and how each idea was tested
- [Encoding details](#encoding-details): each technique with a worked example
- [Results](#results): full tables at 1 MB and 3 TB
- [Findings](#findings): what mattered and what did not
- [Project layout](#project-layout): where the code lives
- [Glossary](#glossary): every term, defined and linked

## Short answer

Woolworths apparently had 3TB of data stolen, this would take quite a bit of time to ship out of the their their network so i made a 3 TB  user table like this one (see [Caveats](#caveats)). This table can be reduced to about 540 GB, 5.55 times smaller, by storing it column by column and compressing each column. An ordinary compressor applied to the whole file gets it to between 776 GB and 1.15 TB.

![Bar chart: a 3 TB table falls to 1.15 TB with zlib, 776 GB with zstd level 19, and 540 GB with columnar storage plus zstd level 19.](assets/sizes-3tb.svg)

| Method                                                                              | Size    | [Ratio](#compression-ratio) | Time at 100 Mbit/s | Time at 1 Gbit/s |
|-------------------------------------------------------------------------------------|---------|-----------------------------|--------------------|------------------|
| Uncompressed [CSV](#csv)                                                            | 3.00 TB | 1.00x                       | 66.7 hours         | 6.7 hours        |
| CSV + [zlib](#zlib) (the algorithm used by gzip)                                    | 1.15 TB | 2.60x                       | 25.6 hours         | 2.6 hours        |
| CSV + [zstd](#zstd) level 19                                                        | 776 GB  | 3.87x                       | 17.2 hours         | 1.7 hours        |
| [Columnar](#columnar-storage) + zstd level 19                                       | 540 GB  | 5.55x                       | 12.0 hours         | 1.2 hours        |
| Columnar + zstd, sign-in times rounded to the minute ([lossy](#lossless-and-lossy)) | 514 GB  | 5.84x                       | 11.4 hours         | 1.1 hours        |

Transfer times assume the full link speed is available, with no protocol overhead. The sizes are projected from a 100 MB sample; see [Projection](#projection).

## How it works, in plain English

1. **Store the table by column instead of by row.** All the names go together, all the suburbs go together, and so on. Values of the same kind sitting next to each other are far easier to compress than a mix of names, dates and numbers. See [columnar storage](#columnar-storage).
2. **Store repeated values once.** There are only a few hundred suburbs, so each suburb name is stored once and every row stores a small number pointing to it. See [dictionary encoding](#dictionary-encoding).
3. **Store differences instead of full values.** Consecutive ids and timestamps are close to each other, so storing "60 seconds after the previous one" takes much less space than a full date. See [delta encoding](#delta-encoding).
4. **Put similar rows next to each other.** The order of the rows changes how well each column compresses. See [sort key](#sort-key).
5. **Use only as many bits as each number needs.** Small numbers are stored in 1 byte instead of 8, and dictionary references in exactly as many bits as required. See [varint](#varint) and [bit-packing](#bit-packing).
6. **Compress each column separately** with a general purpose compressor, [zstd](#zstd), which removes whatever repetition is left.

## Caveats

- **The data is synthetic.** Names, usernames and suburbs come from a fake data library with small word lists. Real data has more variety in some fields and more structure in others. See [Data model](#data-model).
- **3 TB of this table is about 34 billion rows**, more than four times the population of the world. A real 3 TB breach would have fewer rows and more columns (email addresses, street addresses, phone numbers, dates of birth), and each of those compresses differently. The ratios here indicate what is possible; they are not a prediction for any particular dataset.
- **The 3 TB figures are projected**, not measured. See [Projection](#projection).
- **The table has only six columns**, and no attempt was made to exploit links between them, for example usernames that contain the person's first name.

## Usage

```sh
gleam run              # 1 MB of CSV
gleam run -- 50MB      # measured directly
gleam run -- 3TB       # measured on a 100 MB sample, projected to 3 TB
gleam test
```

The argument is the size of the uncompressed [CSV](#csv), not a record count. Units are decimal (1 MB = 1,000,000 bytes) and a bare number is read as MB. Unit suffixes are `B`, `KB`, `MB`, `GB`, `TB`.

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

Records are generated with the `blah` data library, with three changes to make the data closer to a production table:

- `id` is built like a real [ObjectId](#objectid): a 4 byte creation timestamp, a 5 byte value fixed per machine (8 machines), and a 3 byte counter per machine. Records are in order, roughly one per minute, starting about 8 years ago. This likely isn't accurate, because in the real world stores are open only during business hours.
- `postcode` is a deterministic function of `suburb`, so each suburb has exactly one postcode.
- `last_signin` is uniformly random between the record's creation time and now.

The uncompressed baseline is a [CSV](#csv) export with an [ISO 8601](#iso-8601) timestamp, averaging about 88 bytes per row.

## Method

### Row baselines

The [CSV](#csv) is compressed as a single stream with [zlib](#zlib) (level 6), [zstd](#zstd) level 3 and zstd level 19. Unsurprisingly, the higher compression level compresses better, but it takes longer.

### Columnar layout

Each field is stored as a separate column. Each column is prefixed with a [varint](#varint) row count and is compressed independently, in the same way as a [Parquet](#parquet) column chunk. The encodings are described in [Encoding details](#encoding-details).

| Column | Encoding |
|---|---|
| `id` | 12 raw bytes, or [split](#splitting-the-objectid) into `id.time` ([delta](#delta-encoding)), `id.machine` ([dictionary](#dictionary-encoding)) and `id.counter` (delta) |
| `name` | [Dictionary](#dictionary-encoding) of distinct values plus one index per row |
| `username` | Length-prefixed UTF-8 strings |
| `last_signin` | [Unix time](#unix-time) in seconds, [delta](#delta-encoding) or [delta-of-delta](#delta-of-delta), [zigzag](#zigzag-encoding) [varint](#varint) |
| `suburb`, `postcode` | Separate [dictionary](#dictionary-encoding) and [delta](#delta-encoding) columns, or [one dictionary of pairs](#suburb-and-postcode-together) |

### Search

Each technique can be switched on or off, together with the [sort key](#sort-key) and the [zstd](#zstd) level. The search starts from the **previous layout**: raw 12 byte ids, separate suburb and postcode columns, [varint](#varint) dictionary indices, zstd level 3, rows sorted by `(suburb, last_signin)`.

Rather than assuming each technique helps, every one is tested on the same data. For each candidate change, the program:

1. applies the change to the best configuration found so far;
2. encodes the whole sample, decodes it again and checks the result matches the original (see [Verification](#verification));
3. compresses each column and adds up the total size;
4. keeps the change if the total is smaller than before, and discards it otherwise.

This is a [greedy search](#greedy-search). Each run through the list of changes is a **pass**. Whether a change helps can depend on later changes, sort order in particular, so passes repeat until a full pass keeps nothing. The result is the best configuration this search found, together with a record of what each idea was worth, including the ones that made things worse.

The candidate changes are:

1. [Split the ObjectId](#splitting-the-objectid) into time, machine and counter columns.
2. Store [suburb and postcode as one dictionary](#suburb-and-postcode-together) of pairs.
3. [Bit-pack](#bit-packed-indices) dictionary indices instead of using varints.
4. Encode `last_signin` with [delta-of-delta](#differences-of-differences).
5. Raise [zstd](#zstd) from level 3 to level 19.
6. [Sort](#sorting) rows by `(suburb, id)`, `(suburb, name)`, or keep insertion order.

The one [lossy](#lossless-and-lossy) option, storing `last_signin` at minute precision, is applied to the final configuration and reported separately.

### Verification

Every [lossless](#lossless-and-lossy) configuration is decoded and compared with the source records before its size is counted. The test suite round trips every combination of options under every [sort key](#sort-key).

### Projection

Targets above 100 MB are not generated, primarily because I don't have the hard disk space. The program measures a 100 MB sample chunk (about 1.13 million rows) and scales each size linearly to the target. I think that this is a reasonable approximation because [Parquet](#parquet) [row groups](#row-group) and [ClickHouse](#clickhouse) parts are compressed in independent blocks of a similar size.

## Encoding details

Each technique below is shown with a small example. The links point to clear external explanations.

### Storing by column

A [CSV](#csv) file stores one record per line:

```text
5c1cdcb0eb9e7f6da8736f6e,Donna,linear_donna,2026-08-12T17:37:45Z,Oceanside,2808
5c1cdccdeb261c0db62497f9,Jayce,luxurious.jayce,2026-08-12T02:43:13Z,Phoenix,2721
```

A [columnar](#columnar-storage) layout stores each field as its own sequence:

```text
name:   Donna, Jayce, ...
suburb: Oceanside, Phoenix, ...
```

Each column then gets an encoding suited to its type, and the compressor sees long runs of similar values.

Further reading: [Column-oriented DBMS (Wikipedia)](https://en.wikipedia.org/wiki/Column-oriented_DBMS), [Parquet file format](https://parquet.apache.org/docs/file-format/).

### Dictionaries

Distinct values are stored once, in a list. Each row stores its position in that list.

```text
values:     Oceanside, Phoenix, Oceanside, Oceanside, Phoenix
dictionary: [0] Oceanside, [1] Phoenix
indices:    0, 1, 0, 0, 1
```

This is used for `name`, `suburb` and the machine part of the [ObjectId](#objectid).

Further reading: [Parquet dictionary encoding](https://parquet.apache.org/docs/file-format/data-pages/encodings/#dictionary-encoding-plain_dictionary--2-and-rle_dictionary--8).

### Bit-packed indices

[Dictionary](#dictionary-encoding) indices are stored with exactly the number of bits needed for the largest index. With 300 distinct suburbs every index fits in 9 bits. As a [varint](#varint), any index above 127 takes 2 bytes, which is 16 bits.

Further reading: [Parquet RLE / bit-packing hybrid](https://parquet.apache.org/docs/file-format/data-pages/encodings/#run-length-encoding--bit-packing-hybrid-rle--3).

### Differences between rows

[Delta encoding](#delta-encoding) stores the first value in full, then the difference from the previous value.

```text
timestamps: 1700000000, 1700000060, 1700000095
stored:     1700000000, 60, 35
```

Small differences then fit in 1 or 2 bytes instead of 4 or more. This is used for `id.time`, `id.counter`, `last_signin` and `postcode`.

Further reading: [Delta encoding (Wikipedia)](https://en.wikipedia.org/wiki/Delta_encoding), [ClickHouse Delta codec](https://clickhouse.com/docs/sql-reference/statements/create/table#delta).

### Differences of differences

[Delta-of-delta](#delta-of-delta) applies delta encoding twice. It works well for values that arrive at a steady rate:

```text
timestamps:  1700000000, 1700000060, 1700000120, 1700000181
deltas:      1700000000, 60, 60, 61
stored:      1700000000, -1699999940, 0, 1
```

After the first two entries, regular intervals become zeros and small numbers. Sign-in times in this dataset are irregular, so it made the output larger.

Further reading: [ClickHouse DoubleDelta codec](https://clickhouse.com/docs/sql-reference/statements/create/table#doubledelta), [Gorilla: A Fast, Scalable, In-Memory Time Series Database (Facebook, PDF)](https://www.vldb.org/pvldb/vol8/p1816-teller.pdf).

### Small integers

A [varint](#varint) stores 7 bits of a number per byte and uses the eighth bit to mark whether another byte follows. Numbers below 128 take 1 byte, numbers below 16,384 take 2 bytes.

```text
1    -> 0x01
300  -> 0xAC 0x02
```

The specific format used is unsigned [LEB128](https://en.wikipedia.org/wiki/LEB128).

Further reading: [Protocol Buffers: varints](https://protobuf.dev/programming-guides/encoding/#varints).

### Negative numbers

Differences can be negative, and a negative number would take the maximum number of bytes as a varint. [Zigzag encoding](#zigzag-encoding) maps signed numbers to unsigned ones so that small negative numbers stay small:

```text
 0 -> 0
-1 -> 1
 1 -> 2
-2 -> 3
```

Further reading: [Protocol Buffers: signed integers](https://protobuf.dev/programming-guides/encoding/#signed-ints).

### Splitting the ObjectId

An [ObjectId](#objectid) is 12 bytes: a 4 byte timestamp, a 5 byte machine value and a 3 byte counter. Stored as one 12 byte value, it looks random to a compressor. Split into three columns, the timestamp can be [delta encoded](#delta-encoding), the machine value becomes a [dictionary](#dictionary-encoding) of 8 entries, and the counter can be delta encoded.

Further reading: [MongoDB ObjectId](https://www.mongodb.com/docs/manual/reference/method/ObjectId/).

### Suburb and postcode together

Because each suburb always has the same postcode, the pair `(suburb, postcode)` is stored as one [dictionary](#dictionary-encoding) entry. Each row then needs only one index for both fields, and the postcode costs nothing per row. If a suburb had several postcodes, each pair would simply become a separate entry, so the encoding stays [lossless](#lossless-and-lossy).

### Sorting

The [sort key](#sort-key) decides which rows sit next to each other. Sorting by suburb puts all rows for one suburb together, so the suburb column becomes long runs of the same value. It also scatters the ids, which were created in order. Keeping insertion order does the opposite. The search measures both.

Further reading: [Compression in ClickHouse](https://clickhouse.com/docs/data-compression/compression-in-clickhouse).

### Final compression

After encoding, each column is compressed on its own with [zstd](#zstd). zstd finds repeated byte sequences and encodes common bytes with fewer bits. Higher levels search harder and run slower.

Further reading: [Zstandard](https://facebook.github.io/zstd/), [zlib](https://www.zlib.net/).

## Results

### Earlier version (random data)

The first version generated `id` as 24 random hex characters and `postcode` as a random integer from 1000 to 9999. It used the [previous layout](#search) only.

| Size | [CSV](#csv) + [zstd](#zstd) -3 | [Columnar](#columnar-storage), sorted + zstd -3 |
|---|---|---|
| 10,000 rows (0.88 MB) | 2.20x | 2.98x |
| 1,000,000 rows (88 MB) | 2.24x | 3.45x |
| 3 TB (projected) | 2.24x | 3.46x (868 GB) |

`id` and `postcode` were uniformly random and accounted for 475 GB of the 868 GB projection. Random data cannot be compressed; see [entropy](#entropy).

### Current version, 1 MB (11,316 rows)

| Format | Size | [Ratio](#compression-ratio) |
|---|---|---|
| [CSV](#csv) | 1.00 MB | 1.00x |
| CSV + [zlib](#zlib) | 385 KB | 2.60x |
| CSV + [zstd](#zstd) -3 | 335 KB | 2.98x |
| CSV + zstd -19 | 288 KB | 3.48x |
| [Columnar](#columnar-storage), previous layout | 252 KB | 3.96x |
| Columnar, best [lossless](#lossless-and-lossy) | 217 KB | 4.62x |
| Columnar, best + minute precision sign-ins ([lossy](#lossless-and-lossy)) | 208 KB | 4.81x |

**[Search](#search) steps.** Each row is one test: a single change applied to the best configuration found so far, encoded, verified, compressed and measured. *Kept* means the change made the output smaller and is included in every later row. *Dropped* means it made the output the same size or larger, so it was discarded and the next test starts from the same configuration as this one. The sizes are therefore not cumulative: a dropped row shows what that change would have cost, not a new starting point.

| Pass | Change | Size | Ratio | Result |
|---|---|---|---|---|
| | Previous layout | 252.29 KB | 3.96x | |
| 1 | [Split ObjectId](#splitting-the-objectid) | 252.38 KB | 3.96x | dropped |
| 1 | [Suburb + postcode dictionary](#suburb-and-postcode-together) | 251.14 KB | 3.98x | kept |
| 1 | [Bit-packed](#bit-packed-indices) dictionary indices | 250.17 KB | 4.00x | kept |
| 1 | [Delta-of-delta](#differences-of-differences) sign-ins | 251.20 KB | 3.98x | dropped |
| 1 | [zstd](#zstd) -19 | 229.14 KB | 4.36x | kept |
| 1 | [Sort](#sorting) by `(suburb, id)` | 231.37 KB | 4.32x | dropped |
| 1 | Sort by `(suburb, name)` | 232.06 KB | 4.31x | dropped |
| 1 | Insertion order | 228.47 KB | 4.38x | kept |
| 2 | Split ObjectId | 216.64 KB | 4.62x | kept |
| 2 | Delta-of-delta sign-ins | 217.88 KB | 4.59x | dropped |
| 2 | Sort by `(suburb, id)` | 231.67 KB | 4.32x | dropped |
| 2 | Sort by `(suburb, name)` | 236.99 KB | 4.22x | dropped |

Pass 3 kept nothing. Best [lossless](#lossless-and-lossy) configuration: insertion order, split ObjectId, suburb + postcode dictionary, bit-packed indices, zstd level 19.

Per column, best lossless configuration:

| Column | Encoded | Compressed | Share |
|---|---|---|---|
| `id.time` | 16.69 KB | 11.86 KB | 5% |
| `id.machine` | 4.29 KB | 4.30 KB | 2% |
| `id.counter` | 39.03 KB | 20.12 KB | 9% |
| `name` | 37.41 KB | 28.92 KB | 13% |
| `username` | 183.18 KB | 83.47 KB | 39% |
| `last_signin` | 47.74 KB | 45.64 KB | 21% |
| `suburb+postcode` | 25.48 KB | 22.32 KB | 10% |

### Current version, 3 TB (projected from 100 MB)

Sample: 100 MB of [CSV](#csv), 1,132,067 rows. Projected row count at 3 TB: approximately 34 billion. Run time: 26 minutes 48 seconds.

| Format | Size | [Ratio](#compression-ratio) |
|---|---|---|
| [CSV](#csv) | 3.00 TB | 1.00x |
| CSV + [zlib](#zlib) | 1.15 TB | 2.60x |
| CSV + [zstd](#zstd) -3 | 980.12 GB | 3.06x |
| CSV + zstd -19 | 775.90 GB | 3.87x |
| [Columnar](#columnar-storage), previous layout | 662.70 GB | 4.53x |
| Columnar, best [lossless](#lossless-and-lossy) | 540.23 GB | 5.55x |
| Columnar, best + minute precision sign-ins ([lossy](#lossless-and-lossy)) | 513.52 GB | 5.84x |

**[Search](#search) steps**, read the same way as the [1 MB table](#current-version-1-mb-11316-rows): each row tests one change against the best configuration so far, and only *kept* changes carry forward.

| Pass | Change | Size | Ratio | Result |
|---|---|---|---|---|
| | Previous layout | 662.70 GB | 4.53x | |
| 1 | [Split ObjectId](#splitting-the-objectid) | 659.89 GB | 4.55x | kept |
| 1 | [Suburb + postcode dictionary](#suburb-and-postcode-together) | 659.79 GB | 4.55x | kept |
| 1 | [Bit-packed](#bit-packed-indices) dictionary indices | 650.69 GB | 4.61x | kept |
| 1 | [Delta-of-delta](#differences-of-differences) sign-ins | 652.81 GB | 4.60x | dropped |
| 1 | [zstd](#zstd) -19 | 607.98 GB | 4.93x | kept |
| 1 | [Sort](#sorting) by `(suburb, id)` | 571.12 GB | 5.25x | kept |
| 1 | Sort by `(suburb, name)` | 628.72 GB | 4.77x | dropped |
| 1 | Insertion order | 540.23 GB | 5.55x | kept |
| 2 | Delta-of-delta sign-ins | 543.85 GB | 5.52x | dropped |
| 2 | Sort by `(suburb, id)` | 571.12 GB | 5.25x | dropped |
| 2 | Sort by `(suburb, name)` | 628.72 GB | 4.77x | dropped |

Pass 2 kept nothing. The best [lossless](#lossless-and-lossy) configuration is the same as at 1 MB: insertion order, split ObjectId, suburb + postcode dictionary, bit-packed indices, zstd level 19. It averages 15.9 bytes per row, compared with 88.3 bytes per row for CSV.

Per column, best lossless configuration:

| Column | Encoded | Compressed | Share | Bytes per row |
|---|---|---|---|---|
| `id.time` | 49.82 GB | 34.69 GB | 6% | 1.02 |
| `id.machine` | 12.74 GB | 12.74 GB | 2% | 0.38 |
| `id.counter` | 121.00 GB | 57.20 GB | 11% | 1.68 |
| `name` | 51.57 GB | 51.30 GB | 9% | 1.51 |
| `username` | 548.46 GB | 205.88 GB | 38% | 6.06 |
| `last_signin` | 140.55 GB | 135.73 GB | 25% | 4.00 |
| `suburb+postcode` | 42.79 GB | 42.70 GB | 8% | 1.26 |

### Summary across versions

| Version | [CSV](#csv) + [zstd](#zstd) -19 | [Columnar](#columnar-storage), best [lossless](#lossless-and-lossy) |
|---|---|---|
| Earlier, random data, 3 TB projected | not measured | 3.46x (868 GB) |
| Current, 1 MB | 3.48x | 4.62x |
| Current, 3 TB projected | 3.87x (776 GB) | 5.55x (540 GB) |

At 3 TB the current best lossless layout is 328 GB (38%) smaller than the earlier version's result and 236 GB (30%) smaller than CSV compressed with zstd level 19.

## Findings

Percentages are reductions in total compressed size relative to the previous step. Where the two runs differ, both are given.

1. **Data realism has the largest effect.** With the [previous layout](#search) unchanged, replacing random ids and postcodes with structured ones raised the [ratio](#compression-ratio) from 3.46x to 4.53x at 3 TB, and from 2.98x to 3.96x at 1 MB. [CSV](#csv) with [zstd](#zstd) level 3 also improved, from 2.24x to 3.06x at 3 TB. Benchmarks on uniformly random fields understate what any format achieves on production data, because random data has maximum [entropy](#entropy).

2. **The ratio increases with sample size.** The best [lossless](#lossless-and-lossy) configuration reaches 4.62x at 1 MB and 5.55x on the 100 MB sample. The likely causes are fixed costs, such as [dictionary](#dictionary-encoding) entries, being spread over more rows, and [zstd](#zstd) finding more repeated content within each column. The 1 MB run is therefore not a reliable predictor of the large scale result.

3. **[zstd](#zstd) level 19 is the largest gain from a single setting**: 8.4% at 1 MB and 6.6% at 3 TB. It applies equally to the row baseline, where it raises [CSV](#csv) from 3.06x to 3.87x at 3 TB, so it does not account for the gap between row and [columnar](#columnar-storage) storage.

4. **[Sort order](#sort-key) is the largest gain from the layout.** At 3 TB, sorting by `(suburb, id)` instead of `(suburb, last_signin)` saved 6.1%, and insertion order saved a further 5.4%. At 1 MB, `(suburb, id)` made the output larger and only insertion order helped. Insertion order was the best sort key in both runs. Grouping by suburb reduces the suburb column almost to zero, but it scatters ids and creation times. With realistic [ObjectIds](#objectid), preserving their order is worth more than clustering a column with few distinct values.

5. **[Sort key](#sort-key) and column encoding interact.** [Splitting the ObjectId](#splitting-the-objectid) saved 0.4% at 3 TB while rows were sorted by suburb, and was dropped at 1 MB under the same sort key. At 1 MB, after the change to insertion order, splitting saved 5.2%, because adjacent ids then share a timestamp prefix and counter sequence. A [greedy search](#greedy-search) with a single pass misses this, which is why the [search](#search) repeats until a pass keeps nothing.

6. **[Delta-of-delta](#delta-of-delta) made the output larger in both runs** (0.4% at 1 MB, 0.6% at 3 TB). It is effective for timestamps that arrive at a regular interval, such as metrics. Sign-in times here are random within each account's lifetime, so second-order differences are larger than first-order ones.

7. **[Bit-packing](#bit-packing) and the composite [dictionary](#dictionary-encoding) gave small gains.** Bit-packing saved 0.4% at 1 MB and 1.4% at 3 TB. The [suburb + postcode dictionary](#suburb-and-postcode-together) saved 0.5% at 1 MB and 0.02% at 3 TB. In insertion order the `name` and `suburb+postcode` index columns are close to random, so [zstd](#zstd) reduces them by less than 1%, and the bit-packed indices are already close to the minimum size for that data.

8. **Minute precision for `last_signin` saves 4.1% at 1 MB and 4.9% at 3 TB.** This is [lossy](#lossless-and-lossy) and only appropriate if second precision is not required. Let's be honest, they probably didn't use it in the Woolworths data because it's not required.

## Project layout

| Path | Purpose |
|---|---|
| `src/compression.gleam` | Entry point, search and report |
| `src/compression/person.gleam` | `Person` type, data generator, CSV export |
| `src/compression/columnar.gleam` | Column encoders and decoders, `Options`, sort keys |
| `src/compression/codec.gleam` | zlib and zstd wrappers |
| `src/compression/size.gleam` | Parsing and formatting of byte sizes |
| `src/compression_ffi.erl` | Erlang bindings for zlib, zstd and command line arguments |
| `test/compression_test.gleam` | Round trip, encoding and generator tests |

## Glossary

### Bit-packing

Storing each number in exactly as many bits as the largest value needs, packed end to end, instead of rounding each one up to whole bytes. See [Bit-packed indices](#bit-packed-indices). [Parquet reference](https://parquet.apache.org/docs/file-format/data-pages/encodings/#run-length-encoding--bit-packing-hybrid-rle--3).

### ClickHouse

An open source [columnar](#columnar-storage) database designed for analytics. It lets each column choose its own compression codecs, such as Delta and DoubleDelta. [ClickHouse column codecs](https://clickhouse.com/docs/sql-reference/statements/create/table#column_compression_codec).

### Columnar storage

Storing a table one column at a time instead of one row at a time. Values in a column share a type and often repeat, so they compress much better together. See [Storing by column](#storing-by-column). [Wikipedia](https://en.wikipedia.org/wiki/Column-oriented_DBMS).

### Compression ratio

Original size divided by compressed size. A ratio of 5.55x means the compressed data is 5.55 times smaller than the original, or about 18% of its size. [Wikipedia](https://en.wikipedia.org/wiki/Data_compression_ratio).

### CSV

Comma separated values: a plain text table with one record per line and fields separated by commas. It is used here as the uncompressed, row-oriented baseline. [Wikipedia](https://en.wikipedia.org/wiki/Comma-separated_values).

### Delta encoding

Storing the difference from the previous value instead of the value itself. See [Differences between rows](#differences-between-rows). [Wikipedia](https://en.wikipedia.org/wiki/Delta_encoding).

### Delta-of-delta

[Delta encoding](#delta-encoding) applied twice: storing the change in the difference between consecutive values. Called DoubleDelta in [ClickHouse](#clickhouse). See [Differences of differences](#differences-of-differences). [ClickHouse DoubleDelta](https://clickhouse.com/docs/sql-reference/statements/create/table#doubledelta).

### Dictionary encoding

Storing each distinct value once and replacing every occurrence with a small index. See [Dictionaries](#dictionaries). [Parquet reference](https://parquet.apache.org/docs/file-format/data-pages/encodings/#dictionary-encoding-plain_dictionary--2-and-rle_dictionary--8).

### Entropy

The amount of real information in data, which sets a lower limit on how small it can be compressed. Truly random data has maximum entropy and cannot be compressed at all. [Wikipedia](https://en.wikipedia.org/wiki/Entropy_(information_theory)).

### Greedy search

A search that tries one change at a time and keeps it only if it improves the result, without looking further ahead. It is simple and fast, but it can miss changes that only help in combination. Also called hill climbing. [Wikipedia](https://en.wikipedia.org/wiki/Hill_climbing).

### ISO 8601

The international standard text format for dates and times, for example `2026-08-12T17:37:45Z`. [Wikipedia](https://en.wikipedia.org/wiki/ISO_8601).

### Lossless and lossy

Lossless compression returns exactly the original data when decompressed. Lossy compression throws some detail away, such as rounding timestamps to the minute, in exchange for a smaller size. [Wikipedia](https://en.wikipedia.org/wiki/Lossy_compression).

### ObjectId

The 12 byte identifier MongoDB assigns to each record: a 4 byte timestamp, a 5 byte random value fixed per process, and a 3 byte counter. It is usually written as 24 hexadecimal characters. See [Splitting the ObjectId](#splitting-the-objectid). [MongoDB documentation](https://www.mongodb.com/docs/manual/reference/method/ObjectId/).

### Parquet

An open [columnar](#columnar-storage) file format widely used for analytics data. It stores data in [row groups](#row-group), each holding one chunk per column, and supports [dictionary](#dictionary-encoding), [bit-packing](#bit-packing) and [delta](#delta-encoding) encodings. [Apache Parquet](https://parquet.apache.org/docs/file-format/).

### Row group

A block of rows in a [Parquet](#parquet) file, typically 128 MB to 1 GB, within which each column is stored and compressed separately. [ClickHouse](#clickhouse) has a similar unit called a part. [Parquet concepts](https://parquet.apache.org/docs/concepts/).

### Sort key

The column or columns used to order rows before they are stored, written as `ORDER BY (suburb, id)` in [ClickHouse](#clickhouse). Rows with similar values end up next to each other, which helps compression. See [Sorting](#sorting).

### Synthetic data

Artificially generated data that imitates the shape of real data. It is used here so that no real personal information is involved. [Wikipedia](https://en.wikipedia.org/wiki/Synthetic_data).

### Unix time

A point in time stored as the number of seconds since 1 January 1970 UTC. [Wikipedia](https://en.wikipedia.org/wiki/Unix_time).

### Varint

Variable length integer: a number stored in as few bytes as it needs, with 7 bits of the value per byte. See [Small integers](#small-integers). [Protocol Buffers reference](https://protobuf.dev/programming-guides/encoding/#varints).

### Zigzag encoding

A mapping from signed to unsigned numbers (0, -1, 1, -2, 2 become 0, 1, 2, 3, 4) so that small negative numbers stay small as [varints](#varint). See [Negative numbers](#negative-numbers). [Protocol Buffers reference](https://protobuf.dev/programming-guides/encoding/#signed-ints).

### zlib

A widely used general purpose compression library implementing DEFLATE, the same algorithm used by gzip and zip. [zlib.net](https://www.zlib.net/).

### zstd

Zstandard, a general purpose compressor from Meta. It is faster than zlib and usually compresses better, with levels from 1 (fast) to 22 (smallest). [Zstandard](https://facebook.github.io/zstd/).
