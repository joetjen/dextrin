defmodule Dextrin.Convert.Cddl.ParserTest do
  @moduledoc """
  Reading CDDL (RFC 8610 Appendix B, with RFC 9682's changes) into the
  tree the CDDL converter works from (T679, design/cddl.md, "The
  parser").
  """

  use ExUnit.Case, async: true

  alias Dextrin.Convert.Cddl.Parser

  defp rules(text) do
    {:ok, rules} = Parser.parse(text)
    rules
  end

  defp body(text) do
    [%{body: body}] = rules(text)
    body
  end

  defp error(text) do
    {:error, error} = Parser.parse(text)
    error
  end

  describe "rules" do
    test "a rule names a type, and the first rule comes first" do
      assert [
               %{name: "root", assign: :define, params: [], body: {:name, "item", []}, line: 1},
               %{name: "item", body: {:name, "tstr", []}, line: 2}
             ] = rules("root = item\nitem = tstr\n")
    end

    test "/= and //= extend a type and a group choice" do
      assert [%{assign: :define}, %{assign: :extend_type}, %{assign: :extend_group}] =
               rules("a = int\na /= tstr\ng //= (x: int)\n")
    end

    test "a generic rule names its parameters" do
      assert [%{name: "pair", params: ["k", "v"], body: {:array, _}}] =
               rules("pair<k, v> = [k, v]")
    end

    test "the comment lines right above a rule are its comments" do
      assert [%{comments: ["An order.", "Placed once."]}, %{comments: []}] =
               rules("; An order.\n;Placed once.\norder = {id: uint}\n\nx = int ; not above\n")
    end

    test "a rule may run over several lines, and rules need no separator" do
      assert [%{name: "a", body: {:choice, [_, _, _]}}, %{name: "b"}] =
               rules("a = int\n  / tstr\n  / bstr b = bool")
    end

    test "socket names begin with $ and $$" do
      assert [%{name: "$alg"}, %{name: "$$ext"}] = rules("$alg /= 1\n$$ext //= (x: 1)\n")
    end
  end

  describe "types" do
    test "a type choice" do
      assert {:choice, [{:name, "int", []}, {:name, "tstr", []}, {:name, "nil", []}]} =
               body("a = int / tstr / nil")
    end

    test "numbers: integers in every base, floats, a negative value" do
      assert {:choice,
              [
                {:int, 10},
                {:int, 31},
                {:int, 5},
                {:int, -3},
                {:float, 1.5},
                {:float, 1.0e3},
                {:float, 1.0}
              ]} = body("a = 10 / 0x1F / 0b101 / -3 / 1.5 / 1e3 / 0x1p0")
    end

    test "text with escapes, and the byte strings" do
      assert {:choice,
              [{:text, "a\"b\\é\u{1F600}"}, {:bytes, "hi"}, {:bytes, <<1, 255>>}, {:bytes, "AQ"}]} =
               body(~S|a = "a\"b\\é😀" / 'hi' / h'01 ff' / b64'QVE='|)
    end

    test "ranges, inclusive and exclusive, between values and names" do
      assert {:range, {:int, 1}, {:int, 10}, :inclusive} = body("a = 1..10")
      assert {:range, {:float, +0.0}, {:name, "max", []}, :exclusive} = body("a = 0.0...max")
    end

    test "a control operator and its argument" do
      assert {:ctl, {:name, "bstr", []}, "size", {:int, 16}} = body("a = bstr .size 16")

      assert {:ctl, {:name, "tstr", []}, "regexp", {:text, "[a-z]+"}} =
               body(~S|a = tstr .regexp "[a-z]+"|)
    end

    test "a name with generic arguments, and a type in parentheses" do
      assert {:name, "pair", [{:name, "tstr", []}, {:paren, {:choice, _}}]} =
               body("a = pair<tstr, (int / nil)>")
    end

    test "tags and major types" do
      assert {:tag, 6, 32, {:name, "tstr", []}} = body("a = #6.32(tstr)")
      assert {:tag, 6, nil, {:name, "any", []}} = body("a = #6(any)")
      assert {:major, 7, 25} = body("a = #7.25")
      assert {:major, 1, nil} = body("a = #1")
      assert :any_item = body("a = #")
    end

    test "unwrap and choice-from-group" do
      assert {:unwrap, {:name, "base", []}} = body("a = ~base")
      assert {:enum, {:name, "colors", []}} = body("a = &colors")

      assert {:enum, {:group, [[{:member, {1, 1}, {:bare, "red"}, {:int, 1}} | _]]}} =
               body("a = &(red: 1, blue: 2)")
    end
  end

  describe "groups" do
    test "a map's entries: bareword, value and type keys, with occurrences" do
      assert {:map,
              {:group,
               [
                 [
                   {:member, {1, 1}, {:bare, "id"}, {:name, "uint", []}},
                   {:member, {0, 1}, {:value, {:text, "note"}}, {:name, "tstr", []}},
                   {:member, {1, 1}, {:value, {:int, 1}}, {:name, "int", []}},
                   {:member, {0, :infinity}, {:type, {:name, "tstr", []}, false},
                    {:name, "any", []}},
                   {:member, {2, 5}, {:type, {:name, "int", []}, true}, {:name, "bool", []}}
                 ]
               ]}} =
               body(~S|a = {id: uint, ? "note": tstr, 1: int, * tstr => any 2*5 int ^ => bool}|)
    end

    test "1 => T is a type key whose type is a value" do
      assert {:map,
              {:group, [[{:member, {1, 1}, {:type, {:int, 1}, false}, {:name, "int", []}}]]}} =
               body("a = {1 => int}")
    end

    test "an array's entries, a nested group, and + with no bound" do
      assert {:array,
              {:group,
               [
                 [
                   {:entry, {1, 1}, {:name, "tstr", []}},
                   {:group_entry, {1, :infinity},
                    {:group, [[{:entry, {1, 1}, {:name, "int", []}}, {:entry, {1, 1}, _}]]}}
                 ]
               ]}} = body("a = [tstr, + (int, bool)]")
    end

    test "a group choice" do
      assert {:map, {:group, [[{:member, _, {:bare, "a"}, _}], [{:member, _, {:bare, "b"}, _}]]}} =
               body("x = {a: int // b: tstr}")
    end

    test "a rule whose body is a group" do
      assert [%{name: "hdr", body: {:group, [[{:member, _, {:bare, "alg"}, _}, _]]}}] =
               rules("hdr = (alg: int, kid: bstr)")

      assert [%{name: "one", body: {:group, [[{:member, {0, 1}, {:bare, "x"}, _}]]}}] =
               rules("one = ? x: int")
    end

    test "commas are optional, and a trailing one is allowed" do
      assert {:map, {:group, [[_, _]]}} = body("a = {x: int y: int,}")
    end

    test "a name in a group is an entry, which the converter tells apart" do
      assert {:map, {:group, [[{:entry, {0, :infinity}, {:name, "ext", []}}]]}} =
               body("a = {* ext}")
    end
  end

  test "rules from the RFCs: COSE and RFC 8610's examples" do
    rules = rules(File.read!("test/fixtures/cddl/rfc-samples.cddl"))

    assert length(rules) == 53
    assert %{comments: ["COSE (RFC 9052), abridged"]} = hd(rules)

    assert %{body: {:group, [[_, _, _, _, {:group_entry, {0, 1}, {:group, [_, _]}}]]}} =
             Enum.find(rules, &(&1.name == "Generic_Headers"))
  end

  describe "errors" do
    test "name the line, the column and what was expected" do
      assert %{line: 2, column: 11, message: "expected a type"} = error("a = int\nb = int / ]\n")
      assert %{line: 3, column: 1, message: "expected a type"} = error("a = int\nb = int /\n")
    end

    test "an unclosed map" do
      assert %{line: 1, message: "expected } to close the map" <> _} = error("a = {x: int")
    end

    test "text that is no rule" do
      assert %{line: 1, column: 1, message: "expected a rule name"} = error("= int")
    end

    test "an empty specification" do
      assert %{message: "no rules"} = error("; nothing\n")
    end
  end
end
