defmodule Dextrin.Convert.YamlTest do
  @moduledoc """
  The YAML reader (T675, design/yaml.md): YAML 1.2 read into the values
  JSON would have, keys in written order, and what it refuses -- and a
  JSON Schema written in YAML converted as the same schema in JSON.
  The yaml-test-suite is yaml_suite_test.exs.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Dextrin.Convert.{JsonSchema, Yaml}
  alias Mix.Tasks.Dextrin.FromJsonSchema

  import ExUnit.CaptureIO

  doctest Yaml

  defp yaml(text) do
    {:ok, value} = Yaml.decode(text)
    value
  end

  defp json(text) do
    {:ok, value} = JsonSchema.decode_json(text)
    value
  end

  defp refused(text) do
    {:error, why} = Yaml.decode(text)
    why
  end

  describe "block collections" do
    test "a mapping keeps the order its keys are written in" do
      assert yaml("b: 1\na: 2\nc: 3\n") == json(~s|{"b": 1, "a": 2, "c": 3}|)
    end

    test "mappings and sequences nest by indentation" do
      text = """
      type: object
      properties:
        id:
          type: integer
        tags:
          type: array
          items:
            - type: string
            - type: [string, "null"]
      required:
      - id
      """

      assert yaml(text) ==
               json(
                 ~s|{"type": "object", "properties": {"id": {"type": "integer"}, "tags": {"type": "array", "items": [{"type": "string"}, {"type": ["string", "null"]}]}}, "required": ["id"]}|
               )
    end

    test "a sequence of sequences, compact" do
      assert yaml("- - a\n  - b\n- - c\n") == json(~s|[["a", "b"], ["c"]]|)
    end

    test "a key with nothing after it is null" do
      assert yaml("a:\nb: 1\n") == json(~s|{"a": null, "b": 1}|)
    end
  end

  describe "flow collections" do
    test "over several lines, with a trailing comma" do
      assert yaml("a: [1,\n  2, {x: y,\n  z: [],},\n  ]\n") ==
               json(~s|{"a": [1, 2, {"x": "y", "z": []}]}|)
    end

    test "a single pair in a sequence is a map of one entry" do
      assert yaml("[a: 1, b]") == json(~s|[{"a": 1}, "b"]|)
    end

    test "JSON is YAML" do
      text = ~s|{"a":1,"b":[true,false,null,"x\\u00e9\\ud83d\\ude00"],"c":{"d":-1.5e3}}|
      assert yaml(text) == json(text)
    end
  end

  describe "the core schema" do
    test "null, booleans, integers and floats, as 1.2 writes them" do
      text = """
      - null
      - Null
      - ~
      -
      - true
      - FALSE
      - 12
      - -0
      - 0o17
      - 0xfF
      - 123456789012345678901234567890
      - 1.5
      - .5
      - -1.
      - 1e3
      - +2.5E-2
      """

      assert yaml(text) ==
               [nil, nil, nil, nil, true, false, 12, 0, 15, 255] ++
                 [123_456_789_012_345_678_901_234_567_890, 1.5, 0.5, -1.0, 1000.0, 0.025]
    end

    test "anything else is a string, unlike YAML 1.1" do
      assert yaml("[yes, on, 2001-12-14, 0b11, 1_000, '12', \"true\", 012]") ==
               ["yes", "on", "2001-12-14", "0b11", "1_000", "12", "true", 12]
    end

    test ".inf and .nan are refused: JSON has no such numbers" do
      assert refused("a: .inf") =~ "1:4: "
      assert refused("a: -.Inf") =~ "no JSON value"
      assert refused("[.nan]") =~ "1:2: "
    end
  end

  describe "scalars" do
    test "a plain scalar over several lines is folded" do
      assert yaml("a: one\n  two\n\n  three\nb: x\n") ==
               json(~s|{"a": "one two\\nthree", "b": "x"}|)
    end

    test "double quotes take every escape, single quotes double the quote" do
      assert yaml(~S|["a\tb\x41\u00e9\U0001F600\/\N\_", 'it''s', "x\
        y", 'p

        q']|) == ["a\tbAé😀/\u0085\u00a0", "it's", "xy", "p\nq"]
    end

    test "a literal block scalar keeps its lines, a folded one folds them" do
      text = """
      lit: |
        one
          two
        three
      fold: >
        one
        two

        three
      """

      assert yaml(text) ==
               json(~s|{"lit": "one\\n  two\\nthree\\n", "fold": "one two\\nthree\\n"}|)
    end

    test "chomping and an indentation indicator" do
      text = "a: |-\n  x\n\nb: >+\n  y\n\nc: |2\n    z\n"
      assert yaml(text) == json(~s|{"a": "x", "b": "y\\n\\n", "c": "  z\\n"}|)
    end

    test "comments are dropped, a # inside a scalar is not one" do
      assert yaml("# top\na: b#c # comment\n# end\n") == json(~s|{"a": "b#c"}|)
    end
  end

  describe "keys" do
    test "a plain key that is no string is the string as written" do
      assert yaml("200: ok\ntrue: t\n0x1: h\n") ==
               json(~s|{"200": "ok", "true": "t", "0x1": "h"}|)
    end

    test "a key written twice is refused at its second place" do
      assert refused("a: 1\nb: 2\na: 3\n") == ~s|3:1: a key is written once in a mapping: "a"|
      assert refused("{1: a, \"1\": b}") =~ "1:8: "
    end

    test "a mapping or sequence as a key, and ? keys, are refused" do
      assert refused("[a]: b") =~ "a JSON key is a string"
      assert refused("? a\n: b\n") =~ "1:1: "
      assert refused("{[a]: b}") =~ "a JSON key is a string"
    end

    test "<< is YAML 1.1's merge key; quoted, it is the string" do
      assert refused("a: &x {b: 1}\nc:\n  <<: *x\n") =~ "3:3: "
      assert yaml(~s|"<<": 1|) == json(~s|{"<<": 1}|)
    end
  end

  describe "anchors and aliases" do
    test "an alias is a copy of its node" do
      assert yaml("a: &s {type: string}\nb: *s\n") ==
               json(~s|{"a": {"type": "string"}, "b": {"type": "string"}}|)
    end

    test "an alias to an anchor not defined, or not yet complete, is refused" do
      assert refused("a: *nope") =~ "1:4: "
      assert refused("&a [*a]") =~ "1:5: "
    end

    test "aliases copying more than a million nodes are refused" do
      laughs =
        Enum.map_join(1..7, "\n", fn i ->
          "l#{i}: &l#{i} [" <> Enum.map_join(1..10, ", ", fn _ -> "*l#{i - 1}" end) <> "]"
        end)

      assert refused("l0: &l0 [x, x, x, x, x, x, x, x, x, x]\n" <> laughs) =~ "a million"
    end
  end

  describe "tags" do
    test "the core schema's tags, and !" do
      assert yaml(
               "[!!str 12, !!int '7', !!float 1, !!bool true, !!null '', ! 12, !!map {}, !!seq []]"
             ) ==
               ["12", 7, 1.0, true, nil, "12", json("{}"), []]
    end

    test "%TAG and verbatim tags resolve to them" do
      assert yaml("%TAG !y! tag:yaml.org,2002:\n---\n[!y!str 1, !<tag:yaml.org,2002:int> 2]") ==
               ["1", 2]
    end

    test "any other tag, or a value its tag does not take, is refused" do
      assert refused("a: !!binary aGVsbG8=") =~ "1:4: "
      assert refused("a: !local x") =~ "no JSON value"
      assert refused("a: !!int abc") =~ "1:4: "
    end

    test "a scalar with a line break at its end is no number" do
      assert refused("a: !!int |\n  12\n") ==
               ~S|1:4: the tag !!int does not take "12\n"|

      assert refused(~S|a: !!int "12\n"|) == ~S|1:4: the tag !!int does not take "12\n"|
      assert refused(~S|a: !!int "0x1F\n"|) =~ "1:4: the tag !!int does not take"
      assert refused(~S|a: !!float "1.5\n"|) =~ "1:4: the tag !!float does not take"
      assert refused(~S|a: !!float ".inf\n"|) =~ "1:4: the tag !!float does not take"
    end

    test "!!float refuses an integer too large for a float" do
      big = "1" <> String.duplicate("0", 400)
      assert refused("a: !!float #{big}") == "1:4: #{big} is too large for a float"
      assert yaml("a: #{big}") == json(~s|{"a": #{big}}|)
    end
  end

  describe "documents" do
    test "one document, with its markers and a %YAML 1.2 directive" do
      assert yaml("%YAML 1.2\n---\na: 1\n...\n") == json(~s|{"a": 1}|)
    end

    test "decode refuses a second document; decode_all reads them all" do
      assert refused("a: 1\n---\nb: 2\n") =~ "2:1: "

      assert Yaml.decode_all("a: 1\n---\nb: 2\n") ==
               {:ok, [json(~s|{"a": 1}|), json(~s|{"b": 2}|)]}
    end

    test "nothing at all is no document" do
      assert refused("# only a comment\n") =~ "no document"
    end

    test "%YAML 1.1 is refused: it resolves differently" do
      assert refused("%YAML 1.1\n---\na: yes\n") =~ "1:1: "
    end

    test "a tab in indentation is refused" do
      assert refused("a:\n\tb: 1\n") =~ "2:1: "
    end
  end

  describe "the JSON-Schema-Test-Suite" do
    @files Path.wildcard("test/fixtures/json-schema-test-suite/**/*.json")

    test "every file reads as YAML to what it reads as JSON" do
      different =
        for file <- @files,
            text = File.read!(file),
            Yaml.decode(text) != JsonSchema.decode_json(text),
            do: file

      assert length(@files) > 100
      assert different == []
    end
  end

  describe "generated values" do
    property "written as block YAML, read back the same" do
      check all(value <- json_value(), max_runs: 300) do
        text = block(value, 0)
        assert Yaml.decode(text) == {:ok, ordered(value)}, text
      end
    end

    property "any text is read or refused, never raised on" do
      check all(text <- yaml_ish(), max_runs: 1000) do
        assert match?({:ok, _}, Yaml.decode_all(text)) or
                 match?({:error, "" <> _}, Yaml.decode_all(text)),
               inspect(text)
      end
    end
  end

  describe "JSON Schema in YAML" do
    @schema_yaml """
    title: Order
    type: object
    required: [id]
    properties:
      id: {type: integer, minimum: 1}
      note:
        type: string
        description: >
          Whatever the buyer
          wrote.
    """

    @schema_json ~s|{"title": "Order", "type": "object", "required": ["id"], "properties": {"id": {"type": "integer", "minimum": 1}, "note": {"type": "string", "description": "Whatever the buyer wrote.\\n"}}}|

    test "converts as the same schema in JSON" do
      assert JsonSchema.to_dxns({"order.yaml", @schema_yaml}) ==
               JsonSchema.to_dxns({"order.json", @schema_json})
    end

    test "a YAML error names the file, the line and the column" do
      assert JsonSchema.to_dxns({"bad.yml", "a: 1\na: 2\n"}) ==
               {:error, ~s|bad.yml:2:1: a key is written once in a mapping: "a"|}
    end

    test "a $ref may point from YAML to JSON" do
      {:ok, %{document: doc}} =
        JsonSchema.to_dxns([
          {"root.yaml", "properties:\n  m: {$ref: money.json}\n"},
          {"money.json", ~s|{"type": "number"}|}
        ])

      {:ok, text} = Dextrin.encode(doc, pretty: true)
      assert text =~ "m?: money"
    end

    @tag :tmp_dir
    test "mix dextrin.from_json_schema reads .yaml, and finds it under --schemas", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "defs"))
      File.write!(Path.join(dir, "root.yaml"), "properties:\n  m: {$ref: defs/money.yml}\n")
      File.write!(Path.join(dir, "defs/money.yml"), "type: number\n")
      out = Path.join(dir, "out.dxns")

      capture_io(fn ->
        FromJsonSchema.run([
          Path.join(dir, "root.yaml"),
          "--schemas",
          Path.join(dir, "defs"),
          "--out",
          out
        ])
      end)

      assert File.read!(out) =~ "m?: money"
    end
  end

  # ---- generated values ------------------------------------------------------

  defp json_value do
    scalar =
      one_of([
        constant(nil),
        boolean(),
        integer(),
        float(),
        string(:printable, max_length: 12),
        member_of(["true", "null", "12", "1.5", "a: b", "- x", "#c", " pad ", "a\nb\n", "x\n\n"])
      ])

    tree(scalar, fn inner ->
      one_of([
        list_of(inner, max_length: 4),
        uniq_list_of(tuple({string(:alphanumeric, min_length: 1, max_length: 6), inner}),
          uniq_fun: &elem(&1, 0),
          max_length: 4
        )
        |> map(&{:pairs, &1})
      ])
    end)
  end

  # Text made of YAML's own pieces, so that most of it gets past the
  # first character: tags, block and flow indicators, numbers at their
  # limits, escapes, directives, and line breaks where they hurt.
  defp yaml_ish do
    piece =
      one_of([
        string(:printable, max_length: 4),
        member_of(
          ~w(!!int !!float !!bool !!null !!str !!map !!seq ! !<tag:yaml.org,2002:int> &a *a) ++
            [
              "- ",
              ": ",
              "? ",
              " ",
              "  ",
              "\n",
              "\t",
              "\r\n",
              "|",
              "|-",
              "|+",
              ">",
              ">2",
              "\"",
              "'",
              "[",
              "]",
              "{",
              "}",
              ",",
              "#",
              "%YAML 1.2\n",
              "%TAG !y! tag:yaml.org,2002:\n",
              "---\n",
              "...\n",
              "\\u",
              "\\x",
              "\\U",
              "\\uD800",
              "\\",
              "12",
              "-0",
              "0o17",
              "0x",
              "0xfF",
              "1.",
              ".5",
              "1e400",
              "-1e-400",
              ".inf",
              ".nan",
              "null",
              "true",
              "~",
              "1" <> String.duplicate("0", 400),
              "\u00e9",
              "\uFEFF"
            ]
        )
      ])

    map(list_of(one_of([piece, tagged_scalar()]), max_length: 24), &Enum.join/1)
  end

  # A tag on a number-like scalar in each style, its text ending where a
  # conversion is likeliest to choke: a line break, an escape, a limit.
  defp tagged_scalar do
    gen all(
          tag <- member_of(~w(!!int !!float !!bool !!null !!str)),
          number <-
            member_of(
              ["12", "-0", "0o17", "0x1F", "1.5", "1e3", "1e400", ".inf", ".nan", "true", "null"] ++
                ["1" <> String.duplicate("0", 400), "0x" <> String.duplicate("f", 300)]
            ),
          ending <- member_of(["", " ", "\n", "\n\n"]),
          style <- member_of([:plain, :single, :double, :literal, :folded])
        ) do
      case style do
        :plain -> "#{tag} #{number}#{ending}"
        :single -> "#{tag} '#{number}#{ending}'"
        :double -> "#{tag} \"#{number}#{String.replace(ending, "\n", "\\n")}\""
        :literal -> "#{tag} |+\n  #{number}#{ending}"
        :folded -> "#{tag} >\n  #{number}#{ending}"
      end
    end
  end

  # The value the reader answers: a map with its keys' order.
  defp ordered({:pairs, pairs}) do
    pairs
    |> Map.new(fn {k, v} -> {k, ordered(v)} end)
    |> Map.put(:__order__, Enum.map(pairs, &elem(&1, 0)))
  end

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value

  # Block YAML, as a person would write it: plain where it can be,
  # quoted where it must, a literal block for text with line breaks.
  defp block({:pairs, []}, _), do: "{}\n"
  defp block([], _), do: "[]\n"

  defp block({:pairs, pairs}, indent) do
    Enum.map_join(pairs, fn {k, v} -> pad(indent) <> scalar(k) <> ":" <> nested(v, indent) end)
  end

  defp block(list, indent) when is_list(list) do
    Enum.map_join(list, fn v -> pad(indent) <> "-" <> nested(v, indent) end)
  end

  defp block(value, indent), do: scalar_block(value, indent) || scalar(value) <> "\n"

  defp nested({:pairs, [_ | _]} = v, indent), do: "\n" <> block(v, indent + 2)
  defp nested([_ | _] = v, indent), do: "\n" <> block(v, indent + 2)
  defp nested(v, indent), do: " " <> block(v, indent + 2)

  defp pad(n), do: String.duplicate(" ", n)

  defp scalar_block(s, indent) when is_binary(s) do
    lines = String.split(s, "\n")

    if String.contains?(s, "\n") and s =~ ~r/^[a-z]/ and
         not (s =~ ~r/[ \t]\n|[ \t]$|[\r\x00-\x08]/) do
      chomp =
        cond do
          not String.ends_with?(s, "\n") -> "-"
          String.ends_with?(s, "\n\n") -> "+"
          true -> ""
        end

      body = if chomp == "-", do: lines, else: Enum.drop(lines, -1)

      "|" <>
        chomp <>
        "\n" <> Enum.map_join(body, &if(&1 == "", do: "\n", else: pad(indent) <> &1 <> "\n"))
    end
  end

  defp scalar_block(_, _), do: nil

  defp scalar(nil), do: "null"
  defp scalar(b) when is_boolean(b), do: to_string(b)
  defp scalar(n) when is_number(n), do: to_string(n)

  defp scalar(s) when is_binary(s) do
    if s =~ ~r/^[A-Za-z_][A-Za-z0-9_ ]*[A-Za-z0-9_]$/ and
         not (s =~ ~r/^(null|Null|NULL|true|True|TRUE|false|False|FALSE)$/),
       do: s,
       else: JSON.encode!(s)
  end
end
