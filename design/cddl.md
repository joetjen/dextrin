# CDDL to DXNS (T679)

Status: design, 2026-11-22; questions open for Jan (below). Nothing is
built.

Jan, 2026-11-17: convert schemas to DXNS with a mix task, an npm script
and a PHP command; for CBOR the schema language is CDDL (RFC 8610,
with RFC 9165's control operators and RFC 9682's corrections). The
converter follows the decisions of [json-schema.md](json-schema.md) and
[typespec.md](typespec.md) where they apply: logical types, what can't
be said kept in `meta` and reported, `--strict` failing on it.

The goal is [schema-superset.md](schema-superset.md)'s: a converted
schema accepts and refuses the same values as the original, the values
read as DXN reads CBOR's (below). Where it can't, the converter says so.

## The tools

| Where | Command |
|---|---|
| Elixir | `mix dextrin.from_cddl FILE... [--out FILE] [--root NAME] [--strict]` |
| Node | `npx dextrin from-cddl ...`, the same options |
| PHP | `bin/dextrin from-cddl ...`, the same options |
| Library | `Dextrin.Convert.Cddl.to_dxns(sources, opts)` and its ports: the DXNS document and the list of what is not exact |

- Several files are one CDDL specification, read in the order given
  (CDDL has no imports; RFC 8610 §3.1 concatenates).
- The root is the first rule, as RFC 8610 says, or `--root`.
- The output is one `.dxns` document, written by the formatter, rules in
  the order written.

## CBOR's values as DXN values

CDDL describes CBOR data items (and JSON's, through RFC 8610 §E). A
converted schema checks DXN values, so the mapping rests on how a CBOR
item reads as DXN:

| CBOR | DXN |
|---|---|
| unsigned, negative integer; tags 2, 3 (bignums) | integer |
| byte string | bytes |
| text string | string |
| array | list |
| map | map (a shape where the keys are known) |
| float16, float32, float64 | float |
| false, true, null | false, true, nil |
| undefined, other simple values | no DXN value: refused, reported |
| tag 0 (date/time text), tag 1 (epoch) | datetime |
| tag 4 (decimal fraction) | decimal |
| tag 5 (bigfloat) | no exact DXN type: rational, reported |
| tag 30 (rational, RFC 9581 registry) | rational |
| tag 32 (URI) | uri |
| tag 35 (regexp) | regex |
| tag 37 (UUID) | uuid |
| tags 52, 54 (IP addresses) | ip |
| tag 258 (set) | set |
| tag 1004 (full-date, RFC 8943) | date |
| tag 24 (encoded CBOR) | bytes refined by `encodes` (see Q5) |
| any other tag N | `{:tagged cbor.N T}` (see Q4) |

## The mapping

### The prelude (RFC 8610 Appendix D)

| CDDL | DXNS |
|---|---|
| `any` | `:any` |
| `uint` / `nint` / `int`, `integer` | `{:refine :integer %{min: 0}}` / `{:refine :integer %{max: -1}}` / `:integer` |
| `biguint`, `bignint`, `bigint`, `unsigned` | as `uint`, `nint`, `int`, `uint` (DXN integers have no size) |
| `bstr`, `bytes` / `tstr`, `text` | `:bytes` / `:string` |
| `float16`, `float32`, `float64`, `float16-32`, `float32-64`, `float` | `:float`, refined `float32: true` up to 32 bits; float16's range is reported, not checked |
| `number` | `{:any-of :integer :float}` (not `:number`: CBOR has no decimal or rational there) |
| `bool`, `true`, `false` | `:boolean`, `{:const true}`, `{:const false}` |
| `nil`, `null` | `:nil` |
| `undefined` | `:never`, reported (no DXN value) |
| `tdate`, `time` | `:datetime` |
| `decfrac` | `:decimal` |
| `bigfloat` | `:rational`, reported |
| `uri`, `regexp` | `:uri`, `:regex` |
| `encoded-cbor` | `{:refine :bytes %{encodes: :any}}` |
| `b64url`, `b64legacy`, `eb64url`, `eb64legacy`, `eb16` | `{:refine :string %{encoding: ...}}`; the `e*` tags (21-23, "expected conversion") are hints only, so plain `:bytes`, reported |
| `mime-message`, `cbor-any` | `{:refine :string %{media-type: "message/rfc822"}}`, `:any` |

### Types

| CDDL | DXNS |
|---|---|
| `name = type` | named entry `Name: type` (identifier rules as json-schema.md's Names) |
| `a / b` (type choice) | `{:any-of a b}`; values and literals only: `{:enum ...}` |
| `1`, `-2.5`, `"x"`, `h'01'`, `b64'AQ'`, `'x'` (byte text) | `{:const v}` |
| `1..10`, `1...10` | `{:refine :integer %{min: 1, max: 10}}`, `exclusive-max` for `...`; floats likewise |
| `#6.N(T)` | the DXN type of tag N above, or `{:tagged cbor.N T}` |
| `#0`, `#1`, `#2`, `#3`, `#7.N` | the integer, bytes, text types; simple value N refused unless it is false/true/null |
| `&group`, `&name` | `{:enum ...}` of the group's values |
| `~name` (unwrap a map or array) | inside a map: `includes` (DXNS §4b); inside an array: its items spliced into `{:list-items}` |
| `name<T, U>` (generic rule), `name<int>` (use) | `{:generic [t u] body}`, `{:of Name :integer}` |
| `$name` (type socket), `$name /= t` (plug) | see Q3 |
| `a = b` repeated (`/=` and `//=` extensions) | the choices joined into the one named type |

### Control operators

| CDDL | DXNS |
|---|---|
| `.size N` on bytes, text | `max-length` (bytes) / `max-bytes` (text); `.size (a..b)`: min and max |
| `.size N` on uint | `max: 256^N - 1` |
| `.bits group` | `{:refine :bytes %{bits: [...]}}` on bytes; on uint: refused, reported (no DXNS form for set bits of an integer) |
| `.regexp "re"` | `{:refine :string %{pattern: @regex "^(?:re)$"}}`: XSD regex anchored (CDDL matches the whole text), translated as json-schema.md's Q8 |
| `.pcre "re"` (RFC 9165 §2.1 note) | as `.regexp`, not translated |
| `.cbor T`, `.cborseq T` | `encodes: T`, `encodes-seq: T` (see Q5) |
| `.within T`, `.and T` | `{:all-of a T}` |
| `.lt .le .gt .ge` | `exclusive-max`, `max`, `exclusive-min`, `min` |
| `.eq v`, `.ne v` | `{:const v}`, `{:all-of a {:not {:const v}}}` |
| `.default v` | the field's `%field{default: v}`; elsewhere reported |
| `.cat .det .plus` (RFC 9165) | worked out when converting, both sides literal; otherwise refused |
| `.join` (RFC 9165) | worked out when every part is literal; otherwise refused |
| `.abnf`, `.abnfb` (RFC 9165) | the base type, the grammar kept in `meta` (`cddl-abnf`), reported |
| `.feature "name"` | the type, the feature kept in `meta` (`cddl-feature`) |
| an unknown control | the base type, kept in `meta`, reported |

### Groups: maps and arrays

CDDL's maps are closed by default (RFC 8610 §3.5.1): an entry no group
entry matches is refused. A converted map is therefore a `%shape` with
`- *`, unless the group says what it takes beyond its entries.

| CDDL group entry | In a map `{...}` | In an array `[...]` |
|---|---|---|
| `name: T`, `"name" => T` | field `name: T` | item `T` (the key is a label only) |
| `? name: T` | field `name?: T` | `{:repeat T 0 1}` |
| `1 => T` (an integer, or any non-text key) | see Q1 | item `T` |
| `* tstr => T`, `+ K => T`, `n*m K => T` | `* K => T`; `+` and `n*m` add `min-count`/`max-count` where the count can be told, else reported | `{:repeat T n m}` |
| `K => T` with K a type, not a literal (computed key, exactly one) | `* K => T`, plus `min-count`, reported where not exact | as above |
| `(a, b)` nested group | its entries in place | `{:repeat {:group a b} 1 1}` |
| `? (a, b)`, `* (a, b)` | refused where fields would become optional together; reported | `{:repeat {:group a b} 0 1}`, `... 0 nil}` |
| `a // b` (group choice) | `{:any-of %shape{a ...} %shape{b ...}}` over closed shapes | `{:any-of {:list-items a ...} {:list-items b ...}}` |
| `.default v` on an optional entry | `%field{default: v}` | reported |

A map is a `%shape`, never a `%schema`: CBOR has no struct, and DXNS's
§4a says a shape matches a plain map. A `--structs` flag as in
json-schema.md would only rename; see Q2.

## What can't be exact

- `undefined` and the simple values beyond false/true/null: DXN has
  none.
- Float16's range and precision, bigfloats.
- `.bits` on an unsigned integer.
- `.abnf`/`.abnfb`, kept as text.
- Counted optional groups in a map (`? (a: int, b: int)`: both or
  neither).
- CBOR's map keys of other kinds (a float, an array as a key) where a
  field is needed.

Each is printed as `inexact: PATH: why` and kept in the named type's
`meta`, as the JSON Schema converter does.

## Questions for Jan

1. **Integer keys** (COSE, CWT, every IETF CBOR protocol: `1 => alg`).
   DXNS has no way to say "the key 1 is required": `%shape{1 => T}`
   compiles, but the key isn't a field. That is schema-superset.md §3's
   open gap. Recommended: build it as proposed there, `alg: %field{key:
   1, type: :integer}`. The field name is what code and the docs call
   it, the key is what is written. Done in Elixir, Node, PHP, VS Code
   and the code generators first, as G1-G11 were. Without it, a COSE
   header converts to `* {:const 1} => :integer` and its required keys
   are lost, reported.
2. **Maps as `%shape` only**, no `--structs`? Recommended: yes. CBOR has
   no struct, and a CDDL rule name is not written in the data.
3. **Sockets and plugs** (`$alg`, `$$extensions`, extended by other
   documents). schema-superset.md proposed `{:socket ...}` / `{:plug
   ...}`; neither is built. Recommended: no new form. Everything given
   in one run is one specification, so each socket becomes the named
   type of every plug found; a socket with no plug is `:never` for `$`
   and empty for `$$`, as RFC 8610 §3.9 says, reported so a later
   document can add to it.
4. **Unknown tags**: `#6.N(T)` for a tag DXN has no type for becomes
   `{:tagged cbor.N T}`, the tag named `cbor.N`? Recommended: yes. It
   matches a DXN custom tag of that name, which is how a CBOR-to-DXN
   bridge would carry it.
5. **`.cbor T` and tag 24**: the bytes hold CBOR, and `encodes` checks a
   `.dxnb` document. Recommended: `encodes: T` and say so in the docs:
   a CBOR-to-DXN bridge converts the inner item too. The alternative is
   `:bytes` and a report, which loses the check.
6. **JSON through CDDL** (RFC 8610 §E: the same CDDL describes JSON
   texts). Recommended: no `--json` mode in the first round. The DXN
   reading above holds for JSON as Dextrin decodes it.
7. **Tests**: the RFC 8610 Appendix examples plus the cddl-codegen and
   cddl-rs example corpora (COSE RFC 9052, CWT RFC 8392, EAT,
   SUIT), vendored, each converted file checked by compiling the DXNS
   and running CDDL's own example instances from the RFCs? Recommended:
   yes, as the JSON Schema suite is vendored for T674.

## The parser

CDDL's grammar is RFC 8610 Appendix B (ABNF), amended by RFC 9682 (the
`\` escapes, non-literal text in `.size`, and the like). The Elixir
reference reads it with a parser generated by `mix ichor.gen` from a
grammar in `priv/grammar/cddl.aether`, as `dxn.aether` is; Node and PHP
write it by hand, as their DXN readers are. A parse error names the
line, the column and what was expected. Comments (`;`) and the order of
rules are kept, so a rule's comment becomes the named type's
description, as the docs generator reads DXNS comments.
