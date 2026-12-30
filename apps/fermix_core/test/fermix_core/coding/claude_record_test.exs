defmodule FermixCore.Coding.ClaudeRecordTest do
  @moduledoc "The record of a Claude Code session, read on from a place while its CLI writes it."
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.ClaudeRecord
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("claude-record")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    %{path: Path.join(root, "record.jsonl")}
  end

  defp line(n, more \\ %{}), do: Jason.encode!(Map.put(more, "n", n)) <> "\n"
  defp numbers({:ok, rows, place}), do: {Enum.map(rows, & &1["n"]), place}

  test "its newest rows come in their order, and what is written later comes once", ctx do
    File.write!(ctx.path, [line(1), "pears\n", "[2]\n", line(3)])
    assert {[1, 3], place} = numbers(ClaudeRecord.newest(ctx.path))
    assert {[], ^place} = numbers(ClaudeRecord.since(ctx.path, place))

    # A line still being written waits for its end.
    <<start::binary-size(4), rest::binary>> = line(4)
    File.write!(ctx.path, start, [:append])
    assert {[], ^place} = numbers(ClaudeRecord.since(ctx.path, place))
    File.write!(ctx.path, [rest, line(5)], [:append])
    assert {[4, 5], place} = numbers(ClaudeRecord.since(ctx.path, place))
    assert {[], ^place} = numbers(ClaudeRecord.since(ctx.path, place))
  end

  test "a record with no whole line yet is read from its start", ctx do
    File.write!(ctx.path, "")
    assert {[], place} = numbers(ClaudeRecord.newest(ctx.path))
    File.write!(ctx.path, String.slice(line(1), 0, 3))
    assert {[], ^place} = numbers(ClaudeRecord.newest(ctx.path))
    File.write!(ctx.path, line(1))
    assert {[1], _} = numbers(ClaudeRecord.since(ctx.path, place))
  end

  test "only its end is read at first, and all of what comes after", ctx do
    wide = %{"text" => String.duplicate("p", 600_000)}
    File.write!(ctx.path, for(n <- 1..6, do: line(n, wide)))
    assert {newest, place} = numbers(ClaudeRecord.newest(ctx.path))
    assert List.last(newest) == 6 and length(newest) < 6

    File.write!(ctx.path, for(n <- 7..12, do: line(n, wide)), [:append])
    assert {[7, 8, 9, 10, 11, 12], _} = numbers(ClaudeRecord.since(ctx.path, place))
  end

  # A line is written in parts, and one with a picture in it is longer than what is
  # read of the record at first.
  test "a line that is long and not whole yet is read once it is", ctx do
    long = line(2, %{"text" => String.duplicate("p", 1_300_000)})
    <<start::binary-size(1_200_000), rest::binary>> = long
    File.write!(ctx.path, [line(1), start])
    assert {[1], place} = numbers(ClaudeRecord.newest(ctx.path))
    assert {[], ^place} = numbers(ClaudeRecord.since(ctx.path, place))
    File.write!(ctx.path, [rest, line(3)], [:append])
    assert {[2, 3], _} = numbers(ClaudeRecord.since(ctx.path, place))
  end

  # Longer than any line that is ever read whole (`LineReader`).
  test "a line past the longest is passed over, and what comes after it is read", ctx do
    File.write!(ctx.path, [line(1), "{", String.duplicate("p", 17_000_000)])
    assert {[1], place} = numbers(ClaudeRecord.newest(ctx.path))
    File.write!(ctx.path, ["}\n", line(3)], [:append])
    assert {[3], _} = numbers(ClaudeRecord.since(ctx.path, place))
  end

  test "one that is gone, or was cut shorter, is not read as one with nothing new", ctx do
    assert ClaudeRecord.newest(ctx.path) == {:error, :record_unreadable}
    File.write!(ctx.path, [line(1), line(2)])
    assert {[1, 2], place} = numbers(ClaudeRecord.newest(ctx.path))
    File.write!(ctx.path, line(1))
    assert ClaudeRecord.since(ctx.path, place) == {:error, :record_unreadable}
    SafeRm.rm!(ctx.path)
    assert ClaudeRecord.since(ctx.path, place) == {:error, :record_unreadable}
    assert ClaudeRecord.turn(ctx.path, place, "session") == {:error, :record_unreadable}
    assert ClaudeRecord.latest(ctx.path, place, "pears", & &1) == {:error, :record_unreadable}
  end

  # What the test is told of a row, which is asked about with its number.
  defp latest(ctx, place, said) do
    test = self()
    told = fn row -> tap(said.(row), fn _ -> send(test, {:asked, row["n"]}) end) end
    ClaudeRecord.latest(ctx.path, place, "pears", told)
  end

  test "the last row that says something is the one that counts, and is looked for by its name",
       ctx do
    named = &line(&1, Map.merge(%{"of" => "pears"}, &2))

    File.write!(ctx.path, [
      named.(1, %{"said" => "a"}),
      named.(2, %{"said" => "b"}),
      named.(3, %{})
    ])

    # Neither names it: the one has other words, and the other it in the middle of some.
    File.write!(ctx.path, [line(4, %{"of" => "plums"}), line(5, %{"of" => "two pears"})], [
      :append
    ])

    File.write!(ctx.path, "\"pears\"\n", [:append])
    {:ok, _, place} = ClaudeRecord.newest(ctx.path)
    File.write!(ctx.path, named.(6, %{"said" => "c"}), [:append])

    assert latest(ctx, place, & &1["said"]) == {:ok, "b"}
    assert_received {:asked, 3}
    assert_received {:asked, 2}
    refute_received {:asked, _}
    assert latest(ctx, place, & &1["none"]) == {:ok, nil}
  end

  # A result with a picture in it is several MiB, and stands after the row that is looked for.
  # One that no read takes is passed over, and is part of those MiB.
  test "a row is looked for in 64 MiB, a line that is never read whole among them", ctx do
    piece = String.duplicate("p", 65_536)
    mib = [List.duplicate(piece, 15), binary_part(piece, 1, 65_535), "\n"]
    long = [List.duplicate(piece, 260), "\n"]
    asked = fn -> latest(ctx, place!(ctx), & &1["said"]) end
    first = line(1, %{"of" => "pears", "said" => "a"})

    File.write!(ctx.path, [first, List.duplicate(mib, 47), long], [:raw])
    assert asked.() == {:ok, "a"}
    File.write!(ctx.path, [mib, mib], [:append, :raw])
    assert asked.() == {:ok, nil}
  end

  defp place!(ctx) do
    {:ok, _rows, place} = ClaudeRecord.newest(ctx.path)
    place
  end

  test "the turn a place is in is the last prompt's before it", ctx do
    prompt = fn uuid ->
      said = %{"role" => "user", "content" => "Count the pears"}
      line(0, %{"type" => "user", "uuid" => uuid, "sessionId" => "session", "message" => said})
    end

    File.write!(ctx.path, [line(1), line(2)])
    {:ok, _, before} = ClaudeRecord.newest(ctx.path)
    File.write!(ctx.path, [prompt.("first"), line(3), prompt.("second")], [:append])
    {:ok, _, now} = ClaudeRecord.newest(ctx.path)
    assert ClaudeRecord.turn(ctx.path, before, "session") == {:ok, nil}
    assert ClaudeRecord.turn(ctx.path, now, "session") == {:ok, "second"}
  end
end
