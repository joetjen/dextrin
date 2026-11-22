# Protocol Buffers to DXNS (T680)

Status: design, 2026-11-22; questions open for Jan (below). Nothing is
built.

Jan, 2026-11-17: convert schemas to DXNS with a mix task, an npm script
and a PHP command; for Protobuf the schema language is `.proto` files:
proto2, proto3 and editions (2023, 2024). The converter follows
[typespec.md](typespec.md)'s decisions where they apply: types only (no
services), logical types, messages as `%schema`, unknown options kept in
`meta`, deprecation carried over, what can't be said reported and
`--strict` failing on it.

The goal is [schema-superset.md](schema-superset.md)'s: a converted
schema accepts and refuses the same values as the original, the values
read as DXN reads a message (below).

## The tools

| Where | Command |
|---|---|
| Elixir | `mix dextrin.from_proto FILE... [--proto-path DIR]... [--out FILE] [--strict]` |
| Node | `npx dextrin from-proto ...`, the same options |
| PHP | `bin/dextrin from-proto ...`, the same options |
| Library | `Dextrin.Convert.Proto.to_dxns(sources, opts)` and its ports: the DXNS document and the list of what is not exact |

- An `import` resolves among the files given and under each
  `--proto-path`, as `protoc -I` does; nothing is fetched.
  `google/protobuf/*.proto` (the well-known types) are built in.
- One `.dxns` document holds every message and enum of the files given,
  each under its package as the namespace (`package acme.shop;` makes
  `acme.shop/Order`), nested ones dotted (`acme.shop/Order.Line`).
  Imported files' types are converted only as far as the given ones use
  them.

## A message's values as DXN values

Protobuf's wire format isn't self-describing, so "the same values"
means a message as a DXN value, the way a bridge or a generated DXN
reader would carry it (TypeSpec's Q2, "logical"):

| Protobuf | DXN |
|---|---|
| a message | a struct named by its full name (`%acme.shop/Order{...}`), fields by name |
| `int32`, `sint32`, `sfixed32` / `uint32`, `fixed32` | integer in the int32 / uint32 range |
| `int64`, `sint64`, `sfixed64` / `uint64`, `fixed64` | integer in the int64 / uint64 range (not ProtoJSON's strings) |
| `float` / `double` | float, single precision / float |
| `bool`, `string`, `bytes` | boolean, string, bytes |
| an enum value | a keyword, its name (`:RED`); see Q2 |
| `repeated T` / `map<K, V>` | list / map |
| `google.protobuf.Timestamp` / `Duration` | datetime / duration |
| the wrappers (`Int32Value`, `StringValue`, ...) | the value or nil |
| `Struct` / `Value` / `ListValue` / `NullValue` | map of string to any / any / list / nil |
| `Empty`, `FieldMask`, `Any` | a struct with no fields / list of strings / any struct (a DXN value names its own struct) |

## The mapping

### Messages and fields

| `.proto` | DXNS |
|---|---|
| `message Order {...}` | `Order: %schema{...}` (TypeSpec's Q3) |
| a nested message or enum | its own named entry, `Order.Line`, in the same namespace |
| a field with explicit presence (proto2 `optional`, proto3 `optional`, any message field, a `oneof` member, editions `EXPLICIT`) | `name?: T` |
| a field with implicit presence (proto3 scalar without `optional`, editions `IMPLICIT`) | `name: %field{type: T, default: zero}`, the type's zero value as Protobuf has it (`0`, `""`, `false`, the enum's first value) |
| proto2 `required`, editions `LEGACY_REQUIRED` | `name: T` |
| `repeated T` | `name: %field{type: {:list-of T}, default: []}` |
| `map<K, V>` | `name: %field{type: {:map-of K V}, default: %{}}` |
| `[default = v]` (proto2) | `%field{default: v}` |
| `oneof kind { A a = 1; B b = 2; }` | each member `a?: A`, `b?: B`, and at most one present: see Q3 |
| `reserved 2, 15 to 20; reserved "old";` | kept in the schema's `meta` (`proto-reserved`): no value is checked against them |
| field numbers | `%field{meta: %{"proto-number" => 3}}`, so a generator or bridge can use them; see Q4 |
| `[json_name = "x"]` | `meta` (`proto-json-name`) |
| `[deprecated = true]` on a field, message, enum or value | `deprecated: true` (DXNS §1b) |
| proto2 `group` | a nested message, as protoc treats it; reported, since groups are deprecated |
| proto2 `extend Order { ... }` | the fields joined into `Order` when it is among the files given; otherwise reported |
| `extensions 100 to 199;` | reported, kept in `meta`: other files may add fields there, which a converted schema refuses unless it is open (see Q5) |
| any other option, custom options included | `meta`, under its full name |

### Enums

| `.proto` | DXNS |
|---|---|
| `enum Color { RED = 0; GREEN = 1; }` | `Color: {:enum :RED :GREEN}`, numbers in `meta` |
| an open enum (proto3, editions `OPEN`) | also takes an unknown number: `{:any-of {:enum :RED :GREEN} :int32}` (see Q2) |
| `option allow_alias = true` | each alias a value of the enum |
| `reserved` values and names | `meta` |

### Validation rules (protovalidate)

`buf.validate` options are the de-facto way to constrain values in
`.proto` files. See Q6.

| protovalidate | DXNS refine |
|---|---|
| `string.min_len`, `max_len`, `len`, `min_bytes`, `max_bytes`, `pattern`, `prefix`, `suffix`, `contains` | `min-length`, `max-length`, `min-bytes`, `max-bytes`, `pattern` (prefix, suffix and contains written as patterns) |
| `string.email`, `hostname`, `ip`, `ipv4`, `ipv6`, `uri`, `uri_ref`, `uuid`, `address` | `format:` |
| numbers' `const`, `in`, `not_in`, `lt`, `lte`, `gt`, `gte` | `{:const}`, `{:enum}`, `{:not {:enum}}`, `exclusive-max`, `max`, `exclusive-min`, `min` |
| `finite` (float, double) | `finite: true` |
| `bytes.min_len`, `max_len`, `len`, `pattern` | `min-length`, `max-length`, `pattern` |
| `repeated.min_items`, `max_items`, `unique` | `min-count`, `max-count`, `unique` |
| `map.min_pairs`, `max_pairs`, `keys`, `values` | `min-count`, `max-count`, the key and value types refined |
| `timestamp.lt`, `gt`, `lt_now`, `gt_now`, `within`; `duration` ranges | `min`/`max` on datetime and duration; `lt_now`, `gt_now` and `within` reported (schema-superset.md's `before-now`/`within` aren't built) |
| `required` | the field made required |
| `cel` expressions | `meta`, reported |

## What can't be exact

- Protobuf accepts unknown fields (kept and passed on); a converted
  `%schema` keeps unknown fields too, as DXN structs do unless the
  decode is strict. The same, so not reported.
- `oneof` until Q3 is settled.
- `extensions` ranges filled by files not given.
- CEL rules and the time rules relative to now.
- The wire-level features (`packed`, `DELIMITED`, `utf8_validation =
  NONE`): they change bytes, not values; kept in `meta`.

## Questions for Jan

1. **Messages as `%schema`**, named `package/Message`, fields by name?
   Recommended: yes, as you decided for TypeSpec (Q3 there). A `%shape`
   would fit ProtoJSON data, which carries no names.
2. **Enum values as keywords** (`:RED`), and open enums also take an
   unknown `:int32`? Recommended: yes. Keywords are how DXN writes a
   name, and an open enum keeps numbers it doesn't know, which `{:any-of
   ...}` says. The alternative is ProtoJSON's strings.
3. **`oneof`**: DXNS can't say "at most one of these fields".
   schema-superset.md proposed refine `exclusive: [[a b]]` (at most one)
   and `one-required: [[a b]]` (exactly one); neither is built.
   Recommended: build `exclusive` in DXNS (Elixir, Node, PHP, VS Code,
   the code generators), as G1-G11 were, then convert `oneof` to it.
   Without it, members convert as optional fields and the "at most one"
   is reported.
4. **Field numbers in `meta`** (`proto-number`)? Recommended: yes. They
   check nothing, but a later generator or bridge (DXN <-> Protobuf)
   needs them, and `meta` is where TypeSpec's extras went. Reserved
   numbers go in the schema's `meta` likewise.
5. **Extension ranges**: a message with `extensions 100 to 199` takes
   fields other files declare. Recommended: convert the extensions found
   among the files given into the message, and report the range.
   Converted structs keep unknown fields anyway, unless decoded strictly.
6. **protovalidate (`buf.validate`) rules in the first round?**
   Recommended: yes, the table above. They are the only value
   constraints `.proto` files carry, and most map one to one. CEL stays
   in `meta`.
7. **Tests**: protobuf's own test protos (`unittest*.proto`,
   `test_messages_proto2/3.proto`, editions' test files) and
   protovalidate's conformance protos, vendored (both BSD-3 / Apache-2.0
   licensed), each converted and compiled; plus fixtures for the choices
   above. Recommended: yes, as the JSON Schema suite is for T674.

## The parser

Written by hand in Elixir, Node and PHP from the language specification
(protobuf.dev: the proto2, proto3 and editions grammars), as the CDDL
parser is (design/cddl.md). It reads the whole language (services
included, then dropped), so any valid `.proto` file converts, and a
parse error names the line, the column and what was expected. Comments
right above a message, field or enum value become its description, as
the docs generator reads DXNS comments.
