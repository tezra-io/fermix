defmodule FermixTestSupport.PhoneCallGoldens do
  @moduledoc """
  The facts behind the Phone calls goldens (`success.jsonl`, `errors.jsonl`;
  M94 §12): a home whose phone calls are set up and on, a call in progress,
  a call that ended beside one whose end is unconfirmed, a dispatch whose
  answer was lost, and the stop of a call in progress, all on GPT-Live, the
  engine a home that never chose calls with; and a home that calls with Grok
  (M108 §09), with a call that ended beside one whose end is unconfirmed,
  each on Grok, while Talk to Fermix speaks with GPT-Live. Each golden is what
  `Management.PhoneCalls` or `Management.Settings` builds from these invented
  facts, through a ledger of the case's own (`start_repo/0`) and a call
  manager that answers a stop as the real one does for a dialed call
  (`Manager`) and hands the owner's confirmation that a call ended to the
  real call manager over the same ledger, so a golden can only say what the
  engine says.

  Every name, number, id and credential here is invented.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2, on_exit: 1]

  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.Setup.ConfigStore

  @now ~U[2031-05-04 12:00:00.000000Z]
  @dialed_at ~U[2031-05-04 11:58:00.000000Z]
  @caller "+14155550142"
  @destination "+12125550101"
  @username "fermixtrunk01"
  @owner "default"
  @in_progress "pc_0a1b2c3d4e5f"
  @ended "pc_1b2c3d4e5f60"
  @unconfirmed "pc_2c3d4e5f6071"
  @lost "pc_3d4e5f607182"
  # The Grok home's calls, ids of their own, so no two goldens name one call.
  @grok_ids %{ended: "pc_4e5f60718293", unconfirmed: "pc_5f6071829304"}
  @grok "telnyx_credential_grok_v1"
  # The ids Grok's bridge mints and Telnyx gives a call, invented.
  @grok_sessions %{
    ended: "grok_Q2mX0aLwV3nRk8sT1uYcA",
    unconfirmed: "grok_bH7pZ4eN9qJ2wC6vL0tRsg"
  }
  @grok_carrier_calls %{
    ended: "5d0b8f3e-7a21-4c9e-b6f4-2e8a1c7d9f03",
    unconfirmed: "9c4e2a7b-1f86-4d3a-8e5b-6a0f3c2d1e94"
  }
  # What a test host cannot settle for readiness: this engine is the primary,
  # durable memory is on, and the backend a call's turns run on is wired (the
  # test build configures none, `config/test.exs`).
  @host [primary?: true, durable_memory?: true, call_backend?: true]

  defmodule Manager do
    @moduledoc """
    Answers `PhoneCalls.Manager.cancel/3` as the real manager does for a call
    already dialed: it marks the stop on the call's row and answers
    `{:ok, :stopping}`. Every other request is the real manager's
    (`opts[:real]`, which runs no call and reconciles nothing).
    """

    use GenServer

    alias FermixCore.PhoneCalls.Ledger

    def start_link(opts),
      do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call({:cancel, call_id, _owner}, _from, state) do
      {:ok, _row} = Ledger.mark_cancel_requested(call_id, state.now, server: state.repo)
      {:reply, {:ok, :stopping}, state}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.real, request), state}
  end

  @doc "The moment every golden is drawn at."
  @spec now() :: DateTime.t()
  def now, do: @now

  @doc "The ids of the goldens' calls: the GPT-Live home's, or with `:grok`, the Grok home's."
  @spec ids(:gpt_live | :grok) :: %{atom() => String.t()}
  def ids(home \\ :gpt_live)

  def ids(:gpt_live),
    do: %{in_progress: @in_progress, ended: @ended, unconfirmed: @unconfirmed, lost: @lost}

  def ids(:grok), do: @grok_ids

  @doc """
  A ledger of the calling test's own, supervised by it, with the calls of
  `world`: `:empty`, `:in_progress` (a call connected and talking), `:history`
  (a call that ended, then one whose end is unconfirmed) or `:lost` (a
  dispatch whose answer was lost). Answers the options `Management.PhoneCalls`
  takes, a call manager named in them that answers a stop. `{:grok, kind}` is
  the Grok home's: `:empty`, or `:history`, its two calls on Grok.
  """
  @spec world(:empty | :in_progress | :history | :lost | {:grok, :empty | :history}) ::
          keyword()
  def world({:grok, kind}) when kind in [:empty, :history],
    do: :grok |> start_world(kind) |> Keyword.put(:config, config(:grok))

  def world(kind) when kind in [:empty, :in_progress, :history, :lost],
    do: start_world(:gpt_live, kind)

  defp start_world(home, kind) do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-phone-goldens-#{unique}.db")
    repo = :"phone_goldens_repo_#{unique}"
    manager = :"phone_goldens_manager_#{unique}"
    real = :"phone_goldens_real_manager_#{unique}"
    registry = :"phone_goldens_registry_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    start_supervised!({Registry, keys: :unique, name: registry}, id: registry)
    seed(home, kind, repo)
    live_worker(kind, registry)
    start_supervised!(real_manager(real, repo), id: real)
    start_supervised!({Manager, name: manager, repo: repo, now: @now, real: real}, id: manager)

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    [
      repo: repo,
      manager: manager,
      registry: registry,
      now: @now,
      owner_id: @owner,
      config: config(),
      readiness: @host ++ [api_key?: true, sip_password?: true]
    ]
  end

  # The call in progress has a worker: a process registered under its id in
  # the world's call registry, as `PhoneCalls.Call` registers.
  defp live_worker(:in_progress, registry) do
    worker = {Agent, fn -> {:ok, _owner} = Registry.register(registry, @in_progress, nil) end}
    start_supervised!(worker, id: {:phone_goldens_worker, registry})
  end

  defp live_worker(_kind, _registry), do: :ok

  # The real call manager over the world's ledger: it runs no call (nothing is
  # admitted through it), reconciles nothing at boot and arms no timer.
  defp real_manager(name, repo) do
    {FermixCore.PhoneCalls.Manager,
     name: name,
     repo: repo,
     call_module: FermixCore.PhoneCalls.Call,
     hangup: fn _row -> :ok end,
     now_fn: fn -> @now end,
     reconcile: false,
     timer_enabled: false}
  end

  @doc """
  The section as the goldens' home holds it: on, with every setting made, on
  GPT-Live, which a home that never chose calls with; with `:grok`, the Grok
  home's, in Grok's default voice.
  """
  @spec config(:gpt_live | :grok) :: Config.t()
  def config(home \\ :gpt_live)

  def config(:gpt_live),
    do: %Config{enabled: true, voice: "marin", caller_number: @caller, sip_username: @username}

  def config(:grok) do
    %Config{
      enabled: true,
      engine: "xai_realtime",
      voice: "eve",
      caller_number: @caller,
      sip_username: @username
    }
  end

  @doc """
  The settings snapshot of the goldens' home: phone calls set up and on, the
  trunk password and the calling engine's key stored, and Talk to Fermix on
  the other engine: on Grok for the GPT-Live home, on GPT-Live for the Grok
  home (`:grok`).
  """
  @spec snapshot(:gpt_live | :grok) :: map()
  def snapshot(home \\ :gpt_live) do
    %Config{} = config = config(home)
    phone = Config.to_keyword(%{config | sip_password: "invented-trunk-password"})
    {provider, key} = home_key(home)

    Map.update(ConfigStore.current_snapshot(), :fermix_core, [], fn core ->
      providers = Keyword.get(core, :providers, [])
      stored = providers |> Keyword.get(provider, []) |> Keyword.put(:api_key, key)

      core
      |> Keyword.put(:phone_calls, phone)
      |> Keyword.put(:providers, Keyword.put(providers, provider, stored))
      |> Keyword.put(:realtime, talk_to_fermix(home))
    end)
  end

  defp home_key(:gpt_live), do: {:openai, "sk-invented-key"}
  defp home_key(:grok), do: {:xai, "xai-invented-key"}

  defp talk_to_fermix(:gpt_live),
    do: [enabled: true, engine: "xai_realtime", model: "grok-voice-3.0", voice: "eve"]

  defp talk_to_fermix(:grok),
    do: [enabled: true, engine: "openai_live", model: "gpt-live-1", voice: "marin"]

  @doc "The readiness inputs a section golden reads its host by."
  @spec host() :: keyword()
  def host, do: @host

  defp seed(_home, :empty, _repo), do: :ok
  defp seed(:grok, :history, repo), do: seed_grok_history(repo)
  defp seed(:gpt_live, kind, repo), do: seed(kind, repo)

  defp seed(:in_progress, repo) do
    admit!(repo, @in_progress, "main-golden-1")

    {:ok, _row} =
      Ledger.claim_dispatch(@in_progress, CarrierProfile.default(), @dialed_at, server: repo)

    {:ok, _row} = Ledger.record_session(@in_progress, "sess_golden_1", @dialed_at, server: repo)
    {:ok, _row} = Ledger.advance(@in_progress, "active", @dialed_at, server: repo)
    {:ok, _row} = Ledger.record_usage(@in_progress, %{"seconds" => 41}, 41, server: repo)
    :ok
  end

  defp seed(:history, repo) do
    admit!(repo, @ended, "main-golden-2")

    {:ok, _row} =
      Ledger.claim_dispatch(@ended, CarrierProfile.default(), @dialed_at, server: repo)

    {:ok, _row} = Ledger.record_session(@ended, "sess_golden_2", @dialed_at, server: repo)

    {:ok, _row} =
      Ledger.terminalize(
        @ended,
        "ended",
        %{
          ended_at: @dialed_at,
          outcome: "options",
          voice_seconds: 95,
          usage_state: "voice_duration_confirmed",
          backend_usage: %{"cost_usd" => 0.0042}
        },
        server: repo
      )

    admit!(repo, @unconfirmed, "main-golden-3")

    {:ok, _row} =
      Ledger.claim_dispatch(@unconfirmed, CarrierProfile.default(), @now, server: repo)

    {:ok, _row} = Ledger.record_session(@unconfirmed, "sess_golden_3", @now, server: repo)

    {:ok, _row} =
      Ledger.terminalize(@unconfirmed, "closure_unconfirmed", %{ended_at: @now}, server: repo)

    :ok
  end

  defp seed(:lost, repo) do
    admit!(repo, @lost, "main-golden-4")
    {:ok, _row} = Ledger.claim_dispatch(@lost, CarrierProfile.default(), @dialed_at, server: repo)

    {:ok, _row} =
      Ledger.terminalize(@lost, "dispatch_unknown", %{ended_at: @dialed_at}, server: repo)

    :ok
  end

  # A Grok call that ended, then one Fermix hung up on that Telnyx never
  # acknowledged, each with the bridge's session id and Telnyx's call id.
  defp seed_grok_history(repo) do
    profile = CarrierProfile.fetch!(@grok)
    %{ended: ended, unconfirmed: unconfirmed} = @grok_ids

    admit!(repo, ended, "main-golden-5", profile)
    {:ok, _row} = Ledger.claim_dispatch(ended, profile, @dialed_at, server: repo)
    grok_session!(repo, ended, :ended, @dialed_at)

    {:ok, _row} =
      Ledger.terminalize(
        ended,
        "ended",
        %{
          ended_at: @dialed_at,
          outcome: "finished",
          voice_seconds: 128,
          usage_state: "voice_duration_confirmed"
        },
        server: repo
      )

    admit!(repo, unconfirmed, "main-golden-6", profile)
    {:ok, _row} = Ledger.claim_dispatch(unconfirmed, profile, @now, server: repo)
    grok_session!(repo, unconfirmed, :unconfirmed, @now)
    {:ok, _row} = Ledger.consume(unconfirmed, :cleanup_attempts, server: repo)

    {:ok, _row} =
      Ledger.terminalize(unconfirmed, "closure_unconfirmed", %{ended_at: @now}, server: repo)

    :ok
  end

  defp grok_session!(repo, id, which, at) do
    {:ok, _row} =
      Ledger.record_session(id, Map.fetch!(@grok_sessions, which), at,
        server: repo,
        carrier_call_id: Map.fetch!(@grok_carrier_calls, which)
      )
  end

  defp admit!(repo, id, request_id, profile \\ CarrierProfile.default()) do
    brief = brief()

    attrs = %{
      id: id,
      request_id: request_id,
      owner_id: @owner,
      authorization: "direct",
      origin_kind: "chat",
      delivery_mode: "origin",
      platform: "telegram",
      destination: "40017",
      mandate: Brief.to_map(brief),
      mandate_hash: Brief.hash(brief),
      model: profile.model,
      voice: Config.default_voice(profile),
      prompt_version: "phone-golden-1",
      carrier_profile: profile.id
    }

    {:ok, {:admitted, _row}} = Ledger.admit(attrs, @dialed_at, server: repo)
    :ok
  end

  defp brief do
    params = %{
      "destination" => @destination,
      "destination_kind" => "business",
      "number_source" => "The bistro's own website.",
      "contact_name" => "Calloway Bistro",
      "timezone" => "America/New_York",
      "goal" => "Ask for a table for two on Saturday at 19:30.",
      "completion_criteria" => ["The host confirms a table for two at 19:30."]
    }

    {:ok, brief} = Brief.new(params, caller_number: @caller, now: @dialed_at)
    brief
  end
end
