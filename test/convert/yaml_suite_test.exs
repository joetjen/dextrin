defmodule Dextrin.Convert.YamlSuiteTest do
  @moduledoc """
  The YAML reader against the official yaml-test-suite (T675,
  design/yaml.md, test/fixtures/yaml-test-suite): a case with `in.json`
  reads to the same values, keys in the same order; a case with `error`
  is refused; every other case is read or refused, never a crash. The
  cases it refuses on purpose are listed, by reason, in
  test/fixtures/yaml-test-suite-exceptions.txt; a listed case that
  passes fails this too, so the list stays true.
  """

  use ExUnit.Case, async: true

  alias Dextrin.Convert.Yaml

  @root "test/fixtures/yaml-test-suite/cases"

  @exceptions "test/fixtures/yaml-test-suite-exceptions.txt"
              |> File.read!()
              |> String.split("\n")
              |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
              |> Enum.map(&(&1 |> String.split(" ", parts: 2) |> hd()))
              |> MapSet.new()

  @cases @root
         |> Path.join("**/in.yaml")
         |> Path.wildcard()
         |> Enum.map(&(&1 |> Path.dirname() |> Path.relative_to(@root)))
         |> Enum.sort()

  test "the suite passes, but for the listed exceptions" do
    outcomes = for id <- @cases, do: {id, passes?(Path.join(@root, id))}

    failing = for {id, false} <- outcomes, not MapSet.member?(@exceptions, id), do: id
    fixed = for {id, true} <- outcomes, MapSet.member?(@exceptions, id), do: id
    unknown = Enum.reject(@exceptions, &(&1 in @cases))

    assert length(@cases) > 300
    assert failing == [], "failing, not listed:\n" <> Enum.join(failing, "\n")
    assert fixed == [], "listed, but passing now:\n" <> Enum.join(fixed, "\n")
    assert unknown == [], "listed, but no such case:\n" <> Enum.join(unknown, "\n")
  end

  defp passes?(dir) do
    yaml = File.read!(Path.join(dir, "in.yaml"))

    result =
      try do
        Yaml.decode_all(yaml)
      rescue
        e -> {:crash, e}
      end

    cond do
      File.exists?(Path.join(dir, "error")) ->
        match?({:error, why} when is_binary(why), result)

      File.exists?(Path.join(dir, "in.json")) ->
        result == {:ok, json_all(File.read!(Path.join(dir, "in.json")))}

      true ->
        match?({:ok, _}, result) or match?({:error, why} when is_binary(why), result)
    end
  end

  # Every JSON value in `text`, one after the other, each object's keys
  # in order as the reader keeps them.
  defp json_all(text) do
    finish = fn acc, old ->
      pairs = Enum.reverse(acc)
      {pairs |> Map.new() |> Map.put(:__order__, Enum.map(pairs, &elem(&1, 0))), old}
    end

    Stream.unfold(text, fn rest ->
      case String.trim_leading(rest) do
        "" ->
          nil

        rest ->
          {value, :ok, rest} = JSON.decode(rest, :ok, object_finish: finish, null: nil)
          {value, rest}
      end
    end)
    |> Enum.to_list()
  end
end
