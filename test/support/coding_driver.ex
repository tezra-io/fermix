defmodule FermixTestSupport.CodingDriver do
  @moduledoc "Disposable execution computer with a real worker and a deterministic native event stream."
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Protocol

  @doc """
  What an executor of the test's own takes. `worker:` is one the test's module
  started in `setup_all`: a worker is a second VM, and a busy machine takes
  seconds to boot one for each test. A test that watches, suspends or stops
  its worker goes without, and gets its own.
  """
  @spec options(worker: pid()) :: keyword()
  def options(given \\ []) do
    registry = :"code_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    sessions =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
      )

    tails =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one, max_children: 64},
          id: make_ref()
        )
      )

    worker =
      Keyword.get_lazy(given, :worker, fn -> start_supervised!({WorkerManager, name: nil}) end)

    agent_facts = start_supervised!({AgentFacts, name: nil})
    # Under an ID of its own: a test can start another, with a check of its own.
    account = Supervisor.child_spec({AccountCheck, name: nil}, id: :driver_account_check)

    [
      registry: registry,
      sessions: sessions,
      tails: tails,
      worker: worker,
      agent_facts: agent_facts,
      account_check: start_supervised!(account),
      prepare: &prepare/3,
      # No file holds the sign-in, so no check's answer is kept and none
      # reads the profile of the machine the test runs on.
      profile_mark: fn _ -> :fixture end,
      # Who has a session open, which a refusal asks its harness once more
      # (`Shown.fresh/3`): the CLI of the machine the test runs on never starts.
      holds: fn _harness, _opts -> {:error, :agent_list_unavailable} end,
      total_memory_bytes: 2_147_483_648
    ] ++ listening() ++ usage()
  end

  @doc """
  The owner of what is left of each plan (`Coding.Executor.UsageCheck`), one of the test's own.
  A harness is asked through `answer`, and by default says that its plan has no limit: the
  CLI of the machine the test runs on never starts.
  """
  @spec usage((String.t(), keyword() -> term())) :: keyword()
  def usage(answer \\ fn _vendor, _opts -> {:ok, []} end) when is_function(answer, 2) do
    check = Supervisor.child_spec({UsageCheck, name: nil}, id: make_ref())
    [usage_check: start_supervised!(check), ask_usage: answer]
  end

  @doc "What this computer listens for a linked home with (`Coding.Executor.Listener`)."
  @spec listening() :: keyword()
  def listening do
    active = :"code_active_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})

    listeners =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
      )

    [active: active, listeners: listeners]
  end

  @spec prepare(map(), map(), keyword()) :: {:ok, map()}
  def prepare(task, _request, _opts) when is_map(task) do
    # The only output before Send is the native conversation identity.
    # The two reads hold the real child without a sleep or a timeout.
    script = ~S"""
    set -eu
    printf '%s\n' opened >> starts
    IFS= read -r open
    printf '%s\n' '{"type":"bound","native_id":"session-A"}'
    IFS= read -r prompt
    printf '%s\n' '{"type":"item","kind":"progress","phase":"thinking"}'
    printf '%s\n' '{"type":"decision","ref":"link-1","kind":"command","title":"Run tests","detail":"make test","choices":[{"id":"yes","kind":"allow_once","label":"Allow once"},{"id":"no","kind":"deny","label":"Deny"}]}'
    IFS= read -r answer
    printf '%s\n' "$answer" >> answers
    printf '%s\n' '{"type":"resolved","ref":"link-1"}'
    printf '%s\n' '{"type":"item","kind":"usage","output":41,"reasoning":11,"scope":"turn","token":"secret"}'
    printf '%s\n' '{"type":"result","outcome":"completed","text":"Checked"}'
    """

    script =
      if task[:spec_id] || task[:native_id],
        do:
          String.replace(
            script,
            "IFS= read -r prompt",
            "IFS= read -r prompt\nprintf '%s' \"$prompt\" > build-input"
          ),
        else: script

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{"LANG" => "C"}, cwd: task.cwd}
    {:ok, Map.put(program, :launch, stays_up())}
  end

  @doc "What a launch says of itself whose program is spoken with, as Codex's and Claude Code's."
  @spec stays_up() :: Harness.launch()
  def stays_up, do: %{runs: :on, message: :sent, no_result: :failed, stop_ms: 2_000}

  @session "0b5c6a2e-4d8f-4a1b-9c3d-2e7f6a5b4c3d"
  @fill "@@FILL@@"
  # Linux starts no program with an argument longer than this.
  @longest_argument 131_071

  @typedoc """
  One step of a scripted provider CLI: print a provider frame, print one
  whose `@@FILL@@` is that many bytes of filler, read the driver's next
  line into a file of the checkout, write a file of the checkout as the
  vendor's CLI would, wait at a named pipe the test made in the checkout
  until the test opens it (`open_gate/1`), or answer a handshake as the
  vendor's CLI does.
  `{:started, answer}` starts the native turn as `:started` does, and
  answers what a new session sends beside its first message for its name
  with `answer`: `:accepted` (what `:started` does), `:refused` or never.
  `{:named, answer}` gives that answer later, after `:unanswered`.
  `{:lifecycle, state}` says of the message Claude Code read last where it
  stands. `{:asked, file, answer}` reads a request of the driver's into a file
  of the checkout and answers it as Claude Code does: `:accepted`, or its words
  for why not.
  """
  @type step ::
          {:frame, map()}
          | {:long, map(), pos_integer()}
          | {:read, String.t()}
          | {:write, String.t(), String.t()}
          | {:gate, String.t()}
          | {:stderr, String.t()}
          | {:exit, 0..255}
          | :handshake
          | :started
          | {:started, :accepted | :refused | :unanswered}
          | {:named, :accepted | :refused}
          | {:lifecycle, String.t()}
          | {:asked, String.t(), :accepted | String.t()}

  @doc """
  Lets the script that waits to read a line of the named pipe at `path` go
  on. Close the answered file only once the script has: macOS can lose the
  close of a writer that a reader's open has just let in, and a script that
  waits for the pipe's end then waits for ever.
  """
  @spec open_gate(Path.t()) :: File.io_device()
  def open_gate(path) when is_binary(path) do
    {:ok, opened} = File.open(path, [:write, :raw])
    :ok = :file.write(opened, "\n")
    opened
  end

  @doc "The native session a scripted Claude Code turn opens."
  @spec claude_session() :: String.t()
  def claude_session, do: @session

  @doc "The placeholder a `{:long, frame, bytes}` step fills."
  @spec fill() :: String.t()
  def fill, do: @fill

  @doc """
  A launch whose CLI is a script of provider frames, read through the real
  driver of `vendor`, as Claude Code's stream-json or Codex's app-server
  would write them. `:handshake` answers the driver's opening requests and
  `:started` reads the prompt into `sent` and starts the native turn, so a
  test scripts only what the turn does. A new session also sends its name,
  or asks Claude Code for a title (`Live.cli_name/2`), which `:started`
  reads into `renamed` and accepts once the native turn has started.
  `{:stderr, text}` writes a line to the CLI's stderr and `{:exit, code}`
  ends the CLI with that status. A scripted Claude Code answers a change of
  its settings as it reads its next line, and `{:settings, n}` answers `n` of
  them without one, as a script needs whose turn ends before it reads more. With `history: path` in `extra`, a
  scripted Claude Code writes each prompt it reads to its session's
  transcript there, as Claude Code does, and each message it repeats that
  another session sent.
  """
  @spec provider(String.t(), [step()], map()) :: (map(), map(), keyword() -> {:ok, map()})
  def provider(vendor, steps, extra \\ %{})
      when vendor in ["claude", "codex"] and is_list(steps) and is_map(extra) do
    {history, extra} = Map.pop(extra, :history)

    fn task, request, _opts ->
      claim = Map.put(task, :action, request["intent"])
      named? = Live.cli_name(claim, request["text"] || "") != %{}
      lines = Enum.map(steps, &line(vendor, &1, task.cwd, named?))
      script = Enum.join(["set -eu", history(history, task.cwd), take(vendor) | lines], "\n")

      if byte_size(script) > @longest_argument,
        do: raise(ArgumentError, "Linux cannot start this script; print long text with :long")

      base = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
      base = Map.put(base, :launch, stays_up())
      {:ok, base |> Map.merge(native(vendor, task)) |> Map.merge(extra)}
    end
  end

  # What a scripted CLI does with each line it reads: nothing, or for a
  # user's message, a row of the transcript at `path`.
  defp history(nil, _cwd), do: "history() { :; }"

  defp history(path, cwd) when is_binary(path) do
    row = %{type: "user", uuid: "%s", sessionId: @session, cwd: cwd, message: %{content: "asked"}}

    """
    history() {
      case "$1" in *'"type":"user"'*)
        id=$(printf '%s' "$1" | sed -E 's/.*"uuid":"([^"]+)".*/\\1/')
        mkdir -p #{shell(Path.dirname(path))}
        printf #{shell(Jason.encode!(row) <> "\\n")} "$id" >> #{shell(path)};;
      esac
    }
    """
  end

  # How a scripted CLI reads the driver's next line. Claude Code takes a change
  # of its session's settings at any time and says so, as a turn ends above
  # all, so no script has to name one: each is kept in `settings` of the
  # checkout.
  defp take("codex"), do: "take() { IFS= read -r line; }"

  defp take("claude") do
    ~S"""
    changed() {
      printf '%s\n' "$1" >> settings
      asked=$(printf '%s' "$1" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s"}}\n' "$asked"
    }
    take() {
      IFS= read -r line
      while case "$line" in *'"subtype":"apply_flag_settings"'*) :;; *) false;; esac; do
        changed "$line"
        IFS= read -r line
      done
    }
    """
  end

  defp native("claude", _task),
    do: %{driver: "claude", resume_claim: true, steer: true, session_id: @session}

  defp native("codex", %{extras: folders}),
    do: %{driver: "codex", steer: true, extra_folders: Enum.map(folders, & &1.cwd)}

  defp line(vendor, :started, cwd, named?), do: started(vendor, :accepted, cwd, named?)
  defp line(vendor, {:started, answer}, cwd, named?), do: started(vendor, answer, cwd, named?)
  defp line(vendor, {:named, answer}, _cwd, true), do: answer(vendor, answer)
  # A Send to a session its CLI already holds sends no name to answer.
  defp line(_vendor, {:named, _answer}, _cwd, false), do: ":"
  defp line(vendor, step, cwd, _named?), do: step(vendor, step, cwd)

  defp step("claude", {:frame, %{"isReplay" => true, "origin" => _} = frame}, _cwd),
    do: "history #{shell(Jason.encode!(frame))}\n" <> print(frame)

  defp step(_vendor, {:frame, frame}, _cwd), do: print(frame)

  defp step(_vendor, {:stderr, text}, _cwd) when is_binary(text),
    do: "printf '%s\\n' #{shell(text)} >&2"

  defp step(_vendor, {:exit, code}, _cwd) when is_integer(code) and code in 0..255,
    do: "exit #{code}"

  defp step(_vendor, {:read, name}, _cwd),
    do: ~s(take; history "$line"; printf '%s\\n' "$line" >> #{name})

  defp step("claude", {:settings, n}, _cwd) when is_integer(n) and n > 0,
    do: List.duplicate(~S(IFS= read -r set; changed "$set"), n) |> Enum.join("\n")

  defp step("claude", {:lifecycle, state}, _cwd) when is_binary(state) do
    frame = %{type: "command_lifecycle", session_id: @session, command_uuid: "%s", state: state}

    """
    id=$(printf '%s' "$line" | sed -E 's/.*"uuid":"([^"]+)".*/\\1/')
    printf #{shell(Jason.encode!(frame) <> "\\n")} "$id"
    """
  end

  defp step("claude", {:asked, name, answer}, cwd) when is_binary(name) do
    said =
      if answer == :accepted, do: %{subtype: "success"}, else: %{subtype: "error", error: answer}

    frame = %{type: "control_response", response: Map.put(said, :request_id, "%s")}

    """
    #{step("claude", {:read, name}, cwd)}
    asked=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\\1/')
    printf #{shell(Jason.encode!(frame) <> "\\n")} "$asked"
    """
  end

  defp step(_vendor, {:gate, name}, _cwd), do: "IFS= read -r passed < #{shell(name)}"

  defp step(_vendor, {:write, rel, text}, _cwd) when is_binary(rel) and is_binary(text),
    do: "mkdir -p #{shell(Path.dirname(rel))}; printf '%s' #{shell(text)} > #{shell(rel)}"

  defp step(_vendor, {:long, frame, bytes}, _cwd) when is_integer(bytes) and bytes > 0 do
    [head, tail] = frame |> Jason.encode!() |> String.split(@fill, parts: 2)

    "printf '%s' #{shell(head)}; head -c #{bytes} /dev/zero | tr '\\000' a; printf '%s\\n' #{shell(tail)}"
  end

  defp step("claude", :handshake, _cwd) do
    ~S"""
    IFS= read -r init
    req=$(printf '%s' "$init" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.400"}}}\n' "$req"
    """
  end

  defp step("codex", :handshake, cwd) do
    thread = %{
      "id" => 2,
      "result" => %{
        "thread" => %{"id" => "thread-A"},
        "cwd" => cwd,
        "approvalPolicy" => "on-request",
        "approvalsReviewer" => "user",
        "sandbox" => %{"type" => "workspaceWrite"},
        "model" => "fixture-model",
        "modelProvider" => "openai"
      }
    }

    Enum.join(
      [
        "IFS= read -r init",
        print(%{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}),
        "IFS= read -r initialized",
        step("codex", {:read, "sessions"}, cwd),
        print(thread)
      ],
      "\n"
    )
  end

  # The prompt, then for a new session its name, then the native turn's
  # start, then the answer to the name, if any, while the turn runs.
  defp started(vendor, answer, cwd, named?) when answer in [:accepted, :refused, :unanswered] do
    prompt = step(vendor, {:read, "sent"}, cwd)

    if named?,
      do: Enum.join([prompt, name(), opened(vendor, cwd), answer(vendor, answer)], "\n"),
      else: prompt <> "\n" <> opened(vendor, cwd)
  end

  # The name's request ID, which its answer echoes.
  defp name do
    ~S"""
    IFS= read -r name; printf '%s\n' "$name" >> renamed
    key=$(printf '%s' "$name" | sed -E 's/.*"request_id":"([^"]+)".*/\1/; s/^\{"id":([0-9]+),.*/\1/')
    """
  end

  defp opened("claude", cwd) do
    print(%{
      "type" => "system",
      "subtype" => "init",
      "session_id" => @session,
      "cwd" => cwd,
      "permissionMode" => "default",
      "model" => "fixture-model"
    })
  end

  defp opened("codex", _cwd),
    do: print(%{"id" => 3, "result" => %{"turn" => %{"id" => "turn-A"}}})

  defp answer(_vendor, :unanswered), do: ":"

  # A name Claude Code took is answered with no response; asked for a title
  # it could not make, it answers with a null one, as 2.1.354 does.
  defp answer("claude", :accepted),
    do: ~S"""
    case "$name" in *generate_session_title*) made=',"response":{"title":null}';; *) made=;; esac
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s"%s}}\n' "$key" "$made"
    """

  defp answer("claude", :refused),
    do: ~S"""
    printf '{"type":"control_response","response":{"subtype":"error","request_id":"%s","error":"invented refusal"}}\n' "$key"
    """

  defp answer("codex", :accepted), do: ~S(printf '{"id":%s,"result":{}}\n' "$key")

  defp answer("codex", :refused),
    do: ~S(printf '{"id":%s,"error":{"code":-32600,"message":"invented refusal"}}\n' "$key")

  defp print(frame), do: "printf '%s\\n' " <> shell(Jason.encode!(frame))
  defp shell(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  @spec request(map(), String.t(), map()) :: map()
  def request(scope, op, attrs \\ %{}) do
    base = %{
      "type" => "coding_" <> op,
      "coding_v" => Protocol.version(),
      "request_id" => "r_#{System.unique_integer([:positive])}",
      "executor_id" => scope.executor_id,
      "binding_revision" => scope.binding_revision
    }

    if op == "read" or Map.has_key?(attrs, "expected_rev") do
      Map.merge(Map.put(base, "action_window", scope.window), attrs)
    else
      Map.merge(base, attrs)
    end
  end
end
