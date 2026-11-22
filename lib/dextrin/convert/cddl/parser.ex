defmodule Dextrin.Convert.Cddl.Parser do
  @moduledoc """
  CDDL (RFC 8610 Appendix B, with RFC 9682's changes) read into a tree,
  for the CDDL converter (T679, design/cddl.md).

  `parse/1` answers the rules in the order written, each a map:

    * `:name` -- the rule's name, `$` and `$$` sockets included;
    * `:params` -- a generic rule's parameter names, else `[]`;
    * `:assign` -- `:define` (`=`), `:extend_type` (`/=`) or
      `:extend_group` (`//=`);
    * `:body` -- a type, or `{:group, choices}` when the rule names a
      group (`hdr = (alg: int)`, `x = ? a: int`);
    * `:comments` -- the comment lines right above it, their text after
      `;`;
    * `:line` -- the line it starts on.

  A type is one of:

    * `{:choice, [type1, ...]}` -- `a / b`, two or more;
    * `{:range, lo, hi, :inclusive | :exclusive}` -- `..` and `...`;
    * `{:ctl, type, name, argument}` -- `bstr .size 16`;
    * `{:int, n}`, `{:float, f}`, `{:text, s}`, `{:bytes, b}` -- values;
    * `{:name, name, args}` -- a name, with its generic arguments;
    * `{:paren, type}`, `{:map, group}`, `{:array, group}`;
    * `{:unwrap, {:name, ...}}` -- `~name`;
    * `{:enum, {:name, ...} | group}` -- `&name`, `&(group)`;
    * `{:tag, major, tag, type}` -- `#6.32(tstr)`; `tag` is `nil` for
      `#6(...)`, `{:expr, type}` for RFC 9682's `#6.<type>(...)`;
    * `{:major, major, argument}` -- `#7.25`, `#1` (argument `nil`);
    * `:any_item` -- `#`.

  A group is `{:group, choices}`: each choice (`//` between them) a list
  of entries, each one of:

    * `{:member, occurrence, key, type}` -- an entry with a key; the key
      `{:bare, name}` (`name:`), `{:value, value}` (`"x":`, `1:`) or
      `{:type, type1, cut?}` (`tstr => `, `1 =>`, `^ =>` is the cut);
    * `{:entry, occurrence, type}` -- a type alone (an array item, or a
      name the converter finds to be a group);
    * `{:group_entry, occurrence, group}` -- `( group )`.

  An occurrence is `{min, max}`, `max` `:infinity` when unbounded: `?`
  is `{0, 1}`, `*` `{0, :infinity}`, `+` `{1, :infinity}`, `n*m` `{n,
  m}`, none `{1, 1}`.

  Errors name the line, the column, and what was expected there.
  """

  alias Dextrin.Convert.Cddl.Lexer

  @typedoc "A rule as `parse/1` answers it."
  @type rule :: %{
          name: String.t(),
          params: [String.t()],
          assign: :define | :extend_type | :extend_group,
          body: term(),
          comments: [String.t()],
          line: pos_integer()
        }

  @typedoc "Where the text could not be read, and why."
  @type error :: %{line: pos_integer(), column: pos_integer(), message: String.t()}

  @doc "The rules of a CDDL specification, or where it could not be read."
  @spec parse(String.t()) :: {:ok, [rule()]} | {:error, error()}
  def parse(text) when is_binary(text) do
    with {:ok, tokens, comments} <- Lexer.tokenize(text) do
      tokens = List.to_tuple(tokens)

      case rules(tokens, 0, comments, []) do
        [] -> {:error, %{line: 1, column: 1, message: "no rules"}}
        rules -> {:ok, rules}
      end
    end
  catch
    {:parse, pos, message, tokens} ->
      {_, _, line, column, _} = elem(tokens, pos)
      {:error, %{line: line, column: column, message: message}}
  end

  # ---- tokens ----------------------------------------------------------------

  defp at(t, pos), do: elem(t, pos)
  defp kind(t, pos), do: elem(at(t, pos), 0)
  defp value(t, pos), do: elem(at(t, pos), 1)
  defp spaced?(t, pos), do: elem(at(t, pos), 4)
  defp punct?(t, pos, p), do: kind(t, pos) == :punct and value(t, pos) == p

  defp fail(t, pos, message), do: throw({:parse, pos, message, t})

  defp expect(t, pos, p, message) do
    if punct?(t, pos, p), do: pos + 1, else: fail(t, pos, message)
  end

  # ---- rules -----------------------------------------------------------------

  defp rules(t, pos, comments, acc) do
    case kind(t, pos) do
      :eof ->
        Enum.reverse(acc)

      :id ->
        {rule, next} = rule(t, pos, comments)
        rules(t, next, comments, [rule | acc])

      _ ->
        fail(t, pos, "expected a rule name")
    end
  end

  defp rule(t, pos, comments) do
    {_, name, line, _, _} = at(t, pos)
    {params, pos2} = params(t, pos + 1)

    {assign, pos3} =
      case at(t, pos2) do
        {:punct, "=", _, _, _} -> {:define, pos2 + 1}
        {:punct, "/=", _, _, _} -> {:extend_type, pos2 + 1}
        {:punct, "//=", _, _, _} -> {:extend_group, pos2 + 1}
        _ -> fail(t, pos2, "expected =, /= or //= after the rule name #{name}")
      end

    {body, next} =
      case assign do
        :extend_type -> type(t, pos3)
        :extend_group -> rule_group(t, pos3)
        :define -> type_or_group(t, pos3)
      end

    {%{
       name: name,
       params: params,
       assign: assign,
       body: body,
       comments: comments_above(comments, line),
       line: line
     }, next}
  end

  defp params(t, pos) do
    if punct?(t, pos, "<") do
      {names, next} = names(t, pos + 1, [])
      {names, next}
    else
      {[], pos}
    end
  end

  defp names(t, pos, acc) do
    case kind(t, pos) do
      :id ->
        acc = [value(t, pos) | acc]

        cond do
          punct?(t, pos + 1, ",") -> names(t, pos + 2, acc)
          punct?(t, pos + 1, ">") -> {Enum.reverse(acc), pos + 2}
          true -> fail(t, pos + 1, "expected , or > in the generic parameters")
        end

      _ ->
        fail(t, pos, "expected a generic parameter name")
    end
  end

  # `name = ...` names a type or a group, which only the text after it
  # tells: a type when one reads up to the next rule, otherwise a group
  # entry. The error kept is the one that got further.
  defp type_or_group(t, pos) do
    as_type =
      try do
        {type, next} = type(t, pos)
        if rule_start?(t, next), do: {:ok, type, next}, else: {:error, next, "expected a type"}
      catch
        {:parse, at, message, _} -> {:error, at, message}
      end

    case as_type do
      {:ok, type, next} ->
        {type, next}

      {:error, type_at, type_message} ->
        try do
          {group, next} = rule_group(t, pos)

          if rule_start?(t, next),
            do: {group, next},
            else: fail(t, next, "expected the next rule")
        catch
          {:parse, at, _, _} = thrown ->
            if at > type_at, do: throw(thrown), else: fail(t, type_at, type_message)
        end
    end
  end

  defp rule_group(t, pos) do
    {entry, next} = entry(t, pos)

    case entry do
      {:group_entry, {1, 1}, group} -> {group, next}
      entry -> {{:group, [[entry]]}, next}
    end
  end

  # What follows a rule: the end, or a name and an assignment.
  defp rule_start?(t, pos) do
    case kind(t, pos) do
      :eof ->
        true

      :id ->
        pos = if punct?(t, pos + 1, "<"), do: skip_params(t, pos + 2), else: pos + 1
        Enum.any?(["=", "/=", "//="], &punct?(t, pos, &1))

      _ ->
        false
    end
  end

  defp skip_params(t, pos) do
    cond do
      kind(t, pos) == :eof -> pos
      punct?(t, pos, ">") -> pos + 1
      true -> skip_params(t, pos + 1)
    end
  end

  defp comments_above(comments, line) do
    comments
    |> Enum.filter(fn {l, _, own} -> own and l < line end)
    |> Enum.reverse()
    |> Enum.reduce_while({line - 1, []}, fn {l, text, _}, {want, acc} ->
      if l == want, do: {:cont, {want - 1, [text | acc]}}, else: {:halt, {want, acc}}
    end)
    |> elem(1)
  end

  # ---- types -----------------------------------------------------------------

  defp type(t, pos) do
    {first, next} = type1(t, pos)
    choices(t, next, [first])
  end

  defp choices(t, pos, acc) do
    if punct?(t, pos, "/") do
      {more, next} = type1(t, pos + 1)
      choices(t, next, [more | acc])
    else
      case acc do
        [one] -> {one, pos}
        _ -> {{:choice, Enum.reverse(acc)}, pos}
      end
    end
  end

  defp type1(t, pos) do
    {base, next} = type2(t, pos)

    cond do
      punct?(t, next, "..") ->
        {hi, after_hi} = type2(t, next + 1)
        {{:range, base, hi, :inclusive}, after_hi}

      punct?(t, next, "...") ->
        {hi, after_hi} = type2(t, next + 1)
        {{:range, base, hi, :exclusive}, after_hi}

      kind(t, next) == :ctl ->
        {arg, after_arg} = type2(t, next + 1)
        {{:ctl, base, value(t, next), arg}, after_arg}

      true ->
        {base, next}
    end
  end

  defp type2(t, pos) do
    case at(t, pos) do
      {k, v, _, _, _} when k in [:int, :float, :text, :bytes] ->
        {{k, v}, pos + 1}

      {:id, name, _, _, _} ->
        {args, next} = args(t, pos + 1)
        {{:name, name, args}, next}

      {:punct, "(", _, _, _} ->
        {type, next} = type(t, pos + 1)
        {{:paren, type}, expect(t, next, ")", "expected ) to close the type")}

      {:punct, "{", _, _, _} ->
        {group, next} = group(t, pos + 1)
        {{:map, group}, expect(t, next, "}", "expected } to close the map")}

      {:punct, "[", _, _, _} ->
        {group, next} = group(t, pos + 1)
        {{:array, group}, expect(t, next, "]", "expected ] to close the array")}

      {:punct, "~", _, _, _} ->
        case at(t, pos + 1) do
          {:id, name, _, _, _} ->
            {args, next} = args(t, pos + 2)
            {{:unwrap, {:name, name, args}}, next}

          _ ->
            fail(t, pos + 1, "expected a name after ~")
        end

      {:punct, "&", _, _, _} ->
        case at(t, pos + 1) do
          {:id, name, _, _, _} ->
            {args, next} = args(t, pos + 2)
            {{:enum, {:name, name, args}}, next}

          {:punct, "(", _, _, _} ->
            {group, next} = group(t, pos + 2)
            {{:enum, group}, expect(t, next, ")", "expected ) to close the group")}

          _ ->
            fail(t, pos + 1, "expected a name or ( after &")
        end

      {:hash, {nil, nil}, _, _, _} ->
        {:any_item, pos + 1}

      {:hash, {6, :expr}, _, _, _} ->
        {tag, next} = type(t, pos + 2)
        next = expect(t, next, ">", "expected > to close the tag number")
        tagged(t, next, {:expr, tag})

      {:hash, {6, tag}, _, _, _} ->
        tagged(t, pos + 1, tag)

      {:hash, {major, :expr}, _, _, _} ->
        fail(t, pos, "#{major}.<...> is only a tag (#6)")

      {:hash, {major, arg}, _, _, _} ->
        {{:major, major, arg}, pos + 1}

      _ ->
        fail(t, pos, "expected a type")
    end
  end

  defp tagged(t, pos, tag) do
    pos = expect(t, pos, "(", "expected ( and the tagged type")
    {type, next} = type(t, pos)
    {{:tag, 6, tag, type}, expect(t, next, ")", "expected ) to close the tagged type")}
  end

  defp args(t, pos) do
    if punct?(t, pos, "<") and not spaced?(t, pos) do
      arg_list(t, pos + 1, [])
    else
      {[], pos}
    end
  end

  defp arg_list(t, pos, acc) do
    {arg, next} = type1(t, pos)
    acc = [arg | acc]

    cond do
      punct?(t, next, ",") -> arg_list(t, next + 1, acc)
      punct?(t, next, ">") -> {Enum.reverse(acc), next + 1}
      true -> fail(t, next, "expected , or > in the generic arguments")
    end
  end

  # ---- groups ----------------------------------------------------------------

  defp group(t, pos) do
    {first, next} = entries(t, pos, [])
    group_choices(t, next, [first])
  end

  defp group_choices(t, pos, acc) do
    if punct?(t, pos, "//") do
      {more, next} = entries(t, pos + 1, [])
      group_choices(t, next, [more | acc])
    else
      {{:group, Enum.reverse(acc)}, pos}
    end
  end

  defp entries(t, pos, acc) do
    if entry_start?(t, pos) do
      {entry, next} = entry(t, pos)
      next = if punct?(t, next, ","), do: next + 1, else: next
      entries(t, next, [entry | acc])
    else
      {Enum.reverse(acc), pos}
    end
  end

  defp entry_start?(t, pos) do
    case at(t, pos) do
      {k, _, _, _, _} when k in [:id, :int, :float, :text, :bytes, :hash] -> true
      {:punct, p, _, _, _} -> p in ["?", "*", "+", "(", "{", "[", "~", "&"]
      _ -> false
    end
  end

  defp entry(t, pos) do
    {occurrence, pos} = occurrence(t, pos)

    case member_key(t, pos) do
      {:ok, key, after_key} ->
        {type, next} = type(t, after_key)
        {{:member, occurrence, key, type}, next}

      :none ->
        if punct?(t, pos, "(") and not paren_type?(t, pos) do
          {group, next} = group(t, pos + 1)

          {{:group_entry, occurrence, group},
           expect(t, next, ")", "expected ) to close the group")}
        else
          {type, next} = type(t, pos)
          {{:entry, occurrence, type}, next}
        end
    end
  end

  # `(...)` in an entry is a group, unless it reads as a whole type
  # followed by what a type may be followed by in a group.
  defp paren_type?(t, pos) do
    {_, next} = type(t, pos)
    not entry_start?(t, next) or punct?(t, next, ",")
  catch
    {:parse, _, _, _} -> false
  end

  defp occurrence(t, pos) do
    case at(t, pos) do
      {:punct, "?", _, _, _} ->
        {{0, 1}, pos + 1}

      {:punct, "+", _, _, _} ->
        {{1, :infinity}, pos + 1}

      {:punct, "*", _, _, _} ->
        bounded_max(t, pos + 1, 0)

      {:int, n, _, _, _} when n >= 0 ->
        if punct?(t, pos + 1, "*") and not spaced?(t, pos + 1),
          do: bounded_max(t, pos + 2, n),
          else: {{1, 1}, pos}

      _ ->
        {{1, 1}, pos}
    end
  end

  defp bounded_max(t, pos, min) do
    case at(t, pos) do
      {:int, m, _, _, false} when m >= 0 -> {{min, m}, pos + 1}
      _ -> {{min, :infinity}, pos}
    end
  end

  # memberkey = type1 S ["^" S] "=>" / bareword S ":" / value S ":"
  defp member_key(t, pos) do
    case at(t, pos) do
      {:id, name, _, _, _} ->
        if punct?(t, pos + 1, ":"), do: {:ok, {:bare, name}, pos + 2}, else: type_key(t, pos)

      {k, v, _, _, _} when k in [:int, :float, :text, :bytes] ->
        if punct?(t, pos + 1, ":"), do: {:ok, {:value, {k, v}}, pos + 2}, else: type_key(t, pos)

      _ ->
        type_key(t, pos)
    end
  end

  defp type_key(t, pos) do
    {key, next} = type1(t, pos)

    cond do
      punct?(t, next, "=>") -> {:ok, {:type, key, false}, next + 1}
      punct?(t, next, "^") and punct?(t, next + 1, "=>") -> {:ok, {:type, key, true}, next + 2}
      true -> :none
    end
  catch
    {:parse, _, _, _} -> :none
  end
end
