defmodule FermixTestSupport.ProgramTurns do
  @moduledoc """
  A computer with one harness whose sessions are in no file Fermix reads, and an app on it:
  the real store, the real live owner, the real worker and the real driver. The harness is
  Antigravity, or `FermixTestSupport.ChalkHarness`. The stand-in for a program that speaks the
  Agent Client Protocol (`FermixTestSupport.FakeAgy`) plays its program, one part for each start.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.FakeAgy
  alias FermixTestSupport.ThirdHarness

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000

  @typedoc "What an owner picks in the menus: a model and its effort, or permissions."
  @type pick :: {model :: String.t(), effort :: String.t()} | (permissions :: String.t())

  @session "11111111-aaaa-4aaa-8aaa-000000000001"

  # A terminal of the harness: it locks the file it is given until a line comes.
  @terminal ~S"""
  use Fcntl qw(:flock);
  $| = 1;
  open(my $file, '>>', $ARGV[0]) or die;
  flock($file, LOCK_EX | LOCK_NB) or die;
  print "open\n";
  <STDIN>;
  """

  @doc "How long a turn may take on a busy computer, in milliseconds."
  @spec turn_ms() :: pos_integer()
  def turn_ms, do: @turn_ms

  @doc "The session the program makes for the first message."
  @spec session() :: String.t()
  def session, do: @session

  @doc """
  The computer of the harness `agent`, whose programs `worker` runs. An app of this test
  has its list open.
  """
  @spec computer!(String.t(), GenServer.server()) :: map()
  def computer!(agent, worker) do
    c = CodeProjects.start!()
    source = Map.merge(c.source, %{vendor: agent, account_id: "a"})
    ctx = %{agent: agent, c: c, store: c.store, source: source, home: c.s.opts[:os_home]}
    assert {:ok, :active} = catalog(ctx, {:activate, source})
    {:ok, %{cwd: cwd}} = Folders.folder(c.dir, c.s, c.opts)
    replays = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :replays)
    runtime = CodingDriver.options(worker: worker)

    opts =
      c.s.opts
      |> Keyword.merge(runtime)
      |> Keyword.merge(harnesses: [Harness.Codex, Harness.Claude, Harnesses.fetch!(agent)])
      |> Keyword.merge(total_memory_bytes: 64 * 1024 ** 3)
      |> Keyword.delete(:holds)

    {:ok, _} = Registry.register(opts[:registry], {:index, c.s.home, c.s.owner}, :phone)

    vendor = [
      home: ctx.home,
      path: "/usr/bin:/bin",
      user: "someone",
      system_root: ctx.home,
      find_executable: fn _name -> FakeAgy.program() end,
      active: opts[:active],
      replays: replays,
      worker: worker
    ]

    # Whatever a turn is prepared with is asked of the program.
    opts = Keyword.drop(opts, [:prepare, :check]) ++ [vendor_opts: vendor ++ own(agent, ctx)]
    Map.merge(ctx, %{s: %{c.s | opts: opts}, dir: cwd})
  end

  # Chalk is started, and says who has its sessions open, as Antigravity does.
  defp own("antigravity", _ctx), do: []

  defp own("chalk", ctx) do
    someone = %{user: "someone", workspace: nil, name: nil, email: nil, expires: nil}

    [
      chalk_account: Map.put(someone, :billing, :subscription),
      chalk_args: fn _asked -> ["acp"] end,
      chalk_holds: fn -> Harness.Antigravity.holds(home: ctx.home) end
    ]
  end

  # --- the program --------------------------------------------------------------

  @doc "What the program plays each time it is started from now on, and what it then heard."
  @spec plays(map(), [FakeAgy.step()]) :: map()
  def plays(ctx, steps) when is_list(steps) do
    launch = FakeAgy.launch(ctx.home, steps)
    next(ctx, launch["argv"])
    launch
  end

  @doc "From now on it says more of its session, once it is asked for it, than Fermix reads."
  @spec floods(map()) :: :ok
  def floods(ctx) do
    player = Path.join(ctx.home, "flood.sh")
    File.write!(player, FakeAgy.flood(ctx.home, @session))
    next(ctx, [player, "-", "-"])
  end

  defp next(ctx, argv) do
    new = Path.join(ctx.home, "next-#{System.unique_integer([:positive])}")
    File.write!(new, Enum.join(argv, " ") <> "\n")
    File.rename!(new, Path.join(ctx.home, "next"))
  end

  @doc """
  A start in which a session is opened, or copied, and is given a message. `sets` is what it
  plays in between, as a choice is set before the message goes in.
  """
  @spec opens(String.t(), String.t(), [FakeAgy.step()]) :: [FakeAgy.step()]
  def opens(method, session, sets \\ []) do
    FakeAgy.greets() ++
      FakeAgy.answers(method, FakeAgy.opened(session)) ++
      sets ++ [FakeAgy.hears("session/prompt")]
  end

  @doc "A start in which the program says all of its session again."
  @spec says([FakeAgy.step()]) :: [FakeAgy.step()]
  def says(steps) do
    loaded = [FakeAgy.answer(FakeAgy.opened(@session))]
    FakeAgy.greets() ++ [FakeAgy.hears("session/load")] ++ steps ++ loaded
  end

  @doc "A start in which the program lists its sessions, without what is named in its greeting."
  @spec lists([map()], [String.t()]) :: [FakeAgy.step()]
  def lists(rows, without \\ []) do
    FakeAgy.answers("initialize", FakeAgy.greeting(without)) ++
      FakeAgy.answers("session/list", %{"sessions" => rows})
  end

  @doc "A command of its session, and how it stands."
  @spec ran(String.t(), String.t()) :: FakeAgy.step()
  def ran(id, status) do
    more = FakeAgy.printed(status, "wet")
    FakeAgy.update(@session, "tool_call", FakeAgy.command(id, "water", more))
  end

  @doc "What it was asked in the start `launch`, by each request's method."
  @spec methods(map()) :: [String.t() | nil]
  def methods(launch), do: launch |> FakeAgy.heard() |> Enum.map(& &1["method"])

  @doc "A look at all its sessions."
  @spec scan(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def scan(ctx, more \\ []),
    do: Sources.scan(ctx.source, ctx.store, ctx.s.opts[:vendor_opts] ++ more)

  @doc "Where the file is that a terminal locks while it has `session` open."
  @spec lock(map(), String.t()) :: Path.t()
  def lock(ctx, session) do
    folder = Path.join(ctx.home, ".gemini/antigravity-cli/presence")
    File.mkdir_p!(folder)
    Path.join(folder, session <> ".lock")
  end

  @doc "A terminal that has `session` open, until `leaves!/1`."
  @spec terminal!(map(), String.t()) :: port()
  def terminal!(ctx, session) do
    args = ["-e", @terminal, lock(ctx, session)]
    port = Port.open({:spawn_executable, "/usr/bin/perl"}, [:binary, :exit_status, args: args])
    assert_receive {^port, {:data, "open\n"}}, @turn_ms
    port
  end

  @doc "The terminal is closed. Its file stays, with no lock on it."
  @spec leaves!(port()) :: :ok
  def leaves!(port) do
    true = Port.command(port, "\n")
    assert_receive {^port, {:exit_status, 0}}, @turn_ms
    :ok
  end

  # --- the app ------------------------------------------------------------------

  @doc """
  A first message, in the test's folder, with the files of these handles (`holds!/2`). The
  answer is its session's ID.
  """
  @spec start!(map(), String.t(), [String.t()]) :: String.t()
  def start!(ctx, text, files \\ []) do
    fields = %{"intent" => "start", "agent" => ctx.agent, "folder_id" => ctx.c.folder}
    fields = Map.merge(fields, %{"expected_rev" => 0, "text" => text})
    send!(ctx, if(files == [], do: fields, else: Map.put(fields, "attach_ids", files)))
  end

  @doc """
  The same computer, on which the owner's app has handed in these files, each by a handle with
  its name and its bytes. A turn is given copies of them, as the home's own store makes them.
  """
  @spec holds!(map(), %{String.t() => {String.t(), binary()}}) :: map()
  def holds!(ctx, held) when is_map(held) do
    copies = Attachments.copies_dir(ctx.s.opts)
    File.mkdir_p!(copies)

    copy = fn id ->
      {name, bytes} = Map.fetch!(held, id)
      path = Path.join(copies, "#{id}-#{System.unique_integer([:positive])}.bin")
      File.write!(path, bytes)
      {:ok, %{attach_id: id, file_name: name, path: path}}
    end

    files = [attachments: %{max_bytes: 20_971_520, copy: copy}]
    %{ctx | s: %{ctx.s | opts: Keyword.merge(ctx.s.opts, files)}}
  end

  @doc """
  A message on a row of the list, or in a copy of its session, with what is picked in its menus,
  by the names they show: a model with its effort, permissions, or both.
  """
  @spec sent!(map(), map(), String.t(), String.t(), pick() | [pick()]) :: String.t()
  def sent!(ctx, row, intent, text, picks \\ []),
    do: send!(ctx, on_row(row, intent, text), row, List.wrap(picks))

  # An app shows the menus of the place it sends to first.
  defp send!(ctx, fields, place \\ nil, picks \\ []) do
    view = ThirdHarness.options!(ctx.s, place || fields)
    asked = fields |> ThirdHarness.chosen(view) |> Map.merge(picked(view, picks))
    assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", asked))
    id
  end

  defp picked(view, picks) when is_list(picks),
    do: Enum.reduce(picks, %{}, &Map.merge(&2, picked(view, &1)))

  defp picked(view, label) when is_binary(label) do
    assert %{"id" => id} = Enum.find(view["permissions"], &(&1["label"] == label))
    %{"permission_id" => id}
  end

  defp picked(view, {model, effort}) do
    assert %{"id" => id, "efforts" => efforts} =
             Enum.find(view["models"], &(&1["label"] == model))

    assert %{"id" => level} = Enum.find(efforts, &(&1["name"] == effort))
    %{"model_id" => id, "effort_id" => level}
  end

  @doc "What a message on that row is answered, whose sender showed no menus."
  @spec sent(map(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def sent(ctx, row, text),
    do: Service.call(ctx.s, request(ctx.s, "turn", on_row(row, "continue", text)))

  defp on_row(%{"task_id" => id, "revision" => rev}, intent, text),
    do: %{"intent" => intent, "task_id" => id, "expected_rev" => rev, "text" => text}

  @doc "The owner chooses `label` on that card, with what they gave its fields."
  @spec answer!(map(), map(), map(), String.t(), [{map(), String.t()}]) :: map()
  def answer!(ctx, view, card, label, given \\ []) do
    assert {:ok, done} = answered(ctx, view, card, label, given)
    done
  end

  @doc "The same, whatever it is answered."
  @spec answered(map(), map(), map(), String.t(), [{map(), String.t()}]) ::
          {:ok, map()} | {:error, term()}
  def answered(ctx, view, card, label, given) do
    assert %{"id" => choice} = Enum.find(card["choices"], &(&1["label"] == label))

    fields = %{
      "task_id" => card["task_id"],
      "turn_id" => card["turn_id"],
      "decision_id" => card["decision_id"],
      "digest" => card["digest"],
      "choice_id" => choice,
      "expected_rev" => view["revision"]
    }

    answers =
      for {field, value} <- given, do: %{"field_id" => field["field_id"], "value" => value}

    fields = if answers == [], do: fields, else: Map.put(fields, "answers", answers)
    Service.call(ctx.s, request(ctx.s, "answer", fields))
  end

  @doc "The newest page of a session's history."
  @spec history(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def history(ctx, id), do: Service.call(ctx.s, request(ctx.s, "history", %{"task_id" => id}))

  @doc "What an app that has the session open is shown of it."
  @spec view!(map(), String.t()) :: map()
  def view!(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  @doc "The list."
  @spec rows(map()) :: [map()]
  def rows(ctx) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    rows
  end

  @doc "A session's row in it."
  @spec row!(map(), String.t()) :: map()
  def row!(ctx, id) do
    assert %{} = row = Enum.find(rows(ctx), &(&1["task_id"] == id))
    row
  end

  @doc "The IDs that the program gave what these items show."
  @spec ids([map()]) :: [String.t()]
  def ids(items), do: for(%{"item_id" => id} when is_binary(id) <- items, do: id)

  @doc """
  Whoever asks who has the harness's sessions open is told now. A look from the second a turn
  ended in moves no hold of its session, so this one is `later` seconds from now.
  """
  @spec looked(map(), pos_integer()) :: :ok
  def looked(ctx, later) do
    {:ok, held} = Harnesses.fetch!(ctx.agent).holds(ctx.s.opts[:vendor_opts])
    read = {held.held, System.os_time(:second) + later}
    assert :ok = Shown.take(ctx.source, read, ctx.store, ctx.s.opts[:registry])
  end

  @doc "An operation of the store's list."
  @spec catalog(map(), term()) :: {:ok, term()} | {:error, term()}
  def catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
end
