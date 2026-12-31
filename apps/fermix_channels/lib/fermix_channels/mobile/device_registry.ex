defmodule FermixChannels.Mobile.DeviceRegistry do
  @moduledoc """
  Serialized presence registry for Bandit-owned mobile WebSocket processes.

  Bandit, not a `DynamicSupervisor`, owns each socket process. This GenServer
  monitors those processes and makes replacement atomic: attaching a new socket
  stores it before notifying the old one, so stale `terminate/2` and `:DOWN`
  cleanup can never remove the replacement.

  Revoking a device also stops what it already asked for: every unsettled
  request it claimed is marked cancelled and its handed-off turns are stopped
  (`Companion.Turns.revoke_device/2`), so none runs, is answered or is
  recovered after the revocation. That work is handed to `Companion.Turns`,
  never done here: a store call that stalls or exits must not stop this
  process, whose restart would drop every phone's socket. A revocation also
  asks the remote-reach rail to recompute the relays it uses (M62 §5), a cast
  that never waits on the rail.

  A phone's voice call (`Mobile.Call`) outlives the socket it started on, so
  revocation tells the device's call itself (`{:mobile_revoked, device_id}`),
  whether or not a socket is attached; the call cancels the hand-offs it
  started, which run as `voice` and are claimed by no device. A device whose
  row is gone while its socket is attached ends its call too (`{:call_end,
  :unknown_device}`).

  Each entry carries its device's kind, read from the trust store when the
  socket attaches (M75 §3): `:phone`, or `:desktop` for a desktop engine's
  session. The phones' audience (`broadcast/3`, `connected/2`) is phones
  only: a desktop's chat rides its companion tunnel, and a connected desktop
  is not a phone that makes a push unnecessary. A desktop is found through
  `FermixChannels.Desktop.Peer`.

  ## What a phone has acknowledged

  Each entry also holds the highest row its connection has acknowledged
  (`ack/3`), which a push of that row reads as evidence the owner was told on
  that phone (NOTIFY_ON_ACKNOWLEDGEMENT §3.3). The number belongs to the
  connection: it starts at 0 when the entry is made, when a new socket
  replaces it, and when the same socket attaches under another profile; it
  goes with the entry on a detach or the socket's end; and only the socket
  that owns the entry moves it, only forwards. `acked/2` reads it for a
  profile's phones, never a desktop's.

  ## The push relay's reach (M99 §6)

  An Android phone is pushed through Fermix's push relay, and this
  registry also holds, in memory alone, whether the relay could be reached
  when it was last asked (`push_relay/1`): `:unknown` until a push to an
  Android phone has ended since the channel started, `:unreachable` once one
  ended with no push accepted and the relay not reached after its tries, and
  `:reachable` again at the next accepted push (`relay_outcome/2`, which
  `Push.RelayLeg` casts without waiting). The channel's status and Doctor
  read it. Only the transitions are logged and emitted, as
  `[:fermix, :channel, :transport]` with channel `:mobile_push_relay`
  (`degraded` with the failure's class, `recovered` with how many pushes in a
  row could not reach the relay).
  """

  use GenServer

  require Logger

  alias FermixChannels.Companion.Turns
  alias FermixChannels.Mobile.Call
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Iroh.Helper
  alias FermixChannels.Telemetry
  alias FermixCore.Coding.Home.Service, as: CodingService

  @type device_id :: String.t()
  @type profile_id :: String.t()
  @type kind :: :phone | :desktop
  @type entry :: %{device_id: device_id(), pid: pid(), profile_id: profile_id(), kind: kind()}
  @typedoc "The highest row a connection has acknowledged; 0 until it says."
  @type acked_seq :: non_neg_integer()
  @typedoc "Whether Fermix's push relay could be reached when it was last asked."
  @type push_relay :: :unknown | :reachable | :unreachable
  @typedoc "What one push leg learned of the relay (`Push.RelayLeg.relay_outcome/0`)."
  @type relay_outcome :: :reached | {:unreachable, atom()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec attach(GenServer.server(), device_id(), pid()) :: :ok | {:error, term()}
  def attach(server, device_id, pid)
      when is_binary(device_id) and device_id != "" and is_pid(pid) do
    attach(server, device_id, pid, [])
  end

  @spec attach(GenServer.server(), device_id(), pid(), keyword() | map()) ::
          :ok | {:error, term()}
  def attach(server, device_id, pid, opts)
      when is_binary(device_id) and device_id != "" and is_pid(pid) and
             (is_list(opts) or is_map(opts)) do
    GenServer.call(server, {:attach, device_id, pid, opts})
  end

  @spec lookup(GenServer.server(), device_id()) :: {:ok, pid()} | {:error, :not_connected}
  def lookup(server, device_id) when is_binary(device_id) and device_id != "" do
    GenServer.call(server, {:lookup, device_id})
  end

  @spec list(GenServer.server()) :: [entry()]
  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @doc "The phones connected under `profile_id`, by device id; never a desktop."
  @spec connected(GenServer.server(), profile_id()) :: [{device_id(), pid()}]
  def connected(server \\ __MODULE__, profile_id \\ "main")
      when is_binary(profile_id) and profile_id != "" do
    GenServer.call(server, {:connected, profile_id})
  end

  @doc """
  Records, without waiting, that the calling process's connection has
  acknowledged every row of its profile up to `server_seq`. It moves the
  entry of `device_id` only when the caller is that entry's socket, and only
  forwards; anything else is ignored.
  """
  @spec ack(GenServer.server(), device_id(), acked_seq()) :: :ok
  def ack(server, device_id, server_seq)
      when is_binary(device_id) and device_id != "" and is_integer(server_seq) and
             server_seq >= 0 do
    GenServer.cast(server, {:ack, device_id, self(), server_seq})
  end

  @doc "The phones connected under `profile_id`, by device id, with what each connection acknowledged; never a desktop."
  @spec acked(GenServer.server(), profile_id()) :: [{device_id(), acked_seq()}]
  def acked(server, profile_id) when is_binary(profile_id) and profile_id != "" do
    GenServer.call(server, {:acked, profile_id})
  end

  @spec detach(GenServer.server(), device_id(), pid()) :: :ok
  def detach(server, device_id, pid)
      when is_binary(device_id) and device_id != "" and is_pid(pid) do
    GenServer.call(server, {:detach, device_id, pid})
  end

  @spec revoke(GenServer.server(), device_id()) :: :ok | {:error, term()}
  def revoke(server, device_id) when is_binary(device_id) and device_id != "" do
    GenServer.call(server, {:revoke, device_id})
  end

  @doc """
  Verify that a ready socket is still the current durable authorization. A
  device whose row is gone is `{:device_not_authorized, {:device_not_found,
  id}}`, whether or not the socket is still on its entry; a socket off its
  entry whose device is still trusted is `:not_connected`.
  """
  @spec authorized?(GenServer.server(), device_id(), pid()) :: :ok | {:error, term()}
  def authorized?(server, device_id, pid)
      when is_binary(device_id) and device_id != "" and is_pid(pid) do
    GenServer.call(server, {:authorized, device_id, pid})
  end

  @doc "Send a logical event to one socket for per-session encryption."
  @spec send_device_event(device_id(), map()) :: :ok | {:error, :not_connected}
  def send_device_event(device_id, event)
      when is_binary(device_id) and device_id != "" and is_map(event) do
    send_device_event(__MODULE__, device_id, event)
  end

  @spec send_device_event(GenServer.server(), device_id(), map()) ::
          :ok | {:error, :not_connected}
  def send_device_event(server, device_id, event)
      when is_binary(device_id) and device_id != "" and is_map(event) do
    GenServer.call(server, {:send_device_event, device_id, event})
  end

  @doc """
  Fan a logical event out to every phone of a profile for per-session
  encryption, without waiting: a registry that is not running (the mobile
  subtree is off) has no socket to reach. A desktop's session is never sent
  one.
  """
  @spec broadcast(GenServer.server(), profile_id(), map()) :: :ok
  def broadcast(server, profile_id, event)
      when is_binary(profile_id) and profile_id != "" and is_map(event) do
    GenServer.cast(server, {:broadcast, profile_id, event})
  end

  @doc """
  Records what one push leg learned of Fermix's push relay, without waiting:
  a registry that is not running (the phone channel is off) has nothing to
  record it for.
  """
  @spec relay_outcome(GenServer.server(), relay_outcome()) :: :ok
  def relay_outcome(server \\ __MODULE__, outcome)

  def relay_outcome(server, :reached), do: GenServer.cast(server, {:relay_outcome, :reached})

  def relay_outcome(server, {:unreachable, class} = outcome) when is_atom(class),
    do: GenServer.cast(server, {:relay_outcome, outcome})

  @doc "Whether Fermix's push relay could be reached when it was last asked."
  @spec push_relay(GenServer.server()) :: push_relay()
  def push_relay(server \\ __MODULE__), do: GenServer.call(server, :push_relay)

  @doc false
  @spec revoke_requests(String.t()) :: :ok
  def revoke_requests(device) when is_binary(device) and device != "" do
    :ok = CodingService.revoke(device)
    Turns.revoke_device(Turns, device)
  end

  @impl true
  def init(opts) when is_list(opts) do
    {:ok,
     %{
       by_device: %{},
       by_pid: %{},
       by_ref: %{},
       device_store: Keyword.get(opts, :device_store, DeviceStore),
       authorize_device: Keyword.get(opts, :authorize_device, &DeviceStore.fetch/2),
       delete_device: Keyword.get(opts, :delete_device, &DeviceStore.delete/2),
       revoke_requests: Keyword.get(opts, :revoke_requests, &revoke_requests/1),
       end_call: Keyword.get(opts, :end_call, &Call.notify(&1, &2)),
       relays_changed:
         Keyword.get(opts, :relays_changed, fn -> Helper.relays_acknowledged(Helper) end),
       push_relay: :unknown,
       relay_failures: 0,
       emit_relay:
         Keyword.get(
           opts,
           :emit_relay,
           &Telemetry.emit_transport(:mobile_push_relay, &1, &2, &3)
         )
     }}
  end

  @impl true
  def handle_call({:attach, device_id, pid, opts}, _from, state) do
    profile_id = option(opts, :profile_id, "main")

    {reply, state} =
      case authorized_device(state, device_id) do
        {:ok, device} -> attach_socket(state, device_id, pid, {profile_id, kind(device)})
        {:error, reason} -> {{:error, reason}, state}
      end

    {:reply, reply, state}
  end

  def handle_call({:lookup, device_id}, _from, state) do
    reply =
      case Map.get(state.by_device, device_id) do
        nil -> {:error, :not_connected}
        entry -> {:ok, entry.pid}
      end

    {:reply, reply, state}
  end

  def handle_call(:list, _from, state) do
    entries = state.by_device |> Map.values() |> Enum.map(&public_entry/1) |> sort_entries()
    {:reply, entries, state}
  end

  def handle_call({:connected, profile_id}, _from, state) do
    connected =
      state.by_device
      |> Map.values()
      |> Enum.filter(&phone_of?(&1, profile_id))
      |> Enum.map(&{&1.device_id, &1.pid})
      |> Enum.sort_by(&elem(&1, 0))

    {:reply, connected, state}
  end

  def handle_call({:acked, profile_id}, _from, state) do
    acked =
      state.by_device
      |> Map.values()
      |> Enum.filter(&phone_of?(&1, profile_id))
      |> Enum.map(&{&1.device_id, &1.acked_seq})
      |> Enum.sort_by(&elem(&1, 0))

    {:reply, acked, state}
  end

  def handle_call({:detach, device_id, pid}, _from, state) do
    {:reply, :ok, remove_if_current(state, device_id, pid)}
  end

  # The device leaves the trust store and its presence, and what it asked for
  # is handed to `Companion.Turns` without waiting (moduledoc).
  def handle_call({:revoke, device_id}, _from, state) do
    case state.delete_device.(state.device_store, device_id) do
      :ok ->
        state = revoke_presence(state, device_id)
        :ok = state.revoke_requests.(device_id)
        :ok = state.end_call.(device_id, {:mobile_revoked, device_id})
        :ok = state.relays_changed.()
        {:reply, :ok, state}

      {:error, {:device_not_found, ^device_id}} = missing ->
        state = revoke_presence(state, device_id)
        :ok = state.revoke_requests.(device_id)
        :ok = state.end_call.(device_id, {:mobile_revoked, device_id})
        {:reply, missing, state}

      {:error, _reason} = error ->
        {:reply, error, state}

      other ->
        {:reply, {:error, {:invalid_device_delete_reply, other}}, state}
    end
  end

  def handle_call({:authorized, device_id, pid}, _from, state) do
    case Map.get(state.by_device, device_id) do
      %{pid: ^pid} -> reply_authorization(state, device_id)
      _missing_or_replaced -> {:reply, {:error, off_entry(state, device_id)}, state}
    end
  end

  def handle_call(:push_relay, _from, state), do: {:reply, state.push_relay, state}

  def handle_call({:send_device_event, device_id, event}, _from, state) do
    case Map.get(state.by_device, device_id) do
      nil ->
        {:reply, {:error, :not_connected}, state}

      entry ->
        send(entry.pid, {:mobile_event, event})
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast({:broadcast, profile_id, event}, state) do
    state.by_device
    |> Map.values()
    |> Enum.filter(&phone_of?(&1, profile_id))
    |> Enum.each(&send(&1.pid, {:mobile_event, event}))

    {:noreply, state}
  end

  def handle_cast({:relay_outcome, outcome}, state), do: {:noreply, record_relay(state, outcome)}

  def handle_cast({:ack, device_id, pid, server_seq}, state),
    do: {:noreply, record_ack(state, device_id, pid, server_seq)}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {:noreply, remove_down(state, ref, pid)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp attach_socket(state, _device_id, pid, _placement) when not is_pid(pid),
    do: {{:error, :invalid_socket}, state}

  defp attach_socket(state, device_id, pid, {profile_id, _kind} = placement) do
    cond do
      not valid_profile?(profile_id) ->
        {{:error, :invalid_profile_id}, state}

      not Process.alive?(pid) ->
        {{:error, :socket_not_alive}, state}

      Map.has_key?(state.by_pid, pid) and state.by_pid[pid] != device_id ->
        {{:error, {:socket_already_attached, state.by_pid[pid]}}, state}

      true ->
        {:ok, put_socket(state, device_id, pid, placement)}
    end
  end

  defp authorized_device(state, device_id) do
    case state.authorize_device.(state.device_store, device_id) do
      {:ok, device} when is_map(device) -> {:ok, device}
      {:error, reason} -> {:error, {:device_not_authorized, reason}}
      other -> {:error, {:invalid_device_authorization_reply, other}}
    end
  end

  # A revocation takes the socket off its entry before the socket reads that
  # it happened, so a frame it read first asks here: a row that is gone says
  # so, and any other socket without its entry is only not connected.
  defp off_entry(state, device_id) do
    case authorize_device(state, device_id) do
      :ok -> :not_connected
      {:error, reason} -> reason
    end
  end

  defp authorize_device(state, device_id) do
    with {:ok, _device} <- authorized_device(state, device_id), do: :ok
  end

  # A row that names no kind is a phone's (`DeviceStore.Device`).
  defp kind(device) do
    case Map.get(device, :kind, :phone) do
      kind when kind in [:phone, :desktop] -> kind
      nil -> :phone
    end
  end

  defp phone_of?(entry, profile_id), do: entry.kind == :phone and entry.profile_id == profile_id

  defp reply_authorization(state, device_id) do
    case authorize_device(state, device_id) do
      :ok ->
        {:reply, :ok, state}

      {:error, _reason} = error ->
        :ok = state.end_call.(device_id, {:call_end, :unknown_device})
        {:reply, error, revoke_presence(state, device_id)}
    end
  end

  defp revoke_presence(state, device_id) do
    case Map.get(state.by_device, device_id) do
      nil ->
        state

      entry ->
        send(entry.pid, {:mobile_revoked, device_id})
        remove_entry(state, entry)
    end
  end

  defp put_socket(state, device_id, pid, {profile_id, kind}) do
    case Map.get(state.by_device, device_id) do
      %{pid: ^pid} = entry ->
        entry = %{
          entry
          | profile_id: profile_id,
            kind: kind,
            acked_seq: same_profile(entry, profile_id)
        }

        put_in(state, [:by_device, device_id], entry)

      old_entry ->
        ref = Process.monitor(pid)

        entry = %{
          device_id: device_id,
          pid: pid,
          profile_id: profile_id,
          kind: kind,
          ref: ref,
          acked_seq: 0
        }

        state = replace_entry(state, entry, old_entry)
        if old_entry, do: send(old_entry.pid, {:mobile_replaced, pid})
        state
    end
  end

  # The numbers belong to a profile's rows, so another profile starts at 0.
  defp same_profile(%{profile_id: profile_id, acked_seq: acked_seq}, profile_id), do: acked_seq
  defp same_profile(_entry, _profile_id), do: 0

  # Only the entry's own socket moves it, and only forwards (moduledoc).
  defp record_ack(state, device_id, pid, server_seq) do
    case Map.get(state.by_device, device_id) do
      %{pid: ^pid, acked_seq: acked_seq} = entry when server_seq > acked_seq ->
        put_in(state, [:by_device, device_id], %{entry | acked_seq: server_seq})

      _stale_missing_or_behind ->
        state
    end
  end

  defp replace_entry(state, entry, nil) do
    state
    |> put_in([:by_device, entry.device_id], entry)
    |> put_in([:by_pid, entry.pid], entry.device_id)
    |> put_in([:by_ref, entry.ref], {entry.device_id, entry.pid})
  end

  defp replace_entry(state, entry, old_entry) do
    Process.demonitor(old_entry.ref, [:flush])

    state
    |> update_in([:by_pid], &Map.delete(&1, old_entry.pid))
    |> update_in([:by_ref], &Map.delete(&1, old_entry.ref))
    |> replace_entry(entry, nil)
  end

  defp remove_if_current(state, device_id, pid) do
    case Map.get(state.by_device, device_id) do
      %{pid: ^pid} = entry -> remove_entry(state, entry)
      _stale_or_missing -> state
    end
  end

  defp remove_down(state, ref, pid) do
    case Map.get(state.by_ref, ref) do
      {device_id, ^pid} -> remove_if_current(state, device_id, pid)
      _stale_or_missing -> state
    end
  end

  defp remove_entry(state, entry) do
    Process.demonitor(entry.ref, [:flush])

    state
    |> update_in([:by_device], &Map.delete(&1, entry.device_id))
    |> update_in([:by_pid], &Map.delete(&1, entry.pid))
    |> update_in([:by_ref], &Map.delete(&1, entry.ref))
  end

  # The first push that could not reach the relay, and the first accepted one
  # after it, are the transitions said and emitted; the pushes between only
  # count (moduledoc).
  defp record_relay(%{push_relay: :unreachable} = state, :reached) do
    Logger.info(
      "mobile push relay reached again, after #{state.relay_failures} push(es) " <>
        "that could not reach it"
    )

    :ok = state.emit_relay.(:recovered, state.relay_failures, :none)
    %{state | push_relay: :reachable, relay_failures: 0}
  end

  defp record_relay(state, :reached), do: %{state | push_relay: :reachable, relay_failures: 0}

  defp record_relay(%{push_relay: :unreachable} = state, {:unreachable, _class}),
    do: %{state | relay_failures: state.relay_failures + 1}

  defp record_relay(state, {:unreachable, class}) do
    Logger.warning(
      "mobile push relay cannot be reached (#{class}): an Android phone shows new " <>
        "messages when its app is opened"
    )

    :ok = state.emit_relay.(:degraded, 1, class)
    %{state | push_relay: :unreachable, relay_failures: 1}
  end

  defp option(opts, key, default) when is_list(opts), do: Keyword.get(opts, key, default)
  defp option(opts, key, default) when is_map(opts), do: Map.get(opts, key, default)

  defp public_entry(entry), do: Map.take(entry, [:device_id, :pid, :profile_id, :kind])
  defp sort_entries(entries), do: Enum.sort_by(entries, & &1.device_id)
  defp valid_profile?(profile_id), do: is_binary(profile_id) and profile_id != ""
end
