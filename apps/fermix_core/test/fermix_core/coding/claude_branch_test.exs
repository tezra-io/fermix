defmodule FermixCore.Coding.ClaudeBranchTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.ClaudeEvidence
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.History
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-0000000000c1"

  setup do
    root = SafeRm.make_tmp_dir!("claude-branch")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    dir = Path.join(root, "projects/orchard")
    File.mkdir_p!(dir)
    path = Path.join(dir, @id <> ".jsonl")
    task = %{task_id: "t", native_id: @id, agent: "claude", source_path: path, cwd: nil}
    key = %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
    %{path: path, task: task, opts: [claude_config_dir: root, reference: key]}
  end

  # Claude Code writes the message that takes an earlier one back after everything that is
  # taken back, and names the last row that stays as its parent.
  test "what an owner took back is on no page, whatever its size", ctx do
    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      reply("a1", "u1", "Nineteen"),
      said("u2", "a1", "Plant two more"),
      reply("a2", "u2", "Planted"),
      said("u3", "a2", "And water them"),
      reply("a3", "u3", "Watered"),
      said("u4", "a1", "Prune them"),
      reply("a4", "u4", "Pruned")
    ])

    kept = ["Count the trees", "Nineteen", "Prune them", "Pruned"]
    assert {:ok, %{items: items, turns: turns}} = History.page(ctx.task, :phone, %{}, ctx.opts)
    assert Enum.map(items, & &1.text) == kept
    assert [one, one, two, two] = Enum.map(items, & &1.turn_ref)
    assert Enum.map(turns, & &1.turn_ref) == [one, two]
    for limit <- 1..4, do: assert(texts(ctx, limit) == kept, "limit #{limit}")
  end

  test "what an owner took back twice is gone, and what they came back to is there", ctx do
    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      reply("a1", "u1", "Nineteen"),
      said("u2", "a1", "Plant two more"),
      reply("a2", "u2", "Planted"),
      said("u3", "a1", "Plant three more"),
      reply("a3", "u3", "Three planted"),
      said("u4", "a2", "And water them"),
      reply("a4", "u4", "Watered"),
      said("u5", "u4", "Then rest"),
      said("u6", "a4", "Then prune them")
    ])

    kept = ["Count the trees", "Nineteen", "Plant two more", "Planted", "And water them"]
    kept = kept ++ ["Watered", "Then prune them"]
    for limit <- 1..7, do: assert(texts(ctx, limit) == kept, "limit #{limit}")
  end

  test "calls made at once, and a compaction, take nothing back", ctx do
    result = &[%{type: "tool_result", tool_use_id: &1, content: "ten"}]
    call = &[%{type: "tool_use", id: &1, name: "Read", input: %{file_path: "/rows.txt"}}]

    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      row("c1", "u1", %{type: "assistant", message: %{content: call.("one")}}),
      row("c2", "c1", %{type: "assistant", message: %{content: call.("two")}}),
      row("r1", "c1", %{type: "user", message: %{content: result.("one")}}),
      row("r2", "c2", %{type: "user", message: %{content: result.("two")}}),
      reply("a1", "r1", "Nineteen"),
      said("u2", "a1", "Plant two more"),
      reply("a2", "u2", "Planted"),
      boundary("b1", "a2"),
      row("s1", "b1", %{type: "user", isCompactSummary: true, message: %{content: "So far"}}),
      said("u3", "s1", "And water them"),
      reply("a3", "u3", "Watered")
    ])

    shown = ["Count the trees", "Nineteen", "Plant two more", "Planted", nil]
    shown = shown ++ ["And water them", "Watered"]

    assert Enum.reject(items(ctx, 50), &(&1.kind in ~w(command tool tool_result file)))
           |> Enum.map(& &1[:text]) == shown

    File.write!(ctx.path, [said("u4", "a1", "Prune them"), reply("a4", "u4", "Pruned")], [:append])

    kept = ["Count the trees", "Nineteen", "Prune them", "Pruned"]
    assert for(%{text: text} <- items(ctx, 50), do: text) == kept
  end

  # A stretch taken back can be longer than all one page reads.
  test "a page reads past megabytes that were taken back, and its place stands after none of them",
       ctx do
    long = String.duplicate("t", 900_000)
    steps = for n <- 1..8, do: reply("l#{n}", if(n == 1, do: "u2", else: "l#{n - 1}"), long)

    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      reply("a1", "u1", "Nineteen"),
      said("u2", "a1", "Describe each"),
      steps,
      said("u3", "a1", "Prune them"),
      reply("a3", "u3", "Pruned")
    ])

    kept = ["Count the trees", "Nineteen", "Prune them", "Pruned"]
    assert {:ok, %{items: items}} = History.page(ctx.task, :phone, %{}, ctx.opts)
    assert List.last(items).text == "Pruned"
    for limit <- [1, 2, 50], do: assert(texts(ctx, limit) == kept, "limit #{limit}")
  end

  # Claude Code writes a note before a command, which names the parent in its place.
  test "a command that follows what was taken back takes it back too", ctx do
    note = %{
      type: "user",
      isMeta: true,
      message: %{content: "<local-command-caveat>Aside</local-command-caveat>"}
    }

    first = [said("u1", nil, "Count the trees"), reply("a1", "u1", "Nineteen")]

    File.write!(ctx.path, [
      first,
      said("u2", "a1", "Plant two more"),
      reply("a2", "u2", "Planted"),
      row("m1", "a1", note),
      said("c1", "m1", "<command-name>/shelf</command-name>")
    ])

    assert texts(ctx, 50) == ["Count the trees", "Nineteen", "/shelf"]
    # The command was answered by none, so the turn before it is the newest.
    assert {:ok, %{native_turn: "u1"}} = ClaudeTranscript.header(ctx.path)
    assert {:ok, %{native_turn: "u1"}} = ClaudeEvidence.read(ctx.task, nil, ctx.opts)
    assert {:ok, "u1"} = turn_at_end(ctx.path)
  end

  test "a first message that was taken back is neither shown nor the title", ctx do
    first = [said("u1", nil, "Count the trees"), reply("a1", "u1", "Nineteen")]
    File.write!(ctx.path, first)
    assert {:ok, %{prompt_title: "Count the trees"}} = ClaudeTranscript.header(ctx.path)

    File.write!(ctx.path, [said("u2", nil, "Prune the pears"), reply("a2", "u2", "Pruned")], [
      :append
    ])

    assert texts(ctx, 1) == ["Prune the pears", "Pruned"]

    assert {:ok, %{prompt_title: "Prune the pears", native_turn: "u2"}} =
             ClaudeTranscript.header(ctx.path)
  end

  test "a message whose parent the file does not hold takes nothing back", ctx do
    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      reply("a1", "u1", "Nineteen"),
      said("u2", "gone", "Plant two more"),
      reply("a2", "u2", "Planted")
    ])

    assert texts(ctx, 2) == ["Count the trees", "Nineteen", "Plant two more", "Planted"]
    assert {:ok, %{prompt_title: "Count the trees"}} = ClaudeTranscript.header(ctx.path)
  end

  test "a place in what was taken back since is stale, and one before it reads on", ctx do
    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      reply("a1", "u1", "Nineteen"),
      said("u2", "a1", "Plant two more"),
      reply("a2", "u2", "Planted"),
      said("u3", "a2", "And water them"),
      reply("a3", "u3", "Watered")
    ])

    [inside, edge, kept] = for limit <- [1, 4, 5], do: cursor(ctx, limit)
    more = [said("u4", "a1", "Prune them"), reply("a4", "u4", "Pruned")]
    File.write!(ctx.path, more, [:append])
    read = &History.page(ctx.task, :phone, %{"cursor" => &1}, ctx.opts)

    assert {:error, :stale_page} = read.(inside)
    assert {:ok, %{items: items}} = read.(edge)
    assert Enum.map(items, & &1.text) == ["Count the trees", "Nineteen"]
    assert {:ok, %{items: [%{text: "Count the trees"}], next_cursor: nil}} = read.(kept)

    File.write!(ctx.path, [said("u5", "a4", "Then rest")], [:append])
    assert {:ok, _still} = read.(kept)
    File.write!(ctx.path, [said("u6", nil, "Start over")], [:append])
    assert {:error, :stale_page} = read.(kept)
  end

  test "a tail goes on with what is said next, and is over once that takes anything back", ctx do
    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      reply("a1", "u1", "Nineteen"),
      said("u2", "a1", "Plant two more"),
      reply("a2", "u2", "Planted")
    ])

    {:ok, at, _path, _read} = History.anchor(ctx.task, :phone, ctx.opts)
    File.write!(ctx.path, said("u3", "a2", "And water them"), [:append])

    assert {:ok, [%{text: "And water them"}], at} =
             History.since(ctx.task, :phone, at, ctx.opts)

    File.write!(ctx.path, said("u4", "a1", "Prune them"), [:append])
    assert {:error, :stale_page} = History.since(ctx.task, :phone, at, ctx.opts)
  end

  test "a tail on a session's first message goes on, whatever Claude Code wrote before it", ctx do
    File.write!(ctx.path, row("m1", nil, %{type: "system", subtype: "informational"}))
    {:ok, at, _path, _read} = History.anchor(ctx.task, :phone, ctx.opts)
    File.write!(ctx.path, said("u1", nil, "Count the trees"), [:append])
    assert {:ok, [%{text: "Count the trees"}], _} = History.since(ctx.task, :phone, at, ctx.opts)
  end

  test "a turn that was taken back still ended as it did", ctx do
    over = %{type: "assistant", message: %{stop_reason: "end_turn", content: []}}

    File.write!(ctx.path, [
      said("u1", nil, "Count the trees"),
      row("a1", "u1", over),
      said("u2", "a1", "Plant two more"),
      row("a2", "u2", over),
      said("u3", "a1", "Prune them")
    ])

    read = &ClaudeEvidence.read(ctx.task, &1, ctx.opts)
    assert {:ok, %{native_turn: "u2", outcome: "completed"}} = read.("u2")
    assert {:ok, %{native_turn: "u3", outcome: :running}} = read.(nil)
  end

  defp cursor(ctx, limit) do
    {:ok, page} = History.page(ctx.task, :phone, %{"limit" => limit}, ctx.opts)
    page.next_cursor
  end

  defp turn_at_end(path) do
    {:ok, fd} = :file.open(path, [:read, :raw, :binary])

    try do
      size = File.stat!(path).size
      with {:ok, turn} <- ClaudeTranscript.turn_before(fd, size, @id, false), do: {:ok, turn.id}
    after
      :ok = :file.close(fd)
    end
  end

  defp texts(ctx, limit), do: ctx |> items(limit) |> Enum.map(& &1.text)
  defp items(ctx, limit), do: read_back(ctx, %{"limit" => limit}, [], 20)

  defp read_back(ctx, request, later, left) when left > 0 do
    {:ok, page} = History.page(ctx.task, :phone, request, ctx.opts)
    items = page.items ++ later

    if page.next_cursor,
      do: read_back(ctx, Map.put(request, "cursor", page.next_cursor), items, left - 1),
      else: items
  end

  defp said(uuid, parent, text),
    do: row(uuid, parent, %{type: "user", message: %{content: text}})

  defp reply(uuid, parent, text) do
    body = [%{type: "text", text: text}]
    row(uuid, parent, %{type: "assistant", message: %{content: body}})
  end

  defp boundary(uuid, last) do
    row(uuid, nil, %{type: "system", subtype: "compact_boundary", logicalParentUuid: last})
  end

  defp row(uuid, parent, body) do
    place = %{sessionId: @id, uuid: uuid, parentUuid: parent, cwd: "/orchard"}
    Jason.encode!(Map.merge(body, place)) <> "\n"
  end
end
