defmodule Dextrin.Convert.Cddl.Lexer do
  @moduledoc """
  CDDL text as tokens (RFC 8610 Appendix B, with RFC 9682's escapes),
  for `Dextrin.Convert.Cddl.Parser`.

  Each token is `{kind, value, line, column, spaced?}`: `spaced?` says
  whether white space or a comment stands right before it, which CDDL's
  occurrence indicator needs (`2*5 int` is "two to five ints", `2 * 5`
  is no such thing). The kinds:

    * `:id` -- a name, `$` and `$$` sockets included;
    * `:int`, `:float` -- numbers, a sign included;
    * `:text` -- a text string, its escapes resolved;
    * `:bytes` -- `'...'`, `h'...'` or `b64'...'`, as the bytes they are;
    * `:ctl` -- a control operator, its name without the dot;
    * `:hash` -- `#`, `#N` or `#N.M`, value `{major, argument}` (each
      `nil` when not written), `#N.<` with argument `:expr` (RFC 9682);
    * `:punct` -- an operator or bracket, value the text;
    * `:eof`.

  Comments are not tokens. They come back on their own, each
  `{line, text, own_line?}`, so the parser can give a rule the comment
  lines right above it.
  """

  @typedoc "One token: kind, value, line, column, and whether space stands before it."
  @type token :: {atom(), term(), pos_integer(), pos_integer(), boolean()}

  @typedoc "A comment: its line, its text after `;`, and whether nothing else is on the line."
  @type comment :: {pos_integer(), String.t(), boolean()}

  @typedoc "Where the text could not be read, and why."
  @type error :: %{line: pos_integer(), column: pos_integer(), message: String.t()}

  # Longest first, so "//=" is not read as "/" "/" "=".
  @puncts [
    "//=",
    "...",
    "/=",
    "//",
    "=>",
    "..",
    "=",
    "/",
    "(",
    ")",
    "{",
    "}",
    "[",
    "]",
    "<",
    ">",
    ",",
    ":",
    "^",
    "?",
    "*",
    "+",
    "~",
    "&"
  ]

  @doc "The tokens of `text` and its comments, or where it could not be read."
  @spec tokenize(String.t()) :: {:ok, [token()], [comment()]} | {:error, error()}
  def tokenize(text) when is_binary(text) do
    lex(text, 1, 1, true, true, [], [])
  catch
    {:lex, line, column, message} -> {:error, %{line: line, column: column, message: message}}
  end

  # `spaced` is whether space or a comment came since the last token;
  # `fresh` whether nothing but space came since the line began.
  defp lex(<<>>, line, col, spaced, _fresh, tokens, comments),
    do: {:ok, Enum.reverse([{:eof, nil, line, col, spaced} | tokens]), Enum.reverse(comments)}

  defp lex(<<"\n", rest::binary>>, line, _col, _spaced, _fresh, tokens, comments),
    do: lex(rest, line + 1, 1, true, true, tokens, comments)

  defp lex(<<c, rest::binary>>, line, col, _spaced, fresh, tokens, comments)
       when c in [?\s, ?\t, ?\r],
       do: lex(rest, line, col + 1, true, fresh, tokens, comments)

  defp lex(<<";", rest::binary>>, line, col, _spaced, fresh, tokens, comments) do
    {comment, rest} = till_newline(rest, "")

    lex(rest, line, col + 1 + String.length(comment), true, fresh, tokens, [
      {line, String.trim(comment), fresh} | comments
    ])
  end

  defp lex(text, line, col, spaced, _fresh, tokens, comments) do
    {kind, value, rest, width, lines} = token(text, line, col)
    {line2, col2} = if lines == 0, do: {line, col + width}, else: {line + lines, width}
    lex(rest, line2, col2, false, false, [{kind, value, line, col, spaced} | tokens], comments)
  end

  defp till_newline(<<"\n", _::binary>> = rest, acc), do: {acc, rest}
  defp till_newline(<<>>, acc), do: {acc, <<>>}

  defp till_newline(text, acc) do
    {c, rest} = String.next_codepoint(text)
    till_newline(rest, acc <> c)
  end

  # One token at the start of `text`: kind, value, the rest, and how far
  # it reaches -- its width in columns when on one line, or the number of
  # lines it crosses and the column after it.
  defp token(<<"\"", rest::binary>>, line, col) do
    {value, rest, used} = text_string(rest, ?", line, col + 1, [])
    one_line(:text, value, rest, used + 1)
  end

  defp token(<<"'", rest::binary>>, line, col) do
    {value, rest, used} = text_string(rest, ?', line, col + 1, [])
    one_line(:bytes, value, rest, used + 1)
  end

  defp token(<<"h'", rest::binary>>, line, col), do: encoded_bytes(rest, :hex, line, col, 2)
  defp token(<<"b64'", rest::binary>>, line, col), do: encoded_bytes(rest, :base64, line, col, 4)

  defp token(<<"#", rest::binary>>, _line, _col) do
    case rest do
      <<d, ".<", rest::binary>> when d in ?0..?9 ->
        one_line(:hash, {d - ?0, :expr}, "<" <> rest, 3)

      <<d, ".", rest2::binary>> = after_hash when d in ?0..?9 ->
        case digits(rest2) do
          {"", _} ->
            one_line(
              :hash,
              {d - ?0, nil},
              binary_part(after_hash, 1, byte_size(after_hash) - 1),
              2
            )

          {ds, rest3} ->
            one_line(:hash, {d - ?0, String.to_integer(ds)}, rest3, 3 + byte_size(ds))
        end

      <<d, rest::binary>> when d in ?0..?9 ->
        one_line(:hash, {d - ?0, nil}, rest, 2)

      _ ->
        one_line(:hash, {nil, nil}, rest, 1)
    end
  end

  defp token(<<"-", d, _::binary>> = text, line, col) when d in ?0..?9,
    do: number(text, line, col)

  defp token(<<d, _::binary>> = text, line, col) when d in ?0..?9, do: number(text, line, col)

  defp token(<<".", c, _::binary>> = text, line, col) when c != ?. do
    case identifier(binary_part(text, 1, byte_size(text) - 1)) do
      {"", _} -> throw({:lex, line, col, "expected a control operator after ."})
      {name, rest} -> one_line(:ctl, name, rest, 1 + String.length(name))
    end
  end

  defp token(text, line, col) do
    case identifier(text) do
      {"", _} ->
        case Enum.find(@puncts, &String.starts_with?(text, &1)) do
          nil ->
            {c, _} = String.next_codepoint(text)
            throw({:lex, line, col, "unexpected character #{inspect(c)}"})

          p ->
            one_line(
              :punct,
              p,
              binary_part(text, byte_size(p), byte_size(text) - byte_size(p)),
              byte_size(p)
            )
        end

      {name, rest} ->
        one_line(:id, name, rest, String.length(name))
    end
  end

  defp one_line(kind, value, rest, width), do: {kind, value, rest, width, 0}

  # ---- names -----------------------------------------------------------------

  # id = EALPHA *(*("-" / ".") (EALPHA / DIGIT)); EALPHA = ALPHA / "@" / "_" / "$"
  defp identifier(<<c, _::binary>> = text) when c in ?a..?z or c in ?A..?Z or c in [?@, ?_, ?$] do
    {name, rest} = id_rest(binary_part(text, 1, byte_size(text) - 1), <<c>>)
    {name, rest}
  end

  defp identifier(text), do: {"", text}

  defp id_rest(text, acc) do
    case text do
      <<c, rest::binary>> when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?@, ?_, ?$] ->
        id_rest(rest, acc <> <<c>>)

      <<c, _::binary>> when c in [?-, ?.] ->
        {joiners, after_joiners} = joiners(text, "")

        case after_joiners do
          <<c2, _::binary>>
          when c2 in ?a..?z or c2 in ?A..?Z or c2 in ?0..?9 or c2 in [?@, ?_, ?$] ->
            id_rest(after_joiners, acc <> joiners)

          _ ->
            {acc, text}
        end

      _ ->
        {acc, text}
    end
  end

  defp joiners(<<c, rest::binary>>, acc) when c in [?-, ?.], do: joiners(rest, acc <> <<c>>)
  defp joiners(rest, acc), do: {acc, rest}

  # ---- numbers ---------------------------------------------------------------

  defp number(text, line, col) do
    {sign, body} =
      case text do
        <<"-", rest::binary>> -> {-1, rest}
        _ -> {1, text}
      end

    signed = if sign == -1, do: 1, else: 0

    case body do
      <<"0x", rest::binary>> ->
        {hex, rest} = take(rest, &hex?/1)
        if hex == "", do: throw({:lex, line, col, "expected hex digits after 0x"})

        case rest do
          <<c, _::binary>> when c in [?., ?p, ?P] ->
            {value, rest, used} = hexfloat(hex, rest, line, col)
            one_line(:float, sign * value, rest, signed + 2 + byte_size(hex) + used)

          _ ->
            one_line(:int, sign * String.to_integer(hex, 16), rest, signed + 2 + byte_size(hex))
        end

      <<"0b", rest::binary>> ->
        {bin, rest} = take(rest, &(&1 in [?0, ?1]))
        if bin == "", do: throw({:lex, line, col, "expected binary digits after 0b"})
        one_line(:int, sign * String.to_integer(bin, 2), rest, signed + 2 + byte_size(bin))

      _ ->
        {int, rest} = digits(body)

        {frac, rest} =
          case rest do
            <<".", d, _::binary>> when d in ?0..?9 ->
              {f, r} = digits(binary_part(rest, 1, byte_size(rest) - 1))
              {"." <> f, r}

            _ ->
              {"", rest}
          end

        {exp, rest} =
          case rest do
            <<e, s, d, _::binary>> when e in [?e, ?E] and s in [?+, ?-] and d in ?0..?9 ->
              {ds, r} = digits(binary_part(rest, 2, byte_size(rest) - 2))
              {<<"e", s>> <> ds, r}

            <<e, d, _::binary>> when e in [?e, ?E] and d in ?0..?9 ->
              {ds, r} = digits(binary_part(rest, 1, byte_size(rest) - 1))
              {"e" <> ds, r}

            _ ->
              {"", rest}
          end

        width = signed + byte_size(int) + byte_size(frac) + byte_size(exp)

        if frac == "" and exp == "" do
          one_line(:int, sign * String.to_integer(int), rest, width)
        else
          frac = if frac == "", do: ".0", else: frac
          one_line(:float, sign * String.to_float(int <> frac <> exp), rest, width)
        end
    end
  end

  # hexfloat = ["-"] "0x" 1*HEXDIG ["." 1*HEXDIG] "p" exponent
  defp hexfloat(int_hex, rest, line, col) do
    {frac_hex, rest, frac_used} =
      case rest do
        <<".", r::binary>> ->
          {f, r} = take(r, &hex?/1)
          {f, r, 1 + byte_size(f)}

        _ ->
          {"", rest, 0}
      end

    case rest do
      <<p, r::binary>> when p in [?p, ?P] ->
        {esign, r, sused} =
          case r do
            <<"-", r2::binary>> -> {-1, r2, 1}
            <<"+", r2::binary>> -> {1, r2, 1}
            _ -> {1, r, 0}
          end

        {ds, r} = digits(r)
        if ds == "", do: throw({:lex, line, col, "expected an exponent after p"})
        mantissa = String.to_integer(int_hex <> frac_hex, 16)
        value = mantissa * :math.pow(2, esign * String.to_integer(ds) - 4 * byte_size(frac_hex))
        {value * 1.0, r, frac_used + 1 + sused + byte_size(ds)}

      _ ->
        throw({:lex, line, col, "expected p and an exponent in a hex float"})
    end
  end

  defp hex?(c), do: c in ?0..?9 or c in ?a..?f or c in ?A..?F
  defp digits(text), do: take(text, &(&1 in ?0..?9))

  defp take(text, pred, acc \\ "") do
    case text do
      <<c, rest::binary>> -> if pred.(c), do: take(rest, pred, acc <> <<c>>), else: {acc, text}
      <<>> -> {acc, text}
    end
  end

  # ---- strings ---------------------------------------------------------------

  # The body of "..." or '...' up to its closing quote, escapes resolved
  # (RFC 9682 §2.1.1: \" \' \\ \/ \b \f \n \r \t, \uXXXX with surrogate
  # pairs, \u{X...}). Answers the value, the rest, and the columns used.
  defp text_string(text, quote, line, col, acc) do
    case text do
      <<>> ->
        throw(
          {:lex, line, col, "unterminated #{if quote == ?", do: "text", else: "byte"} string"}
        )

      <<"\n", _::binary>> ->
        throw({:lex, line, col, "a line break in a string; write \\n"})

      <<^quote, rest::binary>> ->
        {acc |> Enum.reverse() |> Enum.map_join(&elem(&1, 0)), rest, used(acc) + 1}

      <<"\\", rest::binary>> ->
        {char, rest, width} = escape(rest, line, col)
        text_string(rest, quote, line, col + width, [{char, width} | acc])

      _ ->
        {c, rest} = String.next_codepoint(text)
        text_string(rest, quote, line, col + 1, [{c, 1} | acc])
    end
  end

  defp used(acc), do: acc |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  defp escape(text, line, col) do
    case text do
      <<c, rest::binary>> when c in [?", ?', ?\\, ?/] -> {<<c>>, rest, 2}
      <<"b", rest::binary>> -> {"\b", rest, 2}
      <<"f", rest::binary>> -> {"\f", rest, 2}
      <<"n", rest::binary>> -> {"\n", rest, 2}
      <<"r", rest::binary>> -> {"\r", rest, 2}
      <<"t", rest::binary>> -> {"\t", rest, 2}
      <<"u{", rest::binary>> -> braced_escape(rest, line, col)
      <<"u", h::binary-size(4), rest::binary>> -> four_hex(h, rest, line, col)
      _ -> throw({:lex, line, col, "invalid escape in a string"})
    end
  end

  defp braced_escape(text, line, col) do
    {hex, rest} = take(text, &hex?/1)

    case rest do
      <<"}", rest::binary>> when hex != "" ->
        {codepoint(String.to_integer(hex, 16), line, col), rest, 4 + byte_size(hex)}

      _ ->
        throw({:lex, line, col, "invalid \\u{...} escape"})
    end
  end

  defp four_hex(h, rest, line, col) do
    unless String.match?(h, ~r/\A[0-9a-fA-F]{4}\z/),
      do: throw({:lex, line, col, "invalid \\u escape"})

    high = String.to_integer(h, 16)

    cond do
      high in 0xD800..0xDBFF ->
        case rest do
          <<"\\u", l::binary-size(4), rest2::binary>> ->
            low = if String.match?(l, ~r/\A[0-9a-fA-F]{4}\z/), do: String.to_integer(l, 16)

            if low in 0xDC00..0xDFFF,
              do:
                {codepoint(0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00), line, col), rest2,
                 12},
              else: throw({:lex, line, col, "a high surrogate without its low surrogate"})

          _ ->
            throw({:lex, line, col, "a high surrogate without its low surrogate"})
        end

      high in 0xDC00..0xDFFF ->
        throw({:lex, line, col, "a low surrogate on its own"})

      true ->
        {codepoint(high, line, col), rest, 6}
    end
  end

  defp codepoint(n, line, col) do
    if n > 0x10FFFF or n in 0xD800..0xDFFF,
      do: throw({:lex, line, col, "no Unicode scalar value: #{Integer.to_string(n, 16)}"}),
      else: <<n::utf8>>
  end

  # h'...' and b64'...': the digits, with white space and comments
  # between them (RFC 8610 §G.2), up to the closing quote.
  defp encoded_bytes(text, base, line, col, prefix) do
    {digits, rest, lines, end_col} = encoded(text, line, col + prefix, "", 0)

    value =
      case base do
        :hex ->
          if rem(byte_size(digits), 2) == 1,
            do: throw({:lex, line, col, "h'...' holds an odd number of hex digits"})

          case Base.decode16(digits, case: :mixed) do
            {:ok, v} -> v
            :error -> throw({:lex, line, col, "h'...' holds what is no hex digit"})
          end

        :base64 ->
          base64(digits, line, col)
      end

    if lines == 0,
      do: {:bytes, value, rest, end_col - col, 0},
      else: {:bytes, value, rest, end_col, lines}
  end

  defp encoded(text, line, col, acc, lines) do
    case text do
      <<>> -> throw({:lex, line, col, "unterminated byte string"})
      <<"'", rest::binary>> -> {acc, rest, lines, col + 1}
      <<"\n", rest::binary>> -> encoded(rest, line + 1, 1, acc, lines + 1)
      <<c, rest::binary>> when c in [?\s, ?\t, ?\r] -> encoded(rest, line, col + 1, acc, lines)
      <<"#", rest::binary>> -> skip_comment(rest, line, col, acc, lines)
      <<";", rest::binary>> -> skip_comment(rest, line, col, acc, lines)
      <<c, rest::binary>> -> encoded(rest, line, col + 1, acc <> <<c>>, lines)
    end
  end

  defp skip_comment(text, line, col, acc, lines) do
    {_, rest} = till_newline(text, "")
    encoded(rest, line, col, acc, lines)
  end

  # base64 or base64url, padded or not (RFC 8610 §G.2 takes either).
  defp base64(digits, line, col) do
    normalized =
      digits
      |> String.trim_trailing("=")
      |> String.replace("-", "+")
      |> String.replace("_", "/")

    case Base.decode64(normalized, padding: false) do
      {:ok, v} -> v
      :error -> throw({:lex, line, col, "b64'...' holds what is no base64"})
    end
  end
end
