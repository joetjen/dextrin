defmodule Dextrin.Convert.Yaml do
  @moduledoc """
  A YAML 1.2 reader with the core schema (T675, design/yaml.md), for
  JSON Schema written in YAML: it answers the value the same document
  would have as JSON, in the shape `Dextrin.Convert.JsonSchema.decode_json/1`
  answers -- maps with string keys, each with the order its keys are
  written in under `:__order__`, lists, strings, integers, floats,
  booleans and `nil`.

  It reads block and flow collections, every scalar style, comments,
  `---`/`...`, the `%YAML 1.2` and `%TAG` directives, anchors and
  aliases (an alias is a copy of its node), and the core schema's tags.
  It refuses what JSON cannot say: a collection or alias as a key, any
  other tag, `.inf` and `.nan`, YAML 1.1's `<<` merge key; and every
  error YAML defines. An error is `"LINE:COLUMN: message"`, both
  counted from 1.

  It is hand-written, as Dextrin's other readers are, and depends on
  nothing (Jan, 2026-11-25).
  """

  @order :__order__

  # Aliases may copy this many nodes in all, so a few lines cannot
  # stand for more nodes than memory holds ("billion laughs").
  @max_alias_nodes 1_000_000

  @core "tag:yaml.org,2002:"
  @handles %{"!" => "!", "!!" => @core}

  @typedoc "What the reader answers for one document."
  @type value ::
          nil
          | boolean()
          | integer()
          | float()
          | String.t()
          | [value()]
          | %{optional(String.t()) => value(), optional(:__order__) => [String.t()]}

  @doc """
  Reads `text` as one YAML document.

  Answers `{:ok, value}`, or `{:error, "LINE:COLUMN: message"}` for text
  that is not YAML, that holds no document or more than one, or that
  says something JSON cannot.

      iex> {:ok, value} = Dextrin.Convert.Yaml.decode("b: 1\\na: [x, 2.5]\\n")
      iex> value
      %{"b" => 1, "a" => ["x", 2.5], __order__: ["b", "a"]}
  """
  @spec decode(String.t()) :: {:ok, value()} | {:error, String.t()}
  def decode(text) when is_binary(text) do
    case read(text, 1) do
      {:ok, [value]} -> {:ok, value}
      {:ok, []} -> {:error, "1:1: no document: the text holds only comments and blank lines"}
      error -> error
    end
  end

  @doc """
  Reads every document in `text`, in order: `{:ok, [value]}` or
  `{:error, "LINE:COLUMN: message"}`.
  """
  @spec decode_all(String.t()) :: {:ok, [value()]} | {:error, String.t()}
  def decode_all(text) when is_binary(text), do: read(text, :all)

  # ---- the stream ------------------------------------------------------------

  defp read(text, max) do
    if String.valid?(text) do
      lines =
        text
        |> String.replace_prefix("﻿", "")
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing(&1, "\r"))
        |> without_last_break()
        |> List.to_tuple()

      st = %{
        lines: lines,
        count: tuple_size(lines),
        li: 0,
        col: 0,
        anchors: %{},
        handles: @handles,
        version: nil,
        budget: @max_alias_nodes
      }

      try do
        {:ok, stream(st, max, [])}
      catch
        {:yaml, li, col, why} -> {:error, "#{li + 1}:#{column(lines, li, col)}: #{why}"}
      end
    else
      {:error, "1:1: not UTF-8 text"}
    end
  end

  # The text after the last line break is no line when it is empty: a
  # block scalar kept with + would count it.
  defp without_last_break(lines) do
    case List.last(lines) do
      "" -> Enum.drop(lines, -1)
      _ -> lines
    end
  end

  # The column a person counts: characters, not bytes, from 1.
  defp column(lines, li, col) do
    case lines do
      {} ->
        1

      _ ->
        line = elem(lines, min(li, tuple_size(lines) - 1))
        String.length(binary_part(line, 0, min(col, byte_size(line)))) + 1
    end
  end

  # Documents, one after the other. Directives come before a `---`; a
  # document ends at `...`, at the next `---`, or at the end.
  defp stream(st, max, docs) do
    st = skip_space(st)

    cond do
      eof?(st) ->
        Enum.reverse(docs)

      marker?(st, "...") ->
        stream(after_end_marker(st), max, docs)

      true ->
        start = st
        {st, directives?} = directives(%{st | handles: @handles, version: nil}, false)

        {st, explicit?} =
          cond do
            marker?(st, "---") -> {%{st | col: 3}, true}
            directives? -> fail(st, "a directive needs a --- line after it")
            true -> {st, false}
          end

        if length(docs) == max,
          do:
            fail(
              start,
              "a second document: one file is one schema (decode_all/1 reads several)"
            )

        {value, st} = node(st, -1, if(explicit?, do: :doc, else: :none))
        st = skip_space(st)
        docs = [value | docs]

        cond do
          eof?(st) -> Enum.reverse(docs)
          marker?(st, "...") -> stream(after_end_marker(st), max, docs)
          marker?(st, "---") -> stream(st, max, docs)
          true -> fail(st, "more content after the document's value")
        end
    end
  end

  defp after_end_marker(st) do
    st = skip_inline(%{st | col: 3})

    case peek(st) do
      :eol -> next_line(st)
      :eof -> st
      ?# -> next_line(st)
      _ -> fail(st, "only a comment may follow ... on its line")
    end
  end

  defp directives(st, seen?) do
    if not eof?(st) and st.col == 0 and peek(st) == ?% do
      words =
        Regex.replace(~r/[ \t]+#.*\z/, line(st), "")
        |> String.split([" ", "\t"], trim: true)

      st = directive(st, words)
      directives(skip_space(next_line(st)), true)
    else
      {st, seen?}
    end
  end

  defp directive(st, ["%YAML" | args]) do
    if st.version, do: fail(st, "a second %YAML directive")

    case args do
      [version] ->
        case Regex.run(~r/^1\.(\d+)\z/, version) do
          [_, minor] when byte_size(minor) > 1 or minor >= "2" ->
            %{st | version: version}

          [_, _] ->
            fail(
              st,
              "YAML #{version} resolves yes, on and octals differently: " <>
                "this reader reads YAML 1.2"
            )

          nil ->
            fail(st, "%YAML #{version}: this reader reads YAML 1.2")
        end

      _ ->
        fail(st, "%YAML takes one version, as in %YAML 1.2")
    end
  end

  defp directive(st, ["%TAG" | args]) do
    case args do
      [handle, prefix] ->
        unless handle =~ ~r/^!([0-9A-Za-z-]*!)?\z/,
          do: fail(st, "#{handle} is no tag handle: !, !! or !name!")

        if Map.get(st.handles, handle) != Map.get(@handles, handle),
          do: fail(st, "a second %TAG directive for #{handle}")

        %{st | handles: Map.put(st.handles, handle, prefix)}

      _ ->
        fail(st, "%TAG takes a handle and a prefix, as in %TAG !e! tag:example.com,2000:")
    end
  end

  # Reserved directives are ignored, as YAML says.
  defp directive(st, _), do: st

  # ---- block nodes -----------------------------------------------------------

  # A node whose parent is indented `n`, after `ctx`: `:none` (it starts
  # a line), `:doc` (after `---`), `:key` (after `key:`) or `:seq`
  # (after `- `). A node on a later line must be indented more than its
  # parent, but a mapping's value may be a sequence at the key's column.
  defp node(st, n, ctx) do
    st = skip_space(st)

    cond do
      ended?(st) ->
        {nil, st}

      fresh?(st) ->
        cond do
          st.col > n ->
            content(st, n, ctx, :fresh)

          st.col == n and ctx == :key and dash?(st) ->
            no_tab!(st)
            block_seq(st, n, [])

          true ->
            {nil, st}
        end

      true ->
        content(st, n, ctx, :inline)
    end
  end

  # What a block mapping or sequence may start: everything at the start
  # of a line and after `- `; only a scalar or a flow collection after
  # `key:`, `---`, or properties on the same line.
  defp content(st, n, ctx, where) do
    start = st
    {props, st} = props(st, false)
    open? = where == :fresh or ctx == :seq

    if props == %{} do
      dispatch(st, n, if(open?, do: :all, else: :scalar), nil)
    else
      {props, st} = more_props(props, skip_space(st), n)

      cond do
        ended?(st) ->
          with_props(st, props, fn st -> {:empty, st} end)

        fresh?(st) and (st.col > n or (st.col == n and ctx == :key and dash?(st))) ->
          no_alias!(st)
          with_props(st, props, fn st -> raw(st, n, :all) end)

        fresh?(st) ->
          with_props(st, props, fn st -> {:empty, st} end)

        open? and implicit_key?(st, n) ->
          # The properties are the first key's: `&a key: value`.
          block_mapping(start, start.col, [], %{})

        true ->
          no_alias!(st)
          with_props(st, props, fn st -> raw(st, n, :scalar) end)
      end
    end
  end

  # Properties may take several lines before their node:
  # `&anchor` on one, `!!str` on the next. Those that start a line with
  # a key after them are the key's.
  defp more_props(props, st, n) do
    if not ended?(st) and fresh?(st) and st.col > n and peek(st) in [?&, ?!] and
         not key_with_props?(st, n) do
      {more, after_props} = props(st, false)

      if Map.has_key?(more, :anchor) and Map.has_key?(props, :anchor),
        do: fail(st, "a node has one anchor")

      if Map.has_key?(more, :tag) and Map.has_key?(props, :tag),
        do: fail(st, "a node has one tag")

      more_props(Map.merge(props, more), skip_space(after_props), n)
    else
      {props, st}
    end
  end

  defp key_with_props?(st, n) do
    {_, after_props} = props(st, false)
    after_props = skip_inline(after_props)
    peek(after_props) not in [:eol, :eof] and implicit_key?(after_props, n)
  end

  defp no_alias!(st) do
    if peek(st) == ?* do
      {_, after_name} = name(advance(st, 1), true)

      if key_follows?(after_name),
        do: fail(st, "an alias as a key: a JSON key is a string"),
        else: fail(st, "an alias has no anchor or tag of its own")
    end
  end

  defp dispatch(st, n, allow, tag) do
    with_props(st, %{tag: tag}, fn st -> raw(st, n, allow) end)
  end

  # The node at `st`, before its tag is applied: `{:scalar, text,
  # style, at}`, `{:value, v}` for a collection or an alias, or `:empty`.
  defp raw(st, n, allow) do
    case peek(st) do
      c when c in [?&, ?!] ->
        # Only a key's properties are left here (more_props/3).
        if allow == :all and key_with_props?(st, n),
          do: mapping_here(st, allow),
          else: fail(st, "a block mapping cannot start on this line: put it on the next one")

      ?- ->
        if dash?(st), do: seq_here(st, allow), else: plain_node(st, n, allow)

      c when c in [?|, ?>] ->
        block_scalar(st, n)

      c when c in [?[, ?{] ->
        {v, after_flow} = flow(st, n)
        if key_follows?(after_flow), do: fail(st, complex_key())
        {{:value, v}, after_flow}

      ?* ->
        {v, after_alias} = read_alias(st)
        if key_follows?(after_alias), do: fail(st, "an alias as a key: a JSON key is a string")
        {{:value, v}, after_alias}

      ?? ->
        if indicator?(st), do: fail(st, explicit_key()), else: plain_node(st, n, allow)

      q when q in [?", ?'] ->
        {text, after_quote} = quoted(st, n)

        if key_follows?(after_quote),
          do: mapping_here(st, allow),
          else: {{:scalar, text, :quoted, st}, after_quote}

      _ ->
        plain_node(st, n, allow)
    end
  end

  defp seq_here(st, :all) do
    if fresh?(st), do: no_tab!(st), else: no_tab_before!(st)
    {v, st} = block_seq(st, st.col, [])
    {{:value, v}, st}
  end

  defp seq_here(st, _),
    do: fail(st, "a block sequence cannot start on this line: put it on the next one")

  defp mapping_here(st, :all) do
    if fresh?(st), do: no_tab!(st), else: no_tab_before!(st)
    {v, st} = block_mapping(st, st.col, [], %{})
    {{:value, v}, st}
  end

  defp mapping_here(st, _),
    do: fail(st, "a block mapping cannot start on this line: put it on the next one")

  defp plain_node(st, n, allow) do
    plain_start!(st, false)

    case scan(line(st), st.col, false) do
      {_, :colon} ->
        mapping_here(st, allow)

      _ ->
        {text, after_plain} = plain(st, n, false)
        {{:scalar, text, :plain, st}, after_plain}
    end
  end

  # Whether a key starts at `st` on this line: a scalar and `:`.
  defp implicit_key?(st, n) do
    case peek(st) do
      q when q in [?", ?'] ->
        {_, after_quote} = quoted(st, n)
        key_follows?(after_quote)

      c when c in [?[, ?{, ?*, ?|, ?>, ?&, ?!, :eol, :eof] ->
        false

      _ ->
        match?({_, :colon}, scan(line(st), st.col, false))
    end
  end

  defp block_mapping(st, m, pairs, seen) do
    {key, at, st} = block_key(st, m)

    if Map.has_key?(seen, key),
      do: fail(at, "a key is written once in a mapping: #{inspect(key)}")

    {value, st} = node(st, m, :key)
    pairs = [{key, value} | pairs]
    seen = Map.put(seen, key, true)
    st = skip_space(st)

    cond do
      ended?(st) ->
        {to_map(pairs), st}

      not fresh?(st) ->
        fail(st, "more on this line after the value")

      st.col == m ->
        no_tab!(st)
        block_mapping(st, m, pairs, seen)

      st.col < m ->
        {to_map(pairs), st}

      true ->
        fail(st, "this line is indented more than the keys of its mapping")
    end
  end

  # A block mapping's key: properties, then a scalar on one line, then
  # `:`. Answers the key, where it was, and the position after `:`.
  defp block_key(st, m) do
    {props, st} = props(st, false)
    st = skip_inline(st)
    at = st

    {node, st} =
      case peek(st) do
        q when q in [?", ?'] ->
          {text, after_quote} = quoted(st, m)
          if after_quote.li != st.li, do: fail(st, "a key fits on one line")
          {{:scalar, text, :quoted, st}, after_quote}

        c when c in [?[, ?{] ->
          fail(st, complex_key())

        ?* ->
          fail(st, "an alias as a key: a JSON key is a string")

        c when c in [:eol, :eof] ->
          fail(st, "a key fits on one line with its properties")

        _ ->
          if peek(st) == ?? and indicator?(st), do: fail(st, explicit_key())
          plain_start!(st, false)

          case scan(line(st), st.col, false) do
            {e, :colon} -> {{:scalar, slice(st, e), :plain, st}, %{st | col: e}}
            _ -> fail(st, "a key needs a : after it")
          end
      end

    key = key!(node, at)
    {_, st} = with_props(st, props, fn st -> {node, st} end)
    st = skip_inline(st)

    if peek(st) == ?: and indicator?(st),
      do: {key, at, advance(st, 1)},
      else: fail(st, "a key needs a : after it, and a space after the :")
  end

  defp key!({:scalar, "<<", :plain, _}, at),
    do:
      fail(
        at,
        "<< is YAML 1.1's merge key, which YAML 1.2 does not have: " <>
          "quote it to mean the string \"<<\""
      )

  defp key!({:scalar, text, _, _}, _at), do: text
  defp key!(:empty, _at), do: ""

  defp block_seq(st, m, items) do
    {value, st} = node(advance(st, 1), m, :seq)
    items = [value | items]
    st = skip_space(st)

    cond do
      ended?(st) ->
        {Enum.reverse(items), st}

      not fresh?(st) ->
        fail(st, "more on this line after the entry")

      st.col == m and dash?(st) ->
        no_tab!(st)
        block_seq(st, m, items)

      st.col <= m ->
        {Enum.reverse(items), st}

      true ->
        fail(st, "this line is indented more than the entries of its sequence")
    end
  end

  # ---- properties, anchors and aliases ---------------------------------------

  # An anchor and a tag, in either order, each at most once.
  defp props(st, flow?), do: props(st, flow?, %{})

  defp props(st, flow?, acc) do
    case peek(st) do
      ?& ->
        if Map.has_key?(acc, :anchor), do: fail(st, "a node has one anchor")
        {name, after_name} = name(advance(st, 1), flow?)
        if name == "", do: fail(st, "an anchor needs a name")
        next_prop(after_name, flow?, Map.put(acc, :anchor, name))

      ?! ->
        if Map.has_key?(acc, :tag), do: fail(st, "a node has one tag")
        {tag, after_tag} = tag(st, flow?)
        next_prop(after_tag, flow?, Map.put(acc, :tag, {tag, st}))

      _ ->
        {acc, st}
    end
  end

  defp next_prop(st, flow?, acc) do
    case peek(st) do
      c when c in [?\s, ?\t] ->
        ahead = skip_inline(st)
        if peek(ahead) in [?&, ?!], do: props(ahead, flow?, acc), else: {acc, st}

      c when c in [:eol, :eof] ->
        {acc, st}

      c when flow? and c in [?,, ?], ?}] ->
        {acc, st}

      _ ->
        fail(st, "a space after an anchor or a tag")
    end
  end

  defp name(st, flow?) do
    line = line(st)
    e = name_end(line, st.col, flow?)
    {slice(st, e), %{st | col: e}}
  end

  defp name_end(line, i, flow?) do
    case line do
      <<_::binary-size(^i), c, _::binary>> when c in [?\s, ?\t] -> i
      <<_::binary-size(^i), c, _::binary>> when c in [?,, ?[, ?], ?{, ?}] and flow? -> i
      <<_::binary-size(^i), _, _::binary>> -> name_end(line, i + 1, flow?)
      _ -> i
    end
  end

  # Registers the node's anchor (pending while the node is read, so an
  # alias inside it is a cycle) and applies its tag.
  defp with_props(st, props, fun) do
    anchor = props[:anchor]
    st = if anchor, do: put_in(st.anchors[anchor], :pending), else: st
    {node, st} = fun.(st)
    value = finish(node, props[:tag])

    st =
      if anchor,
        do: put_in(st.anchors[anchor], {value, size(value)}),
        else: st

    {value, st}
  end

  defp read_alias(st) do
    {name, after_name} = name(advance(st, 1), true)
    if name == "", do: fail(st, "an alias needs a name")

    case Map.get(st.anchors, name) do
      nil ->
        fail(st, "an alias to an anchor not defined: *#{name}")

      :pending ->
        fail(st, "an alias inside the node its anchor names (a cycle): *#{name}")

      {value, size} ->
        budget = after_name.budget - size

        if budget < 0,
          do: fail(st, "aliases copying more than a million nodes: the document is too large")

        {value, %{after_name | budget: budget}}
    end
  end

  defp size(map) when is_map(map),
    do: map |> Map.delete(@order) |> Enum.reduce(1, fn {_, v}, acc -> acc + 1 + size(v) end)

  defp size(list) when is_list(list), do: Enum.reduce(list, 1, &(&2 + size(&1)))
  defp size(_), do: 1

  # ---- tags ------------------------------------------------------------------

  defp tag(st, flow?) do
    line = line(st)
    col = st.col

    case line do
      <<_::binary-size(^col), "!<", rest::binary>> ->
        case :binary.match(rest, ">") do
          {e, 1} ->
            uri = binary_part(rest, 0, e)
            {resolve_tag(uri, st), %{st | col: st.col + 2 + e + 1}}

          :nomatch ->
            fail(st, "a verbatim tag !<...> is not closed")
        end

      _ ->
        e = name_end(line, st.col, flow?)
        token = slice(st, e)
        {tag_of(token, st), %{st | col: e}}
    end
  end

  defp tag_of("!", _st), do: :nonspecific

  defp tag_of(token, st) do
    {handle, suffix} =
      case Regex.run(~r/^(!(?:[0-9A-Za-z-]*!)?)(.*)\z/, token) do
        [_, "!", suffix] -> {"!", suffix}
        [_, handle, suffix] -> {handle, suffix}
      end

    prefix = Map.get(st.handles, handle) || fail(st, "the tag handle #{handle} is not defined")
    if suffix == "", do: fail(st, "a tag #{handle} needs a suffix")
    resolve_tag(prefix <> URI.decode(suffix), st)
  end

  defp resolve_tag(@core <> kind, _st) when kind in ~w(str int float bool null map seq),
    do: {:core, kind}

  defp resolve_tag(tag, st),
    do: fail(st, "the tag #{tag}: no JSON value means it, and JSON Schema reads none")

  # A node's value: a plain scalar resolved by the core schema, any
  # other scalar a string, and a tag checked against what it tags.
  defp finish(:empty, nil), do: nil
  defp finish(:empty, {_, at} = tag), do: finish({:scalar, "", :plain, at}, tag)
  defp finish({:value, v}, nil), do: v
  defp finish({:value, v}, {:nonspecific, _}), do: v
  defp finish({:value, v}, {{:core, "map"}, _}) when is_map(v), do: v
  defp finish({:value, v}, {{:core, "seq"}, _}) when is_list(v), do: v

  defp finish({:value, _}, {{:core, kind}, at}),
    do: fail(at, "the tag !!#{kind} does not take this collection")

  defp finish({:scalar, text, :plain, at}, nil), do: resolve(text, at)
  defp finish({:scalar, text, _, _}, nil), do: text
  defp finish({:scalar, text, _, _}, {:nonspecific, _}), do: text
  defp finish({:scalar, text, _, _}, {{:core, "str"}, _}), do: text

  defp finish({:scalar, text, _, _}, {{:core, kind}, at}) when kind in ~w(map seq),
    do: fail(at, "the tag !!#{kind} does not take the scalar #{inspect(text)}")

  defp finish({:scalar, text, _, _}, {{:core, kind}, at}) do
    value = resolve(text, at)

    case {kind, value} do
      {"int", v} when is_integer(v) -> v
      {"float", v} when is_number(v) -> to_float(v, text, at)
      {"bool", v} when is_boolean(v) -> v
      {"null", nil} -> nil
      _ -> fail(at, "the tag !!#{kind} does not take #{inspect(text)}")
    end
  end

  # An integer past the largest float is refused, as a float written
  # that large is.
  defp to_float(v, text, at) do
    v * 1.0
  rescue
    ArithmeticError -> fail(at, "#{text} is too large for a float")
  end

  # YAML 1.2's core schema (10.3.2). Every pattern in this file ends at
  # \z: $ also matches before a final line break, which a quoted or
  # block scalar under a tag can end with.
  defp resolve(text, at) do
    cond do
      text in ["", "~", "null", "Null", "NULL"] ->
        nil

      text in ["true", "True", "TRUE"] ->
        true

      text in ["false", "False", "FALSE"] ->
        false

      text =~ ~r/^[-+]?[0-9]+\z/ ->
        String.to_integer(text)

      text =~ ~r/^0o[0-7]+\z/ ->
        String.to_integer(binary_part(text, 2, byte_size(text) - 2), 8)

      text =~ ~r/^0x[0-9a-fA-F]+\z/ ->
        String.to_integer(binary_part(text, 2, byte_size(text) - 2), 16)

      text =~ ~r/^[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?\z/ ->
        float!(text, at)

      text =~ ~r/^([-+]?\.(inf|Inf|INF)|\.(nan|NaN|NAN))\z/ ->
        fail(at, "#{text} has no JSON value: JSON has no infinite numbers and no NaN")

      true ->
        text
    end
  end

  defp float!(text, at) do
    [_, sign, int, frac, exp] = Regex.run(~r/^([-+]?)([0-9]*)\.?([0-9]*)(.*)\z/, text)
    int = if int == "", do: "0", else: int
    frac = if frac == "", do: "0", else: frac
    sign = if sign == "-", do: "-", else: ""

    try do
      String.to_float("#{sign}#{int}.#{frac}#{exp}")
    rescue
      ArgumentError -> fail(at, "#{text} is too large for a float")
    end
  end

  # ---- scalars ---------------------------------------------------------------

  defp plain_start!(st, flow?) do
    c = peek(st)

    cond do
      c in [?-, ??, ?:] and safe_next?(st, flow?) ->
        :ok

      c in ~c"-?:,[]{}#&*!|>'\"%@`" ->
        fail(st, "a plain scalar cannot start with #{<<c>>}: quote it")

      true ->
        :ok
    end
  end

  defp safe_next?(st, flow?) do
    case peek(advance(st, 1)) do
      c when c in [:eol, :eof, ?\s, ?\t] -> false
      c when flow? and c in [?,, ?[, ?], ?{, ?}] -> false
      _ -> true
    end
  end

  # A plain scalar, over as many lines as are indented more than `n`:
  # each line break between two lines is a space, each empty line a
  # line break.
  defp plain(st, n, flow?) do
    {e, why} = scan(line(st), st.col, flow?)
    text = slice(st, e)
    st = %{st | col: e}
    if why == :eol, do: plain_more(st, n, flow?, [text]), else: {text, st}
  end

  defp plain_more(st, n, flow?, acc) do
    case continuation(st.li + 1, st, n, 0) do
      nil ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), st}

      {li, col, empties} ->
        line = elem(st.lines, li)
        {e, why} = scan(line, col, flow?)

        if e == col do
          {acc |> Enum.reverse() |> IO.iodata_to_binary(), st}
        else
          sep = if empties == 0, do: " ", else: String.duplicate("\n", empties)
          acc = [binary_part(line, col, e - col), sep | acc]
          st = %{st | li: li, col: e}

          if why == :eol,
            do: plain_more(st, n, flow?, acc),
            else: {IO.iodata_to_binary(Enum.reverse(acc)), st}
        end
    end
  end

  # The next line a plain scalar continues on, with the empty lines
  # before it: nil when the scalar ends.
  defp continuation(li, st, n, empties) do
    if li >= st.count do
      nil
    else
      line = elem(st.lines, li)
      lead = leading(line, ?\s)
      start = lead + leading(binary_part(line, lead, byte_size(line) - lead), ?\t, ?\s)

      cond do
        start == byte_size(line) -> continuation(li + 1, st, n, empties + 1)
        marker_line?(line) -> nil
        lead <= n -> nil
        :binary.at(line, start) == ?# -> nil
        true -> {li, start, empties}
      end
    end
  end

  # Where a plain scalar's text ends on `line` from `i`, without the
  # white space before the end, and why: `:eol`, `:colon` (a key),
  # `:comment`, or `:flow` (a flow indicator).
  defp scan(line, i, flow?), do: scan(line, i, flow?, i)

  defp scan(line, i, flow?, last) do
    case line do
      <<_::binary-size(^i)>> ->
        {last, :eol}

      <<_::binary-size(^i), ?:>> ->
        {last, :colon}

      <<_::binary-size(^i), ?:, c, _::binary>> when c in [?\s, ?\t] ->
        {last, :colon}

      <<_::binary-size(^i), ?:, c, _::binary>> when flow? and c in [?,, ?[, ?], ?{, ?}] ->
        {last, :colon}

      <<_::binary-size(^i), c, ?#, _::binary>> when c in [?\s, ?\t] ->
        {last, :comment}

      <<_::binary-size(^i), c, _::binary>> when c in [?\s, ?\t] ->
        scan(line, i + 1, flow?, last)

      <<_::binary-size(^i), c, _::binary>> when flow? and c in [?,, ?[, ?], ?{, ?}] ->
        {last, :flow}

      _ ->
        scan(line, i + 1, flow?, i + 1)
    end
  end

  defp quoted(st, n) do
    case peek(st) do
      ?" -> double(advance(st, 1), n, [], "", st)
      ?' -> single(advance(st, 1), n, [], "", st)
    end
  end

  # `acc` is the text so far, reversed; `ws` the white space not yet
  # known to be inside the line (it is dropped at a line break).
  defp double(st, n, acc, ws, start) do
    case peek(st) do
      :eof ->
        fail(start, "a double-quoted scalar is not closed")

      :eol ->
        {empties, st} = fold(st, n, start)
        double(st, n, [folded(empties) | acc], "", start)

      ?" ->
        {[ws | acc] |> Enum.reverse() |> IO.iodata_to_binary(), advance(st, 1)}

      ?\\ ->
        escape(advance(st, 1), n, [ws | acc], start, st)

      c when c in [?\s, ?\t] ->
        double(advance(st, 1), n, acc, ws <> <<c>>, start)

      _ ->
        {char, st} = char(st)
        double(st, n, [char, ws | acc], "", start)
    end
  end

  @escapes %{
    ?0 => <<0>>,
    ?a => <<7>>,
    ?b => <<8>>,
    ?t => <<9>>,
    ?\t => <<9>>,
    ?n => <<10>>,
    ?v => <<11>>,
    ?f => <<12>>,
    ?r => <<13>>,
    ?e => <<27>>,
    ?\s => " ",
    ?" => "\"",
    ?/ => "/",
    ?\\ => "\\",
    ?N => <<0x85::utf8>>,
    ?_ => <<0xA0::utf8>>,
    ?L => <<0x2028::utf8>>,
    ?P => <<0x2029::utf8>>
  }

  defp escape(st, n, acc, start, at) do
    case peek(st) do
      :eol ->
        # An escaped line break: nothing for it, and the next line's
        # leading white space dropped.
        {empties, st} = fold(st, n, start)
        double(st, n, [String.duplicate("\n", empties) | acc], "", start)

      c when c in [?x, ?u, ?U] ->
        digits = %{?x => 2, ?u => 4, ?U => 8}[c]
        {code, st} = hex(advance(st, 1), digits, at)
        {code, st} = surrogate(code, st, at)
        double(st, n, [<<code::utf8>> | acc], "", start)

      c ->
        case Map.fetch(@escapes, c) do
          {:ok, char} -> double(advance(st, 1), n, [char | acc], "", start)
          :error -> fail(at, "no such escape in a double-quoted scalar: \\#{<<c>>}")
        end
    end
  end

  defp hex(st, digits, at) do
    text = binary_part(line(st), st.col, min(digits, byte_size(line(st)) - st.col))

    if byte_size(text) == digits and text =~ ~r/^[0-9a-fA-F]+\z/,
      do: {String.to_integer(text, 16), advance(st, digits)},
      else: fail(at, "an escape needs #{digits} hexadecimal digits")
  end

  # A UTF-16 surrogate pair written as two \u escapes is one character,
  # as JSON reads it; a lone surrogate is no character.
  defp surrogate(high, st, at) when high in 0xD800..0xDBFF do
    col = st.col

    with <<_::binary-size(^col), "\\u", hex::binary-size(4), _::binary>> <- line(st),
         {low, ""} when low in 0xDC00..0xDFFF <- Integer.parse(hex, 16) do
      {0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00), advance(st, 6)}
    else
      _ -> fail(at, "a lone UTF-16 surrogate is no character")
    end
  end

  defp surrogate(code, _st, at) when code in 0xDC00..0xDFFF or code > 0x10FFFF,
    do: fail(at, "#{Integer.to_string(code, 16)} is no character")

  defp surrogate(code, st, _at), do: {code, st}

  defp single(st, n, acc, ws, start) do
    case peek(st) do
      :eof ->
        fail(start, "a single-quoted scalar is not closed")

      :eol ->
        {empties, st} = fold(st, n, start)
        single(st, n, [folded(empties) | acc], "", start)

      ?' ->
        if peek(advance(st, 1)) == ?',
          do: single(advance(st, 2), n, ["'", ws | acc], "", start),
          else: {[ws | acc] |> Enum.reverse() |> IO.iodata_to_binary(), advance(st, 1)}

      c when c in [?\s, ?\t] ->
        single(advance(st, 1), n, acc, ws <> <<c>>, start)

      _ ->
        {char, st} = char(st)
        single(st, n, [char, ws | acc], "", start)
    end
  end

  defp folded(0), do: " "
  defp folded(empties), do: String.duplicate("\n", empties)

  # From the end of a line inside a quoted scalar to the next line with
  # text, which must be indented more than `n`: the empty lines between,
  # and the position after the next line's leading white space.
  defp fold(st, n, start) do
    st = next_line(st)

    cond do
      eof?(st) ->
        fail(start, "a quoted scalar is not closed")

      marker_line?(line(st)) ->
        fail(st, "a document marker inside a quoted scalar")

      true ->
        line = line(st)
        lead = leading(line, ?\s)
        text = lead + leading(binary_part(line, lead, byte_size(line) - lead), ?\t, ?\s)

        cond do
          text == byte_size(line) ->
            {empties, st} = fold(%{st | col: byte_size(line)}, n, start)
            {empties + 1, st}

          lead <= n ->
            fail(%{st | col: text}, "a quoted scalar's lines are indented more than its parent")

          true ->
            {0, %{st | col: text}}
        end
    end
  end

  defp block_scalar(st, n) do
    {style, chomp, explicit, st} = header(st)

    indent =
      if explicit,
        do: max(n, 0) + explicit,
        else: detect(st.li + 1, st, n, 0)

    {lines, st} = block_lines(st.li + 1, st, indent, [])
    {body, trailing} = split_trailing(lines)

    text =
      case style do
        :literal -> Enum.join(body, "\n")
        :folded -> fold_block(body)
      end

    text =
      case {chomp, body} do
        {:keep, []} -> String.duplicate("\n", trailing)
        {_, []} -> ""
        {:strip, _} -> text
        {:clip, _} -> text <> "\n"
        {:keep, _} -> text <> "\n" <> String.duplicate("\n", trailing)
      end

    {{:scalar, text, :block, st}, st}
  end

  defp header(st) do
    style = if peek(st) == ?|, do: :literal, else: :folded
    {chomp, explicit, st} = indicators(advance(st, 1), :clip, nil)
    after_header = skip_inline(st)

    case peek(after_header) do
      c when c in [:eol, :eof] ->
        {style, chomp, explicit, after_header}

      ?# when after_header.col > st.col ->
        {style, chomp, explicit, after_header}

      _ ->
        fail(after_header, "only a comment may follow a block scalar's header")
    end
  end

  defp indicators(st, chomp, explicit) do
    case peek(st) do
      ?- when chomp == :clip -> indicators(advance(st, 1), :strip, explicit)
      ?+ when chomp == :clip -> indicators(advance(st, 1), :keep, explicit)
      d when d in ?1..?9 and explicit == nil -> indicators(advance(st, 1), chomp, d - ?0)
      _ -> {chomp, explicit, st}
    end
  end

  # The content's indentation, from its first line with text: more than
  # the parent's, and no less than any empty line before it.
  defp detect(li, st, n, longest) do
    if li >= st.count do
      max(n + 1, longest)
    else
      line = elem(st.lines, li)
      lead = leading(line, ?\s)

      cond do
        lead == byte_size(line) ->
          detect(li + 1, st, n, max(longest, lead))

        lead <= n or (lead == 0 and marker_line?(line)) ->
          n + 1

        longest > lead ->
          fail(
            %{st | li: li, col: 0},
            "an empty line at the start of a block scalar is indented more than its first line"
          )

        true ->
          lead
      end
    end
  end

  # The block scalar's lines: those indented `indent` or more (without
  # it), and the empty ones between, as "".
  defp block_lines(li, st, indent, acc) do
    done = {Enum.reverse(acc), %{st | li: li, col: 0}}

    if li >= st.count do
      done
    else
      line = elem(st.lines, li)
      lead = leading(line, ?\s)

      cond do
        indent == 0 and marker_line?(line) ->
          done

        lead >= indent ->
          block_lines(li + 1, st, indent, [
            binary_part(line, indent, byte_size(line) - indent) | acc
          ])

        String.trim(line, " ") == "" ->
          block_lines(li + 1, st, indent, ["" | acc])

        String.trim(line) == "" ->
          fail(%{st | li: li, col: lead}, "a tab in a block scalar's indentation")

        true ->
          done
      end
    end
  end

  defp split_trailing(lines) do
    {trailing, body} = lines |> Enum.reverse() |> Enum.split_while(&(&1 == ""))
    {Enum.reverse(body), length(trailing)}
  end

  # Folding (8.1.3): a line break between two lines of text is a space,
  # and every empty line a line break; around a more indented line, the
  # line breaks are kept.
  defp fold_block(lines) do
    {out, _, _} =
      Enum.reduce(lines, {[], nil, 0}, fn
        "", {out, prev, empties} ->
          {out, prev, empties + 1}

        line, {out, prev, empties} ->
          kind = if String.starts_with?(line, [" ", "\t"]), do: :more, else: :text

          sep =
            case {prev, kind} do
              {nil, _} -> String.duplicate("\n", empties)
              {:text, :text} -> folded(empties)
              _ -> String.duplicate("\n", empties + 1)
            end

          {[line, sep | out], kind, 0}
      end)

    out |> Enum.reverse() |> IO.iodata_to_binary()
  end

  # ---- flow collections ------------------------------------------------------

  defp flow(st, n) do
    case peek(st) do
      ?[ -> flow_seq(skip_flow(advance(st, 1), n, st), n, [], st)
      ?{ -> flow_map(skip_flow(advance(st, 1), n, st), n, [], %{}, st)
    end
  end

  defp flow_seq(st, n, items, open) do
    case peek(st) do
      ?] ->
        {Enum.reverse(items), advance(st, 1)}

      ?, ->
        fail(st, "an empty entry in a flow sequence")

      _ ->
        if peek(st) == ?? and indicator?(st, true), do: fail(st, explicit_key())
        {item, st} = flow_seq_entry(st, n, open)
        st = skip_flow(st, n, open)

        case peek(st) do
          ?, -> flow_seq(skip_flow(advance(st, 1), n, open), n, [item | items], open)
          ?] -> {Enum.reverse([item | items]), advance(st, 1)}
          _ -> fail(st, "a flow sequence needs a , or a ] here")
        end
    end
  end

  # An entry, or a single pair `key: value`, which is a map of one entry.
  defp flow_seq_entry(st, n, open) do
    {value, after_value} = flow_node(st, n, open)
    ahead = skip_flow(after_value, n, open)

    if peek(ahead) == ?: do
      if ahead.li != st.li, do: fail(ahead, "a key fits on one line with its :")
      {key, st} = flow_key(st, n, open)
      st = skip_flow(advance(skip_flow(st, n, open), 1), n, open)

      {value, st} =
        if peek(st) in [?,, ?]], do: {nil, st}, else: flow_node(st, n, open)

      {to_map([{key, value}]), st}
    else
      {value, after_value}
    end
  end

  defp flow_map(st, n, pairs, seen, open) do
    case peek(st) do
      ?} ->
        {to_map(pairs), advance(st, 1)}

      ?, ->
        fail(st, "an empty entry in a flow mapping")

      _ ->
        if peek(st) == ?? and indicator?(st, true), do: fail(st, explicit_key())
        at = st
        {key, st} = flow_key(st, n, open)

        if Map.has_key?(seen, key),
          do: fail(at, "a key is written once in a mapping: #{inspect(key)}")

        st = skip_flow(st, n, open)

        {value, st} =
          case peek(st) do
            ?: ->
              st = skip_flow(advance(st, 1), n, open)
              if peek(st) in [?,, ?}], do: {nil, st}, else: flow_node(st, n, open)

            c when c in [?,, ?}] ->
              {nil, st}

            _ ->
              fail(st, "a flow mapping needs a :, a , or a } here")
          end

        st = skip_flow(st, n, open)
        pairs = [{key, value} | pairs]
        seen = Map.put(seen, key, true)

        case peek(st) do
          ?, -> flow_map(skip_flow(advance(st, 1), n, open), n, pairs, seen, open)
          ?} -> {to_map(pairs), advance(st, 1)}
          _ -> fail(st, "a flow mapping needs a , or a } here")
        end
    end
  end

  defp flow_key(st, n, open) do
    {props, st} = props(st, true)
    st = if props == %{}, do: st, else: skip_flow(st, n, open)
    at = st

    {node, st} =
      case peek(st) do
        q when q in [?", ?'] ->
          {text, after_quote} = quoted(st, n)
          {{:scalar, text, :quoted, at}, after_quote}

        c when c in [?[, ?{] ->
          fail(st, complex_key())

        ?* ->
          fail(st, "an alias as a key: a JSON key is a string")

        c when c in [?:, ?,, ?}, ?]] ->
          if props == %{},
            do: fail(st, "a key with no text: a JSON key is a string, write it in quotes"),
            else: {:empty, st}

        _ ->
          plain_start!(st, true)
          {text, after_plain} = plain(st, n, true)
          {{:scalar, text, :plain, at}, after_plain}
      end

    key = key!(node, at)
    {_, st} = with_props(st, props, fn st -> {node, st} end)
    {key, st}
  end

  defp flow_node(st, n, open) do
    {props, st} = props(st, true)
    st = if props == %{}, do: st, else: skip_flow(st, n, open)

    with_props(st, props, fn st ->
      case peek(st) do
        c when c in [?[, ?{] ->
          {v, st} = flow(st, n)
          {{:value, v}, st}

        q when q in [?", ?'] ->
          {text, after_quote} = quoted(st, n)
          {{:scalar, text, :quoted, st}, after_quote}

        ?* ->
          if props != %{}, do: fail(st, "an alias has no anchor or tag of its own")
          {v, st} = read_alias(st)
          {{:value, v}, st}

        c when c in [?,, ?], ?}] and props != %{} ->
          {:empty, st}

        ?: when props != %{} ->
          if safe_next?(st, true), do: plain_flow(st, n), else: {:empty, st}

        :eof ->
          fail(st, "a flow collection is not closed")

        _ ->
          plain_flow(st, n)
      end
    end)
  end

  defp plain_flow(st, n) do
    plain_start!(st, true)
    {text, after_plain} = plain(st, n, true)
    {{:scalar, text, :plain, st}, after_plain}
  end

  # White space, line breaks and comments inside a flow collection. Its
  # lines are indented more than the block it is in.
  defp skip_flow(st, n, open) do
    case peek(st) do
      :eof ->
        fail(open, "a flow collection is not closed")

      :eol ->
        st = next_line(st)
        flow_line!(st, n)
        skip_flow(st, n, open)

      c when c in [?\s, ?\t] ->
        skip_flow(advance(st, 1), n, open)

      ?# ->
        if st.col == 0 or ws_before?(st),
          do: skip_flow(%{st | col: byte_size(line(st))}, n, open),
          else: st

      _ ->
        st
    end
  end

  defp flow_line!(st, n) do
    unless eof?(st) do
      line = line(st)
      lead = leading(line, ?\s)
      text = lead + leading(binary_part(line, lead, byte_size(line) - lead), ?\t, ?\s)

      cond do
        text == byte_size(line) ->
          :ok

        :binary.at(line, text) == ?# ->
          :ok

        marker_line?(line) ->
          fail(st, "a document marker inside a flow collection")

        lead <= n ->
          fail(%{st | col: text}, "a flow collection's lines are indented more than its parent")

        true ->
          :ok
      end
    end
  end

  # ---- positions -------------------------------------------------------------

  defp line(st), do: elem(st.lines, st.li)
  defp eof?(st), do: st.li >= st.count
  defp next_line(st), do: %{st | li: st.li + 1, col: 0}
  defp advance(st, k), do: %{st | col: st.col + k}
  defp slice(st, e), do: binary_part(line(st), st.col, e - st.col)

  defp peek(st) do
    cond do
      eof?(st) ->
        :eof

      st.col >= byte_size(line(st)) ->
        :eol

      true ->
        :binary.at(line(st), st.col)
    end
  end

  defp char(st) do
    col = st.col
    <<_::binary-size(^col), c::utf8, _::binary>> = line(st)
    {<<c::utf8>>, advance(st, byte_size(<<c::utf8>>))}
  end

  # Spaces, tabs and comments, over as many lines as it takes.
  defp skip_space(st) do
    case peek(st) do
      :eof -> st
      :eol -> skip_space(next_line(st))
      c when c in [?\s, ?\t] -> skip_space(advance(st, 1))
      ?# -> if st.col == 0 or ws_before?(st), do: skip_space(next_line(st)), else: st
      _ -> st
    end
  end

  # Spaces and tabs on this line only.
  defp skip_inline(st) do
    if peek(st) in [?\s, ?\t], do: skip_inline(advance(st, 1)), else: st
  end

  defp ws_before?(st), do: :binary.at(line(st), st.col - 1) in [?\s, ?\t]

  # Whether only white space comes before `st` on its line.
  defp fresh?(st), do: binary_part(line(st), 0, st.col) =~ ~r/^[ \t]*\z/

  defp no_tab!(st) do
    case :binary.match(binary_part(line(st), 0, st.col), "\t") do
      {i, 1} -> fail(%{st | col: i}, "a tab in indentation: YAML indents with spaces")
      :nomatch -> :ok
    end
  end

  # A compact collection after `- ` is indented by the spaces before it,
  # so no tab may be among them.
  defp no_tab_before!(st) do
    gap = Regex.run(~r/[ \t]*\z/, binary_part(line(st), 0, st.col)) |> hd()

    if String.contains?(gap, "\t"),
      do: fail(st, "a tab before a block collection: YAML indents with spaces")
  end

  defp ended?(st), do: eof?(st) or (st.col == 0 and marker_line?(line(st)))

  defp marker?(st, marker),
    do:
      not eof?(st) and st.col == 0 and String.starts_with?(line(st), marker) and
        marker_line?(line(st))

  defp marker_line?(line) do
    case line do
      <<m::binary-size(3)>> when m in ["---", "..."] -> true
      <<m::binary-size(3), c, _::binary>> when m in ["---", "..."] and c in [?\s, ?\t] -> true
      _ -> false
    end
  end

  # A `-` that starts a sequence entry: a space, a tab or the end after it.
  defp dash?(st), do: peek(st) == ?- and indicator?(st)

  defp indicator?(st, flow? \\ false) do
    case peek(advance(st, 1)) do
      c when c in [:eol, :eof, ?\s, ?\t] -> true
      c when flow? and c in [?,, ?[, ?], ?{, ?}] -> true
      _ -> false
    end
  end

  # Whether `:` follows on this line, as after a key.
  defp key_follows?(st) do
    st = skip_inline(st)
    not eof?(st) and peek(st) == ?: and indicator?(st)
  end

  defp leading(binary, char, also \\ nil) do
    case binary do
      <<^char, rest::binary>> -> 1 + leading(rest, char, also)
      <<c, rest::binary>> when c == also -> 1 + leading(rest, char, also)
      _ -> 0
    end
  end

  defp to_map(reversed_pairs) do
    pairs = Enum.reverse(reversed_pairs)
    pairs |> Map.new() |> Map.put(@order, Enum.map(pairs, &elem(&1, 0)))
  end

  defp complex_key, do: "a mapping or a sequence as a key: a JSON key is a string"
  defp explicit_key, do: "an explicit key (? key): write the key before its :, on one line"

  defp fail(st, why), do: throw({:yaml, st.li, st.col, why})
end
