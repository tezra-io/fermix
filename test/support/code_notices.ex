defmodule FermixTestSupport.CodeNotices do
  @moduledoc "One isolated primary, durable device registrations and content-free test events."
  import ExUnit.Callbacks
  import ExUnit.Assertions
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @spec start!() :: map()
  def start! do
    dir = SafeRm.make_tmp_dir!("code-notifications")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    store = CodingStore.start!()
    database = Path.join(dir, "home.db")
    child = {Repo, name: nil, enabled: true, coding_store: store, database_path: database}
    repo = start_supervised!(child)

    opts = [
      repo: repo,
      epoch: 1,
      enabled?: fn -> true end,
      computers: fn -> {:ok, []} end,
      computer_name: "Lab",
      always_on?: false,
      passive: fn v, _ -> %{vendor: v, state: :missing} end
    ]

    %{opts: opts, repo: repo, store: store, path: database, child: child}
  end

  @spec client(map(), atom(), String.t(), String.t() | nil) :: map()
  def client(c, kind, device, binding) do
    id = %{role: :primary, caller: :independent, owner: "main", client: kind, device: device}
    opts = Keyword.put(c.opts, :notice_pairing, binding)
    assert {:ok, s, _} = Service.open(id, opts)
    assert {:ok, :pending} = home(c, {:begin_continue, s, s.window})
    assert {:ok, :granted} = home(c, {:grant_device, s, s.window})
    s
  end

  @spec event(map(), pos_integer(), keyword()) :: map()
  def event(s, seq, opts \\ []) do
    kind = Keyword.get(opts, :kind, "result")
    shown = kind in ~w(result request login)

    record = %{
      kind: kind,
      task_id: Keyword.get(opts, :task, "task#{seq}"),
      turn_id: Keyword.get(opts, :turn, "turn#{seq}"),
      subject: Keyword.get(opts, :subject, "result"),
      revision: Keyword.get(opts, :rev, 1),
      home: s.home,
      owner: s.owner,
      outcome: Keyword.get(opts, :outcome, if(kind == "result", do: "completed")),
      agent: if(shown, do: Keyword.get(opts, :agent, "codex")),
      at: if(shown, do: Keyword.get(opts, :at, 1_750_000_000 + seq)),
      recap: nil
    }

    Map.merge(record, %{seq: seq, event_id: Protocol.digest(record)})
  end

  @doc "Commit one change; `held: ms` is when its alerts start to wait, for an open session."
  @spec publish(map(), pos_integer(), keyword()) :: :ok
  def publish(s, seq, opts \\ []) do
    op = {:change, s.executor_id, event(s, seq, opts), opts[:held]}
    assert {:ok, :accepted} = home(s, op)
    :ok
  end

  @spec home(map(), tuple()) :: term()
  def home(s, op), do: Repo.coding(op, server: s.repo)
  @spec delivery(map(), tuple()) :: term()
  def delivery(s, op), do: home(s, {:delivery, op})
end
