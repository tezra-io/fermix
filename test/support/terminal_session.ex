defmodule FermixTestSupport.TerminalSession do
  @moduledoc """
  A Claude Code session that its owner runs in a terminal, as the engine knows one:
  its record in a profile folder, and the store that lists it in an approved folder.
  Its lines and its requests have the shape of real ones, with invented values: the
  lines about calls are those of `fermix_coding`'s `claude_record_calls.jsonl`.
  """
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias FermixCoding.Claude.Approvals
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @id "7b0c2f1a-3d44-4e19-9a52-5c8e1f60d2b7"
  # The line that opened the turn, and the turn's ID: `prompt_id` in a request, `promptId`
  # in the lines of its prompt and of its results.
  @prompt "0e6d94b1-72ac-4f38-95d7-c18b3ea0f527"
  @turn "c2b7e4a9-5f13-4d60-9b8e-71a0d6c3f245"
  @apps Path.expand("../../apps", __DIR__)
  @fixture Path.join(@apps, "fermix_coding/test/fixtures/claude_record_calls.jsonl")
  @external_resource @fixture
  @lines @fixture |> File.stream!() |> Enum.map(&Jason.decode!/1)

  @called "toolu_01Call000000000000000001"
  @read "toolu_01ReadAllowedByHook00001"
  @server_read "toolu_01ServerReadByHook000001"
  @fetched "toolu_01WebFetchByHook00000001"
  @question "toolu_01QuestionByHook00000001"
  @plan "toolu_01PlanByHook000000000001"
  # Whose message each tool's call is shaped after, where it is not a command's.
  @calls %{
    "Read" => @read,
    "WebFetch" => @fetched,
    "AskUserQuestion" => @question,
    "ExitPlanMode" => @plan,
    "mcp__orchard__read_rows" => @server_read
  }
  @results %{
    allowed_in_terminal: "toolu_01AllowedInTerminal00001",
    allowed_by_hook: "toolu_01AllowedByHook000000000",
    read_by_hook: @read,
    server_read_by_hook: @server_read,
    allowed_by_rule: "toolu_01AllowedByRule000000000",
    denied_by_hook: "toolu_01DeniedByHook0000000000",
    question_by_hook: @question,
    question_in_terminal: "toolu_01QuestionInTerminal0001",
    question_denied: "toolu_01QuestionDenied00000001",
    plan_by_hook: @plan,
    plan_denied: "toolu_01PlanDenied000000000001",
    declined: "toolu_01DeclinedInTerminal0001",
    declined_before: "toolu_01DeclinedInOlderRecord1",
    stopped_before_run: "toolu_01StoppedBeforeRun000001",
    stopped_during_run: "toolu_01StoppedDuringRun000001",
    only_before_run: "toolu_01OnlyBeforeRun000000000"
  }

  @doc """
  The session, listed in a store of the test's own, or in the one `:store` names:
  `store`, `source`, `folder`, `profile`, `path` (its record, with one prompt),
  `native_id` and `task_id`. With `:scope`, an app's own (`Home.Service.open/2`), it is
  a session of that home.
  """
  @spec list!(keyword()) :: map()
  def list!(opts \\ []) when is_list(opts) do
    store = Keyword.get_lazy(opts, :store, &CodingStore.start!/0)
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    root = SafeRm.make_tmp_dir!("terminal-session")
    on_exit(fn -> SafeRm.rm_rf!(root) end)

    of = Map.take(Keyword.get(opts, :scope, %{home: "home1", owner: "owner"}), [:home, :owner])

    source =
      Map.merge(of, %{
        account_id: "account",
        vendor: "claude",
        generation: "binding1",
        executor_id: executor
      })

    {:ok, :active} = MachineStore.operation({:catalog, {:activate, source}}, server: store)
    ctx = %{store: store, source: source, profile: Path.join(root, "profile")}
    add!(ctx, @id, opts)
  end

  @doc "Another session of the same owner's in that store, by its ID."
  @spec add!(map(), String.t(), keyword()) :: map()
  def add!(ctx, id, opts \\ []) when is_map(ctx) and is_binary(id) and is_list(opts) do
    folder = Path.join(Path.dirname(ctx.profile), "orchard-" <> String.slice(id, -8, 8))
    record = Path.join([ctx.profile, "projects", "-orchard-" <> String.slice(id, -8, 8)])
    Enum.each([folder, record], &File.mkdir_p!/1)
    %{cwd: folder, folder_id: folder_id} = place(folder, id, opts[:scope])
    path = Path.join(record, id <> ".jsonl")
    ctx = Map.merge(ctx, %{native_id: id, folder: folder, path: path})
    File.write!(ctx.path, prompt(ctx, @prompt, "Count the pears in every row"))

    row = %{
      native_id: id,
      source_path: path,
      title: "Pear count",
      cwd: folder,
      root: folder,
      agent: "claude",
      source: "cli",
      model: "claude-haiku-5-5",
      holder: Keyword.get(opts, :holder, "external"),
      updated_at: 5,
      project_id: "checkout-" <> id,
      folder_id: folder_id,
      archived: false
    }

    {:ok, 1} = catalog(ctx, {:delta, ctx.source, [row]})
    ctx = Map.put(ctx, :listed, row)
    if Keyword.get(opts, :approved, true), do: approve!(ctx)
    {:ok, %{rows: rows}} = catalog(ctx, {:list, ctx.source, %{}})
    ctx = Map.put(ctx, :rows, rows)
    Map.put(ctx, :task_id, task_id(ctx))
  end

  # The folder's own where a home reaches the session, since each request checks it.
  defp place(folder, id, nil), do: %{cwd: folder, folder_id: "folder-" <> id}

  defp place(folder, _id, scope) do
    {:ok, place} = Folders.folder(folder, scope, scope.opts)
    place
  end

  defp task_id(ctx) do
    sql = "SELECT task_id FROM coding_threads WHERE native_id=?"
    {:ok, [[id]]} = read(ctx, sql, [ctx.native_id])
    id
  end

  @doc "A look of the list at the session's record, which has `more` than the last one had."
  @spec looked!(map(), map()) :: :ok
  def looked!(ctx, more) when is_map(more) do
    {:ok, _moved} = catalog(ctx, {:delta, ctx.source, [Map.merge(ctx.listed, more)]})
    :ok
  end

  @spec approve!(map()) :: map()
  def approve!(ctx) do
    {:ok, :approved} = catalog(ctx, {:grant, ctx.source, ctx.listed.folder_id, 1})
    ctx
  end

  @spec catalog(map(), tuple()) :: {:ok, term()} | {:error, term()}
  def catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)

  @doc "What the store's file says, read beside the store."
  @spec read(map(), String.t(), list()) :: {:ok, [list()]} | {:error, term()}
  def read(ctx, sql, args \\ []) do
    {:ok, conn} = Exqlite.Sqlite3.open(:sys.get_state(ctx.store).path)

    try do
      FermixCore.StoreSql.query_all(conn, sql, args)
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  @doc "Runs `sql` in the store's file, beside the store."
  @spec change!(map(), String.t()) :: :ok
  def change!(ctx, sql) do
    {:ok, conn} = Exqlite.Sqlite3.open(:sys.get_state(ctx.store).path)

    try do
      :ok = Exqlite.Sqlite3.execute(conn, sql)
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  @doc """
  That session, `list!/1`'s, as an app of the home of scope `s` reaches it: with a holder
  of the test's own for its requests (`holder`), which takes `opts`, and the scope that
  calls with it (`s`).
  """
  @spec reached!(map(), keyword()) :: map()
  def reached!(s, opts \\ []) when is_map(s) and is_list(opts) do
    ctx = list!(store: s.store, scope: s)
    given = [name: nil, store: s.store, registry: s.opts[:registry]]
    holder = start_supervised!({TerminalRequests, Keyword.merge(given, opts)})
    called = [terminal_requests: holder, vendor_opts: [claude_config_dir: ctx.profile]]
    Map.merge(ctx, %{holder: holder, s: %{s | opts: Keyword.merge(s.opts, called)}})
  end

  @doc """
  Has the holder hold a request of that session for the calling process, `name` for a call
  of `tool` with `input`, and gives the ID of its card. The session's record is in the turn
  of its one prompt, or in that of the prompt `ctx` has as `:prompt`. What Claude Code
  suggests with the request is what `ctx` has as `:suggested`.
  """
  @spec ask!(map(), String.t(), String.t(), map()) :: String.t()
  def ask!(ctx, name, tool \\ "Bash", input) when is_binary(name) and is_map(input) do
    on = [store: ctx.store, enabled?: fn -> true end]
    {:ok, session} = TerminalRequests.session("claude", ctx.native_id, on)
    place = %{dir: ctx.folder, home: "/home"}
    {:ok, event, _} = Approvals.terminal_card(tool, input, ctx[:suggested], place)

    {:ok, id} =
      TerminalRequests.hold(ctx.holder, %{
        request_id: "request-" <> name,
        session: session,
        tool: tool,
        input: input,
        native_turn: Map.get(ctx, :prompt, @prompt),
        event: event,
        since: System.monotonic_time(:millisecond)
      })

    id
  end

  @doc "What Claude Code hands the hook of a request to approve `tool` with `input`."
  @spec request(map(), String.t(), map()) :: map()
  def request(ctx, tool, input) when is_binary(tool) and is_map(input) do
    %{
      "session_id" => ctx.native_id,
      "transcript_path" => ctx.path,
      "cwd" => ctx.folder,
      "scratchpad_dir" => Path.join(ctx.folder, "scratchpad"),
      "prompt_id" => @turn,
      "permission_mode" => "default",
      "effort" => %{"level" => "medium"},
      "model" => "claude-haiku-5-5",
      "context_window" => %{"context_window_size" => 1_000_000},
      "hook_event_name" => "PermissionRequest",
      "tool_name" => tool,
      "tool_input" => input
    }
    |> Map.merge(server(tool))
    |> Map.merge(suggestions(tool))
  end

  # Claude Code suggests nothing with a question or with a plan, not even an empty list.
  defp suggestions(tool) when tool in ["AskUserQuestion", "ExitPlanMode"], do: %{}
  defp suggestions(tool), do: %{"permission_suggestions" => [suggested(tool)]}

  # Only a request for a connected server's tool names the server beside the tool.
  defp server("mcp__" <> named) do
    [server, _tool] = String.split(named, "__", parts: 2)
    %{"mcp_server" => %{"name" => server, "source" => "dynamic"}}
  end

  defp server(_tool), do: %{}

  defp suggested("Read") do
    rule = %{"toolName" => "Read", "ruleContent" => "//invented/barn/**"}
    %{"type" => "addRules", "rules" => [rule], "behavior" => "allow", "destination" => "session"}
  end

  defp suggested("WebFetch"),
    do: always(%{"toolName" => "WebFetch", "ruleContent" => "domain:pears.example"})

  defp suggested("mcp__" <> _ = tool), do: always(%{"toolName" => tool})

  defp suggested(_tool),
    do: %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}

  defp always(rule) do
    where = %{"behavior" => "allow", "destination" => "localSettings"}
    Map.merge(%{"type" => "addRules", "rules" => [rule]}, where)
  end

  @doc """
  The same as one of the session's helpers asks it: the session and the record it names
  are the main one's, while its own calls are in a record beside that one.
  """
  @spec helper_request(map(), String.t(), map()) :: map()
  def helper_request(ctx, tool, input) do
    Map.merge(request(ctx, tool, input), %{
      "agent_id" => "a5c0e7a2193d44b68",
      "agent_type" => "general-purpose",
      "permission_suggestions" => [always(%{"toolName" => tool, "ruleContent" => "wc:*"})]
    })
  end

  @doc "Adds lines to the end of the session's record, as Claude Code does."
  @spec write!(map(), [String.t()] | String.t()) :: :ok
  def write!(ctx, lines), do: File.write!(ctx.path, lines, [:append, :raw])

  @doc """
  The line of a prompt, which opens the turn of `request/3` as one typed in a terminal
  does, but for what `said` has in place of that.
  """
  @spec prompt(map(), String.t(), String.t(), map()) :: String.t()
  def prompt(ctx, uuid, words, said \\ %{}) do
    typed = %{
      "type" => "user",
      "uuid" => uuid,
      "promptId" => @turn,
      "turnPromptId" => @turn,
      "promptSource" => "typed",
      "entrypoint" => "cli",
      "cwd" => ctx.folder,
      "message" => %{"role" => "user", "content" => words}
    }

    line(ctx, Map.merge(typed, said))
  end

  @spec prompt_id() :: String.t()
  def prompt_id, do: @prompt

  @doc "The line of the message that makes call `id`."
  @spec call(map(), String.t(), String.t(), map()) :: String.t()
  def call(ctx, id, tool, input) when is_map_key(@calls, tool) do
    row = %{seen("assistant", @calls[tool]) | "wireToolInputs" => %{id => input}}
    called(ctx, row, id, tool, input)
  end

  def call(ctx, id, tool, input), do: called(ctx, seen("assistant", @called), id, tool, input)

  defp called(ctx, row, id, tool, input) do
    block = %{"type" => "tool_use", "id" => id, "name" => tool, "input" => input}
    line(ctx, put_in(row, ["message", "content"], [block]))
  end

  @doc "The line that says call `id` began to run, which names its tool and input too."
  @spec started(map(), String.t(), String.t(), map()) :: String.t()
  def started(ctx, id, tool, input) do
    began = %{"toolUseId" => id, "name" => tool, "input" => input}
    line(ctx, Map.merge(seen("call-started", @called), began))
  end

  @doc "The line that comes before the result of a call that the person said No to."
  @spec declined(map(), String.t(), String.t(), map()) :: String.t()
  def declined(ctx, id, tool, input) do
    row = Enum.find(@lines, &(&1["type"] == "declined-call"))
    line(ctx, update_in(row["call"], &%{&1 | "id" => id, "name" => tool, "input" => input}))
  end

  @doc """
  The line of the result of call `id` in a terminal, by what came of it, with `marks` in
  place of its own.
  """
  @spec result(map(), atom(), String.t(), map()) :: String.t()
  def result(ctx, how, id, marks \\ %{}) do
    row = Map.put(seen("user", Map.fetch!(@results, how)), "entrypoint", "cli")
    row = Map.merge(row, marks)
    blocks = for block <- row["message"]["content"], do: %{block | "tool_use_id" => id}
    line(ctx, put_in(row, ["message", "content"], blocks))
  end

  defp line(ctx, row) do
    row = if row["cwd"], do: %{row | "cwd" => ctx.folder}, else: row
    Jason.encode!(Map.put(row, "sessionId", ctx.native_id)) <> "\n"
  end

  defp seen(type, id), do: Enum.find(@lines, &(&1["type"] == type and about?(&1, id)))

  defp about?(%{"toolUseId" => id}, id), do: true

  defp about?(%{"message" => %{"content" => blocks}}, id) when is_list(blocks),
    do: Enum.any?(blocks, &(&1["id"] == id or &1["tool_use_id"] == id))

  defp about?(_row, _id), do: false
end
