defmodule Dextrin.Convert.Proto.Parser do
  @moduledoc """
  A `.proto` file (proto2, proto3 or editions, as protobuf.dev's
  language specifications write them) read into a tree, for the
  Protobuf converter (T680, design/protobuf.md).

  `parse/1` answers a map:

    * `:syntax` -- `"proto2"` (also when no syntax line is written),
      `"proto3"` or `"editions"`; `:edition` -- `"2023"` and so on, else
      `nil`;
    * `:package` -- the package, else `nil`;
    * `:imports` -- each `%{path:, kind: :normal | :public | :weak}`;
    * `:options` -- the file's options, each `{name, value}`;
    * `:definitions` -- its messages, enums, extends and services, in
      the order written.

  A definition, or an element of one's body, is a tagged tuple, each map
  with its `:line` and `:comments` (the comment lines right above it):

    * `{:message, %{name:, body:}}`, `{:enum, %{name:, body:}}`,
      `{:extend, %{type:, body:}}`, `{:service, %{name:, body:}}`;
    * `{:field, %{label:, type:, name:, number:, options:}}` -- `label`
      `nil`, `:optional`, `:required` or `:repeated`; `type`
      `{:scalar, "int32"}`, `{:ref, "pkg.Name"}` (a leading dot kept) or
      `{:map, key_scalar, value_type}`;
    * `{:group, %{label:, name:, number:, options:, body:}}` (proto2);
    * `{:oneof, %{name:, body:}}`;
    * `{:reserved, ranges | names}` -- ranges `{from, to | :max}`;
    * `{:extensions, ranges, options}`;
    * `{:option, name, value}`;
    * `{:value, %{name:, number:, options:}}` -- an enum value;
    * `{:rpc, %{name:, input: {type, stream?}, output: {type, stream?},
      options:}}`.

  An option's name is written as in the source, extensions in
  parentheses (`(buf.validate.field).string`). A value is `{:int, n}`,
  `{:float, f | :infinity | :negative_infinity | :nan}`, `{:string,
  bytes}` (adjacent strings joined), `{:ident, name}` (`true`, an enum
  value), `{:message, [{name, value}]}` (a message literal, text format)
  or, within one, `{:list, values}`.

  Errors name the line, the column, and what was expected there.
  """

  alias Dextrin.Convert.Proto.Lexer

  @scalars ~w(double float int32 int64 uint32 uint64 sint32 sint64 fixed32 fixed64 sfixed32 sfixed64 bool string bytes)

  @typedoc "Where the text could not be read, and why."
  @type error :: %{line: pos_integer(), column: pos_integer(), message: String.t()}

  @doc "The tree of a `.proto` file, or where it could not be read."
  @spec parse(String.t()) :: {:ok, map()} | {:error, error()}
  def parse(text) when is_binary(text) do
    with {:ok, tokens, comments} <- Lexer.tokenize(text) do
      t = %{tokens: List.to_tuple(tokens), comments: comments}
      {:ok, file(t)}
    end
  catch
    {:parse, pos, message, tokens} ->
      {_, _, line, column} = elem(tokens, pos)
      {:error, %{line: line, column: column, message: message}}
  end

  # ---- tokens ----------------------------------------------------------------

  defp at(t, pos), do: elem(t.tokens, pos)
  defp kind(t, pos), do: elem(at(t, pos), 0)
  defp value(t, pos), do: elem(at(t, pos), 1)
  defp line(t, pos), do: elem(at(t, pos), 2)
  defp punct?(t, pos, p), do: kind(t, pos) == :punct and value(t, pos) == p
  defp word?(t, pos, w), do: kind(t, pos) == :ident and value(t, pos) == w

  defp fail(t, pos, message), do: throw({:parse, pos, message, t.tokens})

  defp expect(t, pos, p, message),
    do: if(punct?(t, pos, p), do: pos + 1, else: fail(t, pos, message))

  defp ident(t, pos, message) do
    if kind(t, pos) == :ident, do: {value(t, pos), pos + 1}, else: fail(t, pos, message)
  end

  # name ("." name)*, with a leading "." when `leading?`
  defp full_ident(t, pos, message, leading? \\ false) do
    {lead, pos} = if leading? and punct?(t, pos, "."), do: {".", pos + 1}, else: {"", pos}
    {first, pos} = ident(t, pos, message)
    dotted(t, pos, lead <> first)
  end

  defp dotted(t, pos, acc) do
    if punct?(t, pos, ".") and kind(t, pos + 1) == :ident,
      do: dotted(t, pos + 2, acc <> "." <> value(t, pos + 1)),
      else: {acc, pos}
  end

  defp strings(t, pos, acc \\ []) do
    if kind(t, pos) == :string,
      do: strings(t, pos + 1, [value(t, pos) | acc]),
      else: {IO.iodata_to_binary(Enum.reverse(acc)), pos}
  end

  defp comments_above(t, line) do
    t.comments
    |> Enum.filter(fn {_, last, _, own} -> own and last < line end)
    |> Enum.reverse()
    |> Enum.reduce_while({line - 1, []}, fn {first, last, lines, _}, {want, acc} ->
      if last == want, do: {:cont, {first - 1, lines ++ acc}}, else: {:halt, {want, acc}}
    end)
    |> elem(1)
  end

  defp meta(t, pos), do: %{line: line(t, pos), comments: comments_above(t, line(t, pos))}

  # ---- the file --------------------------------------------------------------

  defp file(t) do
    {syntax, edition, pos} = syntax(t, skip_empty(t, 0))

    acc = %{
      syntax: syntax,
      edition: edition,
      package: nil,
      imports: [],
      options: [],
      definitions: []
    }

    statements(t, pos, acc)
  end

  defp skip_empty(t, pos), do: if(punct?(t, pos, ";"), do: skip_empty(t, pos + 1), else: pos)

  defp syntax(t, pos) do
    cond do
      word?(t, pos, "syntax") and punct?(t, pos + 1, "=") ->
        {s, next} = strings(t, pos + 2)

        unless s in ["proto2", "proto3"],
          do: fail(t, pos + 2, "unknown syntax #{inspect(s)}")

        {s, nil, expect(t, next, ";", "expected ; after the syntax")}

      word?(t, pos, "edition") and punct?(t, pos + 1, "=") ->
        {e, next} = strings(t, pos + 2)
        if e == "", do: fail(t, pos + 2, "expected the edition as a string")
        {"editions", e, expect(t, next, ";", "expected ; after the edition")}

      true ->
        {"proto2", nil, pos}
    end
  end

  defp statements(t, pos, acc) do
    case at(t, pos) do
      {:eof, _, _, _} ->
        %{
          acc
          | imports: Enum.reverse(acc.imports),
            options: Enum.reverse(acc.options),
            definitions: Enum.reverse(acc.definitions)
        }

      {:punct, ";", _, _} ->
        statements(t, pos + 1, acc)

      {:ident, "package", _, _} ->
        {name, next} = full_ident(t, pos + 1, "expected the package name")

        statements(t, expect(t, next, ";", "expected ; after the package"), %{acc | package: name})

      {:ident, "import", _, _} ->
        {import, next} = import_statement(t, pos + 1)
        statements(t, next, %{acc | imports: [import | acc.imports]})

      {:ident, "option", _, _} ->
        {{name, value}, next} = option_statement(t, pos + 1)
        statements(t, next, %{acc | options: [{name, value} | acc.options]})

      {:ident, word, _, _} when word in ["message", "enum", "service", "extend"] ->
        {definition, next} = definition(t, pos)
        statements(t, next, %{acc | definitions: [definition | acc.definitions]})

      _ ->
        fail(t, pos, "expected a message, enum, service, extend, import, package or option")
    end
  end

  defp import_statement(t, pos) do
    {kind, pos} =
      cond do
        word?(t, pos, "public") -> {:public, pos + 1}
        word?(t, pos, "weak") -> {:weak, pos + 1}
        true -> {:normal, pos}
      end

    if kind(t, pos) != :string, do: fail(t, pos, "expected the imported file as a string")
    {path, next} = strings(t, pos)
    {%{path: path, kind: kind}, expect(t, next, ";", "expected ; after the import")}
  end

  defp definition(t, pos) do
    case value(t, pos) do
      "message" -> message(t, pos)
      "enum" -> enum(t, pos)
      "service" -> service(t, pos)
      "extend" -> extend(t, pos)
    end
  end

  # ---- messages --------------------------------------------------------------

  defp message(t, pos) do
    {name, next} = ident(t, pos + 1, "expected the message name")
    next = expect(t, next, "{", "expected { after the message name")
    {body, next} = message_body(t, next, "message #{name}", [])
    {{:message, Map.merge(meta(t, pos), %{name: name, body: body})}, next}
  end

  defp message_body(t, pos, what, acc) do
    case at(t, pos) do
      {:punct, "}", _, _} ->
        {Enum.reverse(acc), pos + 1}

      {:punct, ";", _, _} ->
        message_body(t, pos + 1, what, acc)

      {:eof, _, _, _} ->
        fail(t, pos, "expected } to close the #{what}")

      _ ->
        {element, next} = message_element(t, pos)
        message_body(t, next, what, [element | acc])
    end
  end

  defp message_element(t, pos) do
    case at(t, pos) do
      {:ident, word, _, _} when word in ["message", "enum", "extend"] ->
        if kind(t, pos + 1) == :ident and (word == "extend" or punct?(t, pos + 2, "{")),
          do: definition(t, pos),
          else: field(t, pos)

      {:ident, "option", _, _} ->
        {{name, value}, next} = option_statement(t, pos + 1)
        {{:option, name, value}, next}

      {:ident, "oneof", _, _} ->
        if kind(t, pos + 1) == :ident and punct?(t, pos + 2, "{"),
          do: oneof(t, pos),
          else: field(t, pos)

      {:ident, "map", _, _} ->
        if punct?(t, pos + 1, "<"), do: map_field(t, pos), else: field(t, pos)

      {:ident, "reserved", _, _} ->
        if punct?(t, pos + 1, "="), do: field(t, pos), else: reserved(t, pos + 1)

      {:ident, "extensions", _, _} ->
        if punct?(t, pos + 1, "="), do: field(t, pos), else: extensions(t, pos + 1)

      _ ->
        field(t, pos)
    end
  end

  defp label(t, pos) do
    case at(t, pos) do
      {:ident, l, _, _} when l in ["optional", "required", "repeated"] ->
        # `optional Foo = 1;` would be a field of type `optional`; a label
        # stands only before a type and a name.
        if kind(t, pos + 1) == :ident or punct?(t, pos + 1, "."),
          do: {String.to_atom(l), pos + 1},
          else: {nil, pos}

      _ ->
        {nil, pos}
    end
  end

  defp field(t, pos) do
    {label, p} = label(t, pos)

    if word?(t, p, "group") and kind(t, p + 1) == :ident and punct?(t, p + 2, "="),
      do: group(t, pos, label, p + 1),
      else: plain_field(t, pos, label, p)
  end

  defp plain_field(t, pos, label, p) do
    {type, p} = field_type(t, p)
    {name, p} = ident(t, p, "expected the field name")
    {number, options, next} = number_and_options(t, p)
    next = expect(t, next, ";", "expected ; after the field")

    {{:field,
      Map.merge(meta(t, pos), %{
        label: label,
        type: type,
        name: name,
        number: number,
        options: options
      })}, next}
  end

  defp field_type(t, pos) do
    {name, next} = full_ident(t, pos, "expected a field", true)
    if name in @scalars, do: {{:scalar, name}, next}, else: {{:ref, name}, next}
  end

  defp number_and_options(t, pos) do
    pos = expect(t, pos, "=", "expected = and the field number")

    if kind(t, pos) != :int, do: fail(t, pos, "expected a field number")
    {options, next} = field_options(t, pos + 1)
    {value(t, pos), options, next}
  end

  defp group(t, pos, label, p) do
    {name, p} = ident(t, p, "expected the group name")
    {number, options, p} = number_and_options(t, p)
    p = expect(t, p, "{", "expected { after the group")
    {body, next} = message_body(t, p, "group #{name}", [])

    {{:group,
      Map.merge(meta(t, pos), %{
        label: label,
        name: name,
        number: number,
        options: options,
        body: body
      })}, next}
  end

  defp map_field(t, pos) do
    p = pos + 2
    {key, p} = ident(t, p, "expected the map's key type")
    unless key in @scalars, do: fail(t, p - 1, "a map's key is a scalar type, not #{key}")
    p = expect(t, p, ",", "expected , after the map's key type")
    {value_type, p} = field_type(t, p)
    p = expect(t, p, ">", "expected > to close the map type")
    {name, p} = ident(t, p, "expected the field name")
    {number, options, next} = number_and_options(t, p)
    next = expect(t, next, ";", "expected ; after the field")

    {{:field,
      Map.merge(meta(t, pos), %{
        label: nil,
        type: {:map, key, value_type},
        name: name,
        number: number,
        options: options
      })}, next}
  end

  defp oneof(t, pos) do
    {name, p} = ident(t, pos + 1, "expected the oneof name")
    p = expect(t, p, "{", "expected { after the oneof name")
    {body, next} = oneof_body(t, p, name, [])
    {{:oneof, Map.merge(meta(t, pos), %{name: name, body: body})}, next}
  end

  defp oneof_body(t, pos, name, acc) do
    case at(t, pos) do
      {:punct, "}", _, _} ->
        {Enum.reverse(acc), pos + 1}

      {:punct, ";", _, _} ->
        oneof_body(t, pos + 1, name, acc)

      {:eof, _, _, _} ->
        fail(t, pos, "expected } to close the oneof #{name}")

      {:ident, "option", _, _} ->
        {{n, v}, next} = option_statement(t, pos + 1)
        oneof_body(t, next, name, [{:option, n, v} | acc])

      _ ->
        {element, next} = field(t, pos)
        oneof_body(t, next, name, [element | acc])
    end
  end

  defp reserved(t, pos) do
    {items, next} = reserved_items(t, pos, [])

    kinds = items |> Enum.map(&is_binary/1) |> Enum.uniq()
    if length(kinds) > 1, do: fail(t, pos, "reserved takes numbers or names, not both")
    {{:reserved, items}, expect(t, next, ";", "expected ; after reserved")}
  end

  defp reserved_items(t, pos, acc) do
    {item, next} =
      case kind(t, pos) do
        :string -> strings(t, pos)
        :ident -> ident(t, pos, "")
        :int -> range(t, pos)
        _ -> fail(t, pos, "expected a number, a range or a name")
      end

    if punct?(t, next, ","),
      do: reserved_items(t, next + 1, [item | acc]),
      else: {Enum.reverse([item | acc]), next}
  end

  defp extensions(t, pos) do
    {ranges, next} = ranges(t, pos, [])
    {options, next} = field_options(t, next)
    {{:extensions, ranges, options}, expect(t, next, ";", "expected ; after extensions")}
  end

  defp ranges(t, pos, acc) do
    {range, next} = range(t, pos)

    if punct?(t, next, ","),
      do: ranges(t, next + 1, [range | acc]),
      else: {Enum.reverse([range | acc]), next}
  end

  defp range(t, pos) do
    {from, next} = signed_int(t, pos)

    if word?(t, next, "to") do
      if word?(t, next + 1, "max") do
        {{from, :max}, next + 2}
      else
        {to, after_to} = signed_int(t, next + 1)
        {{from, to}, after_to}
      end
    else
      {{from, from}, next}
    end
  end

  defp signed_int(t, pos) do
    {sign, p} = if punct?(t, pos, "-"), do: {-1, pos + 1}, else: {1, pos}
    if kind(t, p) != :int, do: fail(t, p, "expected a number")
    {sign * value(t, p), p + 1}
  end

  # ---- enums -----------------------------------------------------------------

  defp enum(t, pos) do
    {name, p} = ident(t, pos + 1, "expected the enum name")
    p = expect(t, p, "{", "expected { after the enum name")
    {body, next} = enum_body(t, p, name, [])
    {{:enum, Map.merge(meta(t, pos), %{name: name, body: body})}, next}
  end

  defp enum_body(t, pos, name, acc) do
    case at(t, pos) do
      {:punct, "}", _, _} ->
        {Enum.reverse(acc), pos + 1}

      {:punct, ";", _, _} ->
        enum_body(t, pos + 1, name, acc)

      {:eof, _, _, _} ->
        fail(t, pos, "expected } to close the enum #{name}")

      {:ident, "option", _, _} ->
        {{n, v}, next} = option_statement(t, pos + 1)
        enum_body(t, next, name, [{:option, n, v} | acc])

      {:ident, "reserved", _, _} when elem(elem(t.tokens, pos + 1), 1) != "=" ->
        {element, next} = reserved(t, pos + 1)
        enum_body(t, next, name, [element | acc])

      {:ident, value_name, _, _} ->
        p = expect(t, pos + 1, "=", "expected = and the value's number")
        {number, p} = signed_int(t, p)
        {options, next} = field_options(t, p)
        next = expect(t, next, ";", "expected ; after the enum value")

        value =
          {:value, Map.merge(meta(t, pos), %{name: value_name, number: number, options: options})}

        enum_body(t, next, name, [value | acc])

      _ ->
        fail(t, pos, "expected an enum value")
    end
  end

  # ---- services and extends --------------------------------------------------

  defp service(t, pos) do
    {name, p} = ident(t, pos + 1, "expected the service name")
    p = expect(t, p, "{", "expected { after the service name")
    {body, next} = service_body(t, p, name, [])
    {{:service, Map.merge(meta(t, pos), %{name: name, body: body})}, next}
  end

  defp service_body(t, pos, name, acc) do
    case at(t, pos) do
      {:punct, "}", _, _} ->
        {Enum.reverse(acc), pos + 1}

      {:punct, ";", _, _} ->
        service_body(t, pos + 1, name, acc)

      {:eof, _, _, _} ->
        fail(t, pos, "expected } to close the service #{name}")

      {:ident, "option", _, _} ->
        {{n, v}, next} = option_statement(t, pos + 1)
        service_body(t, next, name, [{:option, n, v} | acc])

      {:ident, "rpc", _, _} ->
        {rpc, next} = rpc(t, pos)
        service_body(t, next, name, [rpc | acc])

      _ ->
        fail(t, pos, "expected an rpc or an option")
    end
  end

  defp rpc(t, pos) do
    {name, p} = ident(t, pos + 1, "expected the rpc name")
    {input, p} = rpc_type(t, p)
    unless word?(t, p, "returns"), do: fail(t, p, "expected returns")
    {output, p} = rpc_type(t, p + 1)

    {options, next} =
      cond do
        punct?(t, p, ";") -> {[], p + 1}
        punct?(t, p, "{") -> rpc_options(t, p + 1, [])
        true -> fail(t, p, "expected ; or { after the rpc")
      end

    {{:rpc,
      Map.merge(meta(t, pos), %{name: name, input: input, output: output, options: options})},
     next}
  end

  defp rpc_type(t, pos) do
    p = expect(t, pos, "(", "expected ( and the message type")

    {stream?, p} =
      if word?(t, p, "stream") and not punct?(t, p + 1, ")") and not punct?(t, p + 1, "."),
        do: {true, p + 1},
        else: {false, p}

    {type, p} = full_ident(t, p, "expected the message type", true)
    {{type, stream?}, expect(t, p, ")", "expected ) after the message type")}
  end

  defp rpc_options(t, pos, acc) do
    cond do
      punct?(t, pos, "}") ->
        {Enum.reverse(acc), pos + 1}

      punct?(t, pos, ";") ->
        rpc_options(t, pos + 1, acc)

      word?(t, pos, "option") ->
        {option, next} = option_statement(t, pos + 1)
        rpc_options(t, next, [option | acc])

      true ->
        fail(t, pos, "expected an option or } in the rpc")
    end
  end

  defp extend(t, pos) do
    {type, p} = full_ident(t, pos + 1, "expected the extended message", true)
    p = expect(t, p, "{", "expected { after the extended message")
    {body, next} = extend_body(t, p, type, [])
    {{:extend, Map.merge(meta(t, pos), %{type: type, body: body})}, next}
  end

  defp extend_body(t, pos, type, acc) do
    case at(t, pos) do
      {:punct, "}", _, _} ->
        {Enum.reverse(acc), pos + 1}

      {:punct, ";", _, _} ->
        extend_body(t, pos + 1, type, acc)

      {:eof, _, _, _} ->
        fail(t, pos, "expected } to close the extend #{type}")

      _ ->
        {element, next} = field(t, pos)
        extend_body(t, next, type, [element | acc])
    end
  end

  # ---- options ---------------------------------------------------------------

  defp option_statement(t, pos) do
    {name, p} = option_name(t, pos)
    p = expect(t, p, "=", "expected = after the option name")
    {value, p} = constant(t, p)
    {{name, value}, expect(t, p, ";", "expected ; after the option")}
  end

  defp field_options(t, pos) do
    if punct?(t, pos, "["), do: field_option_list(t, pos + 1, []), else: {[], pos}
  end

  defp field_option_list(t, pos, acc) do
    {name, p} = option_name(t, pos)
    p = expect(t, p, "=", "expected = after the option name")
    {value, p} = constant(t, p)
    acc = [{name, value} | acc]

    cond do
      punct?(t, p, ",") -> field_option_list(t, p + 1, acc)
      punct?(t, p, "]") -> {Enum.reverse(acc), p + 1}
      true -> fail(t, p, "expected , or ] in the options")
    end
  end

  # optionName = (ident | "(" fullIdent ")") { "." (ident | "(" fullIdent ")") }
  defp option_name(t, pos) do
    {part, p} = option_part(t, pos)
    option_name_rest(t, p, part)
  end

  defp option_name_rest(t, pos, acc) do
    if punct?(t, pos, ".") do
      {part, p} = option_part(t, pos + 1)
      option_name_rest(t, p, acc <> "." <> part)
    else
      {acc, pos}
    end
  end

  defp option_part(t, pos) do
    if punct?(t, pos, "(") do
      {name, p} = full_ident(t, pos + 1, "expected the extension's name", true)
      {"(" <> name <> ")", expect(t, p, ")", "expected ) after the extension's name")}
    else
      ident(t, pos, "expected an option name")
    end
  end

  defp constant(t, pos) do
    case at(t, pos) do
      {:punct, sign, _, _} when sign in ["-", "+"] ->
        case at(t, pos + 1) do
          {:int, n, _, _} ->
            {{:int, if(sign == "-", do: -n, else: n)}, pos + 2}

          {:float, f, _, _} ->
            {{:float, if(sign == "-", do: -f, else: f)}, pos + 2}

          {:ident, "inf", _, _} ->
            {{:float, if(sign == "-", do: :negative_infinity, else: :infinity)}, pos + 2}

          {:ident, "nan", _, _} ->
            {{:float, :nan}, pos + 2}

          _ ->
            fail(t, pos + 1, "expected a number after #{sign}")
        end

      {:int, n, _, _} ->
        {{:int, n}, pos + 1}

      {:float, f, _, _} ->
        {{:float, f}, pos + 1}

      {:string, _, _, _} ->
        {s, next} = strings(t, pos)
        {{:string, s}, next}

      {:ident, "inf", _, _} ->
        {{:float, :infinity}, pos + 1}

      {:ident, "nan", _, _} ->
        {{:float, :nan}, pos + 1}

      {:ident, _, _, _} ->
        {name, next} = full_ident(t, pos, "")
        {{:ident, name}, next}

      {:punct, open, _, _} when open in ["{", "<"] ->
        message_literal(t, pos + 1, closing(open), [])

      _ ->
        fail(t, pos, "expected a value")
    end
  end

  defp closing("{"), do: "}"
  defp closing("<"), do: ">"

  # A message literal in text format: `name: value` or `name { ... }`,
  # separated by `,`, `;` or nothing.
  defp message_literal(t, pos, close, acc) do
    cond do
      punct?(t, pos, close) ->
        {{:message, Enum.reverse(acc)}, pos + 1}

      kind(t, pos) == :eof ->
        fail(t, pos, "expected #{close} to close the message value")

      true ->
        {name, p} = literal_name(t, pos)

        {value, p} =
          cond do
            punct?(t, p, ":") ->
              literal_value(t, p + 1)

            punct?(t, p, "{") or punct?(t, p, "<") ->
              message_literal(t, p + 1, closing(value(t, p)), [])

            true ->
              fail(t, p, "expected : after #{name}")
          end

        p = if punct?(t, p, ",") or punct?(t, p, ";"), do: p + 1, else: p
        message_literal(t, p, close, [{name, value} | acc])
    end
  end

  # A field name, or `[ext.name]` / `[type.googleapis.com/pkg.Type]`.
  defp literal_name(t, pos) do
    if punct?(t, pos, "[") do
      {name, p} = bracketed(t, pos + 1, "")
      {"[" <> name <> "]", p}
    else
      ident(t, pos, "expected a field name in the message value")
    end
  end

  defp bracketed(t, pos, acc) do
    case at(t, pos) do
      {:punct, "]", _, _} -> {acc, pos + 1}
      {:eof, _, _, _} -> fail(t, pos, "expected ] after the extension's name")
      {_, v, _, _} -> bracketed(t, pos + 1, acc <> to_string(v))
    end
  end

  defp literal_value(t, pos) do
    if punct?(t, pos, "["), do: literal_list(t, pos + 1, []), else: constant(t, pos)
  end

  defp literal_list(t, pos, acc) do
    if punct?(t, pos, "]") do
      {{:list, Enum.reverse(acc)}, pos + 1}
    else
      {value, p} = constant(t, pos)
      acc = [value | acc]

      cond do
        punct?(t, p, ",") -> literal_list(t, p + 1, acc)
        punct?(t, p, "]") -> {{:list, Enum.reverse(acc)}, p + 1}
        true -> fail(t, p, "expected , or ] in the list")
      end
    end
  end
end
