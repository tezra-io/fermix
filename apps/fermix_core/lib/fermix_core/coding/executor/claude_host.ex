defmodule FermixCore.Coding.Executor.ClaudeHost do
  @moduledoc """
  Ask Claude Code which account model choices and native mode apply on
  the executor and what is left of the owner's plan, name a session in Claude
  Code itself, ask a copy of one a side question, and ask which files of one it
  would give back. None of them sends a
  user message. What it starts on a
  session, a turn's launch too, runs that session as it last ran, with telemetry
  off where the owner had it off (`ClaudeFlags`).
  """
  require Logger

  alias FermixCoding.Claude
  alias FermixCoding.Driver
  alias FermixCore.Coding.Executor.ClaudeFlags
  alias FermixCore.Coding.Executor.ClaudePermissions
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.Probe
  alias FermixCore.Coding.Executor.SessionNote
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Identity

  @argv ~w(-p --verbose --input-format stream-json --output-format stream-json --include-partial-messages
           --permission-prompt-tool stdio --permission-prompts host)
  # Claude Code tells its stream of a message another Claude Code session sent
  # only when it repeats every message it reads, which `FermixCoding.Claude`
  # sorts. The probe and a rename read no turn, so neither asks for it.
  @repeats "--replay-user-messages"
  # How long each control request's reply may take.
  @reply_ms 10_000
  # The probe's whole session: initialize and get_settings at their reply
  # wait, then the close, whose cancel reaches the worker within
  # WorkerManager's 5 s call bound.
  @probe_ms 2 * @reply_ms + 5_000
  # A rename's whole session: initialize and rename_session at their reply
  # wait, then the close.
  @rename_ms 2 * @reply_ms + 5_000
  # The whole question of what is left of the plan: initialize and get_usage at
  # their reply wait, then the close.
  @usage_ms 2 * @reply_ms + 5_000
  # The whole look at the files that would go back: initialize and rewind_files at
  # their reply wait, then the close.
  @files_ms 2 * @reply_ms + 5_000

  # Claude Code keeps what a file was before it changed it, and gives files back, only in a
  # process that is told so as it starts.
  @file_history %{"CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING" => "1"}

  # Claude Code waits for the commands it left running only while its process
  # stays, and Fermix ends that with the turn.
  @turn_end """
  When your turn ends, every command you left running in the background is ended with it, and its \
  result is lost. Wait for a command whose result you need before you end your turn, however long \
  it takes.\
  """

  # A live process's own file is a few hundred bytes.
  @file_bytes 65_536

  # What Claude Code's own screen says fast mode costs. Its list of models says nothing of it.
  @fast_note "Draws from usage credits, even if your plan has usage left."

  # The commands of its list that Code does not show. A control in Code does what the first
  # five do, and `clear` goes on in a session Code would not follow. The last two are for the
  # program itself.
  @not_shown ~w(model effort rename clear fast __remote-workflow workflow-launch-exec)

  @own_messages " Your own SendMessage still serves your helpers and the sessions open in a terminal."

  @spec probe(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def probe(task, exe, opts) when is_map(task) and is_binary(exe) and is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)
    argv = @argv ++ ["--no-session-persistence"]

    with {:ok, spec} <- Native.setup("claude", exe, argv, opts),
         inspect = %{
           spec
           | cwd: task.cwd,
             mode: "account",
             max_output_bytes: 8_388_608,
             timeout_ms: @probe_ms
         },
         {:ok, stream} <- opened(WorkerManager.start(inspect, worker)) do
      mon = Process.monitor(stream.host)

      try do
        metadata(%{stream: stream, monitor: mon, rest: ""})
      after
        Native.close(stream, mon)
      end
    end
  end

  # A probe that could not start names its step for the log (`Provider`).
  defp opened({:error, reason}), do: {:error, {"open", reason}}
  defp opened(started), do: started

  @doc """
  Name Claude Code's own session `title`, as its `/rename` does, so its
  `/resume` list shows the name: a CLI resumes the session, takes
  initialize, then rename_session, and is closed before it hears anything
  else. Claude Code writes the name into the session's transcript. A
  session another app works in is refused before the CLI starts; one that
  app has open at its prompt is not, since a name is no message there. A
  failed step comes back named for the caller's log.
  """
  @spec rename(map(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def rename(%{native_id: id, cwd: cwd} = task, exe, title, opts)
      when is_binary(id) and is_binary(cwd) and is_binary(exe) and is_binary(title) and
             is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)

    with :ok <- unworked(task, exe, opts),
         {:ok, spec} <- Native.setup("claude", exe, @argv ++ ["--resume", id], kept(task, opts)),
         session = %{
           spec
           | cwd: cwd,
             mode: "account",
             max_output_bytes: 8_388_608,
             timeout_ms: @rename_ms
         },
         {:ok, stream} <- opened(WorkerManager.start(session, worker)) do
      mon = Process.monitor(stream.host)

      try do
        named(%{stream: stream, monitor: mon, rest: ""}, title)
      after
        Native.close(stream, mon)
      end
    end
  end

  # A copy of a session, asked and dropped: its own settings let nothing of the
  # owner's act for it.
  @copy ~w(-p --verbose --input-format stream-json --output-format stream-json
           --permission-prompt-tool stdio --permission-prompts host --permission-mode manual
           --fork-session --no-session-persistence --strict-mcp-config)
  @copied %{crossSessionInbound: "refuse", disableAllHooks: true}
  # A Claude Code too old to only look at the files would give them back. It knows no mode of
  # this name, and ends before it is asked.
  @looks ~w(--permission-mode manual)
  # A process that only answers about the plan or a session: it writes no session and runs
  # nothing of the owner's.
  @asked_alone ~w(--no-session-persistence --strict-mcp-config --settings) ++
                 [Jason.encode!(@copied)]

  @doc """
  What Claude Code says is left of the owner's plan, whole, for `ClaudeUsage` to read: its
  `get_usage`, the answer behind its own `/usage`. It sends no message, and what it starts for
  this keeps no session and runs none of the owner's hooks and servers. A failed step comes back
  named for the caller's log.
  """
  @spec usage(Path.t(), keyword()) :: {:ok, term()} | {:error, {String.t(), term()}}
  def usage(exe, opts) when is_binary(exe) and is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)

    with {:ok, spec} <- opened(Native.setup("claude", exe, @argv ++ @asked_alone, opts)),
         limits = %{max_output_bytes: 8_388_608, timeout_ms: @usage_ms},
         asking = Map.merge(spec, Map.put(limits, :mode, "account")),
         {:ok, stream} <- opened(WorkerManager.start(asking, worker)) do
      mon = Process.monitor(stream.host)

      try do
        plan_usage(%{stream: stream, monitor: mon, rest: ""})
      after
        Native.close(stream, mon)
      end
    end
  end

  @doc """
  The files of a session that Claude Code would give back as they were before the message
  `message`, and the lines that would add and take away. It says so in a process of its own beside
  any that has the session open, which writes nothing in the session, keeps none, and runs none
  of the owner's hooks and servers. `:unavailable` where it keeps none for that message: one from
  before the session's last compaction, or from a time when it was told to keep none. A failed
  step comes back named for the caller's log.
  """
  @spec rewind_files(map(), Path.t(), String.t(), keyword()) ::
          {:ok, %{changed: [Path.t()], insertions: integer(), deletions: integer()}}
          | {:error, :unavailable | {String.t(), term()}}
  def rewind_files(%{native_id: id, cwd: cwd} = session, exe, message, opts)
      when is_binary(id) and is_binary(cwd) and is_binary(exe) and is_binary(message) and
             is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)
    argv = @argv ++ @looks ++ ["--resume", id | @asked_alone]

    with {:ok, spec} <- opened(Native.setup("claude", exe, argv, kept(session, opts))),
         limits = %{max_output_bytes: 8_388_608, timeout_ms: @files_ms},
         looking = Map.merge(spec, Map.merge(limits, %{cwd: cwd, mode: "account"})),
         {:ok, stream} <- opened(WorkerManager.start(with_file_history(looking), worker)) do
      mon = Process.monitor(stream.host)

      try do
        files(%{stream: stream, monitor: mon, rest: ""}, message)
      after
        Native.close(stream, mon)
      end
    end
  end

  defp files(conn, message) do
    fields = %{user_message_id: message, dry_run: true}

    with {:ok, _, next} <- step("initialize", request(conn, "initialize")),
         {:ok, answer, _} <- step("rewind_files", request(next, "rewind_files", fields)),
         do: given_back(answer)
  end

  defp given_back(%{"canRewind" => true, "filesChanged" => paths} = answer) when is_list(paths) do
    counts = %{insertions: answer["insertions"], deletions: answer["deletions"]}

    if Enum.all?(paths, &(is_binary(&1) and &1 != "")) and
         Enum.all?(Map.values(counts), &(is_integer(&1) and &1 >= 0)),
       do: {:ok, Map.put(counts, :changed, paths)},
       else: {:error, {"rewind_files", :unexpected_answer}}
  end

  defp given_back(%{"canRewind" => false}), do: {:error, :unavailable}
  defp given_back(_other), do: {:error, {"rewind_files", :unexpected_answer}}

  defp with_file_history(%{env: env} = started),
    do: %{started | env: Map.merge(env, @file_history)}

  # Without what it makes of the owner's habits, which it would read their sessions for.
  defp plan_usage(conn) do
    with {:ok, _, next} <- step("initialize", request(conn, "initialize")),
         {:ok, answer, _} <-
           step("get_usage", request(next, "get_usage", %{skip_behaviors: true})),
         do: {:ok, answer}
  end

  @doc """
  What a session's agent answers `question`, with the whole session in view and
  on the session's own model: Claude Code's side question, the one behind its
  `/btw`, asked in a copy it neither saves nor shows.

  A side question can run no tool, whatever the owner's settings allow, and is
  not offered their advisor, a second model that the provider would run. It
  leaves the session's tools and instructions as they were, so the provider
  still holds what it was sent. When the model gave no answer, since it tried a
  tool or its provider refused it, Claude Code answers in words of its own and
  says so (`synthetic`): `{:recap_refused, words}`. One that knows no side
  question gives none (`:recap_unsupported`).

  The answer comes whole, with no sign of life before it, and may take
  `answer_ms`: one that has not come by then is `:recap_timeout`.
  """
  @spec aside(map(), Path.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def aside(%{native_id: id, cwd: cwd} = session, exe, question, opts)
      when is_binary(id) and is_binary(cwd) and is_binary(exe) and is_binary(question) and
             is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)
    wait = Keyword.fetch!(opts, :answer_ms)
    argv = @copy ++ ["--resume", id, "--settings", Jason.encode!(@copied)]

    with {:ok, spec} <- Native.setup("claude", exe, argv, kept(session, opts)),
         limits = %{max_output_bytes: 8_388_608, timeout_ms: wait + 3 * @reply_ms + 5_000},
         session = Map.merge(spec, Map.merge(limits, %{cwd: cwd, mode: "account"})),
         {:ok, stream} <- WorkerManager.start(session, worker) do
      mon = Process.monitor(stream.host)

      try do
        asked(%{stream: stream, monitor: mon, rest: ""}, question, wait)
      after
        Native.close(stream, mon)
      end
    end
  end

  defp asked(conn, question, wait) do
    with {:ok, _, conn} <- request(conn, "initialize"),
         {:ok, before, conn} <- used(conn),
         {:ok, answer, conn} <- side_question(conn, question, wait),
         {:ok, text} <- answered(answer) do
      {:ok, before |> spent(used(conn)) |> Map.put(:text, text)}
    end
  end

  defp side_question(conn, question, wait) do
    case exchange(conn, "side_question", %{question: question}, wait) do
      {:error, :rpc_timeout} -> {:error, :recap_timeout}
      answer -> answer
    end
  end

  defp answered(%{"response" => %{"response" => text, "synthetic" => false}})
       when is_binary(text),
       do: {:ok, text}

  defp answered(%{"response" => %{"response" => words, "synthetic" => true}})
       when is_binary(words),
       do: {:error, {:recap_refused, String.slice(words, 0, 200)}}

  defp answered(%{"error_code" => "unsupported_request"}), do: {:error, :recap_unsupported}
  defp answered(_other), do: {:error, :request_failed}

  # The answer names no model and no tokens, so what the CLI counts is read
  # before it and after: it counts on from the copied session's own. That is
  # only told of, so one that does not say costs no recap, unless it ended there.
  defp used(conn) do
    case exchange(conn, "get_usage", %{skip_behaviors: true}, @reply_ms) do
      {:ok, %{"response" => %{"session" => %{"model_usage" => %{} = models}}}, conn} ->
        {:ok, models, conn}

      {:ok, _other, conn} ->
        Logger.info("Claude Code said what a side question used in a shape Fermix does not know")
        {:ok, nil, conn}

      {:error, reason} ->
        Logger.info("Claude Code did not say what a side question used: #{inspect(reason)}")
        if reason in [:cli_exited, :worker_lost], do: {:error, reason}, else: {:ok, nil, conn}
    end
  end

  # A small model can have helped: the one that wrote most gave the answer.
  defp spent(%{} = before, {:ok, %{} = now, _conn}) do
    used = Map.new(now, fn {model, usage} -> {model, more(usage, before[model] || %{})} end)

    {model, _tokens} =
      Enum.max_by(used, fn {_model, tokens} -> tokens.output end, fn -> {nil, 0} end)

    sum = fn key -> used |> Map.values() |> Enum.map(& &1[key]) |> Enum.sum() end
    %{model: model, tokens: %{input: sum.(:input), cached: sum.(:cached), output: sum.(:output)}}
  end

  defp spent(_before, _now), do: %{model: nil, tokens: %{}}

  defp more(usage, before) do
    of = fn key -> (usage[key] || 0) - (before[key] || 0) end
    cached = of.("cacheReadInputTokens")
    input = of.("inputTokens") + of.("cacheCreationInputTokens") + cached
    %{input: input, cached: cached, output: of.("outputTokens")}
  end

  defp named(conn, title) do
    with {:ok, _, next} <- step("initialize", request(conn, "initialize")),
         {:ok, _, _} <- step("rename", request(next, "rename_session", %{title: title})),
         do: :ok
  end

  defp step(_name, {:ok, _, _} = answered), do: answered
  defp step(name, {:error, reason}), do: {:error, {name, reason}}

  defp unworked(%{native_id: id} = t, exe, opts) do
    with {:ok, _} <- ClaudeTranscript.resolve(t, opts),
         {:ok, entries} <- agents(exe, opts) do
      if live(entries)[id] == :working, do: {:error, :external_writer}, else: :ok
    else
      {:error, _} -> {:error, :resume_unconfirmed}
    end
  end

  @doc """
  Claude can initialize twice on one ID. Verify again immediately before
  sending that Fermix's process `pid` has the session and no other app does:
  one at work in it refuses the turn as `external_writer`, and one that has it
  open at its prompt as `held_elsewhere`. What Fermix itself started beside it
  is no other app's (`agents/2`).
  """
  @spec claim(String.t(), String.t(), pos_integer(), keyword()) :: :ok | {:error, atom()}
  def claim(exe, id, pid, opts)
      when is_binary(exe) and is_binary(id) and is_integer(pid) and pid > 1 and is_list(opts) do
    with {:ok, entries} <- agents(exe, opts) do
      {ours, others} = Enum.split_with(entries, &(&1["pid"] == pid))

      case live(others)[id] do
        :working -> {:error, :external_writer}
        :quiet -> {:error, :held_elsewhere}
        nil -> confirmed(Enum.any?(ours, &active?(&1, id)))
      end
    end
  end

  defp confirmed(true), do: :ok
  defp confirmed(false), do: {:error, :resume_unconfirmed}

  # An interactive session reports its `status` and a background one its
  # `state`; `--all` also lists background sessions that have finished.
  @finished ~w(stopped completed failed)

  @spec active?(map(), String.t()) :: boolean()
  def active?(%{"sessionId" => id} = entry, id) when is_binary(id),
    do: entry["status"] not in @finished and entry["state"] not in @finished

  def active?(_, _), do: false

  # Whether another app's process has the session. Claude Code lists Fermix's
  # own like any other, and `agents/2` marked those.
  defp elsewhere?(entry, id), do: active?(entry, id) and not is_map_key(entry, :own)

  # The one place busy and quiet are decided. A process holds a session
  # quietly only while its interactive entry reads that no turn runs: `idle`, or
  # `shell` (`rested/2`). A background session that has not finished, and any other
  # word, one this engine does not know included, is working in it.
  @resting ~w(idle shell)

  defp working?(entry, id),
    do: active?(entry, id) and not (entry["status"] in @resting and is_nil(entry["state"]))

  @doc "The other apps' processes a list `agents/2` read says have a session, as `{session, pid}`."
  @spec held([map()]) :: [{String.t(), integer()}]
  def held(entries) when is_list(entries) do
    for %{"sessionId" => id, "pid" => pid} = e <- entries,
        is_integer(pid),
        elsewhere?(e, id),
        do: {id, pid}
  end

  @doc "Who has Claude Code's sessions open, by a list `agents/2` read."
  @spec holds([map()]) :: Harness.holds()
  def holds(entries) when is_list(entries),
    do: %{held: live(entries), processes: held(entries)}

  @doc """
  The sessions a list `agents/2` read says another app's process holds:
  `:working` when any works in one, `:quiet` when every one that has it sits at
  its prompt.
  """
  @spec live([map()]) :: %{String.t() => :working | :quiet}
  def live(entries) when is_list(entries) do
    for %{"sessionId" => id} = e <- entries, elsewhere?(e, id), reduce: %{} do
      acc -> if acc[id] == :working, do: acc, else: Map.put(acc, id, hold(e, id))
    end
  end

  defp hold(entry, id), do: if(working?(entry, id), do: :working, else: :quiet)

  @doc """
  Claude Code's own list of the sessions its live processes have on this
  computer, each entry as it gives it. It names Fermix's processes as it names a
  terminal's: a turn's, one a session is kept loaded in after it, a rename's, a
  recap's or a side question's copy. Those entries are marked `:own`, by the
  number of the process (`WorkerManager.own/1`), and are no other app's hold.
  Fermix's processes are asked for before the list is read and after, so one that
  starts or ends meanwhile is known too. A chat's or a job's run is not marked:
  it works in its session, and a turn stays out of it.
  """
  @spec agents(String.t(), keyword()) :: {:ok, [map()]} | {:error, :agent_list_unavailable}
  def agents(exe, opts) when is_binary(exe) and is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)

    with {:ok, before} <- WorkerManager.own(worker),
         {:ok, entries} <- listed(exe, opts),
         {:ok, now} <- WorkerManager.own(worker) do
      {:ok, Enum.map(entries, &marked(&1, before ++ now))}
    else
      {:error, _reason} -> {:error, :agent_list_unavailable}
    end
  end

  defp marked(entry, own),
    do: if(entry["pid"] in own, do: Map.put(entry, :own, true), else: entry)

  defp listed(exe, opts) do
    with {:ok, spec} <- Native.setup("claude", exe, ~w(agents --json --all), opts),
         {:ok, %{exit: 0, stdout: data, truncated?: false}} <-
           Native.run(%{spec | max_output_bytes: 2_097_152}, opts),
         {:ok, entries} when is_list(entries) <- Jason.decode(data),
         true <- Enum.all?(entries, &is_map/1) do
      dir = Path.join(Identity.profile_dir("claude", opts), "sessions")
      {:ok, Enum.map(entries, &rested(&1, dir))}
    else
      _unreadable -> {:error, :agent_list_unavailable}
    end
  end

  # The list says `busy` too of a session at its prompt while a command that a turn
  # left in the background still runs, which is for days where that is a server. What
  # tells the two apart is the file each process keeps of itself: `shell` there. A
  # file that cannot be read leaves the list's word, which is work.
  defp rested(%{"status" => "busy", "pid" => pid, "sessionId" => id} = entry, dir)
       when is_integer(pid) do
    with {:ok, {:ok, said}} <- read(Path.join(dir, "#{pid}.json")),
         {:ok, %{"sessionId" => ^id, "status" => "shell"}} <- Jason.decode(said) do
      %{entry | "status" => "shell"}
    else
      _at_work -> entry
    end
  end

  defp rested(entry, _dir), do: entry

  defp read(path), do: File.open(path, [:read, :raw], &:file.read(&1, @file_bytes))

  defp metadata(conn) do
    with {:ok, %{"models" => rows} = init, next} when is_list(rows) and length(rows) <= 100 <-
           request(conn, "initialize"),
         {:ok, %{"applied" => applied} = settings, _} when is_map(applied) <-
           request(next, "get_settings"),
         mode when is_binary(mode) <- Claude.mode(init["current_permission_mode"]) do
      auto = Enum.any?(rows, &(&1["supportsAutoMode"] == true))

      config = %{
        "mode" => mode,
        "set_mode" => set_mode(settings),
        "bash_sandbox" => init["sandbox_enabled"],
        "model" => applied["model"],
        "effort" => applied["effort"],
        # Only whether they change is asked of these, and they may hold secrets.
        "settings" => Protocol.digest(settings["effective"])
      }

      {:ok,
       %{
         models: models(rows),
         config: config,
         default_model: applied["model"],
         auto: auto,
         ultracode: ultracode(applied),
         fast: match?(%{"effective" => %{"fastMode" => true}}, settings)
       }
       |> Map.merge(commands(init["commands"]))}
    else
      _ -> {:error, :unverified_cli}
    end
  end

  # What a message can run: its own commands, and what was installed for it, which it says the
  # `source` of and takes the same way. One from before it listed them has none to keep.
  defp commands(rows) when is_list(rows) do
    listed =
      for %{"name" => name} = row <- rows, name not in @not_shown do
        %{
          name: name,
          description: row["description"],
          hint: row["argumentHint"],
          kind: if(row["source"], do: "skill", else: "command"),
          source: row["source"],
          sign: "/"
        }
      end

    %{commands: Commands.kept("claude", listed)}
  end

  defp commands(_none), do: %{}

  # The mode that the settings name, nil where they name none.
  defp set_mode(%{"effective" => %{"permissions" => %{"defaultMode" => mode}}})
       when is_binary(mode),
       do: Claude.mode(mode) || mode

  defp set_mode(_settings), do: nil

  # Ultracode, Claude Code's own switch for a session: whether it is in
  # effect, or nil where the CLI does not offer it, as an older one says
  # nothing of it.
  defp ultracode(%{"ultracodeAvailable" => true} = applied), do: applied["ultracode"] == true
  defp ultracode(_applied), do: nil

  @doc """
  The models Claude Code's `initialize` lists, as Fermix offers them. Its
  own `default` row is left out: it names no model, and the one it resolves
  to need not be the one Claude Code runs for it. Claude Code marks no other
  row as its default (`Provider.mark_default/2`). A row is `overflow`, drawn
  under More models, exactly when the CLI's own row says `overflow: true`,
  as its own menu does for pinned older models; a null, absent or any other
  value keeps it on top. One whose row says so (`supportsFastMode`) has `fast`.
  """
  @spec models([map()]) :: [map()]
  def models(rows) when is_list(rows) do
    for %{"value" => name, "displayName" => label} = m <- rows,
        is_binary(name) and is_binary(label),
        name != "default",
        do: model(m)
  end

  defp model(m) do
    efforts =
      for name <- m["supportedEffortLevels"] || [],
          name in ~w(low medium high xhigh max),
          do: name

    %{
      model: m["value"],
      auto: m["supportsAutoMode"] == true,
      resolved: m["resolvedModel"],
      label: m["displayName"],
      efforts: efforts,
      default: false,
      overflow: m["overflow"] == true
    }
    |> Map.merge(if m["supportsFastMode"] == true, do: %{fast: %{note: @fast_note}}, else: %{})
  end

  # A success answers with its `response`, or with none when the request
  # has nothing to return (rename_session).
  defp request(conn, method, fields \\ %{}) do
    case exchange(conn, method, fields, @reply_ms) do
      {:ok, %{"subtype" => "success"} = answer, conn} -> {:ok, answer["response"], conn}
      {:ok, _refused, _conn} -> {:error, :request_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  # Whatever the CLI answers one request with, a refusal included.
  defp exchange(conn, method, fields, wait) do
    id = Protocol.id()
    msg = %{type: "control_request", request_id: id, request: Map.put(fields, :subtype, method)}

    with :ok <- Probe.write(conn, Jason.encode!(msg) <> "\n") do
      Probe.next(
        conn,
        fn
          %{"type" => "control_response", "response" => %{"request_id" => ^id} = answer} ->
            {:done, answer}

          %{"type" => "control_request"} ->
            {:error, :unavailable}

          _ ->
            :skip
        end,
        wait
      )
    end
  end

  @spec plan(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(task, host, selected, opts)
      when is_map(task) and is_map(host) and is_map(selected) and is_list(opts) do
    id = task.native_id || Driver.uuid()
    session = session(task, id)
    model = Enum.find(host.models, &(&1.model == selected.model))
    expected = if model, do: model.resolved, else: selected.model

    args =
      @argv ++
        [@repeats | session] ++
        flag("--model", selected.model) ++
        flag("--effort", selected.effort) ++
        flag("--permission-mode", selected.permissions["mode"]) ++
        folders(selected[:extra_folders]) ++
        flag("--settings", settings(selected)) ++
        flag("--append-system-prompt", note(opts))

    with {:ok, cli} <- Native.plan("claude", host.binary, args, kept(task, opts)) do
      attrs = %{
        launch: %{runs: :on, message: :sent, no_result: :failed, stop_ms: 2_000},
        steer: true,
        resume_claim: true,
        session_id: id,
        expected_model: expected,
        # What the card of its plan offers to go on in (`FermixCoding.Claude.Approvals`).
        modes_after_plan: ClaudePermissions.after_plan(host, selected.model)
      }

      {:ok, cli |> with_file_history() |> Native.spec(attrs)}
    end
  end

  @doc """
  What Fermix tells a session of Claude Code's (`SessionNote`): what the end of its turn
  ends, and of the person's other sessions.
  """
  @spec note(keyword()) :: String.t()
  def note(opts) when is_list(opts), do: SessionNote.tell([@turn_end], opts, @own_messages)

  # A session's own choice on telemetry, or its source's for a fork. One that
  # does not tell runs as a new one does.
  defp kept(%{native_id: nil, fork_of: source} = task, opts) when is_binary(source),
    do: kept(%{task | native_id: source}, opts)

  defp kept(%{native_id: nil}, opts), do: opts

  defp kept(session, opts) do
    case ClaudeFlags.last(session, opts) do
      {:ok, :off} ->
        Keyword.put(opts, :telemetry, false)

      {:ok, :on} ->
        opts

      {:error, reason} ->
        Logger.info("Code cannot tell whether a session ran with telemetry off: #{reason}")
        opts
    end
  end

  # A fork copies the source's history into a new session of its own ID
  # and leaves the source as it was, even while another app holds it.
  defp session(%{native_id: id} = task, id) when is_binary(id), do: ["--resume", id | back(task)]

  defp session(%{fork_of: source} = task, id) when is_binary(source),
    do: ["--resume", source, "--fork-session", "--session-id", id | back(task)]

  defp session(_, id), do: ["--session-id", id]

  # The last reply that either one keeps, where its owner goes back to an earlier message.
  defp back(%{rewind: %{by: :launch, to: reply}}), do: ["--resume-session-at", reply]
  defp back(_task), do: []

  # What a launch states for its session, so the CLI's own settings never
  # decide it: that the session takes messages from the owner's other Claude
  # Code sessions while it works, which the driver takes back while it rests
  # (`FermixCoding.Claude`), and the positions of Ultracode and of fast mode, on
  # or off. Nil says nothing of a switch that the CLI or the model does not have.
  defp settings(selected) do
    switches = %{ultracode: selected[:ultracode], fastMode: selected[:fast]}
    stated = Map.reject(switches, fn {_name, on} -> is_nil(on) end)
    Jason.encode!(Map.put(stated, :crossSessionInbound, "accept"))
  end

  # The folders beside the session's own, which Claude Code keeps with no session, so each
  # start names them. The flag takes every word up to the next flag, so one has to follow.
  defp folders(nil), do: []
  defp folders(paths) when is_list(paths), do: Enum.flat_map(paths, &flag("--add-dir", &1))

  defp flag(_, nil), do: []
  defp flag(name, value) when is_binary(value) and value != "", do: [name, value]

  @doc """
  The flags that let a turn read exactly the files at `paths` without
  asking: one Claude Code allow rule for each, naming its absolute path as
  Claude Code writes one (`//` and the path), never a folder or a pattern.

  Claude Code splits the list at a comma or a space outside parentheses, and
  takes the first closing one as the end of a rule, with no way to write one
  inside. A path that holds a parenthesis, which only the home's own folder
  can bring, therefore gets no rule: what follows it could be read as rules
  of its own. Claude Code asks before it reads that file.
  """
  @spec readable([String.t()]) :: [String.t()]
  def readable(paths) when is_list(paths) do
    case Enum.reject(paths, &String.contains?(&1, ["(", ")"])) do
      [] -> []
      plain -> ["--allowedTools" | Enum.map(plain, fn "/" <> _ = path -> "Read(/#{path})" end)]
    end
  end
end
