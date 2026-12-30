defmodule FermixChannels.Desktop.Companion do
  @moduledoc """
  The companion family of a desktop session, on the primary (M75 §6, B1).

  A desktop's engine carries each connection to its own `companion.sock` as
  one `channel` (`Desktop.Tunnel` on the desktop). For each channel the
  primary runs an ordinary, unchanged `Companion.Connection`, started with the
  options its own companion endpoint gives its connections
  (`Companion.Endpoint.connection_opts/1`), so approvals, proposals, search,
  history and turn streams work exactly as on the local socket. A
  `Desktop.CompanionPump` per channel owns the other end of that
  connection's socket and moves its lines to and from the desktop.

  At most 4 channels are open at once; a fifth, and a channel number already
  open, is answered `companion_close` with its reason, and the session stays
  open. The channels end with the session.

  A computer past the server's window (its peer's `standing` is not served,
  `FermixCore.Computers.Versions.served?/1`, M97 §3.4) keeps its link for
  settings alone: every `companion_open` is answered `companion_close`
  with `settings_only_sentence/0`, and no connection starts.

  A phone's list channel (M85 E4) is this family too, for a phone's session
  (`kind: :phone`): one channel, a second answered `companion_close` with
  "One list channel is open from this phone.", and its connection started in
  the lists scope, its edits made via the phone, and the phone's session told
  when it draws lists (`Desktop.CompanionPump`). The phone's Code channel
  (scope `code`) packs its long lines when its `companion_open` says
  `deflate: true`.

  A test names its seams as the family's options (`Desktop.Peer`'s
  `{module, options}`): `:endpoint` (the companion
  endpoint), `:supervisor` (where the connections and pumps run,
  `FermixChannels.Desktop.TunnelSupervisor`), `:socket_dir` (where each
  connection's private socket is made, `<home>/mobile`).
  """

  @behaviour FermixChannels.Desktop.Family

  require Logger

  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Desktop.CompanionPump
  alias FermixChannels.Desktop.Peer
  alias FermixCore.Computers.Versions
  alias FermixCore.Setup.ConfigStore

  @max_channels 4
  @kinds [:desktop, :phone]
  @settings_only_sentence "Update Fermix on this computer to chat through your server."

  @doc "The most channels a desktop holds open at once."
  @spec max_channels() :: pos_integer()
  def max_channels, do: @max_channels

  @doc "Why a computer past the server's window is refused a chat (moduledoc)."
  @spec settings_only_sentence() :: String.t()
  def settings_only_sentence, do: @settings_only_sentence

  @impl true
  def init(%{device_id: device_id, registry: registry} = context) do
    opts = Map.get(context, :options, [])
    kind = Keyword.get(opts, :kind, :desktop)
    true = kind in @kinds

    {:ok,
     %{
       device_id: device_id,
       registry: registry,
       kind: kind,
       code_pairing: Keyword.get(opts, :code_pairing),
       coding?: Keyword.get(opts, :coding?, false),
       code_channel: nil,
       standing: Map.get(context, :standing, :current),
       session: Map.get(context, :session),
       endpoint: Keyword.get(opts, :endpoint, Endpoint),
       supervisor: Keyword.get(opts, :supervisor, FermixChannels.Desktop.TunnelSupervisor),
       socket_dir:
         Keyword.get_lazy(opts, :socket_dir, fn ->
           Path.join(ConfigStore.fermix_home(), "mobile")
         end),
       channels: %{}
     }}
  end

  @impl true
  def handle_event("companion_open", %{"channel" => channel} = header, _payload, state) do
    if Versions.served?(state.standing),
      do: {:ok, open(channel, header["scope"], header["deflate"] == true, prune(state))},
      else: {:ok, close(state, channel, @settings_only_sentence)}
  end

  def handle_event("companion_line", %{"channel" => channel} = header, line, state) do
    case Map.fetch(state.channels, channel) do
      {:ok, pump} -> :ok = CompanionPump.line(pump, header, line)
      :error -> close(state, channel, "That channel is not open.")
    end

    {:ok, state}
  end

  def handle_event("companion_close", %{"channel" => channel}, _payload, state) do
    case Map.pop(state.channels, channel) do
      {nil, _channels} -> {:ok, state}
      {pump, channels} -> {:ok, stop_pump(%{state | channels: channels}, pump)}
    end
  end

  @impl true
  def handle_info({:pump_ended, channel, pump}, state) do
    case Map.fetch(state.channels, channel) do
      {:ok, ^pump} -> {:ok, %{state | channels: Map.delete(state.channels, channel)}}
      _other -> {:ok, state}
    end
  end

  def handle_info(message, state) do
    Logger.debug("desktop companion family ignored #{inspect(message)}")
    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.channels, fn {_channel, pump} -> stop_pump(state, pump) end)
  end

  defp open(channel, _scope, _deflate, %{channels: channels} = state)
       when is_map_key(channels, channel),
       do: close(state, channel, "That channel is already open.")

  defp open(channel, "code", deflate, %{kind: :phone, coding?: true, code_channel: nil} = state),
    do: start_pump(channel, :code, deflate, state)

  defp open(channel, "code", _deflate, %{kind: :phone} = state),
    do: close(state, channel, "This phone cannot open another coding channel.")

  defp open(channel, nil, _deflate, %{kind: :phone} = state) do
    if Enum.any?(Map.keys(state.channels), &(&1 != state.code_channel)),
      do: close(state, channel, "One list channel is open from this phone."),
      else: start_pump(channel, :lists, false, state)
  end

  defp open(channel, scope, _deflate, %{kind: :desktop} = state) when scope in [nil, "code"] do
    if map_size(state.channels) >= @max_channels,
      do: close(state, channel, "Four chats are already open from this desktop."),
      else: start_pump(channel, if(scope == "code", do: :code, else: :all), false, state)
  end

  defp open(channel, _other, _deflate, state),
    do: close(state, channel, "This channel is unavailable.")

  defp start_pump(channel, scope, deflate, state) do
    opts = [
      device_id: state.device_id,
      channel: channel,
      family: self(),
      registry: state.registry,
      endpoint: state.endpoint,
      supervisor: state.supervisor,
      socket_dir: state.socket_dir,
      kind: state.kind,
      code_pairing: state.code_pairing,
      scope: scope,
      deflate: deflate,
      session: state.session
    ]

    case DynamicSupervisor.start_child(state.supervisor, {CompanionPump, opts}) do
      {:ok, pump} ->
        code = if scope == :code, do: channel, else: state.code_channel
        %{state | channels: Map.put(state.channels, channel, pump), code_channel: code}

      {:error, reason} ->
        Logger.error("desktop companion: channel #{channel} did not open: #{inspect(reason)}")
        close(state, channel, "The server could not open this chat.")
    end
  end

  # A pump that died without saying so no longer holds its channel.
  defp prune(state) do
    live = Map.filter(state.channels, fn {_channel, pump} -> Process.alive?(pump) end)
    code = if Map.has_key?(live, state.code_channel), do: state.code_channel
    %{state | channels: live, code_channel: code}
  end

  defp stop_pump(state, pump) do
    _ = DynamicSupervisor.terminate_child(state.supervisor, pump)
    state
  end

  defp close(state, channel, reason) do
    event = %{"t" => "companion_close", "channel" => channel, "reason" => reason}

    case Peer.send(state.device_id, event, <<>>, registry: state.registry) do
      :ok -> :ok
      {:error, error} -> Logger.warning("desktop companion: close not sent: #{inspect(error)}")
    end

    state
  end
end
