defmodule FermixCoding.ClaudeCompactTest do
  @moduledoc """
  A turn that only shortens its session (`compact`), as Claude Code's own command does it: what
  it is sent, when the turn begins, what it shows, and how it ends.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Driver

  @started %{"type" => "started", "model" => "meadow"}

  test "the command goes in as the owner's message, with what to keep behind it" do
    {s, _id} = bound()

    for {more, sent} <- [
          {%{}, "/compact"},
          {%{"text" => "Keep the orchard list"}, "/compact Keep the orchard list"},
          {%{"text" => " the shelf\nand its key \n"}, "/compact  the shelf\nand its key"},
          {%{"text" => "  "}, "/compact"}
        ] do
      assert {:ok, next, [{:write, message}]} = Claude.control(s, compact(more))
      assert %{"type" => "user", "origin" => %{"kind" => "human"}, "uuid" => uuid} = message
      assert message["message"]["content"] == [%{"type" => "text", "text" => sent}]
      assert next.stage == :sent and next.turn == uuid
    end

    assert {:error, :invalid_control} = Claude.control(s, compact(%{"text" => 7}))
    {running, _id} = asked()
    assert {:error, :invalid_control} = Claude.control(begun(running), compact())
  end

  # No message of the session's history opens this turn, so it names none, and the words that
  # the compaction carries forward are no message of anyone's.
  test "it shows one compaction, ends well and leaves the session loaded" do
    {s, id} = asked()
    assert {:ok, s, [{:event, @started}]} = Claude.native(s, begins(id))
    assert {:ok, s, []} = Claude.native(s, status(id, "compacting"))
    assert {:ok, s, [{:event, item}]} = Claude.native(s, boundary(id))
    assert %{"kind" => "compaction", "item_id" => shown} = item
    assert [%{kind: "compaction", item_id: ^shown}] = Claude.items(boundary(id), :phone)

    for row <- carried(id) do
      assert {:ok, ^s, []} = Claude.native(s, row)
      assert Claude.items(row, :desktop) == []
    end

    # Its result counts nothing of what the summary used, so nothing is said of it.
    assert {:ok, %{stage: :idle} = idle, [{:event, done}]} = over(s, result(id, ""))
    assert done == %{"type" => "result", "outcome" => "completed", "idle" => true}

    # The next message is a turn with a name of its own, and needs no compaction to end.
    assert {:ok, next, [_accept, {:write, _}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Go"})

    turn = next.turn
    assert {:ok, next, [{:event, started}]} = Claude.native(next, begins(id))
    assert started == Map.put(@started, "native_turn", turn)
    counted = %{"input_tokens" => 900, "output_tokens" => 40}
    answered = id |> result("Done") |> Map.delete("local_command") |> Map.put("usage", counted)
    assert {:ok, %{stage: :idle}, [{:event, usage}, _done]} = over(next, answered)
    assert %{"kind" => "usage", "input" => 900, "output" => 40} = usage
  end

  # It says that a turn began either before it is at work on the summary or only once it is done.
  test "the first word of a compaction begins the turn, and an init behind it names the model" do
    for first <- [&status(&1, "compacting"), &boundary/1] do
      {s, id} = asked()
      assert {:ok, s, [{:event, begun} | _]} = Claude.native(s, first.(id))
      assert begun == %{"type" => "started", "model" => nil}
      assert {:ok, s, [{:event, @started}]} = Claude.native(s, begins(id))
      assert {:ok, s, [{:event, %{"kind" => "compaction"}}]} = Claude.native(s, boundary(id))
      assert {:ok, %{stage: :idle}, _} = over(s, result(id, ""))
    end

    {s, id} = asked()
    assert {:ok, s, [_begun]} = Claude.native(s, status(id, "compacting"))
    elsewhere = %{begins(id) | "cwd" => "/other"}
    assert {:error, {:binding_mismatch, _}} = Claude.native(s, elsewhere)

    assert {:error, {:incompatible, _}} =
             Claude.native(s, %{begins(id) | "permissionMode" => "plan"})

    # Of any other turn an init once it runs is still none that Fermix expects.
    {s, id} = bound()
    assert {:ok, s, _} = Claude.control(s, %{"type" => "send", "text" => "Go"})
    assert {:ok, s, []} = Claude.native(s, status(id, "compacting"))
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, begins(id))
    assert {:error, {:unexpected_turn, _}} = Claude.native(s, begins(id))
  end

  # Claude Code calls that result a success, and has its own words for why in it, which it also
  # shows in a message that is not the agent's.
  test "a turn that did not shorten the session failed, in Claude Code's own words" do
    for init? <- [true, false], {text, words} <- [{"\nError: No crates\n", "Error: No crates"}] do
      {s, id} = asked()
      s = if init?, do: begun(s), else: s
      assert {:ok, s, []} = Claude.native(s, own_words(id, text))
      assert {:ok, %{stage: :done}, told} = Claude.native(s, result(id, text))
      assert {:event, %{"type" => "error"} = why} = List.last(told)
      assert %{"code" => "not_compacted", "vendor_message" => ^words} = why
      refute Enum.any?(told, &match?({:event, %{"type" => "item"}}, &1))
    end

    # What it says beside a compaction that it made is no reply.
    {s, id} = asked()
    assert {:ok, s, [_compaction]} = s |> begun() |> Claude.native(boundary(id))
    assert {:ok, %{stage: :closing}, [{:write, _}]} = Claude.native(s, result(id, "Compacted"))
  end

  test "one with no words failed too, and one the owner stopped was stopped" do
    failed = {:event, %{"type" => "error", "code" => "not_compacted"}}
    {s, id} = asked()

    for s <- [s, begun(s)], text <- ["", "  \n", nil] do
      assert {:ok, %{stage: :done}, told} = Claude.native(s, result(id, text))
      assert List.last(told) == failed
    end

    # Its API error is the reason, in its own words, though the result calls it a success.
    error = %{
      "type" => "assistant",
      "error" => "rate_limit",
      "session_id" => id,
      "message" => %{"content" => [%{"type" => "text", "text" => "Too many pears"}]}
    }

    assert {:ok, s, [_warning]} = s |> begun() |> Claude.native(error)
    assert {:ok, %{stage: :done}, [{:event, why}]} = Claude.native(s, result(id, "Error: pears"))
    assert %{"code" => "rate_limited", "vendor_message" => "Too many pears"} = why

    {s, id} = asked()
    assert {:ok, s, [_interrupt]} = s |> begun() |> Claude.control(%{"type" => "interrupt"})
    cut = %{result(id, "") | "subtype" => "error_during_execution", "is_error" => true}

    for ended <- [result(id, "Compaction canceled."), cut] do
      assert {:ok, %{stage: :done}, told} = Claude.native(s, ended)
      assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
    end
  end

  # A reopened session can first answer what it had queued, in a turn of its own. What that
  # shows is no answer to the owner's command, which waits for it.
  test "a turn of Claude Code's own before it counts for nothing" do
    {s, id} = bound()
    assert {:ok, s, []} = Claude.native(s, begins(id))
    assert {:ok, s, []} = Claude.control(s, compact())
    assert {:ok, s, [{:event, %{"kind" => "compaction"}}]} = Claude.native(s, boundary(id))
    assert {:ok, s, [{:write, %{"type" => "user"}}]} = Claude.native(s, result(id, "Reported"))
    assert {:ok, %{stage: :done}, told} = s |> begun() |> Claude.native(result(id, ""))
    assert {:event, %{"type" => "error", "code" => "not_compacted"}} = List.last(told)
  end

  test "the command is no message in history either, where it was typed in a terminal" do
    command = &"<command-name>#{&1}</command-name>\n  <command-args>#{&2}</command-args>"
    row = &%{"type" => "user", "uuid" => "row-1", "message" => %{"content" => &1}}

    for args <- ["", "Keep the orchard list"],
        parts <- [& &1, &[%{"type" => "text", "text" => &1}]] do
      assert Claude.items(row.(parts.(command.("/compact", args))), :phone) == []
    end

    for {name, args, text} <- [
          {"/compactor", "", "/compactor"},
          {"/orchard", "/compact", "/orchard /compact"}
        ],
        do: assert([%{text: ^text}] = Claude.items(row.(command.(name, args)), :phone))

    assert [%{text: "/compact the shelf"}] = Claude.items(row.("/compact the shelf"), :phone)
  end

  # The list an app shows has the command as well, and a message that starts with it runs it, in
  # a turn like any other: Claude Code says it began only once the compaction is done.
  test "sent as a message, the command shows its compaction in a turn that ends well" do
    {s, id} = bound()
    send = %{"type" => "send", "text" => "/compact Keep the orchard list"}
    assert {:ok, s, [{:write, message}]} = Claude.control(s, send)
    assert [%{"text" => "/compact Keep the orchard list"}] = message["message"]["content"]
    turn = s.turn

    assert {:ok, s, []} = Claude.native(s, status(id, "compacting"))
    assert {:ok, s, [{:event, started}]} = Claude.native(s, begins(id))
    assert started == Map.put(@started, "native_turn", turn)

    changed = %{"type" => "system", "subtype" => "commands_changed", "commands" => []}
    assert {:ok, s, [{:event, %{"type" => "commands_changed"}}]} = Claude.native(s, changed)
    assert {:ok, s, [{:event, %{"kind" => "compaction"}}]} = Claude.native(s, boundary(id))
    for row <- carried(id), do: assert({:ok, ^s, []} = Claude.native(s, row))

    # Claude Code ran it itself and counted nothing, so there is no usage to tell.
    assert {:ok, %{stage: :idle}, told} = over(s, result(id, ""))
    assert [{:event, %{"type" => "result", "outcome" => "completed"}}] = told
  end

  defp compact(more \\ %{}), do: Map.put(more, "type", "compact")

  defp bound do
    id = Driver.uuid()
    spec = %{"session_id" => id, "permissions" => %{"mode" => "manual"}, "cwd" => "/orchard"}
    open = %{"type" => "open", "native_id" => id}
    assert {:ok, s, [{:write, init}]} = Claude.control(Claude.new(spec), open)

    said = %{
      "claude_code_version" => "2.1.348",
      "current_permission_mode" => "default",
      "sandbox_enabled" => false
    }

    answer = %{"subtype" => "success", "request_id" => init["request_id"], "response" => said}

    assert {:ok, s, [_bound]} =
             Claude.native(s, %{"type" => "control_response", "response" => answer})

    {s, id}
  end

  defp asked do
    {s, id} = bound()
    assert {:ok, s, [{:write, _command}]} = Claude.control(s, compact())
    {s, id}
  end

  defp begun(s) do
    assert {:ok, s, [{:event, @started}]} = Claude.native(s, begins(s.id))
    s
  end

  defp begins(id),
    do: %{
      "type" => "system",
      "subtype" => "init",
      "cwd" => "/orchard",
      "session_id" => id,
      "permissionMode" => "default",
      "model" => "meadow"
    }

  defp status(id, word),
    do: %{"type" => "system", "subtype" => "status", "status" => word, "session_id" => id}

  defp boundary(id),
    do: %{
      "type" => "system",
      "subtype" => "compact_boundary",
      "session_id" => id,
      "uuid" => "boundary-1",
      "compact_metadata" => %{"trigger" => "manual", "pre_tokens" => 90_000}
    }

  # What Claude Code writes behind the boundary, all of it in the owner's voice.
  defp carried(id) do
    for {n, text, more} <- [
          {1, "The session so far: twelve crates.", %{"isCompactSummary" => true}},
          {2, "<local-command-caveat>Not for the agent</local-command-caveat>",
           %{"isMeta" => true}},
          {3, "<command-name>/compact</command-name><command-args>Keep it</command-args>", %{}},
          {4, "<local-command-stdout>Compacted</local-command-stdout>", %{}}
        ] do
      body = [%{"type" => "text", "text" => text}]
      row = %{"type" => "user", "session_id" => id, "uuid" => "row-#{n}"}
      row |> Map.put("message", %{"content" => body}) |> Map.merge(more)
    end
  end

  defp own_words(id, text) do
    body = [%{"type" => "text", "text" => text}]
    said = %{"role" => "assistant", "model" => "<synthetic>", "content" => body}
    %{"type" => "assistant", "session_id" => id, "uuid" => "row-5", "message" => said}
  end

  defp result(id, text),
    do: %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "session_id" => id,
      "uuid" => "result-1",
      "result" => text,
      "local_command" => "compact",
      "usage" => %{"input_tokens" => 0, "output_tokens" => 0}
    }

  defp over(s, result), do: s |> Claude.native(result) |> rested()

  # The session rests once Claude Code has answered twice that it takes no message of another's.
  defp rested(told) do
    Enum.reduce(1..2, told, fn _, {:ok, %{stage: :closing} = s, actions} ->
      assert {:write, %{"request_id" => key}} = List.last(actions)
      answer = %{"subtype" => "success", "request_id" => key}
      Claude.native(s, %{"type" => "control_response", "response" => answer})
    end)
  end
end
