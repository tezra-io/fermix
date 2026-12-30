defmodule FermixCore.Coding.LineReaderTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.LineReader
  alias FermixTestSupport.SafeRm

  @window 524_288
  @page 2_097_152
  @cap 16_777_216

  setup do
    root = SafeRm.make_tmp_dir!("line-reader")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    %{path: Path.join(root, "lines")}
  end

  # A file open for reading, closed with the test's own process.
  defp opened(path, data) do
    File.write!(path, data)
    {:ok, fd} = :file.open(path, [:binary, :read, :raw])
    fd
  end

  defp back(fd, at, budget \\ @page),
    do: LineReader.back(fd, at, budget, [], &{:cont, [&1 | &2]})

  test "lines come newest first with their places, and the bytes after the last newline are none",
       ctx do
    fd = opened(ctx.path, "one\n\nthree\npart")
    assert {:start, [{0, 4, "one"}, {4, 5, ""}, {5, 11, "three"}]} = back(fd, 15)
    assert {:start, [{0, 4, "one"}, {4, 5, ""}]} = back(fd, 5)
    assert {:start, [{0, 4, "one"}, {4, 5, ""}]} = back(fd, 7)
    assert {:start, []} = back(fd, 0)
    assert {:start, []} = back(fd, 3)
    halt = fn line, acc -> {:halt, [line | acc]} end
    assert {:halt, [{5, 11, "three"}]} = LineReader.back(fd, 15, @page, [], halt)
  end

  # Every line is given once and whole, wherever the reads fall in it.
  test "going on from the place a read stopped at gives every line once", ctx do
    sizes = for n <- 1..60, do: rem(n * 97_003, 400_000)
    lines = for {size, n} <- Enum.with_index(sizes), do: "#{n}:" <> String.duplicate("x", size)
    data = Enum.map_join(lines, &(&1 <> "\n"))
    fd = opened(ctx.path, data <> "still being written")
    {found, reads} = follow(fd, byte_size(data) + 19, [], 0)
    assert Enum.map(found, &elem(&1, 2)) == lines
    assert reads > 3

    for {start, stop, line} <- found,
        do: assert(binary_part(data, start, stop - start) == line <> "\n")
  end

  defp follow(fd, at, lines, reads) when reads < 50 do
    case back(fd, at) do
      {:more, next, found} when next < at -> follow(fd, next, found ++ lines, reads + 1)
      {:start, found} -> {found ++ lines, reads + 1}
    end
  end

  # What a read costs follows its own lines, never the file's size.
  test "a read takes half a mebibyte, then more, up to its budget, and further only for one line",
       ctx do
    short = String.duplicate(String.duplicate("s", 99) <> "\n", 40_000)
    File.write!(ctx.path, short)
    first = fn line, _ -> {:halt, line} end
    assert {[@window], {:halt, {3_999_900, 4_000_000, _}}} = reads(ctx.path, 4_000_000, first)
    all = fn _line, acc -> {:cont, acc} end
    assert {lengths, {:more, _, nil}} = reads(ctx.path, 4_000_000, all)
    assert lengths == [@window, @window, 2 * @window]

    long = String.duplicate("l", 3_000_000) <> "\n"
    File.write!(ctx.path, short <> long)
    assert {lengths, {:halt, {4_000_000, 7_000_001, _}}} = reads(ctx.path, 7_000_001, first)
    assert Enum.sum(lengths) == 2 * @page
    assert Enum.max(lengths) == @page

    # A line still being written is no line, however long it is.
    fd = opened(ctx.path, [short, String.duplicate("w", 3_000_000)])
    assert {:more, 4_902_848, []} = back(fd, 7_000_000)
    assert {:more, _, [_ | _]} = back(fd, 4_902_848)
  end

  test "a line past the longest a read takes is named by its end, and reading goes on before it",
       ctx do
    huge = String.duplicate("h", @cap)
    fd = opened(ctx.path, "before\n" <> huge <> "\nafter\n")
    stop = 7 + @cap + 1
    assert {:more, ^stop, [{^stop, _, "after"}]} = back(fd, stop + 6)
    assert {:more, place, [{:long, ^stop}]} = back(fd, stop)
    assert place > 0 and place < stop
    assert {[{0, 7, "before"}], _reads} = follow(fd, place, [], 0)

    fits = String.duplicate("f", @cap - 1)
    fd = opened(ctx.path, "before\n" <> fits <> "\n")
    assert {:more, 7, [{7, _, ^fits}]} = back(fd, 7 + @cap)
  end

  test "a line past the longest that opens the file leaves nothing to read", ctx do
    fd = opened(ctx.path, String.duplicate("h", @cap + 9) <> "\n")
    stop = @cap + 10
    assert {:more, place, [{:long, ^stop}]} = back(fd, stop)
    assert {:start, []} = back(fd, place)
  end

  test "reading ahead gives the whole lines after a place and waits before a partial one", ctx do
    fd = opened(ctx.path, "one\ntwo\npart")
    assert {:ok, lines, {8, :line}} = LineReader.ahead(fd, {0, :line}, 12)
    assert lines == [{0, 4, "one"}, {4, 8, "two"}]
    assert {:ok, [], {8, :line}} = LineReader.ahead(fd, {8, :line}, 12)
    assert {:ok, [], {8, :line}} = LineReader.ahead(fd, {8, :line}, 8)
  end

  test "reading ahead takes a long line whole, and names one past the longest where it ends",
       ctx do
    long = String.duplicate("l", 3_000_000)
    fd = opened(ctx.path, long <> "\nnext\n")

    assert {:ok, [{0, 3_000_001, ^long}], {at, :line}} =
             LineReader.ahead(fd, {0, :line}, 3_000_006)

    assert {:ok, [{^at, _, "next"}], _} = LineReader.ahead(fd, {at, :line}, 3_000_006)

    part = binary_part(long, 0, 2_000_000)
    fd = opened(ctx.path, part)
    assert {:ok, [], {0, :line}} = LineReader.ahead(fd, {0, :line}, 2_000_000)

    size = @cap + 7
    fd = opened(ctx.path, String.duplicate("h", @cap) <> "\nafter\n")
    assert {:ok, [], {@cap, :long}} = LineReader.ahead(fd, {0, :line}, size)
    stop = @cap + 1

    assert {:ok, [{:long, ^stop}, {^stop, _, "after"}], {^size, :line}} =
             LineReader.ahead(fd, {@cap, :long}, size)
  end

  test "a file cut shorter while it is read is an error, never a shorter line", ctx do
    fd = opened(ctx.path, "one\ntwo\n")
    assert {:error, :history_unavailable} = back(fd, 20)
    assert {:error, :history_unavailable} = LineReader.ahead(fd, {0, :line}, 20)
  end

  # The sizes of the reads one call makes, and what it gives. A process does
  # not see its own calls traced, so the call runs in one of the test's own.
  defp reads(path, at, fun) do
    test = self()

    reader =
      spawn_link(fn ->
        {:ok, fd} = :file.open(path, [:binary, :read, :raw])

        receive do
          :read -> send(test, {:done, LineReader.back(fd, at, @page, nil, fun)})
        end
      end)

    session = :trace.session_create(:line_reads, self(), [])
    assert :trace.function(session, {:file, :pread, 3}, true, [:local]) == 1
    assert :trace.process(session, reader, true, [:call]) == 1
    send(reader, :read)
    assert_receive {:done, result}, 10_000
    ref = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^ref}, 10_000
    :trace.session_destroy(session)
    {lengths([]), result}
  end

  defp lengths(acc) do
    receive do
      {:trace, _, :call, {:file, :pread, [_, _, length]}} -> lengths([length | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
