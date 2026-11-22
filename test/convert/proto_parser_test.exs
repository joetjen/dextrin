defmodule Dextrin.Convert.Proto.ParserTest do
  @moduledoc """
  Reading `.proto` files (proto2, proto3 and editions, as protobuf.dev's
  language specifications write them) into the tree the Protobuf
  converter works from (T680, design/protobuf.md, "The parser").
  """

  use ExUnit.Case, async: true

  alias Dextrin.Convert.Proto.Parser

  defp file(text) do
    {:ok, file} = Parser.parse(text)
    file
  end

  defp message(text) do
    %{definitions: [{:message, message}]} = file(text)
    message
  end

  defp error(text) do
    {:error, error} = Parser.parse(text)
    error
  end

  describe "the file" do
    test "syntax, package, imports and file options" do
      assert %{
               syntax: "proto3",
               edition: nil,
               package: "acme.shop.v1",
               imports: [
                 %{path: "google/protobuf/timestamp.proto", kind: :normal},
                 %{path: "acme/common.proto", kind: :public},
                 %{path: "old.proto", kind: :weak}
               ],
               options: [
                 {"java_package", {:string, "com.acme.shop"}},
                 {"optimize_for", {:ident, "SPEED"}}
               ],
               definitions: []
             } =
               file("""
               syntax = "proto3";
               package acme.shop.v1;
               import "google/protobuf/timestamp.proto";
               import public "acme/common.proto";
               import weak 'old.proto';
               option java_package = "com.acme.shop";
               option optimize_for = SPEED;
               """)
    end

    test "no syntax line is proto2, and an edition is read" do
      assert %{syntax: "proto2", edition: nil} = file("message A {}")
      assert %{syntax: "editions", edition: "2023"} = file(~s|edition = "2023";\nmessage A {}|)
    end

    test "empty statements are allowed" do
      assert %{definitions: [{:message, %{name: "A"}}]} =
               file(~s|syntax = "proto3";;\nmessage A {;};|)
    end
  end

  describe "messages" do
    test "fields: labels, scalar and named types, numbers, options" do
      assert %{
               name: "Order",
               body: [
                 {:field,
                  %{label: nil, type: {:scalar, "string"}, name: "id", number: 1, options: []}},
                 {:field, %{label: :repeated, type: {:ref, "Line"}, name: "lines", number: 2}},
                 {:field,
                  %{
                    label: :optional,
                    type: {:ref, ".acme.common.Money"},
                    name: "total",
                    number: 3
                  }},
                 {:field,
                  %{
                    type: {:scalar, "int64"},
                    name: "old",
                    number: 0x10,
                    options: [{"deprecated", {:ident, "true"}}, {"json_name", {:string, "o"}}]
                  }}
               ]
             } =
               message("""
               message Order {
                 string id = 1;
                 repeated Line lines = 2;
                 optional .acme.common.Money total = 3;
                 int64 old = 0x10 [deprecated = true, json_name = "o"];
               }
               """)
    end

    test "map fields, nested messages and enums, oneofs" do
      assert %{
               body: [
                 {:field, %{type: {:map, "string", {:ref, "Line"}}, name: "by_sku", number: 1}},
                 {:message, %{name: "Line", body: [{:field, %{name: "sku"}}]}},
                 {:enum, %{name: "State"}},
                 {:oneof,
                  %{
                    name: "payment",
                    body: [
                      {:field, %{label: nil, type: {:scalar, "string"}, name: "card", number: 4}},
                      {:option, "(acme.required)", {:ident, "true"}},
                      {:field, %{type: {:ref, "Iban"}, name: "iban", number: 5}}
                    ]
                  }}
               ]
             } =
               message("""
               message Order {
                 map<string, Line> by_sku = 1;
                 message Line { string sku = 1; }
                 enum State { NEW = 0; }
                 oneof payment {
                   string card = 4;
                   option (acme.required) = true;
                   Iban iban = 5;
                 }
               }
               """)
    end

    test "reserved numbers, ranges and names, and extension ranges" do
      assert %{
               body: [
                 {:reserved, [{2, 2}, {15, 20}, {100, :max}]},
                 {:reserved, ["old", "older"]},
                 {:extensions, [{1000, 1999}], [{"verification", {:ident, "UNVERIFIED"}}]}
               ]
             } =
               message("""
               message A {
                 reserved 2, 15 to 20, 100 to max;
                 reserved "old", 'older';
                 extensions 1000 to 1999 [verification = UNVERIFIED];
               }
               """)
    end

    test "editions reserve names as identifiers" do
      assert %{body: [{:reserved, ["old"]}]} =
               message(~s|edition = "2023";\nmessage A { reserved old; }|)
    end

    test "proto2: required, defaults, groups, extend" do
      assert %{
               definitions: [
                 {:message,
                  %{
                    body: [
                      {:field,
                       %{
                         label: :required,
                         name: "n",
                         options: [{"default", {:int, -5}}]
                       }},
                      {:field,
                       %{name: "f", options: [{"default", {:float, :negative_infinity}}]}},
                      {:field, %{name: "s", options: [{"default", {:string, "ab\n"}}]}},
                      {:group,
                       %{
                         label: :optional,
                         name: "Result",
                         number: 4,
                         body: [{:field, %{name: "url"}}]
                       }}
                    ]
                  }},
                 {:extend, %{type: "A", body: [{:field, %{name: "extra", number: 100}}]}}
               ]
             } =
               file("""
               syntax = "proto2";
               message A {
                 required int32 n = 1 [default = -5];
                 optional double f = 2 [default = -inf];
                 optional string s = 3 [default = "a" "b\\n"];
                 optional group Result = 4 { optional string url = 1; }
               }
               extend A { optional int32 extra = 100; }
               """)
    end

    test "option names with extensions, and message-literal values" do
      assert %{
               body: [
                 {:field,
                  %{
                    options: [
                      {"(buf.validate.field).string",
                       {:message,
                        [
                          {"min_len", {:int, 1}},
                          {"max_len", {:int, 64}},
                          {"in", {:list, [{:string, "a"}, {:string, "b"}]}}
                        ]}},
                      {"(buf.validate.field).required", {:ident, "true"}}
                    ]
                  }},
                 {:option, "(acme.msg).tags",
                  {:message,
                   [{"name", {:string, "x"}}, {"inner", {:message, [{"on", {:ident, "true"}}]}}]}}
               ]
             } =
               message("""
               message A {
                 string name = 1 [
                   (buf.validate.field).string = {min_len: 1, max_len: 64 in: ["a", "b"]},
                   (buf.validate.field).required = true
                 ];
                 option (acme.msg).tags = { name: "x"; inner { on: true } };
               }
               """)
    end

    test "the comments right above a definition are its comments" do
      assert %{
               comments: ["An order.", "Placed once."],
               body: [{:field, %{comments: ["The id."]}}, {:field, %{comments: []}}]
             } =
               message("""
               // An order.
               /* Placed once. */
               message Order {
                 // The id.
                 string id = 1;

                 string note = 2; // not above
               }
               """)
    end
  end

  describe "enums and services" do
    test "values, negative and hex numbers, value options, aliases, reserved" do
      assert %{
               definitions: [
                 {:enum,
                  %{
                    name: "Color",
                    body: [
                      {:option, "allow_alias", {:ident, "true"}},
                      {:value, %{name: "RED", number: 0, options: []}},
                      {:value,
                       %{name: "CRIMSON", number: 0, options: [{"deprecated", {:ident, "true"}}]}},
                      {:value, %{name: "BLUE", number: -1}},
                      {:value, %{name: "GREEN", number: 16}},
                      {:reserved, [{5, 9}]},
                      {:reserved, ["PINK"]}
                    ]
                  }}
               ]
             } =
               file("""
               enum Color {
                 option allow_alias = true;
                 RED = 0;
                 CRIMSON = 0 [deprecated = true];
                 BLUE = -1;
                 GREEN = 0x10;
                 reserved 5 to 9;
                 reserved "PINK";
               }
               """)
    end

    test "a service is read, its rpcs with their types" do
      assert %{
               definitions: [
                 {:service,
                  %{
                    name: "Shop",
                    body: [
                      {:rpc, %{name: "Get", input: {"Req", false}, output: {"Res", false}}},
                      {:rpc,
                       %{
                         name: "Watch",
                         input: {".acme.Req", false},
                         output: {"Res", true},
                         options: [{"deprecated", {:ident, "true"}}]
                       }}
                    ]
                  }}
               ]
             } =
               file("""
               service Shop {
                 rpc Get (Req) returns (Res);
                 rpc Watch(.acme.Req) returns (stream Res) { option deprecated = true; }
               }
               """)
    end
  end

  describe "literals" do
    test "numbers in every base, floats, inf and nan" do
      assert %{
               body: [
                 {:option, "a", {:int, 8}},
                 {:option, "b", {:int, 255}},
                 {:option, "c", {:float, 1.5}},
                 {:option, "d", {:float, 0.5}},
                 {:option, "e", {:float, 1.0e10}},
                 {:option, "f", {:float, 2.0}},
                 {:option, "g", {:float, :infinity}},
                 {:option, "h", {:float, :nan}},
                 {:option, "i", {:int, -3}}
               ]
             } =
               message(
                 "message A { option a = 010; option b = 0xFF; option c = 1.5; option d = .5; option e = 1e10; option f = 2.; option g = inf; option h = nan; option i = -3; }"
               )
    end

    test "string escapes" do
      assert %{options: [{"x", {:string, <<"\a\b\f\n\r\t\v\\'\"?", 7, 0xFF, "é", "😀">>}}]} =
               file(~S|option x = "\a\b\f\n\r\t\v\\\'\"\?\7\xffé\U0001F600";|)
    end
  end

  describe "fixtures" do
    test "a service file with HTTP annotations, protovalidate and a CEL rule" do
      %{definitions: [{:message, shelf}, {:service, library}, {:message, _}]} =
        file(File.read!("test/fixtures/proto/library.proto"))

      assert %{comments: ["A shelf."], body: body} = shelf

      assert [{"(buf.validate.field).string.pattern", {:string, "^shelves/[0-9]+$"}}] =
               elem(hd(body), 1).options

      assert {:option, "(buf.validate.message).cel",
              {:message, [{"id", _}, {"message", _}, {"expression", _}]}} =
               List.last(body)

      assert %{
               body: [
                 {:rpc,
                  %{options: [{"(google.api.http)", {:message, [_, {"additional_bindings", _}]}}]}},
                 _
               ]
             } =
               library
    end

    test "an editions file with features" do
      assert %{
               syntax: "editions",
               options: [{"features.field_presence", {:ident, "IMPLICIT"}}],
               definitions: [
                 {:message, %{body: [_, _, {:extensions, [{100, :max}], []}]}},
                 {:extend, _}
               ]
             } = file(File.read!("test/fixtures/proto/editions.proto"))
    end
  end

  describe "errors" do
    test "a missing semicolon" do
      assert %{line: 2, column: 1, message: "expected ; after the field"} =
               error("message A { string a = 1\n}")
    end

    test "a field without a number" do
      assert %{line: 1, column: 24, message: "expected a field number"} =
               error("message A { string a = ; }")
    end

    test "an unknown syntax" do
      assert %{line: 1, message: ~s|unknown syntax "proto4"|} = error(~s|syntax = "proto4";|)
    end

    test "reserved numbers and names in one statement" do
      assert %{message: "reserved takes numbers or names, not both"} =
               error(~s|message A { reserved 1, "a"; }|)
    end

    test "an unclosed message" do
      assert %{message: "expected } to close the message A"} = error("message A { string a = 1;")
    end

    test "an unterminated comment" do
      assert %{line: 1, column: 1, message: "unterminated comment"} = error("/* never closed")
    end
  end
end
