defmodule FermixCore.Memory.NamedColumnsTest do
  @moduledoc """
  No store read takes a table's columns by star.

  A row reader matches its columns by position, so a read that selects `*`
  depends on the table's column count and order. Every column a later migration
  adds then shifts or overflows that reader, which is what made each additive
  migration unsafe to roll back. Every read names its columns, in the order its
  reader takes them, and this holds it over the source of every app: any SQL
  string that selects `*` or `table.*` fails here. A `COUNT(*)` is not a column
  read and passes. Doc strings and comments are prose and are not read.
  """

  use ExUnit.Case, async: true

  alias FermixTestSupport.TestSourceScan

  @docs [:doc, :moduledoc, :typedoc]

  # `SELECT *`, `SELECT DISTINCT t.*` or `, t.*` inside a column list.
  @star_column ~r/(?:\bSELECT\s+(?:DISTINCT\s+)?|,\s*)(?:\w+\.)?\*(?=[\s,]|$)/i

  test "no SQL in the apps' source selects a star" do
    found =
      TestSourceScan.umbrella_root()
      |> Path.join("apps/*/lib")
      |> Path.wildcard()
      |> Enum.flat_map(&TestSourceScan.files_under(&1, [".ex"]))
      |> Enum.flat_map(&star_reads/1)

    assert found == [],
           "These SQL strings select a star, so their readers depend on the table's " <>
             "column count and order; name the columns in the order the reader takes them:\n" <>
             Enum.join(found, "\n")
  end

  test "the pattern finds a star read and passes a count" do
    assert Regex.match?(@star_column, "SELECT * FROM messages")
    assert Regex.match?(@star_column, "SELECT j.*, r.retry_at FROM scheduled_jobs j")
    assert Regex.match?(@star_column, "SELECT id, r.* FROM job_runs r")
    refute Regex.match?(@star_column, "SELECT COUNT(*) FROM messages")
    refute Regex.match?(@star_column, "SELECT id, COUNT(*) OVER () AS total FROM cues")
  end

  defp star_reads(path) do
    source = TestSourceScan.read!(path)

    if String.contains?(String.downcase(source), "select") do
      source
      |> Code.string_to_quoted!(file: path, literal_encoder: &{:ok, {:__block__, &2, [&1]}})
      |> strings()
      |> Enum.filter(fn {_line, text} -> Regex.match?(@star_column, text) end)
      |> Enum.map(fn {line, _text} -> "  #{TestSourceScan.relative_path(path)}:#{line}" end)
    else
      []
    end
  end

  # Every string literal outside a doc attribute, as `{line, text}`; an
  # interpolation stands as `?` so the text around it stays one string.
  defp strings(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:@, _meta, [{name, _, _}]}, acc when name in @docs ->
          {nil, acc}

        {:__block__, meta, [text]} = node, acc when is_binary(text) ->
          {node, [{meta[:line], text} | acc]}

        {:<<>>, meta, parts} = node, acc ->
          {node, [{meta[:line], interpolated(parts)} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp interpolated(parts),
    do: Enum.map_join(parts, &if(is_binary(&1), do: &1, else: "?"))
end
