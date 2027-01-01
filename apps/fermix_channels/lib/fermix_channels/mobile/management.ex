defmodule FermixChannels.Mobile.Management do
  @moduledoc """
  Daemon-facing management facade for mobile pairing and paired devices.

  The core daemon resolves this module at runtime, keeping `fermix_core` free
  of a compile-time dependency on channel internals. Pairing secrets appear
  only inside the pairing URI: the v0 verbs render it as a terminal QR, and
  `pair_start/1` returns it once beside the session for a client to render.

  Two families share the builders below. The v0 verbs (`begin_pairing/1`,
  `await_pairing/3`, `decide_pairing/3`, `cancel_pairing/2`, `list_devices/1`,
  `revoke_device/2`, `health/1`) serve the legacy control socket for one more
  release. The v1 provider functions (`pair_start/1`, `pair_get/2`,
  `pair_decide/3`, `pair_cancel/2`, `devices_list/1`, `devices_revoke/2`,
  `status/1`) answer atom-keyed facts; `FermixCore.Management.Mobile` turns
  them into wire JSON and owns every sentence. A device row names its kind
  (M75 §3): a phone or a desktop.

  The phone channel's two switches are live: once core has written one,
  `apply_enabled/2` or `apply_iroh/2` has the transport brought to whom the
  home serves now (`Mobile.Served`), at once (M51 §5.5). The port, the
  address and the announcement are still read when the subtree starts.

  The subtree carries the home's computers too, and runs for them alone while
  the phone channel is off. So a phone's verbs and facts gate on phones being
  served, the switch on and the subtree running, never on either alone; the
  paired devices, which are a file, are listed and revoked from that file
  while the subtree is not running, and a computer is linked whatever the
  phone's switches say.
  """

  require Logger

  alias Fermix.CLI.TerminalQR
  alias FermixChannels.Mobile.AppAttest
  alias FermixChannels.Mobile.Attestation
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Discovery
  alias FermixChannels.Mobile.Identity
  alias FermixChannels.Mobile.Iroh.Helper
  alias FermixChannels.Mobile.Listener
  alias FermixChannels.Mobile.MdnsAdvertiser
  alias FermixChannels.Mobile.PairManager
  alias FermixChannels.Mobile.Protocol
  alias FermixChannels.Mobile.Push.Config, as: PushConfig
  alias FermixChannels.Mobile.Push.PigeonDispatcher
  alias FermixChannels.Mobile.Served
  alias FermixChannels.Mobile.Session
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixCore.Computers.Store, as: ComputerStore
  alias FermixCore.Readiness
  alias FermixCore.Setup.ConfigStore

  @max_wait_ms 120_000
  # How long a pairing link waits for a remote rail still starting: well under
  # the 10 s a client gives `mobile.pair.start`, which also opens the window and
  # reads discovery.
  @rail_wait_ms 5_000
  @max_listed_devices 64
  @v0_device_fields [:device_id, :name, :created_at, :last_seen]
  @open_states [:awaiting_scan, :awaiting_decision]
  @refused_states [:attestation, :attestation_unavailable, :platform_unsupported]

  @type session_state ::
          :awaiting_scan
          | :awaiting_decision
          | :approved
          | :denied
          | :expired
          | :cancelled
          | :failed
  @type request_view :: %{
          device_name: String.t(),
          model: String.t(),
          platform: String.t(),
          app_version: String.t(),
          sas: String.t(),
          build_role: :development | :release | nil,
          boot_state: %{verified: true, locked: true} | nil,
          attestation: :verified | :app_attest | {:app_attest, AppAttest.environment()}
        }
  @type session :: %{
          session_id: String.t(),
          state: session_state(),
          ttl_ms: non_neg_integer() | nil,
          request: request_view() | nil,
          outcome: nil | %{device_id: String.t()} | %{reason: :denied | :timeout | :cancelled},
          failure:
            nil
            | %{reason: :device_disconnected}
            | %{reason: PairManager.refusal_reason(), check: atom()}
        }
  @type device_row :: %{
          device_id: String.t(),
          name: String.t(),
          model: String.t(),
          kind: :phone | :desktop,
          platform: String.t() | nil,
          signer_role: :development | :release | nil,
          boot_state: %{verified: true, locked: true} | nil,
          push_registered: boolean(),
          created_at: String.t(),
          last_seen: String.t() | nil
        }
  @type status :: %{
          enabled: boolean(),
          started: boolean(),
          refused: boolean(),
          refusal: nil | :memory_disabled | :identity | :attachment_manifest | :trust_store,
          hold: nil | :setup,
          listener: %{
            status: :ready | :down | :unavailable,
            reason: nil | Listener.failure(),
            port: :inet.port_number(),
            bind: String.t(),
            candidates: [String.t()]
          },
          mdns: :advertising | :disabled | :down,
          tailnet: %{detected: boolean(), candidates: [String.t()]},
          identity: %{present: boolean(), fingerprint: String.t() | nil},
          remote: Helper.status() | %{state: :off},
          apns: %{
            enabled: boolean(),
            credentials: :ready | :missing,
            delivery: :ready | :degraded | :down,
            reason: nil | :connecting | :connect_failed | :connection_lost
          },
          push_relay: DeviceRegistry.push_relay(),
          paired_devices: non_neg_integer(),
          protocol_version: pos_integer(),
          pairing: nil | %{session_id: String.t(), state: session_state()}
        }
  @type refusal ::
          :mobile_disabled
          | :mobile_surface_refused
          | :mobile_waiting_for_setup
          | :mobile_not_started
  @type start_error ::
          refusal()
          | :pairing_active
          | :identity_unavailable
          | :device_store_unavailable
          | :listener_unavailable
          | term()

  @spec begin_pairing() :: {:ok, map()} | {:error, term()}
  def begin_pairing, do: begin_pairing([])

  @doc false
  @spec begin_pairing(keyword()) :: {:ok, map()} | {:error, term()}
  def begin_pairing(opts) when is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, window} <- invoke(opts, :open_pair, &PairManager.open/1, [manager]) do
      finish_pairing_setup(window, manager, opts)
    end
  end

  defp finish_pairing_setup(window, manager, opts) do
    listener = Keyword.get(opts, :listener, Listener)

    result =
      with {:ok, {_bind, port}} <-
             invoke(opts, :listener_info, &Listener.listener_info/1, [listener]),
           {:ok, candidates} <- discover(opts),
           {:ok, uri} <- pairing_uri(window, candidates, port, opts),
           {:ok, qr} <- TerminalQR.render(uri) do
        {:ok,
         %{
           session_id: window.session_id,
           uri: uri,
           qr: qr,
           expires_in_s: expires_in_seconds(window)
         }}
      end

    cleanup_failed_setup(result, window.session_id, manager, opts)
  end

  defp cleanup_failed_setup({:ok, _result} = result, _session_id, _manager, _opts), do: result

  defp cleanup_failed_setup({:error, reason}, session_id, manager, opts) do
    case invoke(opts, :cancel_pair, &PairManager.cancel/2, [manager, session_id]) do
      :ok -> {:error, reason}
      {:error, cleanup} -> {:error, {:pairing_setup_cleanup_failed, reason, cleanup}}
      other -> {:error, {:invalid_pairing_cleanup_reply, reason, other}}
    end
  end

  @spec await_pairing(String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def await_pairing(session_id, timeout_ms), do: await_pairing(session_id, timeout_ms, [])

  @doc false
  @spec await_pairing(String.t(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def await_pairing(session_id, timeout_ms, opts)
      when is_binary(session_id) and session_id != "" and
             is_integer(timeout_ms) and timeout_ms in 1..@max_wait_ms and is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, request} <-
           invoke(opts, :await_request, &PairManager.await_request/3, [
             manager,
             session_id,
             timeout_ms
           ]) do
      {:ok, Map.take(request, [:name, :model, :sas])}
    end
  end

  @spec decide_pairing(String.t(), boolean()) :: {:ok, map()} | {:error, term()}
  def decide_pairing(session_id, approved?), do: decide_pairing(session_id, approved?, [])

  @doc false
  @spec decide_pairing(String.t(), boolean(), keyword()) :: {:ok, map()} | {:error, term()}
  def decide_pairing(session_id, true, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, device} <-
           invoke(opts, :approve_pair, &PairManager.approve/2, [manager, session_id]) do
      {:ok,
       %{
         approved: true,
         device_id: value(device, :device_id),
         name: value(device, :name)
       }}
    end
  end

  def decide_pairing(session_id, false, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         :ok <- invoke(opts, :deny_pair, &PairManager.deny/2, [manager, session_id]) do
      {:ok, %{approved: false}}
    end
  end

  @spec cancel_pairing(String.t()) :: {:ok, %{cancelled: true}} | {:error, term()}
  def cancel_pairing(session_id), do: cancel_pairing(session_id, [])

  @doc false
  @spec cancel_pairing(String.t(), keyword()) ::
          {:ok, %{cancelled: true}} | {:error, term()}
  def cancel_pairing(session_id, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         :ok <- invoke(opts, :cancel_pair, &PairManager.cancel/2, [manager, session_id]) do
      {:ok, %{cancelled: true}}
    end
  end

  @spec list_devices() :: {:ok, %{devices: [map()]}} | {:error, term()}
  def list_devices, do: list_devices([])

  @doc false
  @spec list_devices(keyword()) :: {:ok, %{devices: [map()]}} | {:error, term()}
  def list_devices(opts) when is_list(opts) do
    with {:ok, devices} <- paired_devices(opts) do
      {:ok, %{devices: Enum.map(devices, &public_device/1)}}
    end
  end

  @spec revoke_device(String.t()) :: {:ok, %{device_id: String.t()}} | {:error, term()}
  def revoke_device(device_id), do: revoke_device(device_id, [])

  @doc false
  @spec revoke_device(String.t(), keyword()) ::
          {:ok, %{device_id: String.t()}} | {:error, term()}
  def revoke_device(device_id, opts)
      when is_binary(device_id) and device_id != "" and is_list(opts),
      do: revoke(device_id, opts)

  @doc "Open one pairing window and return its session with the one-time pairing URI."
  @spec pair_start() :: {:ok, %{session: session(), uri: String.t()}} | {:error, start_error()}
  def pair_start, do: pair_start([])

  @doc false
  @spec pair_start(keyword()) ::
          {:ok, %{session: session(), uri: String.t()}} | {:error, start_error()}
  def pair_start(opts) when is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, window} <- open_window(manager, opts),
         {:ok, uri} <- start_uri(window, manager, opts),
         {:ok, record} <- read_session(manager, window.session_id, opts) do
      {:ok, %{session: session_view(record), uri: uri}}
    end
  end

  @doc "The pairing session as it stands, open or retained after it finished."
  @spec pair_get(String.t()) :: {:ok, session()} | {:error, refusal() | term()}
  def pair_get(session_id), do: pair_get(session_id, [])

  @doc false
  @spec pair_get(String.t(), keyword()) :: {:ok, session()} | {:error, refusal() | term()}
  def pair_get(session_id, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, record} <- read_session(manager, session_id, opts) do
      {:ok, session_view(record)}
    end
  end

  @doc """
  Approve or deny the phone waiting on this session and return the session.

  A session that already finished answers unchanged: the decision came too
  late, and the view says how the ceremony ended instead.
  """
  @spec pair_decide(String.t(), boolean()) :: {:ok, session()} | {:error, refusal() | term()}
  def pair_decide(session_id, approved?), do: pair_decide(session_id, approved?, [])

  @doc false
  @spec pair_decide(String.t(), boolean(), keyword()) ::
          {:ok, session()} | {:error, refusal() | term()}
  def pair_decide(session_id, approved?, opts)
      when is_binary(session_id) and session_id != "" and is_boolean(approved?) and
             is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, record} <- read_session(manager, session_id, opts) do
      decide_record(record, approved?, manager, opts)
    end
  end

  @doc "Close an open session as cancelled; a finished one answers unchanged."
  @spec pair_cancel(String.t()) :: {:ok, session()} | {:error, refusal() | term()}
  def pair_cancel(session_id), do: pair_cancel(session_id, [])

  @doc false
  @spec pair_cancel(String.t(), keyword()) :: {:ok, session()} | {:error, refusal() | term()}
  def pair_cancel(session_id, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    with :ok <- require_serving(opts),
         {:ok, record} <- read_session(manager, session_id, opts) do
      cancel_record(record, manager, opts)
    end
  end

  @doc "Paired devices, oldest first, from the stored file while the channel is not running."
  @spec devices_list() :: {:ok, [device_row()]} | {:error, term()}
  def devices_list, do: devices_list([])

  @doc false
  @spec devices_list(keyword()) :: {:ok, [device_row()]} | {:error, term()}
  def devices_list(opts) when is_list(opts) do
    with {:ok, devices} <- paired_devices(opts) do
      {:ok, oldest_rows(devices)}
    end
  end

  @doc "Revoke one paired device and close its live socket; from the file while not running."
  @spec devices_revoke(String.t()) ::
          {:ok, %{device_id: String.t()}} | {:error, refusal() | :device_not_found | term()}
  def devices_revoke(device_id), do: devices_revoke(device_id, [])

  @doc false
  @spec devices_revoke(String.t(), keyword()) ::
          {:ok, %{device_id: String.t()}} | {:error, refusal() | :device_not_found | term()}
  def devices_revoke(device_id, opts)
      when is_binary(device_id) and device_id != "" and is_list(opts),
      do: revoke(device_id, opts)

  @doc """
  The mobile channel's facts. With the channel off, the surface refused this
  boot, or the subtree not started yet, it always answers, from configuration,
  the recorded boot refusal and the identity files alone, with no process
  call, bar readiness where this boot held the channel for setup. While the
  channel runs, a read that fails is an error rather than an empty fact.
  `hold` is `:setup` while the channel is on and this boot held it for setup
  that still is not finished. `push_relay` is whether Fermix's push relay could
  be reached when a push to an Android phone last ended (`:unknown` until one
  has, and while the channel is not running; `DeviceRegistry.push_relay/1`).
  """
  @spec status() :: {:ok, status()} | {:error, term()}
  def status, do: status([])

  @doc false
  @spec status(keyword()) :: {:ok, status()} | {:error, term()}
  def status(opts) when is_list(opts) do
    config = mobile_config(opts)
    refusal = surface_refusal(opts)
    started? = refusal == :none and serving_phones?(config, opts)

    with {:ok, runtime} <- runtime_facts(started?, config, opts) do
      {:ok,
       Map.merge(runtime, %{
         enabled: enabled?(config),
         started: started?,
         refused: refusal != :none,
         refusal: refusal_fact(refusal),
         hold: hold_fact(enabled?(config) and not started? and refusal == :none, opts),
         identity: identity_fact(opts),
         remote: remote_fact(started? and Served.remote_phones?(config), opts),
         apns: apns_status(Keyword.get(config, :push, enabled: false), started?, opts),
         protocol_version: Protocol.protocol_version()
       })}
    end
  end

  @doc """
  Turns the phone channel on or off while the daemon runs, after core has
  written the switch (`FermixCore.Management.Settings`): the transport is
  brought to whom the home serves now (`Mobile.Served.align/1`), and this
  answers what that did for phones. On: `:started` once the subtree runs, and
  `:not_started` when its start came back empty (the admission check refused
  it and recorded why). Off: `:stopped`, whether the subtree stopped or stays
  up for the home's computers with the phone's own carriers down. A boot that
  registered no subtree has nothing to start: `{:error, :waiting_for_setup}`
  while setup still is not finished, and `{:error, :not_ready}` once it is,
  when the next start runs it. `:align` replaces the alignment in a test.
  """
  @spec apply_enabled(boolean(), keyword()) ::
          {:ok, :started | :not_started | :stopped}
          | {:error, :waiting_for_setup | :not_ready | term()}
  def apply_enabled(enabled?, opts \\ []) when is_boolean(enabled?) and is_list(opts),
    do: opts |> align() |> phones_follow(enabled?) |> name_what_it_waits_for(opts)

  defp phones_follow({:ok, %{transport: true}}, true), do: {:ok, :started}
  defp phones_follow({:ok, %{transport: false}}, true), do: {:ok, :not_started}
  defp phones_follow({:ok, _alignment}, false), do: {:ok, :stopped}
  defp phones_follow({:error, :not_ready}, false), do: {:ok, :stopped}
  defp phones_follow({:error, _reason} = error, _enabled?), do: error

  defp name_what_it_waits_for({:error, :not_ready}, opts) do
    if held_for_setup?(opts), do: {:error, :waiting_for_setup}, else: {:error, :not_ready}
  end

  defp name_what_it_waits_for(reply, _opts), do: reply

  @doc """
  Turns the phone channel's reach from anywhere on or off while the daemon
  runs, after core has written the switch, as `apply_enabled/2` does the
  channel. On: `:started` once the rail runs, and `:not_started` when its
  start came back empty. Off: `:stopped`, whether the rail stopped or stays
  up for the home's computers, the phones' sessions on it ended.
  `{:error, :not_ready}` is a subtree that is not running, so there is no
  rail to move; it reads the switch when it starts.
  """
  @spec apply_iroh(boolean(), keyword()) ::
          {:ok, :started | :not_started | :stopped} | {:error, :not_ready | term()}
  def apply_iroh(on?, opts \\ []) when is_boolean(on?) and is_list(opts),
    do: opts |> align() |> rail_follows(on?)

  defp rail_follows({:ok, %{rail: true}}, true), do: {:ok, :started}
  defp rail_follows({:ok, %{transport: true}}, true), do: {:ok, :not_started}
  defp rail_follows({:ok, %{transport: false}}, true), do: {:error, :not_ready}
  defp rail_follows({:ok, _alignment}, false), do: {:ok, :stopped}
  defp rail_follows({:error, :not_ready}, false), do: {:ok, :stopped}
  defp rail_follows({:error, _reason} = error, _on?), do: error

  defp align(opts), do: Keyword.get(opts, :align, &Served.align/0).()

  @doc """
  Whether a phone is paired here (M106 §8, D3): the phones' channel is on,
  and its paired devices hold a phone whose pairing completed. The home's
  computers are no phones. A phone approved that never said `hello` is a
  pairing still in progress (the store replaces such a row when the same
  phone is approved again), so it does not count; a phone not seen for weeks
  does, since a row written while it is away reaches it at its next
  connection. The one answer for the daemon and a tree-less CLI alike: the
  running store while the channel runs, the stored file while it does not.
  A store that cannot be read answers false and is logged. Seams: `:config`,
  `:root`, `:whereis`, `:device_store`, `:list_devices`.
  """
  @spec phone_paired?(keyword()) :: boolean()
  def phone_paired?(opts \\ []) when is_list(opts) do
    enabled?(mobile_config(opts)) and
      any_device?(
        opts,
        &(phone?(&1) and not is_nil(value(&1, :last_seen))),
        "whether a phone is paired"
      )
  end

  @doc """
  Whether a computer of this home is linked here (M106 §8, D9): its paired
  devices hold a computer, connected now or not, since a row written while it
  is away reaches the Mac chat at its next connection, and whatever the phone
  channel's switches say, since a computer's link is none of theirs
  (`Mobile.Served`). These rows are the home's own record of its computers
  (`Home.Link.computer_rows/0` reads the same ones, with whether each is
  connected). Read as `phone_paired?/1` reads, so the daemon and a tree-less
  CLI give one answer; seams as there, bar `:config`.
  """
  @spec computer_linked?(keyword()) :: boolean()
  def computer_linked?(opts \\ []) when is_list(opts),
    do: any_device?(opts, &(value(&1, :kind) == :desktop), "whether a computer is linked")

  defp any_device?(opts, counts?, question) do
    case paired_devices(opts) do
      {:ok, devices} ->
        Enum.any?(devices, counts?)

      {:error, reason} ->
        Logger.warning("#{question} could not be read, so none counts: #{inspect(reason)}")
        false
    end
  end

  @doc "Fail-closed health for the runtime mobile channel adapter."
  @spec health() :: {:ok, map()} | {:error, term()}
  def health, do: health([])

  @doc false
  @spec health(keyword()) :: {:ok, map()} | {:error, term()}
  def health(opts) when is_list(opts) do
    config = mobile_config(opts)

    with :ok <- require_enabled(config),
         :ok <- require_started(opts),
         :ok <- require_listener(opts),
         :ok <- require_identity(opts),
         {:ok, count} <- paired_device_count(opts) do
      {:ok, %{listener: :ready, identity: :ready, paired_devices: count}}
    end
  end

  # A refused trust store keeps the whole mobile subtree from starting, so every
  # probe below would report processes that were never meant to run. Name the
  # boot refusal instead of the `:noproc` it causes.
  defp require_started(opts) do
    case surface_refusal(opts) do
      :none -> :ok
      {:error, reason} -> {:error, {:mobile_surface_refused, reason}}
    end
  end

  # The pairing verbs' gate: phones are served while their switch is on and
  # the subtree runs. Otherwise the refusal is named before any process call:
  # the switch off, where a subtree may still run for the home's computers, a
  # surface refused, one this boot held for setup that still is not finished,
  # or one turned on that has not started. Without the gate these surfaced as
  # raw `{:dependency_exit, _, {:noproc, _}}` tuples.
  defp require_serving(opts) do
    config = mobile_config(opts)

    cond do
      serving_phones?(config, opts) -> :ok
      not enabled?(config) -> {:error, :mobile_disabled}
      surface_refusal(opts) != :none -> {:error, :mobile_surface_refused}
      held_for_setup?(opts) -> {:error, :mobile_waiting_for_setup}
      true -> {:error, :mobile_not_started}
    end
  end

  # A boot whose setup was not finished registers no transport, the phone among
  # them, and the next boot holds it again until setup is finished: then a
  # restart starts nothing, and setup is what the channel waits for. What this
  # boot held is the channels application's record; readiness is read live, as
  # the boot read it. `:held_at_boot` and `:setup_ready` replace the two reads
  # in a test.
  defp held_for_setup?(opts) do
    held = Keyword.get(opts, :held_at_boot, &FermixChannels.Application.held_at_boot/0).()
    MobileSupervisor in held and not setup_ready?(opts)
  end

  defp setup_ready?(opts), do: Keyword.get(opts, :setup_ready, &Readiness.ready?/0).()

  defp hold_fact(true, opts), do: if(held_for_setup?(opts), do: :setup, else: nil)
  defp hold_fact(false, _opts), do: nil

  defp surface_refusal(opts) do
    store = Keyword.get(opts, :device_store, DeviceStore)
    Keyword.get(opts, :refusal, &MobileSupervisor.refusal/1).(store)
  end

  defp refusal_fact(:none), do: nil
  defp refusal_fact({:error, reason}), do: MobileSupervisor.refusal_word(reason)

  # An enabled flag is not a running channel, and a running subtree is not a
  # phone's: it runs for the home's computers too. Phones are served while
  # both hold (`Mobile.Supervisor.serving_phones?/1`, of this call's config).
  defp serving_phones?(config, opts), do: enabled?(config) and subtree_started?(opts)

  # The running subtree is its supervisor (`Mobile.Supervisor.running?/1`): what
  # decides whether the trust store is asked or its file read.
  defp subtree_started?(opts),
    do: MobileSupervisor.running?(Keyword.get(opts, :whereis, &GenServer.whereis/1))

  # The identity guard reads the trust store to tell a first pairing from a
  # lost identity, so a store it cannot read is named for the store, not for
  # an identity that may well be intact.
  defp open_window(manager, opts) do
    case invoke(opts, :open_pair, &PairManager.open/1, [manager]) do
      {:ok, window} ->
        {:ok, window}

      {:error, {:identity, {:device_store_unavailable, reason}}} ->
        logged_refusal(:device_store_unavailable, reason)

      {:error, {:identity, reason}} ->
        logged_refusal(:identity_unavailable, reason)

      {:error, {:listener, reason}} ->
        logged_refusal(:listener_unavailable, reason)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The client's sentence says "see the daemon log", so the specific reason
  # is written there before it collapses into the word the client switches on.
  defp logged_refusal(kind, reason) do
    Logger.error("mobile pairing could not start (#{kind}): #{inspect(reason)}")
    {:error, kind}
  end

  defp start_uri(window, manager, opts) do
    result =
      with {:ok, port} <- served_port(opts),
           {:ok, candidates} <- discover(opts) do
        pairing_uri(window, candidates, port, opts)
      end

    cleanup_failed_setup(result, window.session_id, manager, opts)
  end

  defp served_port(opts) do
    listener = Keyword.get(opts, :listener, Listener)

    case invoke(opts, :listener_info, &Listener.listener_info/1, [listener]) do
      {:ok, {_bind, port}} -> {:ok, port}
      {:error, reason} -> logged_refusal(:listener_unavailable, reason)
    end
  end

  defp read_session(manager, session_id, opts) do
    case invoke(opts, :pair_session, &PairManager.session/2, [manager, session_id]) do
      {:ok, record} -> {:ok, record}
      :unknown -> {:error, :unknown_pairing_session}
      {:error, reason} -> {:error, reason}
    end
  end

  defp session_view_after(manager, session_id, opts) do
    with {:ok, record} <- read_session(manager, session_id, opts) do
      {:ok, session_view(record)}
    end
  end

  defp decide_record(%{status: :awaiting_scan}, _approved?, _manager, _opts),
    do: {:error, :request_missing}

  defp decide_record(%{status: :awaiting_decision} = record, approved?, manager, opts) do
    case decision_call(record.session_id, approved?, manager, opts) do
      :ok -> session_view_after(manager, record.session_id, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp decide_record(record, _approved?, _manager, _opts), do: {:ok, session_view(record)}

  # A window that closed between the read and the decision (its time ran out,
  # or the phone was gone at approval) is not an error here: the retained
  # session read next says how the ceremony ended.
  defp decision_call(session_id, true, manager, opts) do
    case invoke(opts, :approve_pair, &PairManager.approve/2, [manager, session_id]) do
      {:ok, _device} -> :ok
      {:error, :device_disconnected} -> :ok
      {:error, :session_not_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp decision_call(session_id, false, manager, opts) do
    case invoke(opts, :deny_pair, &PairManager.deny/2, [manager, session_id]) do
      :ok -> :ok
      {:error, :session_not_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp cancel_record(%{status: status} = record, manager, opts) when status in @open_states do
    case invoke(opts, :cancel_pair, &PairManager.cancel/2, [manager, record.session_id]) do
      :ok -> session_view_after(manager, record.session_id, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp cancel_record(record, _manager, _opts), do: {:ok, session_view(record)}

  defp session_view(record) do
    %{
      session_id: record.session_id,
      state: session_state(record.status),
      ttl_ms: record.remaining_ms,
      request: request_view(record.request),
      outcome: session_outcome(record),
      failure: session_failure(record)
    }
  end

  defp session_state(:device_disconnected), do: :failed
  defp session_state(status) when status in @refused_states, do: :failed
  defp session_state(status), do: status

  # The words are the pair manager's, so the phone's `pair_denied` and this
  # view name each ending the same way.
  defp session_outcome(%{status: :approved, device_id: device_id}), do: %{device_id: device_id}

  defp session_outcome(%{status: status}) when status in [:denied, :expired, :cancelled],
    do: %{reason: PairManager.outcome_reason(status)}

  defp session_outcome(_record), do: nil

  defp session_failure(%{status: :device_disconnected}),
    do: %{reason: PairManager.outcome_reason(:device_disconnected)}

  # A refused attestation names the check that refused it (M51 section 6.2).
  defp session_failure(%{status: status, refusal: %{check: check}})
       when status in @refused_states,
       do: %{reason: PairManager.outcome_reason(status), check: check}

  defp session_failure(_record), do: nil

  # What the phone's verified proof says of it (M51 D3, M19 §6.5): no request
  # reaches the owner unverified, and the platform is the one its proof
  # verified as. An Android phone's proof says its boot is verified and
  # locked; an iPhone's says nothing of its boot.
  defp request_view(nil), do: nil

  defp request_view(request) do
    %{
      device_name: request.name,
      model: request.model,
      platform: request.platform,
      app_version: request.app_version,
      sas: request.sas,
      build_role: build_role(request.attestation),
      boot_state: boot_state(request.attestation),
      attestation: proof(request.attestation)
    }
  end

  # An iPhone before iOS 27 names no build. Its role then rests on Apple's
  # environment alone, which a build signed by a developer may set to
  # production, so the owner is told the environment and no role.
  defp build_role(%{platform: "ios", validation_category: nil}), do: nil
  defp build_role(%{signer_role: role}), do: role

  defp proof(%{platform: "ios", validation_category: nil, environment: environment}),
    do: {:app_attest, environment}

  defp proof(%{platform: "ios"}), do: :app_attest
  defp proof(_keymint), do: :verified

  # Only a verified boot on a locked phone pairs, so a state that is known is
  # that one; a phone paired before attestation was verified has none.
  defp boot_state(%{boot_state: :verified, device_locked: true}),
    do: %{verified: true, locked: true}

  defp boot_state(_facts), do: nil

  # The running store serializes every write, so it answers while it runs;
  # otherwise nothing else writes the file, and it is read where it lies.
  defp paired_devices(opts) do
    if subtree_started?(opts) do
      store = Keyword.get(opts, :device_store, DeviceStore)
      invoke(opts, :list_devices, &DeviceStore.list/1, [store])
    else
      DeviceStore.list(Keyword.take(opts, [:root]))
    end
  end

  # `DeviceStore.list/1` orders by id; the sort is stable, so devices paired in
  # the same second keep that order.
  defp oldest_rows(devices) do
    devices
    |> Enum.sort_by(&value(&1, :created_at), DateTime)
    |> Enum.take(@max_listed_devices)
    |> Enum.map(&device_row/1)
  end

  defp revoke(device_id, opts) do
    with {:ok, device} <- revocable(device_id, opts) do
      case revoke_call(device_id, opts) do
        :ok -> revoked(device, device_id, opts)
        # The facade's wire vocabulary: the registry's tuple would reach the CLI
        # as an inspect() dump, and the id is already in the caller's hands.
        {:error, {:device_not_found, _id}} -> {:error, :device_not_found}
        {:error, _reason} = error -> error
      end
    end
  end

  # A computer can be removed (M97 §3.3): one removed joins again with a code.
  # The one computer that keeps the server's backup copies is named first, and
  # removed only once the owner confirmed (`opts[:confirmed]`). Read from the
  # same place the revoke would delete it.
  defp revocable(device_id, opts) do
    case fetch_device(device_id, opts) do
      {:ok, %{kind: :desktop} = desktop} -> backups_checked(desktop, opts)
      {:ok, phone} -> {:ok, phone}
      {:error, {:device_not_found, _id}} -> {:error, :device_not_found}
      {:error, _reason} = error -> error
    end
  end

  defp backups_checked(desktop, opts) do
    with false <- Keyword.get(opts, :confirmed, false) == true,
         true <- keeps_copies?(desktop),
         {:ok, devices} <- paired_devices(opts),
         [] <- other_holders(devices, desktop.device_id) do
      {:error, {:only_backups, desktop.name}}
    else
      {:error, _reason} = error -> error
      _confirmed_or_not_the_only_holder -> {:ok, desktop}
    end
  end

  # A row that does not say keeps copies, as every computer did before the
  # flag (M97 D7).
  defp keeps_copies?(%{backups: backups}), do: backups != false

  defp other_holders(devices, device_id) do
    for %{kind: :desktop} = row <- devices,
        row.device_id != device_id and keeps_copies?(row),
        do: row
  end

  # A removed computer's record of what it offered goes with its row
  # (`FermixCore.Computers.Store`); a record that cannot go is said in the log,
  # since the computer itself is already removed. It may have been the last
  # the transport served, so the transport is aligned (`Served.changed/1`;
  # `:served_changed` replaces it in a test).
  defp revoked(%{kind: :desktop}, device_id, opts) do
    home = Keyword.get_lazy(opts, :root, &ConfigStore.fermix_home/0)
    :ok = Keyword.get(opts, :served_changed, &Served.changed/0).()

    case ComputerStore.forget(home, device_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("revoke: the removed computer's record stays: #{inspect(reason)}")
    end

    {:ok, %{device_id: device_id}}
  end

  defp revoked(_phone, device_id, _opts), do: {:ok, %{device_id: device_id}}

  defp fetch_device(device_id, opts) do
    if subtree_started?(opts) do
      store = Keyword.get(opts, :device_store, DeviceStore)
      invoke(opts, :fetch_device, &DeviceStore.fetch/2, [store, device_id])
    else
      DeviceStore.fetch(device_id, Keyword.take(opts, [:root]))
    end
  end

  # A running registry also closes the phone's live socket; with nothing
  # running there is no socket, and the row is deleted from the file. Either
  # way, what the device asked for stops with it.
  defp revoke_call(device_id, opts) do
    if subtree_started?(opts) do
      registry = Keyword.get(opts, :device_registry, DeviceRegistry)
      invoke(opts, :revoke_device, &DeviceRegistry.revoke/2, [registry, device_id])
    else
      with :ok <- DeviceStore.delete(device_id, Keyword.take(opts, [:root])) do
        revoke_requests(device_id, opts)
      end
    end
  end

  # The device is already gone from the file; what it asked for stops by the
  # registry's own revocation (`DeviceRegistry.revoke_requests/1`).
  defp revoke_requests(device_id, opts) do
    revoke = Keyword.get(opts, :revoke_requests, &DeviceRegistry.revoke_requests/1)
    :ok = revoke.(device_id)
  end

  defp runtime_facts(false, config, _opts) do
    {:ok,
     %{
       listener: listener_fact(:down, nil, configured_bind(config), configured_port(config), []),
       mdns: idle_mdns(config),
       tailnet: %{detected: false, candidates: []},
       push_relay: :unknown,
       paired_devices: 0,
       pairing: nil
     }}
  end

  defp runtime_facts(true, config, opts) do
    with {:ok, candidates} <- discover(opts),
         {:ok, count} <- paired_device_count(opts),
         {:ok, pairing} <- pairing_fact(opts),
         {:ok, push_relay} <- push_relay_fact(opts) do
      addresses = Enum.map(candidates, & &1.address)
      tailnet = for %{scope: :tailnet, address: address} <- candidates, do: address

      {:ok,
       %{
         listener: listener_status(opts, config, addresses),
         mdns: mdns_status(opts, config),
         tailnet: %{detected: tailnet != [], candidates: tailnet},
         push_relay: push_relay,
         paired_devices: count,
         pairing: pairing
       }}
    end
  end

  defp push_relay_fact(opts) do
    registry = Keyword.get(opts, :device_registry, DeviceRegistry)

    case invoke(opts, :push_relay, &DeviceRegistry.push_relay/1, [registry]) do
      state when state in [:unknown, :reachable, :unreachable] -> {:ok, state}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_push_relay_reply, other}}
    end
  end

  defp remote_fact(false, _opts), do: %{state: :off}

  defp remote_fact(true, opts) do
    helper = Keyword.get(opts, :iroh_helper, Helper)
    invoke(opts, :iroh_status, &Helper.status/1, [helper])
  end

  defp idle_mdns(config) do
    if enabled?(config) and Keyword.get(config, :advertise_mdns, false),
      do: :down,
      else: :disabled
  end

  defp pairing_fact(opts) do
    manager = Keyword.get(opts, :pair_manager, PairManager)

    case invoke(opts, :latest_pair, &PairManager.latest/1, [manager]) do
      {:ok, record} ->
        {:ok, %{session_id: record.session_id, state: session_state(record.status)}}

      :none ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Status is a fact sheet, not a gate: an identity that is missing, partial or
  # unreadable is simply not present. Its faults are reported where they
  # refuse something: the boot refusal log, `pair_start/1`, and doctor.
  defp identity_fact(opts) do
    case invoke(opts, :load_identity, &Identity.load/1, [Keyword.take(opts, [:root])]) do
      {:ok, identity} when is_map(identity) ->
        present_identity(value(identity, :gateway_public_key))

      {:error, _reason} ->
        %{present: false, fingerprint: nil}
    end
  end

  defp present_identity(<<_::256>> = public_key),
    do: %{present: true, fingerprint: fingerprint(public_key)}

  defp present_identity(_incomplete), do: %{present: false, fingerprint: nil}

  defp fingerprint(public_key) do
    hex = :sha256 |> :crypto.hash(public_key) |> Base.encode16(case: :lower)
    Enum.join(for(<<group::binary-size(4) <- hex>>, do: group), " ")
  end

  defp pairing_uri(window, candidates, port, opts) do
    identity = window.identity

    with {:ok, gateway_public} <- binary_field(identity, :gateway_public_key, 32),
         {:ok, fingerprint} <- binary_field(identity, :tls_fingerprint, 32),
         {:ok, secret} <- binary_field(window, :secret, 32),
         {:ok, name} <- host_label(opts),
         {:ok, profile} <- profile_label(opts) do
      # Discovery orders candidates best first, so the link keeps the likeliest
      # routes, as hello_ack does, and stays a QR code a phone can scan.
      # `phones` names the platforms this engine pairs, so a phone of another
      # kind says so before it connects; the engine's own refusal is the check.
      addresses =
        candidates |> Enum.take(Session.max_candidates()) |> Enum.map(& &1.address)

      query =
        URI.encode_query([
          {"v", "2"},
          {"candidates", Jason.encode!(addresses)},
          {"port", Integer.to_string(port)},
          {"tls_fp", Base.encode16(fingerprint, case: :lower)},
          {"gateway_pk", Base.encode64(gateway_public)},
          {"secret", Base.encode64(secret)},
          {"name", name},
          {"profile", profile},
          {"phones", Enum.join(Attestation.platforms(), ",")}
          | remote_params(opts)
        ])

      {:ok, "fermix://pair?" <> query}
    end
  end

  # Reach from anywhere, when the rail is ready (M62 §2): the endpoint id, the
  # relays in a compact `host:port` list (the relay source fixes https and the
  # path), and that list's revision. The first window of a boot is what starts
  # the rail, and a link without the route pairs only a phone on this
  # computer's network or tailnet, so the link waits for a rail still starting.
  # One that is not ready after the wait adds nothing; the phone learns the
  # route from `pair_approved` once it is ready.
  defp remote_params(opts) do
    if Served.remote_phones?(mobile_config(opts)), do: rail_params(opts), else: []
  end

  # Asked only while the rail serves phones: one that runs for a computer
  # alone is no route of a phone's, and is not waited for.
  defp rail_params(opts) do
    helper = Keyword.get(opts, :iroh_helper, Helper)
    :ok = await_rail(helper, opts)

    case invoke(opts, :iroh_candidate, &Helper.candidate/1, [helper]) do
      {:ok, %{"node_id" => node_id, "relays" => relays, "relays_rev" => rev}} ->
        [{"iroh", node_id}, {"relays", compact_relays(relays)}, {"relays_rev", rev}]

      :none ->
        []
    end
  end

  # A rail switched off, failed or missing answers its status at once and
  # reports itself; only a wait that ran out is this link's to name.
  defp await_rail(helper, opts) do
    case invoke(opts, :iroh_await_ready, &Helper.await_ready/2, [helper, @rail_wait_ms]) do
      %{state: _state} ->
        :ok

      :timeout ->
        Logger.warning(
          "remote reach was still starting #{@rail_wait_ms} ms into the pairing window; " <>
            "its link reaches this computer over the home network or Tailscale only"
        )
    end
  end

  defp compact_relays(relays) do
    Enum.map_join(relays, ",", fn %{"url" => url, "quic_port" => port} ->
      "#{URI.parse(url).host}:#{port}"
    end)
  end

  # Status and the pairing verbs run only while the subtree does, so they read
  # its discovery cache, the list its sockets send.
  defp discover(opts) do
    discovery = Keyword.get(opts, :discovery, Discovery)
    invoke(opts, :discover, fn -> Discovery.candidates(discovery) end, [])
  end

  defp host_label(opts) do
    case Keyword.get(opts, :host_label, &:inet.gethostname/0).() do
      {:ok, host} -> {:ok, to_string(host)}
      host when is_binary(host) and host != "" -> {:ok, host}
      {:error, reason} -> {:error, {:hostname_unavailable, reason}}
      other -> {:error, {:invalid_hostname, other}}
    end
  end

  # The configured profile (`[fermix_core] profile`), which tells this home
  # from another on the same host, so the phone can name the instance it pairs.
  defp profile_label(opts) do
    case Keyword.get_lazy(opts, :profile, fn ->
           Application.get_env(:fermix_core, :profile, "general")
         end) do
      profile when is_binary(profile) and profile != "" -> {:ok, profile}
      other -> {:error, {:invalid_profile, other}}
    end
  end

  defp expires_in_seconds(window) do
    remaining = max(window.expires_at_ms - window.opened_at_ms, 1)
    min(div(remaining + 999, 1_000), 120)
  end

  defp public_device(device), do: device |> device_row() |> Map.take(@v0_device_fields)

  # Platform, signer role and boot state are what the phone's attestation
  # proved when it was approved; a phone paired before it was verified
  # carries them empty, and a desktop never has them. An iPhone's role is
  # shown by the rule its request was (build_role/1): none until its proof
  # names a build.
  defp device_row(device) do
    %{
      device_id: value(device, :device_id),
      name: value(device, :name),
      model: value(device, :model),
      kind: Map.get(device, :kind, :phone),
      platform: value(device, :platform),
      signer_role:
        build_role(%{
          platform: value(device, :platform),
          validation_category: value(device, :app_validation_category),
          signer_role: value(device, :signer_role)
        }),
      boot_state:
        boot_state(%{
          boot_state: value(device, :boot_state),
          device_locked: value(device, :device_locked)
        }),
      push_registered: push_registered?(value(device, :push_token)),
      created_at: iso8601(value(device, :created_at)),
      last_seen: iso8601(value(device, :last_seen))
    }
  end

  defp push_registered?(token), do: is_binary(token) and token != ""

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp iso8601(value) when is_binary(value), do: value

  defp listener_status(opts, config, addresses) do
    server = Keyword.get(opts, :listener, Listener)
    bind = configured_bind(config)
    configured_port = configured_port(config)

    case process_query(opts, :listener_status, &Listener.status/1, [server]) do
      {:listening, {address, port}} ->
        listener_fact(:ready, nil, address, port, addresses)

      {:unavailable, failure} ->
        listener_fact(:unavailable, failure, bind, configured_port, addresses)

      :dormant ->
        listener_fact(:down, nil, bind, configured_port, addresses)

      {:error, _reason} ->
        listener_fact(:down, nil, bind, configured_port, addresses)
    end
  end

  defp listener_fact(status, reason, bind, port, addresses) do
    %{
      status: status,
      reason: reason,
      port: port,
      bind: bind_text(bind),
      candidates: endpoint_candidates(addresses, port)
    }
  end

  defp bind_text(bind) when is_binary(bind), do: bind
  defp bind_text(bind) when is_tuple(bind), do: bind |> :inet.ntoa() |> to_string()

  defp configured_port(config), do: Keyword.get(config, :port, 4_031)
  defp configured_bind(config), do: Keyword.get(config, :bind, "0.0.0.0")

  defp mdns_status(opts, config) do
    if Keyword.get(config, :advertise_mdns, false) do
      server = Keyword.get(opts, :mdns_advertiser, MdnsAdvertiser)

      case process_query(opts, :mdns_status, &MdnsAdvertiser.status/1, [server]) do
        :advertising -> :advertising
        :disabled -> :disabled
        {:error, _reason} -> :down
      end
    else
      :disabled
    end
  end

  defp endpoint_candidates(addresses, port) do
    Enum.map(addresses, &"wss://#{&1}:#{port}/ws")
  end

  defp apns_status(push, started?, opts) do
    case PushConfig.new(push) do
      {:ok, %PushConfig{enabled: true}} ->
        Map.merge(%{enabled: true, credentials: :ready}, push_delivery(started?, opts))

      {:ok, %PushConfig{enabled: false}} ->
        %{enabled: false, credentials: :missing, delivery: :down, reason: nil}

      {:error, _reason} ->
        %{
          enabled: Keyword.get(push, :enabled, false),
          credentials: :missing,
          delivery: :down,
          reason: nil
        }
    end
  end

  # The dispatcher connects lazily and stays up when APNs is unreachable, so
  # delivery is its own fact: ready, degraded with the reason, or down when no
  # dispatcher runs (the channel is not running, or its key did not resolve).
  defp push_delivery(false, _opts), do: %{delivery: :down, reason: nil}

  defp push_delivery(true, opts) do
    server = Keyword.get(opts, :push_dispatcher, PigeonDispatcher)

    case process_query(opts, :push_status, &PigeonDispatcher.status/1, [server]) do
      :ready -> %{delivery: :ready, reason: nil}
      {:degraded, reason} -> %{delivery: :degraded, reason: reason}
      {:error, _reason} -> %{delivery: :down, reason: nil}
    end
  end

  defp mobile_config(opts),
    do: Keyword.get(opts, :config, Application.get_env(:fermix_channels, :mobile, []))

  defp enabled?(config), do: require_enabled(config) == :ok

  defp require_enabled(config) do
    if Keyword.get(config, :enabled, false), do: :ok, else: {:error, :mobile_disabled}
  end

  defp require_listener(opts) do
    server = Keyword.get(opts, :listener, Listener)

    case process_query(opts, :listener_status, &Listener.status/1, [server]) do
      {:listening, {_bind, port}} when is_integer(port) and port > 0 -> :ok
      :dormant -> {:error, :listener_down}
      {:unavailable, failure} -> {:error, {:listener_unavailable, failure}}
      {:error, reason} -> {:error, {:listener_unavailable, reason}}
      other -> {:error, {:invalid_listener_status, other}}
    end
  end

  defp require_identity(opts) do
    identity_opts = Keyword.take(opts, [:root])

    case invoke(opts, :load_identity, &Identity.load/1, [identity_opts]) do
      {:ok, _identity} -> :ok
      {:error, reason} -> {:error, {:identity_unavailable, reason}}
      other -> {:error, {:invalid_identity_reply, other}}
    end
  end

  # The channel's phones: a desktop (M75) holds a row in the same store but is
  # no phone, and the count is what the phone surfaces show beside their list.
  defp paired_device_count(opts) do
    store = Keyword.get(opts, :device_store, DeviceStore)

    case invoke(opts, :list_devices, &DeviceStore.list/1, [store]) do
      {:ok, devices} when is_list(devices) -> {:ok, Enum.count(devices, &phone?/1)}
      {:error, reason} -> {:error, {:device_store_unavailable, reason}}
      other -> {:error, {:invalid_device_store_reply, other}}
    end
  end

  defp phone?(device), do: Map.get(device, :kind, :phone) == :phone

  defp binary_field(map, key, bytes) do
    case value(map, key) do
      binary when is_binary(binary) and byte_size(binary) == bytes -> {:ok, binary}
      other -> {:error, {:invalid_pairing_material, key, other}}
    end
  end

  defp process_query(opts, key, default, args) do
    invoke(opts, key, default, args)
  catch
    :exit, reason -> {:error, {:process_unavailable, reason}}
  end

  defp invoke(opts, key, default, args) do
    fun = Keyword.get(opts, key, default)
    apply(fun, args)
  catch
    :exit, reason -> {:error, {:dependency_exit, key, reason}}
  end

  defp value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
