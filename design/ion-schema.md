# Ion Schema to DXNS (T681)

Status: design, 2026-11-22; questions open for Jan (below). Nothing is
built.

Jan, 2026-11-17: convert schemas to DXNS with a mix task, an npm script
and a PHP command; for Amazon Ion the schema language is Ion Schema
(ISL 1.0 and 2.0). The converter follows
[json-schema.md](json-schema.md)'s and [typespec.md](typespec.md)'s
decisions where they apply: logical types, what can't be said kept in
`meta` and reported, `--strict` failing on it.

The goal is [schema-superset.md](schema-superset.md)'s: a converted
schema accepts and refuses the same values as the original, the values
read as DXN reads Ion's (below).

## The tools

| Where | Command |
|---|---|
| Elixir | `mix dextrin.from_ion_schema FILE... [--schemas DIR] [--out FILE] [--strict]` |
| Node | `npx dextrin from-ion-schema ...`, the same options |
| PHP | `bin/dextrin from-ion-schema ...`, the same options |
| Library | `Dextrin.Convert.IonSchema.to_dxns(sources, opts)` and its ports |

- A schema's `imports` resolve by `id` among the files given and those
  under `--schemas DIR` (the id is the path relative to it, as the ISL
  reference authority does); nothing is fetched.
- Each schema document becomes one `.dxns` document; the named types of
  imported schemas are converted with it, under a namespace from their
  id (`acme/shop.isl` makes `acme.shop/`).

## Ion's values as DXN values

| Ion | DXN |
|---|---|
| `null`, typed nulls (`null.int`, ...) | nil (the type of a typed null is lost; see "What can't be exact") |
| `bool`, `int`, `float`, `decimal` | boolean, integer, float, decimal |
| `timestamp` | datetime with an offset; local-datetime for Ion's unknown offset `-00:00`; date for a day-precision timestamp (see Q3) |
| `string` / `symbol` | string / keyword (see Q2) |
| `blob` / `clob` | bytes / bytes |
| `list` / `sexp` | list / tuple |
| `struct` | map (Ion structs may repeat a field name: see "What can't be exact") |
| annotations (`a::v`) | none in DXN (see Q1) |

## The mapping

### Types

| ISL | DXNS |
|---|---|
| `type::{name: T, ...}` | named entry `T: ...` |
| `type: int` (a core type) | `:integer`; `bool` `:boolean`; `float` `:float`; `decimal` `:decimal`; `string` `:string`; `symbol` `:keyword`; `blob` `:bytes`; `clob` `:bytes`, reported; `timestamp` `{:any-of :datetime :local-datetime :date}`; `list` `{:list-of :any}`; `sexp` `{:tuple-of-all :any}`; `struct` `{:map-of :any :any}` |
| `text`, `lob`, `number` | `{:any-of :string :keyword}`, `:bytes`, `{:any-of :integer :float :decimal}` |
| `any` / `nothing` | `:any` without nil / `:never`; `$any` `:any` |
| `$null`, `$int`, ... (the `$` types take typed nulls) | `{:nilable T}` |
| `nullable::int` (ISL 1.0), `$null_or::int` (2.0) | `{:nilable :integer}` |
| `all_of`, `any_of`, `one_of`, `not` | `{:all-of}`, `{:any-of}`, `{:one-of}`, `{:not}` |
| `valid_values: [a, b, range::[1, 5]]` | `{:enum a b}`, ranges `{:refine ... %{min: 1, max: 5}}`, joined with `{:any-of}`; `exclusive::` gives `exclusive-min`/`exclusive-max`; `min`/`max` for an open end |
| an inline type (`type::{...}` anonymous, or `{...}` in a field) | an inline type expression; a struct an inline `%shape` |

### Structs

| ISL | DXNS |
|---|---|
| `fields: {a: int, b: {type: string, occurs: required}}` | `%shape{a?: :integer, b: :string}`: fields are optional unless `occurs: required` (ISL's default) |
| `occurs: optional` / `required` / `range::[0, 3]` | `?` / required / a repeated field: see "What can't be exact" |
| `fields: closed::{...}` (2.0), `content: closed` (1.0) | `- *` |
| `field_names: T` (2.0) | `* T => :any` with `- *` beside it, as JSON Schema's `propertyNames` converts |
| `container_length` | `min-count`/`max-count` |

### Lists and s-expressions

| ISL | DXNS |
|---|---|
| `element: T` | `{:list-of T}`, `{:tuple-of-all T}` on a sexp |
| `ordered_elements: [A, {type: B, occurs: optional}, ...]` | `{:list-items A {:repeat B 0 1} ...}`; on a sexp, see "What can't be exact" |
| `contains: [a, b]` | refine `contains:` for each value, joined with `{:all-of}` |
| `container_length: range::[1, max]` | `min-count`, `max-count` |
| `element: {type: T, distinct}` (2.0 `distinct::`) | `unique: true` |

### Scalars

| ISL | DXNS refine |
|---|---|
| `codepoint_length`, `byte_length` (lobs), `utf8_byte_length` | `min-length`/`max-length`, `min-length`/`max-length` on bytes, `min-bytes`/`max-bytes` |
| `regex: "..."` (with `i::`, `m::`) | `pattern: @regex(flags) "..."`, ISL's regex subset translated as json-schema.md's Q8 |
| `precision`, `exponent` (2.0), `scale` (1.0) | `min-precision`/`max-precision`, `min-exponent`/`max-exponent`; `scale` as the negated exponent |
| `timestamp_precision: range::[day, second]` | the DXN type chosen by precision; finer limits reported |
| `timestamp_offset: ["+00:00"]` | `offsets:` is not built (schema-superset.md §5); reported, kept in `meta` |
| `ieee754_float: binary32` (2.0) | `float32: true`; `binary16` reported |
| `valid_values` on timestamps | `min`/`max` on datetime |

### Annotations, open content, and the rest

| ISL | DXNS |
|---|---|
| `annotations: [a, b]` (on values) | see Q1 |
| user-reserved fields (`user_reserved_fields`), open content in a type | `meta` |
| `schema_header`/`schema_footer` | the header's open content in the document's `meta` |
| `imports: [{id: ..., type: T, as: U}]` | the imported type, renamed as `as:` says |

## What can't be exact

- Ion annotations on values (until Q1 is settled).
- A typed null's type (`null.int` versus `null.string`): DXN's nil is one
  value. `$int` taking `null.int` but refusing `null.string` becomes
  `{:nilable :integer}`, which takes either; reported.
- Ion structs that repeat a field name, and `occurs` above one on a
  field: a DXN map has each key once.
- `ordered_elements` on a sexp: `{:list-items}` stands for lists only.
- `timestamp_offset`, finer `timestamp_precision` limits, `binary16`.
- clob's "text in bytes" meaning.

## Questions for Jan

1. **Annotations on values.** Ion values may carry annotations
   (`USD::12.50`), and ISL can require or forbid them. DXN has no value
   annotations. Recommended: report the `annotations` constraint and keep
   it in `meta`. A DXN reading of annotated Ion would need a convention,
   such as an annotated value as a custom tag `@USD 12.50M`, which is
   bridge territory. The alternative is to decide that convention now and
   convert `annotations: required::[USD]` to `{:tagged USD ...}`.
2. **Symbols as keywords?** Recommended: yes. Both are interned names.
   `text` then is `{:any-of :string :keyword}`.
3. **Timestamps**: Ion's timestamp has a precision from year to fraction
   and an optional offset. Recommended: `timestamp` converts to
   `{:any-of :datetime :local-datetime :date}`, and
   `timestamp_precision` narrows it (day or coarser `:date`; finer a
   datetime). Year- and month-precision timestamps have no DXN type:
   reported.
4. **Structs as `%shape`**, never `%schema`? Recommended: yes. Ion
   structs carry no type name, as CBOR maps and JSON objects don't.
5. **The Ion text reader**: ISL documents are Ion text. None of the
   three libraries reads Ion, so the converter brings a reader of Ion
   text (long strings, symbols, sexps, annotations, typed nulls,
   timestamps, decimals, blobs, clobs), hand-written in each library like
   the CDDL and Protobuf parsers, with no new dependency. Recommended:
   yes, for Ion text only; Ion binary isn't needed to read schemas.
6. **Tests**: amazon-ion/ion-schema-tests (Apache-2.0), vendored. Each
   ISL file converted and compiled, and its `should_accept_as_valid` /
   `should_reject_as_invalid` values read as DXN and checked, with
   exceptions listed by reason as for the JSON Schema suite. Recommended:
   yes.
