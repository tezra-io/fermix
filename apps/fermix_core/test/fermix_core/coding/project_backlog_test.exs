defmodule FermixCore.Coding.ProjectBacklogTest do
  # A project's list: what a session's agent may do with it through its tool,
  # what the owner does from the project's page and with their list tools, and
  # that each item says which session it came from.
  use ExUnit.Case, async: true

  alias FermixCore.Checklists.Registry, as: Checklists
  alias FermixCore.Coding.Executor.SessionTools
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Kept.Access
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.TelemetryCapture
  import FermixTestSupport.CodingDriver, only: [request: 3]

  setup do
    c = CodeProjects.start!(["Checkout", "Cellar"])
    registry = :"backlog_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    test = self()

    opts =
      Keyword.merge(c.opts,
        registry: registry,
        notifier: fn change ->
          send(test, {:lists_changed, change})
          :ok
        end
      )

    c = %{c | opts: opts, s: %{c.s | opts: opts}}
    task = CodeProjects.recap(c, 1, "The pears are counted.", title: "Count the pears")
    Map.merge(c, %{task: task, turn: "turn_#{System.unique_integer([:positive])}"})
  end

  defp caller(c, more) do
    Map.merge(%{scope: c.s, task_id: c.task, turn_id: c.turn, agent: "codex", over: false}, more)
  end

  defp tool(c, arguments, more \\ %{}),
    do: SessionTools.call(caller(c, more), "project_backlog", arguments)

  defp said!(c, arguments, more \\ %{}) do
    assert {text, false} = tool(c, arguments, more)
    text
  end

  defp page(c) do
    assert {:ok, page} = CodeProjects.call(c, "status")
    page
  end

  defp list(c, id) do
    assert {:ok, list} = Checklists.device_list(id, false, :independent, repo: c.s.repo)
    list
  end

  defp edit(c, list, op, id \\ nil) do
    params = %{
      "client_msg_id" => "m#{System.unique_integer([:positive])}",
      "list_id" => list,
      "op" => op
    }

    params = if id, do: put_in(params["op"]["row_id"], id), else: params
    Checklists.device_edit(params, :independent, repo: c.s.repo)
  end

  test "the first item makes the project's list, and says which session it came from", c do
    assert said!(c, %{"action" => "read"}) =~ "has no list yet"
    assert page(c)["list"] == nil

    said = said!(c, %{"action" => "add", "text" => "Weigh the pears", "note" => "In grams."})
    assert said == ~s(Added [1] "Weigh the pears" on the list "Checkout".)

    assert %{"list_id" => id, "title" => "Checkout", "open" => 1, "done" => 0} = page(c)["list"]
    assert_received {:lists_changed, %{lists: [%{id: ^id}]}}
    assert %{list: %{folder: "Projects"}, rows: [row]} = list(c, id)
    assert row.text == "Weigh the pears" and row.note == "In grams."
    # An agent can repeat what it read, so its words stand as outside text.
    assert row.stamped and row.made_via == "session"

    assert row.made_by == %{
             executor_id: c.s.executor_id,
             task_id: c.task,
             title: "Count the pears",
             agent: "codex"
           }

    assert row.done_by == nil
  end

  test "an agent ticks what is done, and the owner's own hand always wins", c do
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    said!(c, %{"action" => "add", "text" => "Name the crates"})
    id = page(c)["list"]["list_id"]

    assert said!(c, %{"action" => "tick", "number" => 1, "state" => "finished"}) =~
             ~s(Ticked [1] "Weigh the pears")

    assert said!(c, %{"action" => "tick", "number" => 1, "state" => "finished"}) ==
             "[1] was ticked already."

    assert %{rows: [%{done: true, done_by: by} = first, second]} = list(c, id)
    assert by.task_id == c.task and second.done_by == nil

    read = said!(c, %{"action" => "read"})
    assert read =~ "1 open, 1 done"
    assert read =~ ~s([1] (added after outside content\) "Weigh the pears")

    # The owner unticks it: nobody ticked it any more. Their own tick has no session.
    assert {:ok, _} = edit(c, id, %{"op" => "uncheck"}, first.id)
    assert %{rows: [%{done: false, done_by: nil, made_by: %{}}, _]} = list(c, id)
    assert {:ok, _} = edit(c, id, %{"op" => "check"}, first.id)
    assert %{rows: [%{done: true, done_by: nil}, _]} = list(c, id)
    assert %{"open" => 1, "done" => 1} = page(c)["list"]
  end

  # An agent that did its own part of an item often calls the item done.
  test "a tick says whether all of the item is done, and one with work left stays open", c do
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    left = %{"action" => "tick", "number" => 1, "state" => "work_left"}
    assert said!(c, left) =~ "stays open"
    assert %{"open" => 1, "done" => 0} = page(c)["list"]
    assert said!(c, %{left | "state" => "finished"}) =~ "Ticked [1]"
  end

  test "an open item is not added twice, however it is written", c do
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    said = said!(c, %{"action" => "add", "text" => " weigh the PEARS "})
    assert said == "That is on the list already, as [1]."
    said!(c, %{"action" => "tick", "number" => 1, "state" => "finished"})
    # Done once, it can come up again.
    assert said!(c, %{"action" => "add", "text" => "Weigh the pears"}) =~ "Added [2]"
  end

  test "the tool takes nothing away and reaches no other project's list", c do
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})

    for action <- ~w(remove untick uncheck rename edit) do
      assert {text, true} = tool(c, %{"action" => action, "number" => 1})
      assert text =~ "Nothing was done"
    end

    other = CodeProjects.project(c, "Cellar")
    task = CodeProjects.recap(other, 7, "The jars are full.", title: "Fill the jars")
    assert said!(c, %{"action" => "read"}, %{task_id: task}) =~ ~s("Cellar" has no list yet)

    assert {text, true} =
             tool(c, %{"action" => "tick", "number" => 1, "state" => "finished"}, %{task_id: task})

    assert text =~ "no list yet"
    # What it is told cannot name another project either.
    assert {_, true} =
             tool(
               c,
               %{"action" => "tick", "number" => 1, "state" => "finished", "project" => "x"},
               %{task_id: task}
             )

    assert page(c)["list"]["open"] == 1
  end

  test "words a list does not take are refused with what to change", c do
    for {arguments, words} <- [
          {%{"action" => "add"}, "`text`"},
          {%{"action" => "add", "text" => "two\nlines"}, "one line"},
          {%{"action" => "add", "text" => String.duplicate("a", 281)}, "280"},
          {%{"action" => "add", "text" => 4}, "are text"},
          {%{"action" => "tick", "state" => "finished"}, "`number`"},
          {%{"action" => "tick", "number" => "1", "state" => "finished"}, "whole number"},
          {%{"action" => "tick", "number" => 1}, "`state`"},
          {%{"action" => "tick", "number" => 1, "state" => "done"}, "`state`"},
          {%{}, "`action`"},
          {[], "`action`"}
        ] do
      assert {text, true} = tool(c, arguments)
      assert text =~ words, "#{inspect(arguments)}: #{text}"
    end

    assert page(c)["list"] == nil
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    assert {text, true} = tool(c, %{"action" => "tick", "number" => 9, "state" => "finished"})
    assert text =~ "no row [9]"
  end

  test "a turn that is over changes nothing, and a project switched off is left alone", c do
    assert {over, true} = tool(c, %{"action" => "add", "text" => "Weigh"}, %{over: true})
    assert over =~ "stopping or over"

    off = %{"on" => false, "expected_rev" => page(c)["revision"]}
    assert {:ok, _} = CodeProjects.call(c, "recaps", off)
    assert {text, true} = tool(c, %{"action" => "add", "text" => "Weigh the pears"})
    assert text =~ "switched this off"
    assert page(c)["list"] == nil
  end

  test "a list the owner removed is none, and the next item makes another", c do
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    id = page(c)["list"]["list_id"]
    assert {:ok, _} = edit(c, id, %{"op" => "remove_list"})
    assert page(c)["list"] == nil
    assert said!(c, %{"action" => "read"}) =~ "has no list yet"

    said!(c, %{"action" => "add", "text" => "Name the crates"})
    assert %{"list_id" => next, "title" => "Checkout", "open" => 1} = page(c)["list"]
    assert next != id
  end

  test "a name another list has gets a name of its own, and one waiting in Projects is taken",
       c do
    create = %{"op" => "create", "title" => "checkout"}
    mine = %{"client_msg_id" => "own", "op" => create}
    assert {:ok, _} = Checklists.device_edit(mine, :independent, repo: c.s.repo)
    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    assert page(c)["list"]["title"] == "Checkout backlog"

    other = CodeProjects.project(c, "Cellar")
    task = CodeProjects.recap(other, 7, "The jars are full.")
    named = %{"op" => "create", "title" => "Cellar", "folder" => "Projects"}
    ready = %{"client_msg_id" => "ready", "op" => named}
    assert {:ok, %{list_id: id}} = Checklists.device_edit(ready, :independent, repo: c.s.repo)
    said!(c, %{"action" => "add", "text" => "Seal the jars"}, %{task_id: task})
    assert %{"list_id" => ^id, "open" => 1} = page(other)["list"]
  end

  test "the owner adds from the page, and points the project at a list they have", c do
    rev = page(c)["revision"]
    add = %{"text" => "Weigh the pears", "expected_rev" => rev}
    assert {:ok, done} = CodeProjects.call(c, "item", add)
    assert %{"revision" => ^rev, "list_id" => id, "row_id" => row} = done
    assert %{rows: [%{id: ^row, made_by: nil, made_via: "phone", stamped: false}]} = list(c, id)

    assert {:error, {:stale_revision, ^rev}} =
             CodeProjects.call(c, "item", %{add | "expected_rev" => rev + 1})

    assert {:error, :invalid_field} =
             CodeProjects.call(c, "item", %{add | "text" => "two\nlines"})

    create = %{"client_msg_id" => "own", "op" => %{"op" => "create", "title" => "Harvest"}}
    assert {:ok, %{list_id: own}} = Checklists.device_edit(create, :independent, repo: c.s.repo)
    point = %{"list_id" => own, "expected_rev" => rev}
    assert {:ok, %{"revision" => next}} = CodeProjects.call(c, "list", point)
    assert page(c)["list"]["title"] == "Harvest"
    assert said!(c, %{"action" => "add", "text" => "Name the crates"}) =~ ~s("Harvest")

    # Away from it, the list stays the owner's.
    none = %{"list_id" => nil, "expected_rev" => next}
    assert {:ok, %{"revision" => last}} = CodeProjects.call(c, "list", none)
    assert page(c)["list"] == nil
    assert %{rows: [_]} = list(c, own)

    assert {:error, :unknown_list} =
             CodeProjects.call(c, "list", %{"list_id" => "ck_0000000000", "expected_rev" => last})
  end

  test "the same press of a button sent twice adds once", c do
    fields = %{
      "project_id" => c.project,
      "text" => "Weigh",
      "expected_rev" => page(c)["revision"]
    }

    once = request(c.s, "project_item", fields)
    assert {:ok, first} = Service.call(c.s, once)
    assert {:ok, again} = Service.call(c.s, once)
    assert again["project_id"] == first["project_id"]
    assert page(c)["list"]["open"] == 1
  end

  test "a question that comes twice is done once", c do
    ask = %{
      "id" => "ask-1",
      "op" => "add",
      "text" => "Weigh the pears",
      "note" => nil,
      "n" => nil,
      "project_id" => c.project,
      "session" => %{
        "task_id" => c.task,
        "turn_id" => c.turn,
        "title" => "Count",
        "agent" => "claude"
      }
    }

    alias FermixCore.Coding.Home.Backlog
    assert Backlog.valid?(ask)
    assert {"Added [1]" <> _, false} = Backlog.answer(c.s, ask)
    assert {"That was done already.", false} = Backlog.answer(c.s, ask)
    assert page(c)["list"]["open"] == 1

    for bad <- [
          Map.put(ask, "extra", 1),
          %{ask | "op" => "remove"},
          %{ask | "project_id" => nil},
          put_in(ask["session"]["agent"], "guest"),
          put_in(ask["session"]["title"], String.duplicate("a", 641)),
          %{ask | "n" => "1"},
          "ask"
        ],
        do: refute(Backlog.valid?(bad))
  end

  test "Fermix adds a project's first item with the owner's list tools", c do
    context =
      Map.merge(Access.device_context(), %{
        source_trust: :operator,
        effective_trust: :operator,
        chat_type: :private
      })

    add = %{"list" => "checkout", "ops" => [%{"op" => "add", "text" => "Weigh the pears"}]}
    {owner, agent} = {context.memory_owner_id, context.memory_agent_id}

    op = %{op: :add, text: "Weigh the pears", note: nil, section: nil, after: nil}
    edit = %{now: ~U[2026-12-24 09:00:00.000000Z], outside?: true, made_via: "chat"}
    changes = [%{list: add["list"], ops: [op]}]

    assert {:ok, %{summary: [%{title: "Checkout", open: 1}]}} =
             Repo.checklists_call({:edit, owner, agent, changes, edit}, server: c.s.repo)

    assert %{"title" => "Checkout", "open" => 1} = page(c)["list"]

    # A name that is no project's is still nobody's list, and an add that
    # fails leaves none behind.
    unknown = [%{list: "Orchard", ops: [op]}]

    assert {:error, {:op_failed, 1, "Orchard", 1, {:no_list, "Orchard", _}}} =
             Repo.checklists_call({:edit, owner, agent, unknown, edit}, server: c.s.repo)

    failing = [%{list: "Cellar", ops: [%{op | section: "Later"}]}]

    assert {:error, {:op_failed, _, _, _, {:no_section, "Later", []}}} =
             Repo.checklists_call({:edit, owner, agent, failing, edit}, server: c.s.repo)

    assert page(CodeProjects.project(c, "Cellar"))["list"] == nil
  end

  # The list tool teaches `create` for a new list, so a first item comes with
  # one as often as without.
  test "a first item that comes with a create makes the same list, after outside content too",
       c do
    %{memory_owner_id: owner, memory_agent_id: agent} = Access.device_context()
    add = %{op: :add, text: "Weigh the pears", note: nil, section: nil, after: nil}
    edit = %{now: ~U[2026-12-24 09:00:00.000000Z], outside?: true, made_via: "chat"}

    call = fn list, ops, edit ->
      changes = [%{list: list, ops: ops}]
      Repo.checklists_call({:edit, owner, agent, changes, edit}, server: c.s.repo)
    end

    create = %{op: :create, folder: "projects"}

    assert {:ok, %{summary: [%{title: "Checkout", open: 1}]}} =
             call.("checkout", [create, add], edit)

    assert %{"title" => "Checkout", "open" => 1, "list_id" => id} = page(c)["list"]
    assert %{list: %{folder: "Projects"}, rows: [%{stamped: true}]} = list(c, id)

    # Any other new list still waits, and so does the project's own elsewhere.
    for {name, op} <- [{"Orchard", create}, {"Cellar", %{create | folder: "Home"}}] do
      assert {:error, {:op_failed, 1, ^name, 1, :outside_content}} = call.(name, [op, add], edit)
    end

    # The list it has already is not made again.
    assert {:error, {:op_failed, 1, "Checkout", 1, {:title_taken, "Checkout"}}} =
             call.("Checkout", [create, add], %{edit | outside?: false})

    failing = [create, add, %{add | section: "Later"}]

    assert {:error, {:op_failed, 1, "Cellar", 3, {:no_section, "Later", []}}} =
             call.("Cellar", failing, edit)

    assert page(CodeProjects.project(c, "Cellar"))["list"] == nil
  end

  test "each use is one tool event of its turn, and one of the list", c do
    session = "harness_code_#{c.turn}"

    TelemetryCapture.attach(
      [[:fermix, :tool, :exec], [:fermix, :checklist, :edit], [:fermix, :checklist, :read]],
      session_id: session
    )

    said!(c, %{"action" => "add", "text" => "Weigh the pears"})
    said!(c, %{"action" => "read"})
    assert {_, true} = tool(c, %{"action" => "tick", "number" => 5, "state" => "finished"})

    assert_received {:telemetry, [:fermix, :checklist, :edit], %{ops: 1, lists: 1},
                     %{made_via: "session", outcome: :ok}}

    assert_received {:telemetry, [:fermix, :checklist, :read], %{lists: 1}, %{scope: :list}}

    assert_received {:telemetry, [:fermix, :checklist, :edit], %{lists: 0},
                     %{outcome: :refused, error_code: "no_row"} = refused}

    refute inspect(refused) =~ "pears"

    for success <- [true, true, false] do
      assert_received {:telemetry, [:fermix, :tool, :exec], _,
                       %{tool: "project_backlog", success: ^success}}
    end
  end

  test "a long list shows its open items while they fit, and the last ones done", c do
    text = &(String.duplicate("a", 200) <> " #{&1}")
    note = String.duplicate("b", 900)
    for n <- 1..30, do: said!(c, %{"action" => "add", "text" => text.(n), "note" => note})
    for n <- 1..12, do: said!(c, %{"action" => "tick", "number" => n, "state" => "finished"})

    read = said!(c, %{"action" => "read"})
    assert read =~ "18 open, 12 done"
    assert read =~ "Only the last 10 done are shown."
    assert byte_size(read) < 60_000

    assert {:ok, %{}} =
             MachineStore.operation({:catalog, {:names, c.s, [c.task]}}, server: c.store)
  end
end
