defmodule FermixCoding.AcpTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Acp
  alias FermixCoding.Session
  alias FermixCoding.Stream
  alias FermixCoding.Wire
  alias FermixTestSupport.FakeAgy

  @session "11111111-aaaa-4aaa-8aaa-000000000001"
  @other "22222222-bbbb-4bbb-8bbb-000000000002"
  @can ~w(additionalDirectories close fork list load resume)
  @open %{"type" => "open", "native_id" => nil, "fork_of" => nil}
  @go %{"type" => "send", "text" => "Plan the herb bed", "images" => []}
  @replay %{"type" => "replay", "native_id" => @session, "cwd" => "/garden"}
  @unreadable "invalid_event"
  @questions [{"Which bed is first?", ["North", "South"]}, {"Which herb?", ["Sage", "Dill"]}]

  # The worker's own session over the fake program. Nothing here waits for time: each wait
  # is for a line of the program or for its end.
  defp connect(launch) do
    id = "acp-#{System.unique_integer([:positive])}"
    start = {GenServer, :start_link, [Session, {self(), id, launch}]}
    pid = start_supervised!(%{id: id, start: start, restart: :temporary})
    assert_receive {:out, ^id, %{"type" => "prepared"}}, 10_000
    send(pid, {:control, %{"type" => "dispatch"}})
    %{id: id, pid: pid}
  end

  defp tell(link, control) do
    data = control |> Jason.encode!() |> Base.encode64()
    send(link.pid, {:control, %{"type" => "input", "data" => data}})
    link
  end

  # What the driver said, up to the first event of `type`, or up to the program's end.
  defp until(link, type) do
    {said, left} = link |> heard_until(type, waiting(link)) |> Enum.split(taken(link, type))
    Process.put(link.id, left)
    said
  end

  defp taken(link, type) do
    link |> waiting() |> Enum.find_index(&(&1["type"] == type)) |> Kernel.+(1)
  end

  defp waiting(link), do: Process.get(link.id, [])

  defp heard_until(link, type, events) do
    if Enum.any?(events, &(&1["type"] == type)) do
      events
    else
      id = link.id
      assert_receive {:out, ^id, frame}, 10_000
      events = events ++ said(link, frame)
      Process.put(id, events)
      heard_until(link, type, events)
    end
  end

  # A frame ends where a piece of the output does, which need not be a line's end.
  defp said(link, %{"type" => "data", "data" => data}) do
    send(link.pid, {:control, %{"type" => "ack"}})
    text = Process.get({:open, link.id}, "") <> Base.decode64!(data)

    {open, lines} = text |> String.split("\n") |> List.pop_at(-1)

    Process.put({:open, link.id}, open)
    Enum.map(lines, &Jason.decode!/1)
  end

  defp said(_link, exit), do: [exit]

  defp items(events), do: for(%{"type" => "item"} = item <- events, do: Map.delete(item, "type"))

  # The word that the program's commands changed, with the list it said.
  defp listed(entries \\ [%{"name" => "tidy", "description" => "Invented"}]),
    do: %{"type" => "commands_changed", "listed" => entries}

  defp types(events), do: Enum.map(events, & &1["type"])

  # What comes once the owner answered the questions, and in the order it came.
  defp asked_and_done(session) do
    for(
      status <- ["in_progress", "completed"],
      call = FakeAgy.questions("call_q", @questions, %{"status" => status}),
      do: FakeAgy.update(session, "tool_call_update", call)
    ) ++ [FakeAgy.reply(session, "step-3", "South first.")]
  end

  defp file(more), do: FakeAgy.writes("call_w", "/garden/beds.txt", "sage\n", more)
  defp wrote, do: FakeAgy.wrote("/garden/beds.txt", "sage\n")

  # It says that the write runs before it waits for the owner. Only what asks for it has
  # the lines.
  defp asks_to_write(session) do
    waits = %{"status" => "pending"}

    [
      FakeAgy.update(session, "tool_call", file(%{})),
      FakeAgy.update(session, "tool_call_update", file(waits)),
      FakeAgy.asks(session, "2", waits |> Map.merge(wrote()) |> file())
    ]
  end

  defp written(session) do
    done = Map.merge(%{"status" => "completed", "rawOutput" => %{}}, wrote())

    [
      FakeAgy.update(session, "tool_call_update", file(%{})),
      FakeAgy.update(session, "tool_call_update", file(done)),
      FakeAgy.reply(session, "step-7", "Done.")
    ]
  end

  # The turn every test of the way through begins with.
  defp greets_and(method, session),
    do: FakeAgy.greets() ++ FakeAgy.answers(method, FakeAgy.opened(session))

  # What the program says of one turn, live and when the session is read back alike.
  defp work(session) do
    [
      FakeAgy.reply(session, "step-1", "Soil "),
      FakeAgy.reply(session, "step-1", "first."),
      FakeAgy.update(session, "tool_call", FakeAgy.command("call_a", "water --beds 2")),
      FakeAgy.update(
        session,
        "tool_call_update",
        FakeAgy.command("call_a", "water --beds 2", FakeAgy.printed("completed", "two beds\n"))
      ),
      FakeAgy.reply(session, "step-3", "\n\nThe beds are wet.")
    ]
  end

  # What the program lets its client choose, of what the driver knows, as it opens a session.
  defp offer do
    choices = &for({value, name} <- &1, do: %{"value" => value, "name" => name})
    levels = [{"low", "Low"}, {"medium", "Medium"}, {"high", "High"}, {"xhigh", "Extra"}]
    plain = [{"default", "Default"}, {"accept-edits", "Accept edits"}]
    modes = plain ++ [{"auto", "Auto"}, {"plan", "Plan"}]

    [
      %{
        "kind" => "model",
        "name" => "Model",
        "value" => "marble-2",
        "choices" => choices.([{"marble-2", "Marble 2"}, {"slate-4", "Slate 4"}])
      },
      %{
        "kind" => "thought_level",
        "name" => "Thinking Level",
        "value" => "high",
        "choices" => choices.(levels)
      },
      %{"kind" => "mode", "name" => "Mode", "value" => "default", "choices" => choices.(modes)}
    ]
  end

  describe "a turn" do
    @describetag :tmp_dir

    test "in a new session runs in the launch's folder and shows what the program says", %{
      tmp_dir: dir
    } do
      steps =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt")] ++
          FakeAgy.asides(@session) ++ work(@session) ++ [FakeAgy.ends("end_turn")]

      launch = FakeAgy.launch(dir, steps)
      link = launch |> connect() |> tell(@open)

      assert until(link, "bound") == [
               %{
                 "type" => "bound",
                 "native_id" => @session,
                 "model" => "marble-2",
                 "model_names" => %{"marble-2" => "Marble 2", "slate-4" => "Slate 4"},
                 "offer" => offer(),
                 "effective" => %{"mode" => "default"},
                 "can" => @can
               }
             ]

      assert [list, started | _] = events = link |> tell(@go) |> until("result")
      assert list == listed()
      assert started == %{"type" => "started", "native_turn" => "step-1", "model" => "marble-2"}
      assert List.last(events) == %{"type" => "result", "outcome" => "completed"}

      command = %{
        "kind" => "command",
        "item_id" => "call_a",
        "command" => "water --beds 2",
        "category" => "run",
        "summary" => "water --beds 2"
      }

      assert items(events) == [
               reply("step-1", "delta", "Soil "),
               reply("step-1", "delta", "first."),
               reply("step-1", "final", "Soil first."),
               Map.merge(command, %{"phase" => "started", "status" => "running"}),
               Map.merge(command, %{"phase" => "final", "status" => "completed"}),
               reply("step-3", "delta", "The beds are wet."),
               reply("step-3", "final", "The beds are wet.")
             ]

      assert [greeting, new, prompt] = FakeAgy.heard(launch)

      assert greeting == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "method" => "initialize",
               "params" => %{
                 "protocolVersion" => 1,
                 "clientCapabilities" => %{
                   "fs" => %{"readTextFile" => false, "writeTextFile" => false},
                   "terminal" => false,
                   "elicitation" => %{"form" => %{}}
                 },
                 "clientInfo" => %{"name" => "fermix", "title" => "Fermix", "version" => "1"}
               }
             }

      assert {new["method"], new["params"]} ==
               {"session/new", %{"cwd" => dir, "mcpServers" => []}}

      assert {prompt["method"], prompt["params"]} ==
               {"session/prompt",
                %{
                  "sessionId" => @session,
                  "prompt" => [%{"type" => "text", "text" => "Plan the herb bed"}]
                }}
    end

    test "in a session it has resumes it, or loads it where the launch says so", %{tmp_dir: dir} do
      for {reopen, replayed} <- [{"resume", []}, {"load", [FakeAgy.asked(@session, "Before")]}] do
        method = "session/" <> reopen

        steps =
          FakeAgy.greets() ++
            [FakeAgy.hears(method)] ++
            replayed ++
            Enum.map(replayed, fn _ -> FakeAgy.reply(@session, "step-1", "Read back") end) ++
            [FakeAgy.answer(FakeAgy.opened(@session)), FakeAgy.hears("session/prompt")] ++
            [FakeAgy.reply(@session, "step-5", "Weeded."), FakeAgy.ends("end_turn")]

        launch = FakeAgy.launch(dir, steps, %{"reopen" => reopen})
        link = launch |> connect() |> tell(%{@open | "native_id" => @session})
        assert [%{"type" => "bound", "native_id" => @session}] = until(link, "bound")

        assert link |> tell(@go) |> until("result") |> items() == [
                 reply("step-5", "delta", "Weeded."),
                 reply("step-5", "final", "Weeded.")
               ]

        assert Enum.at(FakeAgy.heard(launch), 1)["params"] ==
                 %{"sessionId" => @session, "cwd" => dir, "mcpServers" => []}
      end
    end

    test "in a copy runs under the copy's ID and says nothing to the original", %{tmp_dir: dir} do
      steps =
        greets_and("session/fork", @other) ++
          [FakeAgy.hears("session/prompt"), FakeAgy.reply(@other, "step-4", "Copied.")] ++
          [FakeAgy.ends("end_turn")]

      launch = FakeAgy.launch(dir, steps)
      link = launch |> connect() |> tell(%{@open | "fork_of" => @session})
      assert [%{"type" => "bound", "native_id" => @other}] = until(link, "bound")
      assert [_, _ | _] = link |> tell(@go) |> until("result") |> items()

      assert [_greeting, fork, prompt] = FakeAgy.heard(launch)
      assert fork["params"]["sessionId"] == @session
      assert prompt["params"]["sessionId"] == @other
    end

    test "is told the folders it works in beside its own, in a new session, one it has and a copy",
         %{tmp_dir: dir} do
      folders = ["/shelves", "/labels"]

      for {more, method, session} <- [
            {%{}, "session/new", @session},
            {%{"native_id" => @session}, "session/resume", @session},
            {%{"fork_of" => @session}, "session/fork", @other}
          ] do
        launch = FakeAgy.launch(dir, short(method, session), %{"extra_folders" => folders})
        link = launch |> connect() |> tell(Map.merge(@open, more))
        assert [%{"type" => "bound", "native_id" => ^session}] = until(link, "bound")
        assert link |> tell(@go) |> until("result") |> List.last() |> done?()
        assert ["initialize", ^method, "session/prompt"] = methods(launch)
        assert FakeAgy.folders(launch) == folders
      end
    end

    # Such a program would open the session in fewer folders than its owner chose, and its answer
    # would not say so.
    test "that works in other folders is run by no program that does not say it takes them", %{
      tmp_dir: dir
    } do
      steps = short("session/new", @session, FakeAgy.greeting(["additionalDirectories"]))
      launch = FakeAgy.launch(dir, steps, %{"extra_folders" => ["/shelves"]})
      assert [failed] = launch |> connect() |> tell(@open) |> until("error")
      assert %{"code" => "folders_unconfirmed", "detail" => detail} = failed
      assert detail == "the program does not report additionalDirectories"
      assert methods(launch) == ["initialize"]

      # One that works in its own alone asks nothing of it.
      for none <- [[], nil] do
        launch = FakeAgy.launch(dir, steps, %{"extra_folders" => none})
        link = launch |> connect() |> tell(@open)
        assert [%{"type" => "bound"}] = until(link, "bound")
        assert link |> tell(@go) |> until("result") |> List.last() |> done?()
        assert FakeAgy.folders(launch) == nil
      end
    end

    # A turn with one reply, in the session that `method` opens.
    defp short(method, session, greeting \\ FakeAgy.greeting()) do
      FakeAgy.answers("initialize", greeting) ++
        FakeAgy.answers(method, FakeAgy.opened(session)) ++
        [FakeAgy.hears("session/prompt"), FakeAgy.reply(session, "step-1", "Labelled.")] ++
        [FakeAgy.ends("end_turn")]
    end

    defp methods(launch), do: Enum.map(FakeAgy.heard(launch), & &1["method"])

    # The program keeps no choice with a session, so each turn sets its own again.
    test "runs on the model, at the level and in the mode that were chosen, each set before its message",
         %{tmp_dir: dir} do
      chosen = %{"model" => "slate-4", "effort" => "low", "permissions" => %{"mode" => "auto"}}

      for {open, method} <- [
            {@open, "session/new"},
            {%{@open | "native_id" => @session}, "session/resume"}
          ] do
        stands = %{"model" => "slate-4", "thought_level" => "low"}

        steps =
          greets_and(method, @session) ++
            FakeAgy.sets(@session, "model", "slate-4") ++
            FakeAgy.sets(@session, "thought_level", "low", %{"model" => "slate-4"}) ++
            FakeAgy.sets(@session, "mode", "auto", stands) ++
            [FakeAgy.hears("session/prompt"), FakeAgy.reply(@session, "step-1", "Wet.")] ++
            [FakeAgy.ends("end_turn")]

        launch = FakeAgy.launch(dir, steps, chosen)
        link = launch |> connect() |> tell(open)

        # What the program offers is as it opened the session, before anything was set.
        offer = offer()

        assert [%{"type" => "bound", "model" => "slate-4", "offer" => ^offer} = bound] =
                 link |> until("bound") |> Enum.reject(&(&1 == listed()))

        assert Wire.offer(bound) == {:ok, offer}
        assert bound["effective"] == %{"mode" => "auto"}

        events = link |> tell(@go) |> until("result") |> Enum.reject(&(&1 == listed()))
        assert %{"type" => "started", "model" => "slate-4"} = hd(events)
        assert List.last(events) == %{"type" => "result", "outcome" => "completed"}

        assert Enum.map(FakeAgy.heard(launch), & &1["method"]) ==
                 ["initialize", method] ++
                   List.duplicate("session/set_config_option", 3) ++ ["session/prompt"]
      end
    end

    # A model is gone. A mode is no model, so its turn ends on the word for a choice that was
    # not confirmed.
    test "is not run on a choice the program refuses, and ends in the program's own words", %{
      tmp_dir: dir
    } do
      for {id, chosen, code, words} <- [
            {"model", %{"model" => "slate-9"}, "model_unavailable", "Unknown model: slate-9"},
            {"thought_level", %{"effort" => "dim"}, "model_unavailable", "Unknown level: dim"},
            {"mode", %{"permissions" => %{"mode" => "dim"}}, "incompatible", "Unknown mode: dim"}
          ] do
        value = words |> String.split(": ") |> List.last()

        steps =
          greets_and("session/new", @session) ++
            [FakeAgy.hears_choice(@session, id, value), FakeAgy.fails(-32_602, words)]

        launch = FakeAgy.launch(dir, steps, chosen)

        assert launch |> connect() |> tell(@open) |> until("error") == [
                 %{"type" => "error", "code" => code, "vendor_message" => words}
               ]

        assert List.last(FakeAgy.heard(launch))["method"] == "session/set_config_option"
      end
    end

    test "has the pictures of its message after the words, each as it is and in the owner's order",
         %{tmp_dir: dir} do
      kinds = [{"bed.webp", "image/webp"}, {"rows.png", "image/png"}, {"map.jpg", "image/jpeg"}]

      sent = for {name, type} <- kinds, do: pictured(dir, name, type, "invented " <> name)

      blocks =
        for {name, type} <- kinds, data = Base.encode64("invented " <> name) do
          %{"type" => "image", "mimeType" => type, "data" => data}
        end

      steps =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt"), FakeAgy.reply(@session, "step-1", "Sage.")] ++
          [FakeAgy.ends("end_turn")]

      launch = FakeAgy.launch(dir, steps)
      link = launch |> connect() |> tell(@open)
      until(link, "bound")
      assert link |> tell(%{@go | "images" => sent}) |> until("result") |> List.last() |> done?()

      assert List.last(FakeAgy.heard(launch))["params"]["prompt"] ==
               [%{"type" => "text", "text" => "Plan the herb bed"} | blocks]
    end

    test "is not run where a picture of its message cannot be read", %{tmp_dir: dir} do
      fine = pictured(dir, "bed.png", "image/png", "invented")

      for bad <- [%{fine | "path" => Path.join(dir, "gone.png")}, %{fine | "bytes" => 2}] do
        launch = FakeAgy.launch(dir, greets_and("session/new", @session))
        link = launch |> connect() |> tell(@open)
        until(link, "bound")
        said = link |> tell(%{@go | "images" => [fine, bad]}) |> until("error")
        assert [%{"type" => "error", "code" => "input_failed"}] = said
        assert Enum.map(FakeAgy.heard(launch), & &1["method"]) == ["initialize", "session/new"]
      end
    end

    defp pictured(dir, name, type, bytes) do
      path = Path.join(dir, name)
      File.write!(path, bytes)
      %{"path" => path, "media_type" => type, "bytes" => byte_size(bytes)}
    end

    defp done?(result), do: result == %{"type" => "result", "outcome" => "completed"}

    test "asks the owner, and the answer goes back on the same connection", %{tmp_dir: dir} do
      call = FakeAgy.command("call_a", "water --beds 2", %{"status" => "pending"})

      steps =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt"), FakeAgy.update(@session, "tool_call", call)] ++
          [FakeAgy.asks(@session, "1", call), {:hear, ~s("outcome")}] ++
          [FakeAgy.reply(@session, "step-3", "Wet."), FakeAgy.ends("end_turn")]

      launch = FakeAgy.launch(dir, steps)
      link = launch |> connect() |> tell(@open)
      until(link, "bound")
      card = link |> tell(@go) |> until("decision") |> List.last()

      assert %{"kind" => "command", "item_id" => "call_a", "title" => "Run a command"} = card
      assert card["detail"] == "water --beds 2\n\nWaitMsBeforeAsync: 4000\ntoolSummary: Water"
      assert [{"allow_once", "Allow"}, {"deny", "Deny"}] = choices(card)

      events = link |> tell(answer(card, "allow_once")) |> until("result")
      assert hd(events) == %{"type" => "resolved", "ref" => card["ref"]}
      assert List.last(events)["outcome"] == "completed"

      assert launch |> FakeAgy.heard() |> List.last() == %{
               "jsonrpc" => "2.0",
               "id" => "1",
               "result" => %{"outcome" => %{"outcome" => "selected", "optionId" => "allow"}}
             }
    end

    test "asks its questions as a form, and what was left empty is not in the answer", %{
      tmp_dir: dir
    } do
      steps =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt"), FakeAgy.thought(@session, "step-1", "Which bed?")] ++
          [FakeAgy.update(@session, "tool_call", FakeAgy.questions("call_q", @questions))] ++
          [FakeAgy.questionnaire(@session, "1", "call_q", @questions), {:hear, ~s("accept")}] ++
          asked_and_done(@session) ++ [FakeAgy.ends("end_turn")]

      launch = FakeAgy.launch(dir, steps)
      link = launch |> connect() |> tell(@open)
      until(link, "bound")
      events = link |> tell(@go) |> until("decision")

      # What it thinks is the first thing it says, so the turn starts and is named there.
      assert [
               %{"type" => "started", "native_turn" => "step-1"},
               %{"kind" => "progress", "phase" => "thinking"},
               %{"kind" => "tool", "name" => "ask_question", "item_id" => "call_q"},
               %{"kind" => "question", "item_id" => "call_q"} = card
             ] = events

      # Each question is one field: its answers, and the owner's own words in place of one.
      assert Enum.map(card["fields"], &{&1["id"], &1["label"], &1["required"], &1["free_text"]}) ==
               [{"q1", "Which bed is first?", false, true}, {"q2", "Which herb?", false, true}]

      given = %{"q1" => "2", "q2" => "Mint"}
      events = link |> tell(answer(card, "submit", given)) |> until("result")
      assert List.last(events)["outcome"] == "completed"

      # The owner's own words go in the room that the program has for them.
      assert launch |> FakeAgy.heard() |> List.last() == %{
               "jsonrpc" => "2.0",
               "id" => "1",
               "result" => %{
                 "action" => "accept",
                 "content" => %{"q1" => "2", "q2_other" => "Mint"}
               }
             }
    end

    test "writes a file once the owner lets it, and shows what it wrote", %{tmp_dir: dir} do
      steps =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt")] ++
          asks_to_write(@session) ++
          [{:hear, ~s("outcome")}] ++ written(@session) ++ [FakeAgy.ends("end_turn")]

      link = dir |> FakeAgy.launch(steps) |> connect() |> tell(@open)
      until(link, "bound")
      card = link |> tell(@go) |> until("decision") |> List.last()

      assert {card["kind"], card["title"], card["item_id"]} ==
               {"edit", "Edit beds.txt", "call_w"}

      assert card["detail"] == """
             Create /garden/beds.txt
             @@ -0,0 +1,1 @@
             +sage

             File beds.txt
             Overwrite: true\
             """

      events = link |> tell(answer(card, "allow_once")) |> until("result")

      assert [%{"status" => "completed", "files" => ["beds.txt"], "change" => change}] =
               for(%{"kind" => "files", "phase" => "final"} = item <- events, do: item)

      assert %{"files" => [%{"change" => "added", "added" => 1}]} = change
    end

    test "that is stopped with an approval open answers it cancelled, and the next message works",
         %{tmp_dir: dir} do
      call = FakeAgy.command("call_a", "sleep 40", %{"status" => "pending"})
      ended = FakeAgy.command("call_a", "sleep 40", FakeAgy.printed("failed", "stopped"))

      steps =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt"), FakeAgy.asks(@session, "1", call)] ++
          [FakeAgy.hears("session/cancel"), {:hear, ~s("outcome")}] ++
          [FakeAgy.update(@session, "tool_call_update", ended), FakeAgy.ends("cancelled")]

      launch = FakeAgy.launch(dir, steps)
      link = launch |> connect() |> tell(@open)
      until(link, "bound")
      card = link |> tell(@go) |> until("decision") |> List.last()
      events = link |> tell(%{"type" => "interrupt"}) |> until("result")

      assert hd(events) == %{"type" => "resolved", "ref" => card["ref"]}
      assert List.last(events) == %{"type" => "result", "outcome" => "interrupted"}
      assert [%{"item_id" => "call_a", "status" => "failed"}] = items(events)

      assert [_, _, _, cancel, answered] = FakeAgy.heard(launch)
      assert cancel["params"] == %{"sessionId" => @session}
      refute is_map_key(cancel, "id")

      assert {answered["id"], answered["result"]} ==
               {"1", %{"outcome" => %{"outcome" => "cancelled"}}}

      # The connection said all it will: the next message opens the session on its own.
      next =
        greets_and("session/resume", @session) ++
          [FakeAgy.hears("session/prompt"), FakeAgy.reply(@session, "step-12", "Awake.")] ++
          [FakeAgy.ends("end_turn")]

      link = dir |> FakeAgy.launch(next) |> connect() |> tell(%{@open | "native_id" => @session})
      until(link, "bound")

      assert link |> tell(@go) |> until("result") |> List.last() |> Map.get("outcome") ==
               "completed"
    end

    # Each message has a program of its own, so the second knows nothing of the first.
    test "that the plan stopped says each time that its last words used no model", %{tmp_dir: dir} do
      fresh = [FakeAgy.hears("session/prompt"), FakeAgy.used(@session, 0)]
      again = [FakeAgy.hears("session/prompt")]

      for {open, method, steps} <- [
            {@open, "session/new", fresh},
            {%{@open | "native_id" => @session}, "session/resume", again}
          ] do
        steps = greets_and(method, @session) ++ steps ++ FakeAgy.refuses(@session, "step-1")
        link = dir |> FakeAgy.launch(steps) |> connect() |> tell(open)
        assert [%{"type" => "bound"}] = until(link, "bound")
        events = link |> tell(@go) |> until("result")

        assert %{"type" => "result", "outcome" => "completed", "unmetered" => true} ==
                 List.last(events)

        assert [%{"kind" => "reply", "text" => "The garden is closed" <> _} | _] =
                 Enum.reverse(items(events))
      end
    end

    test "ends where the program does", %{tmp_dir: dir} do
      opened = greets_and("session/new", @session)
      half = [FakeAgy.hears("session/prompt"), FakeAgy.reply(@session, "step-1", "Half a")]

      # In the greeting, as the session opens, and in the middle of a reply.
      for steps <- [[FakeAgy.hears("initialize")], Enum.drop(opened, -1), opened ++ half] do
        link = dir |> FakeAgy.launch(steps ++ [{:exit, 3}]) |> connect() |> tell(@open)
        if length(steps) > length(opened), do: link |> tap(&until(&1, "bound")) |> tell(@go)
        events = until(link, "exit")
        assert %{"type" => "exit", "exit" => 3} = List.last(events)
        # What it had said stands, and nothing says that the turn ended well.
        assert for(%{"phase" => "final"} = item <- items(events), do: item["text"]) ==
                 if(length(steps) > length(opened), do: ["Half a"], else: [])

        refute "result" in types(events)
      end
    end
  end

  describe "a read" do
    @describetag :tmp_dir

    defp reads(dir, steps), do: FakeAgy.launch(dir, steps, %{"mode" => "account"})

    test "lists the sessions of every folder on a connection that prompts nothing", %{
      tmp_dir: dir
    } do
      rows = [
        FakeAgy.row(@session, "/garden", "Plan the herb bed", "2031-04-05T06:07:08Z"),
        FakeAgy.row(@other, "/shed", "Sort the seeds", "2031-04-04T00:00:00Z")
      ]

      launch =
        reads(dir, FakeAgy.greets() ++ FakeAgy.answers("session/list", %{"sessions" => rows}))

      assert [listed] = launch |> connect() |> tell(%{"type" => "list"}) |> until("listed")

      assert listed == %{
               "type" => "listed",
               "can" => @can,
               "rows" => [
                 %{
                   "id" => @session,
                   "cwd" => "/garden",
                   "title" => "Plan the herb bed",
                   "updated_at" => 1_933_135_628
                 },
                 %{
                   "id" => @other,
                   "cwd" => "/shed",
                   "title" => "Sort the seeds",
                   "updated_at" => 1_933_027_200
                 }
               ]
             }

      assert [%{"method" => "initialize"}, %{"method" => "session/list", "params" => %{}} = ask] =
               FakeAgy.heard(launch)

      assert ask["params"] == %{}
    end

    # The whole of what makes a session read back the one that was seen live.
    test "of a session gives the items its turn gave, with the same IDs", %{tmp_dir: dir} do
      live =
        greets_and("session/new", @session) ++
          [FakeAgy.hears("session/prompt")] ++ work(@session) ++ [FakeAgy.ends("end_turn")]

      link = dir |> FakeAgy.launch(live) |> connect() |> tell(@open)
      until(link, "bound")
      events = link |> tell(@go) |> until("result")
      [%{"native_turn" => turn}] = for %{"type" => "started"} = event <- events, do: event

      seen =
        for %{"phase" => "final"} = item <- items(events), do: Map.delete(item, "phase")

      again =
        FakeAgy.greets() ++
          [FakeAgy.hears("session/load"), FakeAgy.asked(@session, "Plan the herb bed")] ++
          work(@session) ++ [FakeAgy.answer(FakeAgy.opened(@session))] ++ FakeAgy.asides(@session)

      launch = reads(dir, again)
      replay = %{"type" => "replay", "native_id" => @session, "cwd" => "/garden"}
      events = launch |> connect() |> tell(replay) |> until("replayed")

      assert List.last(events) ==
               %{"type" => "replayed", "native_id" => @session, "count" => 4, "can" => @can}

      # Each comes once nothing more can come for it, and says where it stands: the reply
      # before the call could still have gone on after it.
      records = for %{"type" => "record", "record" => record} <- events, do: record
      assert Enum.map(records, & &1["at"]) == [0, 2, 1, 3]
      records = Enum.sort_by(records, & &1["at"])
      place = %{dir: dir}

      assert [asked | read] =
               for(
                 record <- records,
                 item <- Acp.items(record, :desktop, place),
                 do: worded(item)
               )

      assert asked == %{
               "kind" => "user",
               "text" => "Plan the herb bed",
               "item_id" => "message-0"
             }

      assert read == seen
      assert hd(read)["item_id"] == turn

      assert [nil, nil, %{id: "call_a", output: "two beds\n"}, nil] =
               Enum.map(records, &Acp.step(&1, dir))

      assert List.last(FakeAgy.heard(launch))["params"] ==
               %{"sessionId" => @session, "cwd" => "/garden", "mcpServers" => []}
    end

    test "ends where the program does", %{tmp_dir: dir} do
      for steps <- [
            [FakeAgy.hears("initialize")],
            FakeAgy.greets() ++ [FakeAgy.hears("session/list")]
          ] do
        link = dir |> reads(steps ++ [{:exit, 4}]) |> connect() |> tell(%{"type" => "list"})
        assert [%{"type" => "exit", "exit" => 4}] = until(link, "exit")
      end
    end
  end

  # From here the driver is asked without a process: what it is told, and what it says.

  defp launch(more \\ %{}) do
    Map.merge(
      %{
        "cwd" => "/garden",
        "env" => %{"HOME" => "/Users/someone"},
        "mode" => "interactive",
        "reopen" => "resume",
        "denied" => "goes_on"
      },
      more
    )
  end

  # The steps of the fake, as its lines would come.
  defp hear(state, steps) do
    Enum.reduce(List.wrap(steps), {state, []}, fn step, {state, said} ->
      assert {:ok, state, actions} = Acp.native(state, message(step))
      {state, said ++ actions}
    end)
  end

  defp message({:say, message}), do: message

  defp answered(state, id, result),
    do: hear(state, {:say, %{"jsonrpc" => "2.0", "id" => id, "result" => result}})

  defp erred(state, id, code, words) do
    error = %{"code" => code, "message" => words}
    hear(state, {:say, %{"jsonrpc" => "2.0", "id" => id, "error" => error}})
  end

  defp events(actions), do: for({:event, event} <- actions, do: event)
  defp writes(actions), do: for({:write, message} <- actions, do: message)

  defp greeted(open \\ @open, more \\ %{}, greeting \\ FakeAgy.greeting()) do
    assert {:ok, state, [{:write, %{"id" => 1, "method" => "initialize"}}]} =
             Acp.control(Acp.new(launch(more)), open)

    answered(state, 1, greeting)
  end

  defp bound(more \\ %{}) do
    {state, [{:write, %{"id" => 2}}]} = greeted(@open, more)
    {state, _said} = answered(state, 2, FakeAgy.opened(@session))
    state
  end

  defp running(more \\ %{}) do
    assert {:ok, state, [{:write, %{"id" => 3}}]} = Acp.control(bound(more), @go)
    state
  end

  # A turn that said something, all of which is shown.
  defp spoken do
    ended = %{"title" => "Look", "status" => "completed"}
    {state, _said} = hear(running(), call("call_0", ended))
    state
  end

  defp reading(control, greeting \\ FakeAgy.greeting()) do
    state = Acp.new(launch(%{"mode" => "account"}))

    assert {:ok, state, [{:write, %{"id" => 1}}, {:after, ms, late}]} =
             Acp.control(state, control)

    assert ms == 60_000
    {state, actions} = answered(state, 1, greeting)
    {state, actions, late}
  end

  defp reply(id, phase, text),
    do: %{"kind" => "reply", "item_id" => id, "phase" => phase, "text" => text}

  defp worded(item), do: Map.new(item, fn {key, value} -> {Atom.to_string(key), value} end)
  defp choices(card), do: for(choice <- card["choices"], do: {choice["kind"], choice["label"]})

  defp answer(card, kind, answers \\ %{}) do
    choice = Enum.find(card["choices"], &(&1["kind"] == kind))["id"]
    %{"type" => "answer", "ref" => card["ref"], "choice" => choice, "answers" => answers}
  end

  defp call(id, fields),
    do: FakeAgy.update(@session, "tool_call", Map.put(fields, "toolCallId", id))

  describe "the greeting" do
    test "of another version, or one that cannot be read, starts nothing" do
      {state, _said} = greeted()
      assert state.can == @can

      for greeting <- [
            %{FakeAgy.greeting() | "protocolVersion" => 2},
            %{"agentCapabilities" => %{}},
            %{FakeAgy.greeting() | "agentCapabilities" => "all of them"}
          ] do
        {state, said} = greeted(@open, %{}, greeting)
        assert [{:event, %{"type" => "error", "code" => @unreadable}}] = said
        assert {^state, []} = hear(state, FakeAgy.reply(@session, "step-1", "More"))
      end
    end

    test "says what the program can do, and nothing is asked of it that it cannot" do
      for {without, open, more} <- [
            {"resume", %{@open | "native_id" => @session}, %{}},
            {"load", %{@open | "native_id" => @session}, %{"reopen" => "load"}},
            {"fork", %{@open | "fork_of" => @session}, %{}}
          ] do
        {state, said} = greeted(open, more, FakeAgy.greeting([without]))
        assert state.can == @can -- [without]
        assert [{:event, %{"type" => "error", "code" => "incompatible"}}] = said
      end

      without = FakeAgy.greeting(@can)
      {state, [{:write, %{"method" => "session/new"}}]} = greeted(@open, %{}, without)
      {_state, [{:event, bound}]} = answered(state, 2, FakeAgy.opened(@session))
      assert bound["can"] == []
    end

    test "that fails says so in the program's words" do
      {:ok, state, _hello} = Acp.control(Acp.new(launch()), @open)
      {_state, said} = erred(state, 1, -32_603, "No room left")
      assert [%{"code" => "native_error", "vendor_message" => "No room left"}] = events(said)

      {:ok, state, _hello} = Acp.control(Acp.new(launch()), @open)
      {_state, said} = erred(state, 1, -32_000, "Sign in first")
      assert [%{"code" => "signed_out", "vendor_message" => "Sign in first"}] = events(said)
    end
  end

  describe "the opening" do
    test "takes only the session it asked for, and a copy that is one" do
      for {open, more, session} <- [
            {%{@open | "native_id" => @session}, %{}, @other},
            {%{@open | "native_id" => @session}, %{"reopen" => "load"}, @other},
            {%{@open | "fork_of" => @session}, %{}, @session}
          ] do
        {state, _said} = greeted(open, more)
        {_state, said} = answered(state, 2, FakeAgy.opened(session))
        assert [%{"type" => "error", "code" => "binding_mismatch"}] = events(said)
      end
    end

    test "names the folders beside the session's own, whichever way it opens, and no empty list" do
      for {open, more} <- [
            {@open, %{}},
            {%{@open | "native_id" => @session}, %{}},
            {%{@open | "native_id" => @session}, %{"reopen" => "load"}},
            {%{@open | "fork_of" => @session}, %{}}
          ],
          {told, named} <- [
            {["/shelves", "/labels"], %{"additionalDirectories" => ["/shelves", "/labels"]}},
            {[], %{}},
            {nil, %{}}
          ] do
        {_state, said} = greeted(open, Map.put(more, "extra_folders", told))
        assert [%{"params" => params}] = writes(said)
        assert Map.drop(params, ~w(cwd mcpServers sessionId)) == named
      end
    end

    # What a loaded session said of its past, or says of itself, is no part of the turn.
    test "shows nothing that is said before the message goes in" do
      {state, said} = hear(bound(), FakeAgy.reply(@session, "step-0", "An old answer"))
      assert said == []
      assert {:ok, state, [{:write, %{"id" => 3}}]} = Acp.control(state, @go)
      {_state, said} = hear(state, FakeAgy.reply(@session, "step-1", "A new one"))
      assert [%{"type" => "started", "native_turn" => "step-1"}, _reply] = events(said)
    end

    # Its own name for a model is passed on as it says it. What is no name is none, and a
    # list longer than any program's is cut.
    test "passes on the name of each model that has one" do
      names = fn offered ->
        option = %{"category" => "model", "currentValue" => "a", "options" => offered}
        {state, _said} = greeted()
        opened = %{FakeAgy.opened(@session) | "configOptions" => [option]}
        {_state, said} = answered(state, 2, opened)
        assert [%{"type" => "bound", "model" => "a", "model_names" => names}] = events(said)
        names
      end

      long = String.duplicate("n", 201)

      assert names.([
               %{"value" => "a", "name" => "A"},
               %{"value" => "b"},
               %{"value" => 3, "name" => "C"},
               %{"value" => "d", "name" => ""},
               %{"value" => "e", "name" => long},
               %{"value" => long, "name" => "F"},
               "g"
             ]) == %{"a" => "A"}

      assert names.(nil) == %{}
      assert names.(%{"a" => "A"}) == %{}

      many = for n <- 1..101, do: %{"value" => "m#{n}", "name" => "M #{n}"}
      assert names.(many) == Map.new(1..100, &{"m#{&1}", "M #{&1}"})

      {state, _said} = greeted()
      {_state, said} = answered(state, 2, Map.delete(FakeAgy.opened(@session), "configOptions"))
      assert [%{"type" => "bound", "model" => nil, "model_names" => %{}}] = events(said)
    end

    # A list longer than any program's is cut, and what has no name is no choice.
    test "passes on what the program lets its client choose, and what stands now" do
      assert offered(FakeAgy.options()) == offer()

      long = String.duplicate("n", 201)
      many = for n <- 1..101, do: %{"value" => "m#{n}", "name" => "M #{n}"}
      unnamed = [%{"value" => "b"}, %{"value" => 3, "name" => "C"}, "d"]
      unfit = [%{"value" => "e", "name" => long}, %{"value" => long, "name" => "F"}]

      [model | _others] = FakeAgy.options()

      assert [%{"kind" => "model", "choices" => choices}] =
               offered([%{model | "options" => unnamed ++ unfit ++ many}])

      assert choices == Enum.take(many, 100 - length(unnamed ++ unfit))
    end

    # It goes by what an option is for, which the protocol says in its category. The ID is the
    # program's own word. A switch has no choices.
    test "leaves out an option it does not know, and one in no form of the protocol" do
      [model, level, mode] = FakeAgy.options()
      renamed = %{model | "id" => "brain"}

      assert [%{"kind" => "model", "value" => "marble-2"}, %{"kind" => "mode"}] =
               offered([mode, renamed])

      other = %{model | "category" => "speed", "id" => "model"}
      none = Map.delete(model, "category")
      for odd <- [[other], [none], [], nil, %{"model" => model}], do: assert(offered(odd) == [])

      broken = [
        Map.delete(level, "id"),
        %{level | "type" => "boolean"},
        %{level | "name" => ""},
        %{level | "currentValue" => true},
        %{level | "currentValue" => String.duplicate("n", 201)},
        %{level | "options" => "many"},
        %{level | "options" => []},
        "thought_level"
      ]

      for odd <- broken do
        assert [%{"kind" => "model"}] = offered([odd, model]), inspect(odd)
      end
    end

    test "sets nothing where nothing was chosen, or where what was chosen stands" do
      for chosen <- [
            %{},
            %{"model" => nil, "effort" => nil, "permissions" => nil},
            %{"permissions" => %{}},
            %{"model" => "marble-2"},
            %{"permissions" => %{"mode" => "default"}},
            %{"model" => "marble-2", "effort" => "high"}
          ] do
        {state, _said} = greeted(@open, chosen)
        {_state, said} = answered(state, 2, FakeAgy.opened(@session))
        assert [{:event, %{"type" => "bound", "model" => "marble-2"}}] = said
      end
    end

    # A program can have another level for another model, so the level is looked at once the
    # model is set.
    test "sets a choice by the option's ID, and looks at how the others then stand" do
      [model, level, _mode] = FakeAgy.options()
      options = [%{model | "id" => "brain"}, %{level | "id" => "depth"}]
      {state, _said} = greeted(@open, %{"model" => "slate-4", "effort" => "high"})
      opened = %{FakeAgy.opened(@session) | "configOptions" => options}
      assert {state, [{:write, asked}]} = answered(state, 2, opened)

      assert %{"id" => 3, "method" => "session/set_config_option", "params" => params} = asked
      assert params == %{"sessionId" => @session, "configId" => "brain", "value" => "slate-4"}

      moved = [%{model | "currentValue" => "slate-4"}, %{level | "currentValue" => "low"}]
      assert {state, [{:write, asked}]} = answered(state, 3, %{"configOptions" => moved})
      assert asked["params"]["configId"] == "thought_level"
      assert asked["params"]["value"] == "high"

      stands = [%{model | "currentValue" => "slate-4"}, level]
      {_state, said} = answered(state, 4, %{"configOptions" => stands})
      assert [{:event, %{"type" => "bound", "model" => "slate-4"}}] = said
    end

    test "ends where there is no such choice to make, or where it does not stand" do
      [model, level, mode] = FakeAgy.options()

      for {chosen, options} <- [
            {%{"model" => "slate-4"}, [level, mode]},
            {%{"effort" => "low"}, [model, mode]},
            {%{"effort" => "low"}, nil},
            {%{"permissions" => %{"mode" => "plan"}}, [model, level]}
          ] do
        {state, _said} = greeted(@open, chosen)
        opened = %{FakeAgy.opened(@session) | "configOptions" => options}
        {_state, said} = answered(state, 2, opened)
        code = if chosen["permissions"], do: "incompatible", else: "model_unavailable"
        assert [%{"type" => "error", "code" => ^code} = ended] = events(said)
        assert ended["detail"] =~ "no option"
        refute Map.has_key?(ended, "vendor_message")
      end

      {state, _said} = greeted(@open, %{"model" => "slate-4"})
      {state, _said} = answered(state, 2, FakeAgy.opened(@session))

      for {answer, code} <- [
            {%{"configOptions" => FakeAgy.options()}, "incompatible"},
            {%{}, @unreadable}
          ] do
        {_state, said} = answered(state, 3, answer)
        assert [%{"type" => "error", "code" => ^code}] = events(said)
      end

      {_state, said} = erred(state, 3, -32_000, "Sign in first")
      assert [%{"code" => "signed_out", "vendor_message" => "Sign in first"}] = events(said)
    end

    # The session has the mode that the program says it has, and no other word for it.
    test "says which mode the session is in, and nothing of one where the program has none" do
      [model, level, mode] = FakeAgy.options()

      for {options, effective} <- [
            {[model, level, %{mode | "currentValue" => "plan"}], %{"mode" => "plan"}},
            {[model, level], nil},
            {nil, nil}
          ] do
        {state, _said} = greeted()
        opened = %{FakeAgy.opened(@session) | "configOptions" => options}
        {_state, said} = answered(state, 2, opened)
        assert [%{"type" => "bound"} = bound] = events(said)
        assert bound["effective"] == effective
        assert is_map_key(bound, "effective") == is_map(effective)
      end
    end

    test "ends where the mode that was chosen does not stand once it was set" do
      {state, _said} = greeted(@open, %{"permissions" => %{"mode" => "auto"}})
      {state, [{:write, asked}]} = answered(state, 2, FakeAgy.opened(@session))
      assert %{"configId" => "mode", "value" => "auto"} = asked["params"]
      {_state, said} = answered(state, 3, %{"configOptions" => FakeAgy.options()})
      assert [%{"type" => "error", "code" => "incompatible", "detail" => why}] = events(said)
      assert why == "mode auto asked, default reported"
    end

    defp offered(options) do
      {state, _said} = greeted()
      opened = %{FakeAgy.opened(@session) | "configOptions" => options}
      {_state, said} = answered(state, 2, opened)
      assert [%{"type" => "bound", "offer" => offer}] = events(said)
      offer
    end

    # The protocol gives a session that was opened again no ID of its own to say.
    test "takes an answer that names no session for the one it asked for" do
      {state, _said} = greeted(%{@open | "native_id" => @session})
      {_state, said} = answered(state, 2, %{})
      assert [%{"type" => "bound", "native_id" => @session, "model" => nil}] = events(said)

      {state, _said} = greeted()
      {_state, said} = answered(state, 2, %{})
      assert [%{"type" => "error", "code" => @unreadable}] = events(said)
    end

    test "is refused where the launch does not say how a session it has is opened" do
      for more <- [%{"reopen" => nil}, %{"reopen" => "either"}] do
        state = Acp.new(launch(more))

        assert Acp.control(state, %{@open | "native_id" => @session}) ==
                 {:error, :invalid_control}
      end

      both = %{@open | "native_id" => @session, "fork_of" => @other}
      assert Acp.control(Acp.new(launch()), both) == {:error, :invalid_control}
    end

    # A card would have to guess what a no in it does.
    test "is refused where the launch does not say what a denied call does to the turn" do
      for denied <- [nil, "either"], open <- [@open, %{@open | "native_id" => @session}] do
        state = Acp.new(launch(%{"denied" => denied}))
        assert Acp.control(state, open) == {:error, :invalid_control}
      end
    end
  end

  describe "the items of a turn" do
    test "leave out what changes nothing an app shows" do
      {state, said} = hear(running(), FakeAgy.asides(@session))
      assert events(said) == [listed()]

      changed = [
        FakeAgy.update(@session, "current_mode_update", %{"currentModeId" => "plan"}),
        FakeAgy.update(@session, "config_option_update", %{"configOptions" => FakeAgy.options()})
      ]

      assert {state, []} = hear(state, changed)
      assert {_state, []} = hear(state, FakeAgy.reply(@other, "step-1", "Another's"))
      assert {_state, []} = hear(state, FakeAgy.asked(@session, "The owner's own words"))
    end

    test "say that the harness is thinking, once, and never what" do
      thought = FakeAgy.thought(@session, "step-1", "Hm")
      {state, said} = hear(running(), [thought, thought, FakeAgy.reply(@session, "step-1", "So")])

      assert events(said) == [
               %{"type" => "started", "native_turn" => "step-1", "model" => "marble-2"},
               %{"type" => "item", "kind" => "progress", "phase" => "thinking"},
               Map.put(reply("step-1", "delta", "So"), "type", "item")
             ]

      {state, said} = hear(state, thought)
      assert [%{"kind" => "progress"}] = events(said)

      {_state, said} = hear(state, [call("call_a", %{"title" => "Look"}), thought])

      assert [%{"kind" => "reply"}, %{"kind" => "tool"}, %{"kind" => "progress"}] =
               items(events(said))
    end

    # In its Plan mode the program writes the plan as a file of its own, outside the session's
    # folder, and marks it as one that asks for the owner's word.
    test "show the plan that it wrote as a file for the owner as the plan, once it is written" do
      folder = "/Users/someone/.program/brain/#{@session}/"
      plan = "## Goal\nSow the north bed.\n"
      done = fn path, text -> Map.merge(%{"status" => "completed"}, FakeAgy.wrote(path, text)) end
      says = fn kind, call -> FakeAgy.update(@session, kind, call) end

      path = folder <> "implementation_plan.md"

      {state, said} =
        hear(running(), says.("tool_call", FakeAgy.notes("call_p", path, plan, true)))

      assert items(events(said)) == []

      written = FakeAgy.notes("call_p", path, plan, true, done.(path, plan))
      {state, said} = hear(state, says.("tool_call_update", written))

      assert items(events(said)) == [
               %{"kind" => "plan", "text" => plan, "item_id" => "call_p", "phase" => "final"}
             ]

      # A file for the owner that asks for no word of theirs is a file that it wrote, as one
      # that it could not write is.
      path = folder <> "walkthrough.md"
      walk = FakeAgy.notes("call_w", path, "Done.\n", false, done.(path, "Done.\n"))
      {state, said} = hear(state, says.("tool_call", walk))

      assert [%{"kind" => "files", "item_id" => "call_w", "status" => "completed"}] =
               items(events(said))

      failed =
        FakeAgy.notes("call_f", folder <> "implementation_plan.md", plan, true, %{
          "status" => "failed"
        })

      {_state, said} = hear(state, says.("tool_call", failed))

      assert [%{"kind" => "files", "item_id" => "call_f", "status" => "failed"}] =
               items(events(said))
    end

    test "say a message whole again where it goes on after a call" do
      steps = [
        FakeAgy.reply(@session, "step-1", "One"),
        call("call_a", %{"kind" => "read", "title" => "Read", "status" => "in_progress"}),
        FakeAgy.reply(@session, "step-1", ", two")
      ]

      {_state, said} = hear(running(), steps)

      assert [
               reply("step-1", "delta", "One"),
               reply("step-1", "final", "One"),
               reply("step-1", "final", "One, two")
             ] == Enum.filter(items(events(said)), &(&1["kind"] == "reply"))
    end

    # A list has no ID of its own to name the turn by.
    test "hold a checklist until something names the turn" do
      entries = [
        %{"content" => "Dig", "priority" => "high", "status" => "completed"},
        %{"content" => "Sow", "priority" => "low", "status" => "in_progress"}
      ]

      plan = FakeAgy.update(@session, "plan", %{"entries" => entries})
      {state, []} = hear(running(), plan)
      {_state, said} = hear(state, FakeAgy.reply(@session, "step-1", "So"))
      assert ["started", "item", "item"] = said |> events() |> types()

      assert [%{"kind" => "checklist", "steps" => steps}, %{"kind" => "reply"}] =
               said |> events() |> items()

      assert steps == [
               %{"text" => "Dig", "state" => "completed"},
               %{"text" => "Sow", "state" => "running"}
             ]

      # A turn that says nothing else still shows it.
      {_state, said} = answered(state, 3, %{"stopReason" => "end_turn"})
      assert ["started", "item", "result"] = said |> events() |> types()
    end

    test "are not said again where an update changed nothing they show" do
      pending = %{"kind" => "execute", "title" => "water", "status" => "pending"}
      {state, said} = hear(running(), call("call_a", pending))
      assert [%{"status" => "running"}] = said |> events() |> items()
      {_state, said} = hear(state, call("call_a", %{"status" => "in_progress"}))
      assert said == []
    end

    test "are of a session's own words, so one that cannot be read ends the turn" do
      for {kind, fields} <- [
            {"tool_call", %{"title" => "No ID"}},
            {"tool_call_update", %{"toolCallId" => 7}},
            {"plan", %{"entries" => "all"}},
            {"agent_message_chunk", %{"content" => "bare words"}},
            {"agent_message_chunk", %{"content" => %{"type" => "text"}}}
          ] do
        {state, said} = hear(spoken(), FakeAgy.update(@session, kind, fields))
        assert [%{"type" => "error", "code" => @unreadable}] = events(said)
        assert {^state, []} = hear(state, FakeAgy.reply(@session, "step-1", "More"))
      end

      {_state, said} = hear(spoken(), FakeAgy.notifies("session/update", %{"update" => %{}}))
      assert [%{"type" => "error", "code" => @unreadable}] = events(said)
    end

    # A program that gives its messages no ID says one after another as one text.
    test "take pieces with no ID for one message until something else comes" do
      bare = fn text ->
        content = %{"type" => "text", "text" => text}
        FakeAgy.update(@session, "agent_message_chunk", %{"content" => content})
      end

      steps = [bare.("One"), bare.(" two"), call("call_a", %{"title" => "Look"}), bare.("Three")]
      {state, said} = hear(running(), steps)
      {_state, last} = answered(state, 3, %{"stopReason" => "end_turn"})
      events = events(said ++ last)
      replies = for %{"kind" => "reply", "phase" => "final"} = item <- events, do: item
      assert Enum.map(replies, & &1["text"]) == ["One two", "Three"]
      refute Enum.any?(replies, &is_map_key(&1, "item_id"))
      assert %{"type" => "started", "native_turn" => name} = hd(events)
      assert byte_size(name) in 1..256
    end

    test "show nothing more of a call that ended" do
      ended = FakeAgy.command("call_a", "water", FakeAgy.printed("completed", "wet"))
      {state, _said} = hear(running(), FakeAgy.update(@session, "tool_call", ended))
      late = FakeAgy.command("call_a", "water", %{"status" => "in_progress"})
      assert {_state, []} = hear(state, FakeAgy.update(@session, "tool_call_update", late))
    end

    # What a program never ends would be kept for as long as its turn runs.
    test "give up the oldest of more calls than can be open" do
      calls = for n <- 1..65, do: call("call_#{n}", %{"title" => "Look", "status" => "pending"})
      {_state, said} = hear(running(), calls)
      ended = for %{"phase" => "final"} = item <- events(said), do: item
      assert [%{"item_id" => "call_1"} = oldest] = ended
      refute is_map_key(oldest, "status")
    end

    test "show a gap for a line too long to read" do
      assert {:ok, _state, [{:event, gap}]} = Acp.oversized(running())
      assert %{"kind" => "gap", "reason" => "item_too_large"} = gap
      assert {:ok, _state, []} = Acp.oversized(bound())
    end
  end

  describe "the commands and skills the program lists" do
    @shelf [
      %{"name" => "prune", "description" => "Cut back what has flowered"},
      %{"name" => "beds:sow", "description" => ""}
    ]

    # It says them once it answered for the session, most often with the message on its way, and
    # again after each choice. They are of the folder, so a turn that is being stopped tells them.
    test "go to the engine whenever it says them, from the opening of its session on" do
      {state, said} = hear(bound(), FakeAgy.commands(@session, @shelf))
      assert events(said) == [listed(@shelf)]
      assert {:ok, state, [{:write, %{"id" => 3}}]} = Acp.control(state, @go)
      {state, said} = hear(state, FakeAgy.commands(@session, tl(@shelf)))
      assert events(said) == [listed(tl(@shelf))]
      assert {:ok, state, [_cancel]} = Acp.control(state, %{"type" => "interrupt"})
      {state, said} = hear(state, FakeAgy.commands(@session, []))
      assert events(said) == [listed([])]
      # None of them is the first thing it says of the turn.
      {_state, said} = answered(state, 3, %{"stopReason" => "cancelled"})
      assert [%{"type" => "started"}, %{"outcome" => "interrupted"}] = events(said)
    end

    # A session read back says them too. Nobody there asks for them.
    test "are its own session's, and go nowhere from a connection that only reads" do
      assert {_state, []} = hear(running(), FakeAgy.commands(@other, @shelf))
      {opening, _said} = greeted()
      assert {_state, []} = hear(opening, FakeAgy.commands(@session, @shelf))
      {_state, said} = hear(opening, FakeAgy.commands(nil, @shelf))
      assert [%{"type" => "error", "code" => @unreadable}] = events(said)
      {state, _said, _late} = reading(@replay)
      assert {_state, []} = hear(state, FakeAgy.commands(@session, @shelf))
    end

    test "have a name and a line each, and no more is passed on of one" do
      [prune, _sow] = @shelf
      more = Map.merge(prune, %{"input" => %{"hint" => "[bed]"}, "_meta" => %{"bed" => 1}})
      odd = [%{"name" => "dig"}, %{"description" => "Dig"}, %{prune | "name" => 7}, "dig", nil]
      {_state, said} = hear(running(), FakeAgy.commands(@session, odd ++ [more]))
      assert events(said) == [listed([prune])]
    end

    test "end the turn where they are in no form of the protocol" do
      for state <- [bound(), spoken()], odd <- [nil, "prune", %{"prune" => %{}}] do
        {_state, said} = hear(state, FakeAgy.commands(@session, odd))
        assert [%{"type" => "error", "code" => @unreadable}] = events(said)
      end
    end
  end

  describe "what the program says that nobody here knows" do
    test "lets the turn run on, and its end names it" do
      steps = [
        FakeAgy.update(@session, "weather_update", %{"sky" => "grey"}),
        FakeAgy.update(@session, "weather_update", %{"sky" => "blue"}),
        FakeAgy.notifies("_garden/gate", %{}),
        FakeAgy.reply(@session, "step-1", "Done"),
        FakeAgy.used(@session, 1300)
      ]

      {state, _said} = hear(running(), steps)
      {_state, said} = answered(state, 3, %{"stopReason" => "end_turn"})

      assert List.last(events(said)) == %{
               "type" => "result",
               "outcome" => "completed",
               "unread" => ["weather_update", "_garden/gate"]
             }
    end

    test "is refused at once where it waits for an answer" do
      for method <- ["fs/read_text_file", "terminal/create", "_garden/gate"] do
        {state, said} = hear(running(), FakeAgy.request(9, method, %{"sessionId" => @session}))
        assert [%{"id" => 9, "error" => %{"code" => -32_601}}] = writes(said)
        assert events(said) == []
        assert {_state, [_ | _]} = hear(state, FakeAgy.reply(@session, "step-1", "On"))
      end
    end

    # A line that is no JSON never reaches a driver. The word for it is every harness's.
    test "ends the turn where it is no message at all" do
      launch = launch(%{"driver" => "Elixir.FermixCoding.Acp"})
      {:ok, stream} = Stream.new(launch)
      {:ok, stream, [_greeting]} = Stream.control(stream, Jason.encode!(@open))
      line = "Loading the garden"
      assert Stream.output(stream, line <> "\n") == {:error, {:unreadable, line}}

      for message <- [%{"jsonrpc" => "2.0"}, %{"id" => 3}, %{"method" => 7}] do
        {_state, said} = hear(spoken(), {:say, message})
        assert [%{"type" => "error", "code" => @unreadable}] = events(said)
      end
    end

    test "ends the turn where it answers what nobody asked" do
      {_state, said} = answered(spoken(), 44, %{"stopReason" => "end_turn"})
      assert [%{"type" => "error", "code" => @unreadable}] = events(said)

      {_state, said} = erred(spoken(), nil, -32_700, "Cannot read that")
      assert [%{"code" => "native_error", "vendor_message" => "Cannot read that"}] = events(said)
    end
  end

  describe "the end of a turn" do
    test "is what the program says of it" do
      for {reason, outcome} <- [{"end_turn", "completed"}, {"cancelled", "interrupted"}] do
        {_state, said} = answered(spoken(), 3, %{"stopReason" => reason})
        assert events(said) == [%{"type" => "result", "outcome" => outcome}]
      end

      for reason <- ~w(max_tokens max_turn_requests refusal) do
        {_state, said} = answered(spoken(), 3, %{"stopReason" => reason})

        assert events(said) ==
                 [%{"type" => "error", "code" => "native_error", "vendor_message" => reason}]
      end

      for result <- [%{"stopReason" => "bored"}, %{}] do
        {_state, said} = answered(spoken(), 3, result)
        assert [%{"type" => "error", "code" => @unreadable}] = events(said)
      end
    end

    # What the program says of a turn from its message on, and the event that ends it.
    defp ends(steps, reason \\ "end_turn") do
      {state, _said} = hear(running(), steps)
      {_state, said} = answered(state, 3, %{"stopReason" => reason})
      said |> events() |> List.last()
    end

    @plain %{"type" => "result", "outcome" => "completed"}
    @unmetered Map.put(@plain, "unmetered", true)
    @closed "The garden is closed for today."

    test "says so where its last words used no model, by the program's own count" do
      used = &FakeAgy.used(@session, &1)
      says = &FakeAgy.reply(@session, &1, @closed)
      dug = call("call_a", %{"title" => "Dig", "status" => "completed"})

      for {name, steps} <- [
            {"a new session, counted before the words", [used.(0), says.("step-1")]},
            {"a session it had, in which it counts nothing", [says.("step-7")]},
            {"a count of nothing that comes late", [says.("step-1"), used.(0)]},
            {"a turn stopped between two calls of a model",
             [FakeAgy.reply(@session, "step-1", "I dig."), used.(700), dug, says.("step-4")]},
            {"a count that is none", [says.("step-1"), used.("many"), used.(nil)]}
          ],
          do: assert({name, ends(steps)} == {name, @unmetered})
    end

    test "says nothing of it where a model said the last of its words, or nobody did" do
      used = &FakeAgy.used(@session, &1)
      says = &FakeAgy.reply(@session, &1, &2)
      dug = call("call_a", %{"title" => "Dig", "status" => "completed"})
      thinks = FakeAgy.thought(@session, "step-1", "Which bed?")
      quoted = "The sign says: \"Individual quota reached. Resets in 3h.\""

      for {name, steps} <- [
            {"a good turn", [used.(0), says.("step-1", "Dug."), used.(900)]},
            {"words counted before the last of them came",
             [says.("step-1", "Dug"), used.(900), says.("step-1", " and wet.")]},
            {"words that go on after a call",
             [says.("step-1", "Dug"), used.(900), dug, says.("step-1", " and wet.")]},
            {"no words after its last call", [says.("step-1", "I dig."), used.(700), dug]},
            {"no words at all", [dug]},
            {"thoughts alone", [thinks]},
            {"the owner's words alone", [FakeAgy.asked(@session, "Dig the bed")]},
            {"a message with nothing in it", [says.("step-1", "")]},
            {"one with nothing in it after its words",
             [says.("step-1", "Dug."), used.(900), says.("step-2", "")]},
            {"words that quote a plan used up", [says.("step-1", quoted), used.(900)]}
          ],
          do: assert({name, ends(steps)} == {name, @plain})
    end

    test "says nothing of it where the turn was stopped, or ended short" do
      said = [FakeAgy.reply(@session, "step-1", @closed)]
      assert ends(said, "cancelled") == %{"type" => "result", "outcome" => "interrupted"}

      for reason <- ~w(max_tokens max_turn_requests refusal),
          do: assert(%{"type" => "error", "vendor_message" => ^reason} = ends(said, reason))
    end

    # The engine shows the message a turn ran for once the turn says that it started.
    test "says that the turn started where nothing else had" do
      {_state, said} = erred(running(), 3, -32_603, "Out of credit")
      assert [%{"type" => "started"}, %{"type" => "error"} = ended] = events(said)
      assert ended["vendor_message"] == "Out of credit"

      assert {:ok, _state, [{:event, %{"type" => "started"}}]} = Acp.exited(running())
      assert {:ok, _state, []} = Acp.exited(spoken())
      assert {:ok, _state, []} = Acp.exited(bound())
    end

    test "leaves no reply and no call half said" do
      steps = [
        call("call_a", %{"kind" => "execute", "title" => "water", "status" => "in_progress"}),
        FakeAgy.reply(@session, "step-2", "Half")
      ]

      {state, _said} = hear(running(), steps)
      {state, said} = erred(state, 3, -32_603, "Lost the line")

      assert [
               %{"item_id" => "call_a", "phase" => "final"} = call,
               %{"item_id" => "step-2", "phase" => "final"},
               %{"type" => "error", "vendor_message" => "Lost the line"}
             ] = events(said)

      refute is_map_key(call, "status")
      assert {^state, []} = hear(state, FakeAgy.reply(@session, "step-3", "More"))
    end
  end

  describe "the owner's controls" do
    test "are refused where the turn takes none, and the turn runs on" do
      steer = %{"type" => "steer", "ref" => "r1", "text" => "Also the roses"}
      assert {:ok, _state, [{:event, %{"type" => "rejected"}}]} = Acp.control(running(), steer)

      stop = %{"type" => "interrupt"}
      assert {:ok, _state, [{:event, %{"type" => "rejected"}}]} = Acp.control(bound(), stop)

      assert {:ok, state, [{:write, %{"method" => "session/cancel"}}]} =
               Acp.control(running(), stop)

      assert {:ok, ^state, []} = Acp.control(state, stop)

      late = %{"type" => "answer", "ref" => "gone", "choice" => "x", "answers" => %{}}
      assert {:ok, _state, [{:event, %{"type" => "rejected"}}]} = Acp.control(running(), late)
    end

    # The worker reads a picture before the driver has it (`FermixCoding.Stream`).
    test "take no message whose pictures or files are in no form of theirs" do
      unread = %{"path" => "/tmp/a.png", "media_type" => "image/png", "bytes" => 3}

      for odd <- [
            %{"images" => [unread]},
            %{"images" => [%{"media_type" => "image/png", "data" => 3}]},
            %{"images" => "a.png"},
            %{"files" => "/copies/t1/notes.txt"},
            %{"files" => [%{"path" => "/copies/t1/notes.txt"}]}
          ],
          do: assert(Acp.control(bound(), Map.merge(@go, odd)) == {:error, :invalid_control})
    end
  end

  describe "a request of the program" do
    defp card(steps) do
      {state, said} = hear(running(), steps)
      assert %{"type" => "decision"} = card = said |> events() |> List.last()
      {state, card}
    end

    test "for an edit shows every line of it" do
      diffs = [
        %{
          "type" => "diff",
          "path" => "/garden/beds.txt",
          "oldText" => "sage\nmint\n",
          "newText" => "sage\ndill\n"
        },
        %{"type" => "diff", "path" => "/garden/new.txt", "oldText" => nil, "newText" => "thyme\n"}
      ]

      edit = %{
        "kind" => "edit",
        "title" => "Edit two files",
        "status" => "pending",
        "content" => diffs,
        "rawInput" => %{"TargetFile" => "/garden/beds.txt", "Why" => "No mint"}
      }

      {_state, card} = card(FakeAgy.asks(@session, 5, Map.put(edit, "toolCallId", "call_e")))
      assert {card["kind"], card["title"]} == {"edit", "Change 2 files"}

      assert card["detail"] == """
             Edit beds.txt
             @@ -1,2 +1,2 @@
              sage
             -mint
             +dill

             Create new.txt
             @@ -0,0 +1,1 @@
             +thyme

             Edit two files
             Why: No mint\
             """
    end

    test "for any other call shows its name, its title and what it was given" do
      call = %{
        "toolCallId" => "call_f",
        "kind" => "fetch",
        "name" => "read_page",
        "title" => "Fetch the frost dates",
        "status" => "pending",
        "rawInput" => %{"Url" => "https://frost.example/dates", "Depth" => 2}
      }

      {_state, card} = card(FakeAgy.asks(@session, 5, call))
      assert {card["kind"], card["title"]} == {"tool", "Use read_page"}

      assert card["detail"] ==
               "Fetch the frost dates\n\nDepth: 2\nUrl: https://frost.example/dates"
    end

    # The protocol says that such an answer is remembered, and not for how long or for what.
    test "offers the program's own answers, without one that is remembered" do
      options = [
        %{"optionId" => "a", "name" => "Go", "kind" => "allow_once"},
        %{"optionId" => "b", "name" => "Always", "kind" => "allow_always"},
        %{"optionId" => "c", "name" => "Never", "kind" => "reject_always"},
        %{"optionId" => "d", "name" => "No", "kind" => "reject_once"}
      ]

      call = FakeAgy.command("call_a", "water")
      {state, card} = card(FakeAgy.asks(@session, 5, call, options))
      assert choices(card) == [{"allow_once", "Go"}, {"deny", "No"}]

      assert {:ok, _state, actions} = Acp.control(state, answer(card, "deny"))

      assert [%{"id" => 5, "result" => %{"outcome" => outcome}}] = writes(actions)
      assert outcome == %{"outcome" => "selected", "optionId" => "d"}

      {_state, said} = hear(running(), FakeAgy.asks(@session, 5, call, [Enum.at(options, 1)]))

      assert %{"type" => "error", "code" => "unsupported_decision"} =
               said |> events() |> List.last()
    end

    # The protocol leaves it to the program what a no does to the turn, and the program's own
    # word for it does not say.
    test "says that a denial ends the turn where the launch says that it does" do
      call = FakeAgy.command("call_a", "water")
      ending = running(%{"denied" => "ends_turn"})

      for {state, no} <- [{running(), {"deny", "Deny"}}, {ending, {"cancel", "Deny and stop"}}] do
        {state, said} = hear(state, FakeAgy.asks(@session, 5, call))
        card = said |> events() |> List.last()
        assert choices(card) == [{"allow_once", "Allow"}, no]
        assert {:ok, _state, actions} = Acp.control(state, answer(card, elem(no, 0)))
        assert [%{"id" => 5, "result" => %{"outcome" => outcome}}] = writes(actions)
        assert outcome == %{"outcome" => "selected", "optionId" => "deny"}
      end
    end

    test "that says nothing of its call can only be denied" do
      {_state, card} = card(FakeAgy.asks(@session, 5, %{"toolCallId" => "call_a"}))
      assert {card["kind"], card["title"]} == {"tool", "Use a tool"}
      assert card["detail"] == "The harness did not say more of it."
      assert choices(card) == [{"deny", "Deny"}]
    end

    test "names its call as the turn does, however long its ID is" do
      call = FakeAgy.command(String.duplicate("c", 400), "water")
      {_state, said} = hear(running(), FakeAgy.asks(@session, 5, call))
      assert [_started, %{"item_id" => shown}, %{"item_id" => asked}] = events(said)
      assert shown == asked
      assert byte_size(shown) <= 120
    end

    @notes "/copies/t1/notes.txt"
    @rows "/copies/t1/rows.csv"

    # A turn whose message names these two files after its words.
    defp handed(files \\ [@notes, @rows]) do
      assert {:ok, state, [{:write, _prompt}]} =
               Acp.control(bound(), Map.put(@go, "files", files))

      state
    end

    # The owner handed it over with the message, so a question about it is one they have answered.
    test "to read a file of its own message is allowed at once, and shows as any read does" do
      pending = %{"status" => "pending"}

      for locations <- [[@notes], [@rows], [@rows, @notes]] do
        call = FakeAgy.reads("call_r", @notes, %{"locations" => located(locations)})
        said = [FakeAgy.update(@session, "tool_call", call)]
        said = said ++ [FakeAgy.update(@session, "tool_call_update", Map.merge(call, pending))]
        asks = FakeAgy.asks(@session, "ask-1", Map.merge(call, pending))

        {_state, unasked} = hear(handed(), said)
        {state, asked} = hear(handed(), said ++ [asks])
        assert events(asked) == events(unasked)
        assert [%{"type" => "started"}, %{"kind" => "tool", "category" => "read"}] = events(asked)
        assert [%{"id" => "ask-1", "result" => %{"outcome" => outcome}}] = writes(asked)
        assert outcome == %{"outcome" => "selected", "optionId" => "allow"}

        # It is answered, so there is nothing of it to take back or to cancel.
        {:ok, _state, stopped} = Acp.control(state, %{"type" => "interrupt"})
        assert [%{"method" => "session/cancel"}] = writes(stopped)
      end
    end

    test "to read anything else is the owner's to answer, and so is all but a read" do
      options = [
        %{"optionId" => "always", "name" => "Always", "kind" => "allow_always"},
        %{"optionId" => "no", "name" => "No", "kind" => "reject_once"}
      ]

      for {files, more, options} <- [
            {[@notes], %{"locations" => located(["/garden/.env"])}, nil},
            {[@notes], %{"locations" => located([@notes, "/garden/.env"])}, nil},
            {[@notes], %{"locations" => located([@rows])}, nil},
            {[@notes], %{"locations" => located(["/copies/t1/../t1/notes.txt"])}, nil},
            {[@notes], %{"locations" => located(["/copies/t1"])}, nil},
            {[@notes], %{"locations" => []}, nil},
            {[@notes], %{"locations" => nil}, nil},
            {[@notes], %{"locations" => [@notes]}, nil},
            {[@notes], %{"locations" => [%{"path" => @notes}, %{"line" => 2}]}, nil},
            {[@notes], %{"kind" => "edit"}, nil},
            {[@notes], %{"kind" => "other"}, nil},
            {[@notes], %{"kind" => nil}, nil},
            {[@notes], %{}, options},
            {[], %{}, nil}
          ] do
        call = FakeAgy.reads("call_r", @notes, Map.put(more, "status", "pending"))
        {_state, said} = hear(handed(files), FakeAgy.asks(@session, "ask-1", call, options))
        assert %{"type" => "decision"} = said |> events() |> List.last(), inspect(more)
        assert writes(said) == [], inspect(more)
      end
    end

    defp located(paths), do: for(path <- paths, do: %{"path" => path})

    test "that it takes back is taken off the screen" do
      {state, card} = card(FakeAgy.asks(@session, 5, FakeAgy.command("call_a", "water")))
      {state, said} = hear(state, FakeAgy.notifies("$/cancel_request", %{"requestId" => 5}))
      assert events(said) == [%{"type" => "resolved", "ref" => card["ref"]}]
      assert [%{"id" => 5, "error" => %{"code" => -32_800}}] = writes(said)

      assert {:ok, _state, [{:event, %{"type" => "rejected", "control" => "answer"}}]} =
               Acp.control(state, answer(card, "deny"))
    end

    test "gets no card once the turn is asked to stop, or before one runs" do
      ask = FakeAgy.asks(@session, 5, FakeAgy.command("call_a", "water"))
      form = FakeAgy.form(@session, 6, "Which bed?", %{"properties" => %{}})
      {:ok, stopping, _cancel} = Acp.control(running(), %{"type" => "interrupt"})

      for state <- [stopping, bound()] do
        assert {_state, [{:write, %{"id" => 5, "result" => result}}]} = hear(state, ask)
        assert result == %{"outcome" => %{"outcome" => "cancelled"}}
        assert {_state, [{:write, %{"id" => 6, "result" => result}}]} = hear(state, form)
        assert result == %{"action" => "cancel"}
      end
    end

    test "takes no answer once its turn has ended" do
      {state, card} = card(FakeAgy.asks(@session, 5, FakeAgy.command("call_a", "water")))
      {state, _said} = answered(state, 3, %{"stopReason" => "end_turn"})

      assert {:ok, _state, [{:event, %{"type" => "rejected", "control" => "answer"}}]} =
               Acp.control(state, answer(card, "allow_once"))
    end

    test "that cannot be read ends the turn" do
      for params <- [
            %{"sessionId" => @session, "toolCall" => %{"title" => "No ID"}, "options" => []},
            %{"sessionId" => @session, "options" => []}
          ] do
        {_state, said} =
          hear(spoken(), FakeAgy.request(5, "session/request_permission", params))

        assert [%{"type" => "error", "code" => @unreadable}] = events(said)
      end
    end
  end

  # The one form the real program was seen to ask is `FakeAgy.questionnaire/4`: a text field
  # with answers to choose from and one to write in. Every other kind of field here is built
  # from the protocol, and nothing says that the program asks one.
  describe "a form" do
    @fields %{
      "properties" => %{
        "bed" => %{"type" => "string", "title" => "Bed", "description" => "Where to sow"},
        "rows" => %{"type" => "integer", "minimum" => 1, "maximum" => 9},
        "space" => %{"type" => "number"},
        "covered" => %{"type" => "boolean", "title" => "Under glass"},
        "herb" => %{
          "type" => "string",
          "oneOf" => [
            %{"const" => "sage", "title" => "Sage"},
            %{"const" => "dill", "title" => "Dill"}
          ]
        },
        "days" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ["Mon", "Tue"]}}
      },
      "required" => ["bed", "rows"]
    }

    defp asked(schema) do
      {state, said} = hear(running(), FakeAgy.form(@session, "f1", "What shall I sow?", schema))
      {state, said |> events() |> List.last()}
    end

    test "is a card with a field for each of its own, and says which may stay empty" do
      {_state, card} = asked(@fields)
      assert {card["kind"], card["item_id"]} == {"question", nil}

      assert {card["title"], card["detail"]} ==
               {"The harness has a question", "What shall I sow?"}

      assert choices(card) == [{"submit", "Answer"}, {"deny", "Decline"}]
      fields = Map.new(card["fields"], &{&1["id"], &1})

      assert Map.new(fields, fn {id, field} -> {id, field["required"]} end) == %{
               "bed" => true,
               "rows" => true,
               "space" => false,
               "covered" => false,
               "herb" => false,
               "days" => false
             }

      # A text that is no number is refused before the card is used up.
      assert for({id, %{"takes" => takes}} <- fields, do: {id, takes}) |> Enum.sort() ==
               [{"rows", "whole_number"}, {"space", "number"}]

      assert fields["bed"]["label"] == "Bed: Where to sow"
      assert fields["rows"]["label"] == "rows (whole number, between 1 and 9)"
      assert fields["space"]["label"] == "space (number)"
      assert fields["bed"]["free_text"] and fields["rows"]["free_text"]

      assert fields["covered"]["options"] ==
               [%{"label" => "Yes", "value" => "true"}, %{"label" => "No", "value" => "false"}]

      assert fields["herb"]["options"] ==
               [%{"label" => "Sage", "value" => "sage"}, %{"label" => "Dill", "value" => "dill"}]

      assert fields["days"]["multiple"]
      refute fields["days"]["free_text"]
    end

    test "is answered in the types it asked for, without what was left empty" do
      {state, card} = asked(@fields)

      given = %{
        "bed" => "north",
        "rows" => "3",
        "space" => "1.5",
        "covered" => "false",
        "herb" => "dill",
        "days" => ["Mon", "Tue"]
      }

      assert {:ok, _state, [{:write, all}, {:event, resolved}]} =
               Acp.control(state, answer(card, "submit", given))

      assert resolved == %{"type" => "resolved", "ref" => card["ref"]}

      assert {all["id"], all["result"]} ==
               {"f1",
                %{
                  "action" => "accept",
                  "content" => %{
                    "bed" => "north",
                    "rows" => 3,
                    "space" => 1.5,
                    "covered" => false,
                    "herb" => "dill",
                    "days" => ["Mon", "Tue"]
                  }
                }}

      few = %{"bed" => "north", "rows" => "3", "space" => ""}
      assert {:ok, _state, actions} = Acp.control(state, answer(card, "submit", few))
      assert [%{"result" => %{"content" => content}}] = writes(actions)
      assert content == %{"bed" => "north", "rows" => 3}

      for bad <- [%{"bed" => "north"}, %{few | "rows" => "three"}, Map.put(few, "extra", "x")],
          do: assert(Acp.control(state, answer(card, "submit", bad)) == {:error, :invalid_choice})

      assert {:ok, _state, actions} = Acp.control(state, answer(card, "deny"))
      assert [%{"id" => "f1", "result" => %{"action" => "decline"}}] = writes(actions)
    end

    # The program asks a question as two fields: its answers, and a text of the same name with
    # `_other` after it for another answer. To the owner that is one question.
    test "has one field for a question and the room it has for another answer" do
      herbs = [%{"const" => "1", "title" => "Sage"}, %{"const" => "2", "title" => "Dill"}]
      herb = %{"type" => "string", "title" => "Which herb?", "oneOf" => herbs}
      room = %{"type" => "string", "title" => "Other", "description" => "Another answer"}

      properties = %{
        "herb" => herb,
        "herb_other" => room,
        # A text is no question with answers to choose from, so what follows it is its own.
        "bed" => %{"type" => "string", "title" => "Bed"},
        "bed_other" => room,
        # Nor is room for another answer anything but a plain text.
        "day" => %{herb | "title" => "Which day?"},
        "day_other" => %{"type" => "integer"}
      }

      {state, card} = asked(%{"properties" => properties})
      shown = for field <- card["fields"], do: {field["id"], field["label"], field["free_text"]}

      assert shown == [
               {"bed", "Bed", true},
               {"bed_other", "Other: Another answer", true},
               {"day", "Which day?", false},
               {"day_other", "day_other (whole number)", true},
               {"herb", "Which herb?", true}
             ]

      content = fn answers ->
        assert {:ok, _state, actions} = Acp.control(state, answer(card, "submit", answers))

        assert [%{"id" => "f1", "result" => %{"action" => "accept", "content" => content}}] =
                 writes(actions)

        content
      end

      assert content.(%{"herb" => "2"}) == %{"herb" => "2"}
      assert content.(%{"herb" => "Mint"}) == %{"herb_other" => "Mint"}
      assert content.(%{"herb" => "", "bed" => "north"}) == %{"bed" => "north"}

      assert content.(%{"herb" => "Mint", "day" => "1"}) == %{
               "herb_other" => "Mint",
               "day" => "1"
             }

      refused = answer(card, "submit", %{"herb_other" => "Mint"})
      assert Acp.control(state, refused) == {:error, :invalid_choice}

      # Where the program needs both answered, they stay two fields.
      both = %{
        "properties" => Map.take(properties, ~w(herb herb_other)),
        "required" => ["herb_other"]
      }

      {_state, card} = asked(both)
      assert Enum.map(card["fields"], & &1["id"]) == ~w(herb herb_other)
    end

    test "that a stop finds open is cancelled" do
      {state, card} = asked(@fields)
      assert {:ok, _state, actions} = Acp.control(state, %{"type" => "interrupt"})
      assert [%{"method" => "session/cancel"}, answered] = writes(actions)
      assert {answered["id"], answered["result"]} == {"f1", %{"action" => "cancel"}}
      assert events(actions) == [%{"type" => "resolved", "ref" => card["ref"]}]
    end

    test "Code cannot show ends the turn, and one that opens a page is refused" do
      many = Map.new(1..13, &{"field#{&1}", %{"type" => "string"}})

      for schema <- [
            %{"properties" => many},
            %{"properties" => %{"plot" => %{"type" => "object"}}},
            %{"properties" => %{"bed" => "north"}},
            %{@fields | "required" => "bed"}
          ] do
        {_state, event} = asked(schema)
        assert %{"type" => "error", "code" => "unsupported_decision"} = event
      end

      page = %{
        "mode" => "url",
        "sessionId" => @session,
        "message" => "Open this",
        "url" => "https://frost.example",
        "elicitationId" => "e1"
      }

      {_state, said} = hear(running(), FakeAgy.request("f2", "elicitation/create", page))
      assert [{:write, %{"id" => "f2", "error" => %{"code" => -32_602}}}] = said
    end
  end

  describe "the list" do
    test "goes on where the program ended a page, on the same connection" do
      {state, [{:write, %{"method" => "session/list", "params" => first}}], _late} =
        reading(%{"type" => "list"})

      assert first == %{}

      {state, said} = answered(state, 2, %{"sessions" => [], "nextCursor" => "p2"})
      assert [%{"type" => "listed", "rows" => [], "next" => "p2"}] = events(said)

      assert {:ok, _state, [{:write, more}, {:after, _ms, _late}]} =
               Acp.control(state, %{"type" => "list", "cursor" => "p2"})

      assert {more["id"], more["params"]} == {3, %{"cursor" => "p2"}}
    end

    test "says how many rows it could not read, and shows the others" do
      {state, _said, _late} = reading(%{"type" => "list"})
      bare = %{"sessionId" => @session, "cwd" => "/garden", "title" => nil}
      rows = [bare, %{"cwd" => "/shed"}, "a row", %{bare | "sessionId" => ""}]
      {_state, said} = answered(state, 2, %{"sessions" => rows})
      assert [%{"rows" => [row], "unread_rows" => 3}] = events(said)
      assert row == %{"id" => @session, "cwd" => "/garden", "title" => nil, "updated_at" => nil}

      {state, _said, _late} = reading(%{"type" => "list"})
      {_state, said} = answered(state, 2, %{"sessions" => "none"})
      assert [%{"type" => "error", "code" => @unreadable}] = events(said)
    end

    test "is not asked for where the program has none" do
      {_state, said, _late} = reading(%{"type" => "list"}, FakeAgy.greeting(["list"]))
      assert [{:event, %{"type" => "error", "code" => "incompatible"}}] = said
    end

    # The bound of a read is its own: no turn waits on it, and nobody stops it.
    test "that is not answered in a minute ends, and one that was answered does not" do
      {state, _said, late} = reading(%{"type" => "list"})
      assert {:ok, done, [{:event, ended}]} = Acp.control(state, late)
      assert %{"type" => "error", "code" => "timeout"} = ended
      assert {^done, []} = answered(done, 2, %{"sessions" => []})

      {state, _said, late} = reading(%{"type" => "list"})
      {state, _said} = answered(state, 2, %{"sessions" => []})
      assert {:ok, ^state, []} = Acp.control(state, late)
    end

    test "comes only on a connection that is not a turn's, and no turn on one that reads" do
      assert Acp.reads?()
      assert Acp.control(Acp.new(launch()), %{"type" => "list"}) == {:error, :invalid_control}

      reads = Acp.new(launch(%{"mode" => "account"}))
      assert Acp.control(reads, @open) == {:error, :invalid_control}
    end

    # A real one gave a session that it had loaded itself a time five minutes on.
    test "is not taken from a connection that loaded a session" do
      replay = %{"type" => "replay", "native_id" => @session, "cwd" => "/garden"}
      {state, _said, _late} = reading(replay)
      {state, _said} = answered(state, 2, %{})
      assert Acp.control(state, %{"type" => "list"}) == {:error, :invalid_control}
      assert {:ok, _state, _asked} = Acp.control(state, replay)
    end
  end

  describe "a session read back" do
    # The recorded order: the message with no ID, what was thought in one piece, each call
    # once and as it ended, and never the form or the approval.
    test "gives a form's call and a written file as their turns did, and names each turn" do
      ended = %{"status" => "completed"}

      {_state, first} =
        hear(running(), [
          FakeAgy.thought(@session, "step-1", "Which "),
          FakeAgy.thought(@session, "step-1", "bed?"),
          FakeAgy.update(@session, "tool_call", FakeAgy.questions("call_q", @questions)),
          FakeAgy.questionnaire(@session, "1", "call_q", @questions) | asked_and_done(@session)
        ])

      {_state, second} = hear(running(), asks_to_write(@session) ++ written(@session))

      {state, _ask, _late} = reading(@replay)

      {_state, said} =
        hear(state, [
          FakeAgy.asked(@session, "Plan the herb bed"),
          FakeAgy.thought(@session, "step-1", "Which bed?"),
          FakeAgy.update(@session, "tool_call", FakeAgy.questions("call_q", @questions, ended)),
          FakeAgy.reply(@session, "step-3", "South first."),
          FakeAgy.asked(@session, "Write it down"),
          FakeAgy.update(@session, "tool_call", ended |> Map.merge(wrote()) |> file()),
          FakeAgy.reply(@session, "step-7", "Done."),
          {:say, %{"jsonrpc" => "2.0", "id" => 2, "result" => FakeAgy.opened(@session)}}
        ])

      records = for %{"type" => "record", "record" => record} <- events(said), do: record
      records = Enum.sort_by(records, & &1["at"])

      # A thought is a record with none of its words, for the ID it has.
      assert Enum.map(records, & &1["id"]) ==
               ~w(message-0 step-1 call_q step-3 message-4 call_w step-7)

      assert Enum.at(records, 1) == %{"type" => "thought", "id" => "step-1", "at" => 1}

      read =
        for record <- records,
            item <- Acp.items(record, :desktop, %{dir: "/project"}),
            item.kind != "user",
            do: worded(item)

      final = fn said ->
        for %{"phase" => "final"} = item <- items(events(said)), do: Map.delete(item, "phase")
      end

      # The last reply of a turn is final as the turn ends, which these two never did.
      reply = fn id, text -> %{"kind" => "reply", "item_id" => id, "text" => text} end

      assert read ==
               final.(first) ++
                 [reply.("step-3", "South first.")] ++
                 final.(second) ++ [reply.("step-7", "Done.")]

      # Each turn has the name of the first record after the owner's message.
      names = for said <- [first, second], %{"native_turn" => name} <- events(said), do: name
      assert names == [Enum.at(records, 1)["id"], Enum.at(records, 5)["id"]]
    end

    test "names each message without an ID by its place, and keeps a gap" do
      {state, [{:write, %{"method" => "session/load"}}], _late} = reading(@replay)

      {state, said} =
        hear(state, [FakeAgy.asked(@session, "Hello"), FakeAgy.reply(@session, "step-1", "Hi")])

      assert [%{"record" => %{"id" => "message-0", "text" => "Hello"}}] = events(said)

      {:ok, state, [{:event, %{"record" => gap}}]} = Acp.oversized(state)
      assert [%{kind: "gap", item_id: "gap-2"}] = Acp.items(gap, :desktop, %{})

      {state, _said} = hear(state, FakeAgy.asked(@session, "More"))
      {state, said} = answered(state, 2, FakeAgy.opened(@session))

      assert [%{"record" => %{"id" => "message-3"}}, %{"type" => "replayed", "count" => 4}] =
               events(said)

      # The next one starts from nothing.
      {:ok, state, _asked} = Acp.control(state, @replay)
      {state, _said} = hear(state, FakeAgy.asked(@session, "Hello"))
      {_state, said} = answered(state, 3, %{})
      assert [%{"record" => %{"id" => "message-0"}}, %{"count" => 1}] = events(said)
    end

    # It says each of the owner's messages in one piece with no ID, also one that nothing
    # answered, such as one that was stopped. A command's words come in a piece of their own.
    test "takes the owner's text with no ID for whole, and a command's words for the command's" do
      texts = fn pieces ->
        {state, _ask, _late} = reading(@replay)
        {state, said} = hear(state, for(text <- pieces, do: FakeAgy.asked(@session, text)))
        {_state, last} = answered(state, 2, %{})
        for %{"record" => %{"text" => text}} <- events(said ++ last), do: text
      end

      assert texts.(["Water the mint", "Is it done?"]) == ["Water the mint", "Is it done?"]
      assert texts.(["/plan", " Water the mint"]) == ["/plan Water the mint"]
      assert texts.(["/plan", " Water", "Is it done?"]) == ["/plan Water", "Is it done?"]
      assert texts.(["/sow", "/plan", " Dig"]) == ["/sow", "/plan Dig"]
      # Only what stands alone is a command, and only words after a space are its own.
      assert texts.(["/plan beds", " and paths"]) == ["/plan beds", " and paths"]
      assert texts.(["/plan", "Water"]) == ["/plan", "Water"]
      assert texts.(["Water", " it"]) == ["Water", " it"]

      # A picture is its message's, and so is text where the pieces say which message they are of.
      picture = %{"type" => "image", "mimeType" => "image/png", "data" => "aW52ZW50ZWQ="}
      picture = FakeAgy.update(@session, "user_message_chunk", %{"content" => picture})
      named = %{"content" => %{"type" => "text", "text" => " it"}, "messageId" => "ask-1"}
      first = %{named | "content" => %{"type" => "text", "text" => "Water"}}

      pieces =
        for piece <- [first, named], do: FakeAgy.update(@session, "user_message_chunk", piece)

      {state, _ask, _late} = reading(@replay)
      {state, said} = hear(state, pieces ++ [FakeAgy.asked(@session, "Dig"), picture])
      {_state, last} = answered(state, 2, %{})
      read = for %{"record" => record} <- events(said ++ last), do: record
      records = Enum.map(read, &Map.take(&1, ~w(text pictures)))

      assert records == [
               %{"text" => "Water it", "pictures" => 0},
               %{"text" => "Dig", "pictures" => 1}
             ]
    end

    # The program keeps a message that was sent in its Plan mode as its command for a plan and
    # the words. Its own screen shows the words alone, as the owner wrote them.
    test "shows a message of the program's Plan mode as the words that the owner wrote" do
      shown = fn pieces ->
        {state, _ask, _late} = reading(@replay)
        {state, said} = hear(state, for(text <- pieces, do: FakeAgy.asked(@session, text)))
        {_state, last} = answered(state, 2, %{})

        for %{"record" => record} <- events(said ++ last),
            item <- Acp.items(record, :desktop, %{}),
            do: {item.kind, item.text}
      end

      assert shown.(["/plan", " Water the mint"]) == [{"user", "Water the mint"}]
      assert shown.(["/plan"]) == [{"user", "/plan"}]
      assert shown.(["/planner Water"]) == [{"user", "/planner Water"}]
      assert shown.(["/sow", " the mint"]) == [{"user", "/sow the mint"}]
    end

    # The file of a plan is outside the session's folder. Read back, it is the plan as it was live.
    test "shows the plan that the program wrote as a file, and no step of it" do
      path = "/Users/someone/.program/brain/#{@session}/implementation_plan.md"
      plan = "## Goal\nSow the north bed.\n"
      done = Map.merge(%{"status" => "completed"}, FakeAgy.wrote(path, plan))

      call =
        FakeAgy.update(@session, "tool_call", FakeAgy.notes("call_p", path, plan, true, done))

      {state, _ask, _late} = reading(@replay)
      {state, said} = hear(state, [FakeAgy.asked(@session, "Plan the bed"), call])
      {_state, last} = answered(state, 2, %{})

      assert [_asked, %{"id" => "call_p"} = record] =
               for(%{"record" => r} <- events(said ++ last), do: r)

      refute is_map_key(record, "input")

      for audience <- [:desktop, :phone],
          do:
            assert(
              Acp.items(record, audience, %{}) == [%{kind: "plan", text: plan, item_id: "call_p"}]
            )

      assert Acp.step(record, "/garden") == nil
    end

    test "has one record of a thought that goes on" do
      hm = %{"content" => %{"type" => "text", "text" => "Hm"}}
      unnamed = FakeAgy.update(@session, "agent_thought_chunk", hm)
      named = FakeAgy.thought(@session, "step-1", "Hm")
      ended = call("call_a", %{"status" => "completed"})

      {state, _ask, _late} = reading(@replay)

      {_state, said} =
        hear(state, [
          named,
          ended,
          named,
          unnamed,
          unnamed,
          ended,
          call("b", %{"status" => "completed"}),
          unnamed
        ])

      assert for(%{"record" => record} <- events(said), do: {record["type"], record["id"]}) == [
               {"thought", "step-1"},
               {"call", "call_a"},
               {"thought", nil},
               {"call", "b"},
               {"thought", nil}
             ]
    end

    test "shows that the owner sent a picture" do
      picture = %{"type" => "image", "mimeType" => "image/png", "data" => "aW52ZW50ZWQ="}

      steps = [
        FakeAgy.asked(@session, "Which herb is this?"),
        FakeAgy.update(@session, "user_message_chunk", %{"content" => picture})
      ]

      {state, _said, _late} = reading(@replay)
      {state, []} = hear(state, steps)
      {_state, said} = answered(state, 2, %{})
      assert [%{"record" => record}, _replayed] = events(said)
      refute Jason.encode!(record) =~ "aW52ZW50ZWQ="

      assert Acp.items(record, :desktop, %{}) == [
               %{
                 kind: "user",
                 text: "Which herb is this?",
                 attachments: [%{kind: "picture"}],
                 item_id: "message-0"
               }
             ]
    end

    test "says in order what ended out of it" do
      steps = [
        call("call_a", %{"kind" => "execute", "title" => "slow"}),
        call("call_b", %{"kind" => "execute", "title" => "quick", "status" => "completed"})
      ]

      {state, _said, _late} = reading(@replay)
      {state, said} = hear(state, steps)
      assert [%{"record" => %{"id" => "call_b", "at" => 1}}] = events(said)
      {_state, said} = answered(state, 2, %{})
      assert [%{"record" => %{"id" => "call_a", "at" => 0} = slow}, _replayed] = events(said)
      assert [%{item_id: "call_a"} = item] = Acp.items(slow, :desktop, %{})
      refute is_map_key(item, :status)
    end

    test "names what it holds that nobody here knows, and asks the owner nothing" do
      {state, _said, _late} = reading(@replay)
      {state, []} = hear(state, FakeAgy.update(@session, "weather_update", %{}))
      ask = FakeAgy.asks(@session, 5, FakeAgy.command("call_a", "water"))
      assert {_state, [{:write, %{"id" => 5}}]} = hear(state, ask)
      {_state, said} = answered(state, 2, %{})

      assert [%{"type" => "replayed", "count" => 0, "unread" => ["weather_update"]}] =
               events(said)
    end
  end
end
