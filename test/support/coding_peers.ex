defmodule FermixTestSupport.CodingPeers do
  @moduledoc """
  Three Claude Code sessions of one computer in two folders, listed in a store
  of the test's own, for a test of what one session writes to another. Turns
  begin and settle by the store's own operations, with no CLI and no worker.
  """
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, stop_supervised: 1]

  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.SafeRm

  @titles [
    apples: "Count the apples",
    boats: "Paint the boats",
    ropes: "Splice the ropes"
  ]

  @typedoc """
  The store and its clock, the home the sessions are listed under (`source`),
  the folders `orchard` and `harbour`, and the sessions' IDs: `apples` in the
  first folder, `boats` and `ropes` in the second.
  """
  @type ctx :: map()

  @doc "The computer, whose store reads its time from a clock `later/2` moves."
  @spec start!() :: ctx()
  def start! do
    home = SafeRm.make_tmp_dir!("code-messages")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    [orchard, harbour] = for name <- ~w(orchard harbour), do: folder(Path.join(home, name))
    clock = start_supervised!({Agent, fn -> System.os_time(:second) end})
    ctx = open_store(%{path: MachineStore.path(home), clock: clock})

    source = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "claude",
      generation: "binding1",
      executor_id: machine(ctx, :executor_id)
    }

    ctx = Map.merge(ctx, %{source: source, orchard: orchard, harbour: harbour})
    catalog(ctx, {:activate, source})

    for {native, dir} <- [apples: orchard, boats: harbour, ropes: harbour],
        do: seen(ctx, Atom.to_string(native), listed(@titles[native], dir))

    for folder <- ~w(orchard harbour), do: catalog(ctx, {:grant, source, folder, 1})
    ids = Map.new(catalog(ctx, {:list, source, %{}}).rows, &{&1.title, &1.task_id})
    Map.merge(ctx, Map.new(@titles, fn {name, title} -> {name, ids[title]} end))
  end

  defp folder(path) do
    File.mkdir_p!(Path.join(path, ".git"))
    {:ok, [dir]} = Workspace.physical_roots([path])
    dir
  end

  defp listed(title, dir), do: %{title: title, cwd: dir, root: dir, folder_id: Path.basename(dir)}

  @doc "The same store closed and opened anew, as an engine that starts again opens it."
  @spec restart!(ctx()) :: ctx()
  def restart!(ctx) do
    :ok = stop_supervised(:store)
    open_store(ctx)
  end

  defp open_store(ctx) do
    clock = fn -> Agent.get(ctx.clock, & &1) end
    # No turn here has a worker, so its group is gone. The computer is not
    # asked: a process of its own may bear the number.
    gone = fn _group -> {:error, :esrch} end
    opts = [name: nil, path: ctx.path, open?: true, clock: clock, group_check: gone]
    child = {MachineStore, [recover: true] ++ opts}
    Map.put(ctx, :store, start_supervised!(Supervisor.child_spec(child, id: :store)))
  end

  @doc "Move the store's clock on by so many seconds."
  @spec later(ctx(), integer()) :: :ok
  def later(ctx, seconds) when is_integer(seconds), do: Agent.update(ctx.clock, &(&1 + seconds))

  @spec now(ctx()) :: integer()
  def now(ctx), do: Agent.get(ctx.clock, & &1)

  @doc "What the store answers `op`, which it must take."
  @spec machine(ctx(), term()) :: term()
  def machine(ctx, op) do
    {:ok, result} = operation(ctx, op)
    result
  end

  @spec operation(ctx(), term()) :: {:ok, term()} | {:error, term()}
  def operation(ctx, op), do: MachineStore.operation(op, server: ctx.store)

  @spec catalog(ctx(), term()) :: term()
  def catalog(ctx, op), do: machine(ctx, {:catalog, op})

  @doc "The answer of one of the store's message operations."
  @spec message(ctx(), term()) :: {:ok, term()} | {:error, term()}
  def message(ctx, op), do: operation(ctx, {:message, op})

  @doc "List a session as a scan of the CLI's own store found it, ten minutes ago."
  @spec seen(ctx(), String.t(), map()) :: term()
  def seen(ctx, native, fields) when is_binary(native) and is_map(fields) do
    row = %{
      native_id: native,
      native_turn: nil,
      title: native,
      agent: "claude",
      source: "cli",
      model: "native_model",
      holder: "idle",
      quiet: false,
      updated_at: now(ctx) - 600,
      project_id: nil,
      archived: false
    }

    catalog(ctx, {:delta, ctx.source, [Map.merge(row, fields)]})
  end

  @spec open(ctx(), String.t()) :: map()
  def open(ctx, id), do: catalog(ctx, {:open, ctx.source, id})

  @doc """
  A turn Fermix runs on session `id`, and the message that started it, if any.
  With `observe` the store watches the caller as the turn's owner.
  """
  @spec running(ctx(), String.t(), String.t() | nil, map()) :: map()
  def running(ctx, id, message \\ nil, observe \\ %{}) do
    task = open(ctx, id)
    {:ok, {:new, r}} = begin(ctx, id, message, observe)
    :dispatching = machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 4242})
    :running = machine(ctx, {:turn, {:transition, r, {:bound, task.native_id, nil, nil, nil}}})
    r
  end

  @doc "What the store answers the begin of such a turn."
  @spec begin(ctx(), String.t(), String.t() | nil, map()) :: {:ok, term()} | {:error, term()}
  def begin(ctx, id, message \\ nil, observe \\ %{}) do
    task = open(ctx, id)
    turn = "turn-#{System.unique_integer([:positive])}"

    claim = %{
      holder: task.thread_id,
      source: :code,
      roots: [task.root],
      cwd: task.cwd,
      generation: turn,
      actor: "phone",
      home: ctx.source.home,
      owner: ctx.source.owner,
      request_id: message || turn,
      message_id: message,
      digest: turn,
      action: "continue",
      expected_rev: task.revision,
      folder_revision: 2,
      vendor_config: %{},
      profile: ctx.source.generation,
      task_id: id,
      turn_id: turn,
      agent: "claude",
      folder_id: task.folder_id,
      limit: 4
    }

    operation(ctx, {:turn, {:begin, Map.merge(claim, observe)}})
  end

  @doc "The owner stops turn `r`, whose end is yet to come."
  @spec stop(ctx(), map()) :: :stopping
  def stop(ctx, r) do
    revision = open(ctx, r.task_id).revision
    machine(ctx, {:turn, {:transition, r, {:stopping, revision}}})
  end

  @doc "The turn ends and its process is proven gone, so its folder is free again."
  @spec settled(ctx(), map(), String.t(), map()) :: map()
  def settled(ctx, r, outcome \\ "completed", fields \\ %{}) do
    change = machine(ctx, {:turn, {:settle, Map.merge(r, fields), outcome, :release}})
    {:ok, _} = operation(ctx, {:reaped, r.thread_id, r.generation, "worker", 4242})
    change
  end

  @doc "Who sends from turn `r`, as `Store.Messages` takes it."
  @spec sender(map(), map()) :: map()
  def sender(r, binding \\ %{"device" => "phone"}),
    do: %{task_id: r.task_id, turn_id: r.turn_id, binding: binding}
end
