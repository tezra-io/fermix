defmodule FermixCore.Coding.CodexHistoryTest do
  @moduledoc """
  A Codex session whose thread Codex keeps item by item: its pages, its tail
  and its commands' output, read a step at a time however long its turns are.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexItems
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.PagedCodex
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("codex-history")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    exe = PagedCodex.install!(home, "thread-1")
    rollout = Path.join([home, ".codex", "sessions", "2026", "12", "18", "rollout-x.jsonl"])
    File.mkdir_p!(Path.dirname(rollout))
    File.write!(rollout, "{}\n")

    opts =
      [
        worker: start_supervised!({WorkerManager, name: nil}),
        home: home,
        user: "owner",
        path: "/bin:/usr/bin",
        system_root: home,
        find_executable: fn name -> if name == "codex", do: exe end,
        reference: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
      ] ++ CodexReaders.start!()

    task = %{agent: "codex", task_id: "t", native_id: "thread-1", cwd: nil, source_path: rollout}
    %{home: home, opts: opts, task: task}
  end

  test "a turn of any length is paged a few items at a time, each once and in order", ctx do
    thread = [{"turn-1", said("u1")}, {"turn-1", reply("m1")}, {"turn-2", said("u2")}]
    long = thread ++ for n <- 1..130, do: {"turn-2", ran("c#{n}")}
    PagedCodex.write!(ctx.home, long)

    pages = pages(ctx, %{"limit" => 40})
    assert ids(Enum.concat(pages)) == for({_turn, item} <- long, do: item["id"])
    assert Enum.map(pages, &length/1) == [13, 40, 40, 40]

    [first | _] = items = Enum.concat(pages)
    assert [_, _] = items |> Enum.map(& &1.turn_ref) |> Enum.uniq()
    assert first.turn_ref == Enum.at(items, 1).turn_ref

    reads = for {"thread/items/list", asked} <- PagedCodex.asked(ctx.home), do: asked
    assert reads != []
    assert Enum.all?(reads, &(&1["limit"] <= 25 and &1["deferImages"] == true))
  end

  test "what is written between two pages neither moves the older one nor repeats in it", ctx do
    before = for n <- 1..60, do: {"turn-1", ran("c#{n}")}
    PagedCodex.write!(ctx.home, before)
    assert {:ok, %{items: newest, next_cursor: next}} = page(ctx, %{"limit" => 10})
    assert ids(newest) == names("c", 51..60)

    # More than any one read of the newest items would go through.
    PagedCodex.write!(ctx.home, before ++ for(n <- 1..400, do: {"turn-2", ran("d#{n}")}))
    assert {:ok, %{items: older}} = page(ctx, %{"limit" => 10, "cursor" => next})
    assert ids(older) == names("c", 41..50)
  end

  test "a page that ends inside the newest item goes on inside it, whatever came after", ctx do
    thought = %{"type" => "reasoning", "id" => "r1", "summary" => ["First", "Second", "Third"]}
    before = [{"turn-1", said("u1")}, {"turn-1", thought}]
    PagedCodex.write!(ctx.home, before)
    assert {:ok, %{items: items, next_cursor: next}} = page(ctx, %{"limit" => 2})
    assert Enum.map(items, & &1.text) == ["Second", "Third"]

    PagedCodex.write!(ctx.home, before ++ for(n <- 1..300, do: {"turn-1", ran("c#{n}")}))
    assert {:ok, %{items: items, next_cursor: nil}} = page(ctx, %{"cursor" => next})
    assert ["u1", "r1"] = ids(items)
    assert List.last(items).text == "First"
  end

  test "a cursor into items Codex took back is stale", ctx do
    PagedCodex.write!(ctx.home, for(n <- 1..60, do: {"turn-1", ran("c#{n}")}))
    assert {:ok, %{next_cursor: next}} = page(ctx, %{"limit" => 10})
    PagedCodex.write!(ctx.home, for(n <- 1..3, do: {"turn-1", ran("c#{n}")}))
    assert {:error, :stale_page} = page(ctx, %{"cursor" => next})
  end

  test "items that show nothing fill no page, and are read past a bounded way", ctx do
    hidden =
      for n <- 1..400, do: {"turn-1", %{"type" => "reasoning", "id" => "r#{n}", "summary" => []}}

    PagedCodex.write!(ctx.home, [{"turn-1", said("u1")} | hidden])
    assert {:ok, %{items: [], next_cursor: next}} = page(ctx, %{})
    reads = for {"thread/items/list", _asked} <- PagedCodex.asked(ctx.home), do: :read
    assert length(reads) == 8
    assert is_binary(next)
    assert ["u1"] = ctx |> pages(%{}) |> Enum.concat() |> ids()
  end

  test "a command's output is found again however much came after it", ctx do
    PagedCodex.write!(ctx.home, [{"turn-1", ran("c1", "one\n")}, {"turn-1", ran("c2", "two\n")}])
    assert {:ok, %{items: [first, newest]}} = page(ctx, %{})

    PagedCodex.write!(
      ctx.home,
      [{"turn-1", ran("c1", "one\n")}, {"turn-1", ran("c2", "two\n")}] ++
        for(n <- 1..300, do: {"turn-2", ran("d#{n}")})
    )

    for {item, said} <- [{first, "one\n"}, {newest, "two\n"}] do
      assert {:ok, %{bytes: ^said, mime: "text/plain"}} =
               History.output(ctx.task, ctx.opts[:reference], item.output_id, ctx.opts)
    end

    PagedCodex.write!(ctx.home, [{"turn-1", ran("c1", "other\n")}])

    for item <- [first, newest] do
      assert {:error, :output_changed} =
               History.output(ctx.task, ctx.opts[:reference], item.output_id, ctx.opts)
    end
  end

  test "a file a step shows in part opens whole from the thread, on a phone too", ctx do
    ctx = put_in(ctx.task.cwd, "/work/orders")
    text = Enum.map_join(1..9, &"line #{&1}\n")
    step = wrote("f1", [{"/work/orders/short.txt", "one\n"}, {"/work/orders/long.txt", text}])
    PagedCodex.write!(ctx.home, [{"turn-1", step}])

    PagedCodex.write!(ctx.home, [{"turn-1", step} | for(n <- 1..60, do: {"turn-2", ran("d#{n}")})])

    for client <- [:phone, :desktop] do
      assert {:ok, items, _} = History.since(ctx.task, client, {0, nil}, ctx.opts)
      assert %{change: %{file_count: 2, files: [short, long]}} = hd(items)
      assert short.lines == [%{k: "added", new: 1, text: "one"}]
      refute is_map_key(short, :file_id) or is_map_key(short, :more)
      assert %{added: 9, removed: 0, more: true, file_id: id} = long
      refute is_map_key(long, :lines)

      assert {:ok, %{bytes: diff, mime: "text/x-diff"}} =
               History.change(ctx.task, ctx.opts[:reference], id, ctx.opts)

      assert diff ==
               "--- a/long.txt\n+++ b/long.txt\n@@ -0,0 +1,9 @@\n" <>
                 Enum.map_join(1..9, &"+line #{&1}\n")
    end
  end

  test "a helper's own thread is paged the same way, and its items have no turn", ctx do
    PagedCodex.write!(ctx.home, for(n <- 1..30, do: {"turn-1", ran("c#{n}")}))
    task = %{ctx.task | native_id: "parent"}
    asked = %{"subagent" => FermixCoding.Codex.helper_id("thread-1"), "limit" => 20}

    assert {:ok, %{items: items, next_cursor: next}} =
             History.page(task, :desktop, asked, ctx.opts)

    assert ids(items) == names("c", 11..30)
    refute Enum.any?(items, &Map.has_key?(&1, :turn_ref))

    assert {:ok, %{items: items, next_cursor: nil}} =
             History.page(task, :desktop, Map.put(asked, "cursor", next), ctx.opts)

    assert ids(items) == names("c", 1..10)
  end

  test "a step of several megabytes is read whole", ctx do
    big = String.duplicate("x", 1_000_000)
    PagedCodex.write!(ctx.home, for(n <- 1..6, do: {"turn-1", ran("c#{n}", big)}))
    assert {:ok, %{items: items}} = page(ctx, %{})
    assert ids(items) == names("c", 1..6)
  end

  describe "a tail" do
    test "gives what was written after the newest item, once, and reads no more", ctx do
      items = [{"turn-1", said("u1")}, {"turn-1", ran("c1")}]
      PagedCodex.write!(ctx.home, items)
      {place, page} = anchor(ctx)
      assert ids(page) == ["u1", "c1"]

      # The file grows with every event, most of which finish no item.
      PagedCodex.asked(ctx.home)
      assert {:ok, [], place} = since(ctx, place)

      assert [{"thread/read", _}, {"thread/items/list", %{"limit" => 1}}] =
               PagedCodex.asked(ctx.home)

      items = items ++ [{"turn-1", ran("c2")}, {"turn-1", reply("m1")}, {"turn-2", said("u2")}]
      PagedCodex.write!(ctx.home, items)
      assert {:ok, new, place} = since(ctx, place)
      assert ids(new) == ["c2", "m1", "u2"]
      assert {:ok, whole} = page(ctx, %{})

      assert Enum.map(new, &Map.delete(&1, :output_id)) ==
               whole.items |> Enum.take(-3) |> Enum.map(&Map.delete(&1, :output_id))

      assert {:ok, [], _place} = since(ctx, place)
    end

    test "that starts before the first item gives the first ones", ctx do
      {place, []} = anchor(ctx)
      assert {:ok, [], place} = since(ctx, place)
      PagedCodex.write!(ctx.home, for(n <- 1..30, do: {"turn-1", ran("c#{n}")}))
      assert {:ok, new, _place} = since(ctx, place)
      assert ids(new) == names("c", 1..30)
    end

    test "is over once its place is gone or too far back", ctx do
      items = for n <- 1..10, do: {"turn-1", ran("c#{n}")}
      PagedCodex.write!(ctx.home, items)
      {place, _page} = anchor(ctx)

      PagedCodex.write!(ctx.home, items ++ for(n <- 1..170, do: {"turn-2", ran("d#{n}")}))
      assert {:ok, new, _place} = since(ctx, place)
      assert length(new) == 170

      PagedCodex.write!(ctx.home, items ++ for(n <- 1..180, do: {"turn-2", ran("d#{n}")}))
      assert {:error, :stale_page} = since(ctx, place)

      PagedCodex.write!(ctx.home, Enum.take(items, 4))
      assert {:error, :stale_page} = since(ctx, place)
    end
  end

  # Both kinds of thread go through one module: nothing read from the one
  # leads into the other.
  test "a place or a mark from before Codex kept a thread item by item is stale", ctx do
    PagedCodex.write!(ctx.home, [{"turn-1", said("u1")}])
    assert {:ok, thread} = CodexItems.open(ctx.task, ctx.opts)
    assert {:error, :stale_page} = CodexItems.from(thread, [nil, "turn-1", "u1"])
    assert {:error, :stale_page} = CodexItems.since(thread, MapSet.new([1]))
    legacy = %{thread | paged?: false}
    assert {:error, :stale_page} = CodexItems.from(legacy, [["at-1", nil], "turn-1", "u1"])
    assert {:error, :stale_page} = CodexItems.since(legacy, ["turn-1", "u1"])
  end

  defp page(ctx, request), do: History.page(ctx.task, :desktop, request, ctx.opts)

  # Every page, the oldest first.
  defp pages(ctx, request, read \\ []) do
    assert length(read) < 60
    assert {:ok, %{items: items, next_cursor: next}} = page(ctx, request)
    read = [items | read]
    if next, do: pages(ctx, Map.put(request, "cursor", next), read), else: read
  end

  defp anchor(ctx) do
    assert {:ok, place, _file, read} = History.anchor(ctx.task, :desktop, ctx.opts)

    assert {:ok, %{items: items}} =
             History.page(ctx.task, :desktop, %{}, Keyword.put(ctx.opts, :read, read))

    {place, items}
  end

  defp since(ctx, place), do: History.since(ctx.task, :desktop, place, ctx.opts)

  defp ids(items), do: Enum.map(items, & &1.item_id) |> Enum.map(&hd(String.split(&1, ":")))
  defp names(kind, range), do: for(n <- range, do: "#{kind}#{n}")

  defp said(id) do
    text = %{"type" => "text", "text" => "Count the crates"}
    %{"type" => "userMessage", "id" => id, "content" => [text]}
  end

  defp reply(id), do: %{"type" => "agentMessage", "id" => id, "text" => "Twelve"}

  defp wrote(id, files) do
    changes =
      for {path, text} <- files,
          do: %{"path" => path, "kind" => %{"type" => "add"}, "diff" => text}

    %{"type" => "fileChange", "id" => id, "status" => "completed", "changes" => changes}
  end

  defp ran(id, output \\ nil) do
    %{
      "type" => "commandExecution",
      "id" => id,
      "command" => "ls",
      "status" => "completed",
      "exitCode" => 0,
      "aggregatedOutput" => output
    }
  end
end
