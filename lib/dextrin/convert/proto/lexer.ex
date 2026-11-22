defmodule Dextrin.Convert.Proto.Lexer do
  @moduledoc """
  `.proto` text as tokens (protobuf.dev's language specifications for
  proto2, proto3 and editions), for `Dextrin.Convert.Proto.Parser`.

  Each token is `{kind, value, line, column}`:

    * `:ident` -- a name; dotted names are put together by the parser;
    * `:int`, `:float` -- unsigned numbers (a sign is the parser's), a
      float's `inf` and `nan` excepted, which are identifiers here;
    * `:string` -- a string literal's bytes, escapes resolved (a string
      may hold bytes that are no UTF-8, as a `bytes` default does);
    * `:punct` -- one of `; , . = ( ) { } [ ] < > : - + /`;
    * `:eof`.

  Comments come back on their own, each `{first_line, last_line, lines,
  own_line?}`: its text, line by line, without `//`, `/*`, `*/` or a
  leading `*`, and whether nothing but space stands before it on its
  first line.
  """

  @typedoc "One token: kind, value, line, column."
  @type token :: {atom(), term(), pos_integer(), pos_integer()}

  @typedoc "A comment: first and last line, its text lines, whether it stands on its own line."
  @type comment :: {pos_integer(), pos_integer(), [String.t()], boolean()}

  @typedoc "Where the text could not be read, and why."
  @type error :: %{line: pos_integer(), column: pos_integer(), message: String.t()}

  @puncts ~c";,.=(){}[]<>:-+/"

  @doc "The tokens of `text` and its comments, or where it could not be read."
  @spec tokenize(String.t()) :: {:ok, [token()], [comment()]} | {:error, error()}
  def tokenize(text) when is_binary(text) do
    lex(text, 1, 1, true, [], [])
  catch
    {:lex, line, column, message} -> {:error, %{line: line, column: column, message: message}}
  end

  # `fresh` is whether nothing but space came since the line began.
  defp lex(<<>>, line, col, _fresh, tokens, comments),
    do: {:ok, Enum.reverse([{:eof, nil, line, col} | tokens]), Enum.reverse(comments)}

  defp lex(<<"\n", rest::binary>>, line, _col, _fresh, tokens, comments),
    do: lex(rest, line + 1, 1, true, tokens, comments)

  defp lex(<<c, rest::binary>>, line, col, fresh, tokens, comments)
       when c in [?\s, ?\t, ?\r, ?\f, ?\v],
       do: lex(rest, line, col + 1, fresh, tokens, comments)

  defp lex(<<"//", rest::binary>>, line, col, fresh, tokens, comments) do
    {text, rest} = till_newline(rest, "")
    comment = {line, line, [String.trim(text)], fresh}
    lex(rest, line, col + 2 + String.length(text), fresh, tokens, [comment | comments])
  end

  defp lex(<<"/*", rest::binary>>, line, col, fresh, tokens, comments) do
    {text, rest, lines, end_col} = block_comment(rest, line, col, col + 2, "", 0)
    comment = {line, line + lines, block_lines(text), fresh}
    lex(rest, line + lines, end_col, false, tokens, [comment | comments])
  end

  defp lex(text, line, col, _fresh, tokens, comments) do
    {kind, value, rest, width} = token(text, line, col)
    lex(rest, line, col + width, false, [{kind, value, line, col} | tokens], comments)
  end

  defp till_newline(<<"\n", _::binary>> = rest, acc), do: {acc, rest}
  defp till_newline(<<>>, acc), do: {acc, <<>>}

  defp till_newline(text, acc) do
    {c, rest} = String.next_codepoint(text)
    till_newline(rest, acc <> c)
  end

  defp block_comment(text, line, start_col, col, acc, lines) do
    case text do
      <<>> ->
        throw({:lex, line, start_col, "unterminated comment"})

      <<"*/", rest::binary>> ->
        {acc, rest, lines, col + 2}

      <<"\n", rest::binary>> ->
        block_comment(rest, line, start_col, 1, acc <> "\n", lines + 1)

      _ ->
        {c, rest} = String.next_codepoint(text)
        block_comment(rest, line, start_col, col + 1, acc <> c, lines)
    end
  end

  # A block comment's lines, each without the leading `*` many write,
  # leading and trailing empty lines dropped.
  defp block_lines(text) do
    text
    |> String.split("\n")
    |> Enum.map(fn l -> l |> String.trim() |> String.replace_prefix("*", "") |> String.trim() end)
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
  end

  # ---- tokens ----------------------------------------------------------------

  defp token(<<q, rest::binary>>, line, col) when q in [?", ?'] do
    {value, rest, used} = string(rest, q, line, col, [], 1)
    {:string, value, rest, used}
  end

  defp token(<<".", d, _::binary>> = text, line, col) when d in ?0..?9,
    do: number(text, line, col)

  defp token(<<d, _::binary>> = text, line, col) when d in ?0..?9, do: number(text, line, col)

  defp token(<<c, _::binary>> = text, _line, _col) when c in ?a..?z or c in ?A..?Z or c == ?_ do
    {name, rest} = take(text, &(&1 in ?a..?z or &1 in ?A..?Z or &1 in ?0..?9 or &1 == ?_))
    {:ident, name, rest, byte_size(name)}
  end

  defp token(<<c, rest::binary>>, _line, _col) when c in @puncts, do: {:punct, <<c>>, rest, 1}

  defp token(text, line, col) do
    {c, _} = String.next_codepoint(text)
    throw({:lex, line, col, "unexpected character #{inspect(c)}"})
  end

  # ---- numbers ---------------------------------------------------------------

  # intLit = decimalLit | octalLit | hexLit; floatLit = decimals "."
  # [decimals] [exponent] | decimals exponent | "." decimals [exponent]
  defp number(text, line, col) do
    case text do
      <<"0", x, rest::binary>> when x in [?x, ?X] ->
        {hex, rest} = take(rest, &(&1 in ?0..?9 or &1 in ?a..?f or &1 in ?A..?F))
        if hex == "", do: throw({:lex, line, col, "expected hex digits after 0x"})
        {:int, String.to_integer(hex, 16), rest, 2 + byte_size(hex)}

      _ ->
        {int, rest} = digits(text)

        {frac, rest} =
          case rest do
            <<".", r::binary>> ->
              {f, r} = digits(r)
              {"." <> f, r}

            _ ->
              {nil, rest}
          end

        {exp, rest} = exponent(rest)
        width = byte_size(int) + byte_size(frac || "") + byte_size(exp)

        cond do
          frac == nil and exp == "" and String.starts_with?(int, "0") and int != "0" ->
            unless String.match?(int, ~r/\A0[0-7]+\z/),
              do: throw({:lex, line, col, "#{int} is no octal number"})

            {:int, String.to_integer(int, 8), rest, width}

          frac == nil and exp == "" ->
            {:int, String.to_integer(int), rest, width}

          true ->
            int = if int == "", do: "0", else: int
            frac = if frac in [nil, "."], do: ".0", else: frac
            {:float, String.to_float(int <> frac <> exp), rest, width}
        end
    end
  end

  defp exponent(text) do
    case text do
      <<e, s, d, _::binary>> when e in [?e, ?E] and s in [?+, ?-] and d in ?0..?9 ->
        {ds, r} = digits(binary_part(text, 2, byte_size(text) - 2))
        {<<"e", s>> <> ds, r}

      <<e, d, _::binary>> when e in [?e, ?E] and d in ?0..?9 ->
        {ds, r} = digits(binary_part(text, 1, byte_size(text) - 1))
        {"e" <> ds, r}

      _ ->
        {"", text}
    end
  end

  defp digits(text), do: take(text, &(&1 in ?0..?9))

  defp take(text, pred, acc \\ "") do
    case text do
      <<c, rest::binary>> -> if pred.(c), do: take(rest, pred, acc <> <<c>>), else: {acc, text}
      <<>> -> {acc, text}
    end
  end

  # ---- strings ---------------------------------------------------------------

  # A string's body up to its closing quote: \a \b \f \n \r \t \v \\ \'
  # \" \?, octal \ooo, hex \xhh, \uXXXX and \UXXXXXXXX.
  defp string(text, quote, line, col, acc, used) do
    case text do
      <<>> ->
        throw({:lex, line, col, "unterminated string"})

      <<"\n", _::binary>> ->
        throw({:lex, line, col, "a line break in a string; write \\n"})

      <<^quote, rest::binary>> ->
        {IO.iodata_to_binary(Enum.reverse(acc)), rest, used + 1}

      <<"\\", rest::binary>> ->
        {bytes, rest, width} = escape(rest, line, col + used)
        string(rest, quote, line, col, [bytes | acc], used + width)

      _ ->
        {c, rest} = String.next_codepoint(text)
        string(rest, quote, line, col, [c | acc], used + 1)
    end
  end

  @simple %{
    ?a => "\a",
    ?b => "\b",
    ?f => "\f",
    ?n => "\n",
    ?r => "\r",
    ?t => "\t",
    ?v => "\v",
    ?\\ => "\\",
    ?' => "'",
    ?" => "\"",
    ?? => "?"
  }

  defp escape(text, line, col) do
    case text do
      <<c, rest::binary>> when is_map_key(@simple, c) ->
        {Map.fetch!(@simple, c), rest, 2}

      <<x, rest::binary>> when x in [?x, ?X] ->
        case take(rest, &(&1 in ?0..?9 or &1 in ?a..?f or &1 in ?A..?F)) do
          {"", _} -> throw({:lex, line, col, "expected hex digits after \\x"})
          {hex, _} -> hex_escape(String.slice(hex, 0, 2), rest)
        end

      <<d, _::binary>> when d in ?0..?7 ->
        {oct, _} = take(text, &(&1 in ?0..?7))
        oct = String.slice(oct, 0, 3)
        value = String.to_integer(oct, 8)
        if value > 255, do: throw({:lex, line, col, "\\#{oct} is more than a byte"})

        {<<value>>, binary_part(text, byte_size(oct), byte_size(text) - byte_size(oct)),
         1 + byte_size(oct)}

      <<"u", h::binary-size(4), rest::binary>> ->
        {unicode(h, line, col), rest, 6}

      <<"U", h::binary-size(8), rest::binary>> ->
        {unicode(h, line, col), rest, 10}

      _ ->
        throw({:lex, line, col, "invalid escape in a string"})
    end
  end

  defp hex_escape(hex, rest) do
    {<<String.to_integer(hex, 16)>>,
     binary_part(rest, byte_size(hex), byte_size(rest) - byte_size(hex)), 2 + byte_size(hex)}
  end

  defp unicode(hex, line, col) do
    unless String.match?(hex, ~r/\A[0-9a-fA-F]+\z/),
      do: throw({:lex, line, col, "invalid \\u escape"})

    n = String.to_integer(hex, 16)

    if n > 0x10FFFF or n in 0xD800..0xDFFF,
      do: throw({:lex, line, col, "no Unicode scalar value: #{hex}"}),
      else: <<n::utf8>>
  end
end
