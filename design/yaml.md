# JSON Schema written in YAML (T675)

Status: built in Elixir, 2026-11-26 (`Dextrin.Convert.Yaml`, read by
`mix dextrin.from_json_schema` for `.yaml` and `.yml` files); ported to
node, not yet merged; PHP is next.

## Decisions (Jan, 2026-11-25)

- Dextrin reads YAML with a reader of its own, YAML 1.2 with the core
  schema. No third-party YAML library, in any of the three
  implementations: the Elixir one would be the first runtime
  dependency besides `decimal` and `ichor_runtime`.
- A mapping keeps the order its keys are written in, as the JSON
  reader does: properties become fields in that order.

## Scope

JSON Schema is written in YAML about as often as in JSON, and
OpenAPI's schemas nearly always are. T675 is the first of these: a JSON
Schema document (MongoDB's `$jsonSchema` included) written in YAML is
converted exactly as the same document written in JSON
([json-schema.md](json-schema.md)). Nothing in the mapping changes.

- **The reader turns YAML text into the value JSON would have**: maps
  with string keys in written order, lists, strings, integers, floats,
  booleans and `nil`. It is the same shape `JsonSchema.decode_json/1`
  answers, so the converter does not know which it was given.
- **The converter takes a source as YAML when its name ends in `.yaml`
  or `.yml`.** `--schemas DIR` finds `.json`, `.yaml` and `.yml` files,
  and a `$ref` may point from one kind to the other.
- **The tool is the existing one**, `mix dextrin.from_json_schema`
  (later `from-json-schema` in node and PHP): a YAML schema is a JSON
  Schema, and a second command for it would be the same command.
- **Out of this step**: OpenAPI documents (their `components/schemas`,
  `nullable`, and the 3.0 dialect), and YAML data to DXN. Both would
  build on this reader.

## What the reader reads

YAML 1.2.2, as the yaml-test-suite tests it, but for the parts below.

| Construct | Read? |
|---|---|
| Block mappings and sequences, compact (`- a: 1`) and nested | yes |
| Flow mappings and sequences, over several lines, a trailing comma | yes |
| A single pair in a flow sequence, `[a: 1]` | yes, a map of one entry |
| Plain, single- and double-quoted scalars, over several lines (folded) | yes |
| Every double-quoted escape, `\uXXXX` surrogate pairs joined as JSON does | yes |
| Literal `\|` and folded `>` block scalars, chomping and indentation indicators | yes |
| Comments | yes, and dropped |
| `---` and `...`, a `%YAML 1.2` and a `%TAG` directive | yes |
| Anchors and aliases | yes, an alias is a copy of its node (below) |
| The tags `!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq`, `!!map` and `!` | yes |
| JSON itself | yes: YAML 1.2 is a superset of JSON, and the reader reads every file of the JSON-Schema-Test-Suite as JSON does |

### Resolution: the core schema

A plain scalar is resolved by YAML 1.2's core schema (10.3.2), and only
by it:

| Written | Value |
|---|---|
| `null`, `Null`, `NULL`, `~`, nothing | `nil` |
| `true`, `True`, `TRUE`, `false`, `False`, `FALSE` | a boolean |
| `[-+]?[0-9]+`, `0o[0-7]+`, `0x[0-9a-fA-F]+` | an integer, of any size |
| `[-+]?(\.[0-9]+\|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?` | a float |
| anything else, and every quoted or block scalar | a string |

So `yes`, `on` and `2001-12-14` are strings, as in 1.2 and unlike 1.1.

### Keys

- **A key is a string.** JSON's are, and JSON Schema's keywords and
  property names are. A plain key that resolves to something else is
  the string as written: `200:` is `"200"`, `true:` is `"true"`, as
  OpenAPI's response codes need.
- **A key is written once in a mapping**, as YAML requires: a second
  one is an error at its own position. `1` and `"1"` are the same key.

### Anchors and aliases

An alias is read as a copy of the node its anchor names. The value is a
tree, as DXN values are (schema-superset.md, "Out on purpose": graphs
are not values); what a reader of YAML sees is the same.

- An alias to an anchor not yet complete, which is a cycle, is an
  error. So is an alias to an anchor not defined.
- Aliases are counted: a document whose aliases would copy more than a
  million nodes in all is refused. A few lines of YAML can otherwise
  stand for more nodes than memory holds (the "billion laughs").

## What the reader refuses

Each with the line and column where it starts, and a message saying
what to write instead.

| Construct | Why |
|---|---|
| A mapping or a sequence as a key, `? ` explicit keys | a JSON key is a string |
| An alias as a key | the same |
| Any other tag (`!!binary`, `!!timestamp`, `!!set`, `!local`, ...) | no JSON value means it; JSON Schema reads none of them |
| A value its tag does not take (`!!int abc`) | |
| `.inf`, `-.inf`, `.nan` | no JSON value |
| `<<` as a plain key | YAML 1.1's merge key, which 1.2 does not have: reading it as a key would put an unknown `<<` keyword into the schema. Quote it to mean the string |
| More than one document in a file | one file, one schema. `Dextrin.Convert.Yaml.decode_all/1` reads them all |
| A `%YAML` directive for 1.0 or 1.1, or for 2.0 and later (1.3 and the like are read as 1.2) | 1.1 resolves `yes`, `on` and octals differently |
| A tab in indentation, before a compact collection after `- `, or in a block scalar's indentation | YAML forbids it |
| Anything else YAML calls an error | |

## Errors

A reader error is `{:error, "LINE:COLUMN: message"}`, both counted from
1, as Dextrin's other readers count. The converter prefixes the source's
name: `order.yaml:3:7: a key is written once in a mapping: "id"`.

## Testing

- **The yaml-test-suite** (MIT, release `data-2022-01-17`, 402
  cases; the reader passes all but the 33 it refuses on purpose:
  explicit keys, other tags, aliases as keys and `%YAML 1.1`), vendored
  into test/fixtures/yaml-test-suite with its licence: only each case's
  name, `in.yaml`, `in.json` and `error` files.
  - A case with `in.json` is read to the same values, keys in the same
    order.
  - A case with `error` is refused.
  - Every other case is read or refused, never a crash.
  - What the reader refuses on purpose (the table above) is listed in
    test/fixtures/yaml-test-suite-exceptions.txt, by reason. A listed
    case that passes fails the test, so the list stays true.
- **Every file of the JSON-Schema-Test-Suite**, already vendored, read
  as YAML equals the file read as JSON.
- **A property test**: generated JSON-like values written as block YAML
  read back the same.
- **Unit tests** per construct, and for the converter: a schema in YAML
  converts to the same DXNS as the schema in JSON.
