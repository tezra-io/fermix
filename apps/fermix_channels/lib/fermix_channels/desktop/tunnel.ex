defmodule FermixChannels.Desktop.Tunnel do
  @moduledoc """
  One connection to a desktop engine's `companion.sock`, carried to its
  primary (M75 §6, B1).

  After a move, the device-role engine's companion endpoint hands each
  accepted connection to a tunnel instead of a `Companion.Connection`. The
  primary runs the ordinary companion connection for it; the tunnel is the
  wire between the two: each line the app writes goes to the primary as one
  `companion_line` of the tunnel's `channel` (`Desktop.Relay`), and each line
  the primary's connection writes comes back to the app as it was written.

  ## Who may use it

  Before it reads a line it places the process that connected, with the
  resolver every local socket uses (`FermixCore.SocketPeer`). The primary
  serves the channel with owner trust, so only the owner's app reaches it:
  a process this engine started (a command the primary's agent asked this
  desktop to run) or a detached one is refused with
  `error: unattended_client`, and one that cannot be placed with
  `error: unidentified_client`. Neither reaches the primary.

  ## Code's lines are packed

  Once the primary answered the app's Code hello with a `coding_hello` of
  this Code version, it reads packed lines (`FermixCore.Coding.Deflate`): a
  long line of the app goes packed, and each says that this computer reads
  them too (`deflate: true`), so the primary packs its own. The app sees
  none of it. A primary that says no such hello is sent every line as it is,
  and a packed line that cannot be unpacked ends the connection as an
  unreachable primary does.

  ## The primary unreachable, or this desktop revoked

  A connection that arrives while the relay has no session, or whose channel
  the relay could not open, is answered with `error: primary_unreachable`,
  its `message` naming the primary, and closed; so is every open one when the
  session drops. The app keeps its outbox and reconnects. Once the primary no
  longer knows this computer (revoked), which no retry mends until the
  engine restarts, the reason is `desktop_revoked` instead, its `message` the
  relay's sentence, so the app stops keeping messages that can never be sent.

  ## Media, answered here

  A `media_fetch` asks for a file on this machine, so it is answered here:
  once the app's `client_hello` declared a version that has it, the relay
  fetches the blob with the phone wire's `media_fetch` and stages it, and
  `Companion.MediaGrants` grants the managed file as it does on any engine,
  answered `media_path` or `media_missing`. A `media_release` is answered by
  nothing, as on any engine. Every other line, the hello included, is the
  primary's.

  ## Files the app attaches, taken here (companion protocol 7, M97 §9.3)

  The app writes a file it attaches on this computer, so this engine takes
  it (`Desktop.Uploads`, D22): on a connection whose hello declared version
  7 or later, the primary's `server_hello` gains `attachments`, this
  computer's inbox and the server's bound on a file, while the server takes
  a computer's uploads; each `attach_file` is then answered here, never
  passed on, by `attach_status` `present` once the server holds the file,
  or `error: request_failed` with the sentence and the `attach_id`, as a
  primary answers it. The `msg` that names it goes to the primary, which
  finds the file in its own store. Where the server takes no upload from a
  computer the hello offers none, and an `attach_file` sent anyway is the
  primary's to refuse, as before.

  ## Always On, answered here (companion protocol 6)

  The app's Always On pane reads this computer's own `home.status`, so on a
  connection whose hello declared version 6 the tunnel subscribes to this
  engine's Always On watch (`FermixCore.Home.StatusWatch`, `:status_watch`)
  when the primary's `server_hello` comes back, before passing it on, and
  writes `home_status_changed` whenever the watch tells it. The primary's own
  `home_status_changed` is never passed on: it says the primary's part of this
  computer's `home.status` may have moved, so the tunnel tells the watch
  (`:server`), which reads this computer's summary again and tells the app
  only if it changed.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixChannels.Companion.MediaGrants
  alias FermixChannels.Desktop.Relay
  alias FermixChannels.Desktop.Relay.Media
  alias FermixChannels.Desktop.Uploads
  alias FermixChannels.Mobile.Chunks
  alias FermixCore.Coding.Deflate
  alias FermixCore.Coding.Protocol, as: CodingProtocol
  alias FermixCore.Companion.Protocol
  alias FermixCore.Home.StatusWatch
  alias FermixCore.SocketPeer

  @profile "main"
  @handover_timeout_ms 5_000
  @media_events ~w(media_fetch media_release)
  @local_events @media_events ++ ~w(attach_file)
  @code_version CodingProtocol.version()
  @unreadable "Fermix could not read what the server sent. Try again."

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Every `error.reason` a tunnel sends itself; every other comes from the primary."
  @spec error_reasons() :: [String.t()]
  def error_reasons,
    do: ~w(primary_unreachable desktop_revoked unattended_client unidentified_client
           line_too_large max_clients_reached unsupported_profile request_failed)

  @impl true
  def init(opts) do
    state = %{
      socket: Keyword.fetch!(opts, :socket),
      relay: Keyword.get(opts, :relay, Relay),
      media_grants: Keyword.get(opts, :media_grants, MediaGrants),
      media_grants_module: Keyword.get(opts, :media_grants_module, MediaGrants),
      staging: Keyword.fetch!(opts, :staging),
      # This computer's own inbox (`Desktop.Uploads`), nil where none runs;
      # whether the app was offered it, once the primary's hello passed.
      uploads: Keyword.get(opts, :uploads),
      attachments?: false,
      # This engine's Always On watch, for a version 6 app (moduledoc).
      status_watch: Keyword.get(opts, :status_watch, StatusWatch),
      watching: false,
      daemon_os_pid: Keyword.get(opts, :daemon_os_pid, String.to_integer(System.pid())),
      os: Keyword.get(opts, :os, :os.type()),
      channel: nil,
      relay_monitor: nil,
      buffer: "",
      version: nil,
      # Whether the primary reads packed lines on this channel (moduledoc).
      deflate: false
    }

    {:ok, state, @handover_timeout_ms}
  end

  @impl true
  def handle_info(:socket_handover, state) do
    case SocketPeer.classify(state.socket, state.daemon_os_pid, state.os) do
      {:ok, :independent} -> open(state)
      {:ok, placed} -> refuse("unattended_client", unattended(placed), state)
      {:error, :peer_closed} -> {:stop, :normal, state}
      {:error, reason} -> refuse("unidentified_client", unidentified(reason), state)
    end
  end

  # The endpoint died between starting this process and handing it the socket.
  def handle_info(:timeout, %{channel: nil} = state),
    do: {:stop, {:shutdown, :handover_timeout}, state}

  def handle_info({:tcp, socket, bytes}, %{socket: socket} = state) do
    case drain(%{state | buffer: state.buffer <> bytes}) do
      {:cont, state} -> rearm(state)
      {:stop, state} -> {:stop, :normal, close(state)}
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state),
    do: {:stop, :normal, close(state)}

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state),
    do: {:stop, :normal, close(state)}

  def handle_info({:relay_line, channel, header, bytes}, %{channel: channel} = state) do
    # The wire's bound: the primary's lines pass the app's own 64 KiB.
    {:ok, bound} = Chunks.bound("companion_line")

    case Deflate.unpack(header, bytes, bound) do
      {:ok, line} ->
        primary_line(line, state)

      {:error, reason} ->
        Logger.warning("desktop tunnel: a packed line was refused: #{inspect(reason)}")
        refuse("primary_unreachable", @unreadable, state)
    end
  end

  # This engine's Always On changed (version 6): the app reads its own
  # `home.status`.
  def handle_info(:home_status_changed, state), do: reply({"home_status_changed", %{}}, state)

  # The primary's connection ended; its last lines (an error, say) are
  # already written.
  def handle_info({:relay_closed, channel, _reason}, %{channel: channel} = state),
    do: {:stop, :normal, state}

  def handle_info({:relay_down, channel, sentence}, %{channel: channel} = state),
    do: refuse("primary_unreachable", sentence, state)

  def handle_info({:relay_revoked, channel, sentence}, %{channel: channel} = state),
    do: refuse("desktop_revoked", sentence, state)

  def handle_info({:DOWN, monitor, :process, _relay, _reason}, %{relay_monitor: monitor} = state),
    do: refuse("primary_unreachable", "Fermix lost its link to the server.", state)

  def handle_info({:relay_media, ref, result}, state), do: media_answer(ref, result, state)

  def handle_info({:upload_done, attach_id, outcome}, state),
    do: reply(upload_answer(attach_id, outcome), state)

  def handle_info(message, state) do
    Logger.debug("desktop tunnel ignored #{inspect(message)}")
    {:noreply, state}
  end

  # -- opening -----------------------------------------------------------------

  defp open(state) do
    case Relay.open_channel(state.relay) do
      {:ok, channel, relay} ->
        arm(%{state | channel: channel, relay_monitor: Process.monitor(relay)})

      {:error, {:unreachable, sentence}} ->
        refuse("primary_unreachable", sentence, state)

      {:error, {:revoked, sentence}} ->
        refuse("desktop_revoked", sentence, state)

      {:error, :busy} ->
        refuse("max_clients_reached", nil, state)
    end
  end

  defp arm(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, reason} -> {:stop, {:shutdown, {:socket_arm_failed, reason}}, close(state)}
    end
  end

  defp rearm(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, close(state)}
    end
  end

  defp unattended(placed) do
    Logger.warning(
      "desktop tunnel refused a #{placed} client: only the owner's app reaches the primary"
    )

    "Only the Fermix app chats with the server from this computer, and this " <>
      "process was started by Fermix or runs detached."
  end

  defp unidentified(reason) do
    Logger.warning("desktop tunnel refused a client it could not identify: #{inspect(reason)}")
    "The daemon could not identify the process on this connection."
  end

  # -- lines ---------------------------------------------------------------------

  defp drain(state) do
    case :binary.split(state.buffer, "\n") do
      [line, rest] -> state |> Map.put(:buffer, rest) |> line(line) |> continue()
      [_partial] -> partial(state)
    end
  end

  defp continue({:cont, state}), do: drain(state)
  defp continue({:stop, state}), do: {:stop, state}

  defp partial(state) do
    if byte_size(state.buffer) > Protocol.max_line_bytes(),
      do: {:stop, write_error("line_too_large", nil, state)},
      else: {:cont, state}
  end

  defp line(state, line) do
    cond do
      byte_size(line) > Protocol.max_line_bytes() ->
        {:stop, write_error("line_too_large", nil, state)}

      String.trim(line) == "" ->
        {:cont, state}

      true ->
        route(String.trim(line), state)
    end
  end

  # A media event is answered here once the hello declared a version that
  # has it; every other line, the hello and any refusal included, is the
  # primary's to answer.
  defp route(line, state) do
    case local(line, state) do
      {:ok, %{type: "media_fetch", payload: payload}} -> media_fetch(payload, state)
      {:ok, %{type: "media_release", payload: payload}} -> media_release(payload, state)
      {:ok, %{type: "attach_file", payload: payload}} -> attach_file(payload, state)
      :primary -> forward(line, state)
    end
  end

  # An `attach_file` is this computer's only once its hello offered the app
  # this computer's inbox; before that, or with none, it is the primary's.
  defp local(_line, %{coding?: true}), do: :primary

  defp local(line, %{version: version} = state) when is_integer(version) do
    with true <- String.contains?(line, "media_") or String.contains?(line, "attach_file"),
         {:ok, %{type: type} = event} when type in @local_events <-
           Protocol.decode_client_event(line),
         true <- Protocol.client_event_version(type) <= version,
         true <- type != "attach_file" or state.attachments? do
      {:ok, event}
    else
      _primary -> :primary
    end
  end

  defp local(_line, _state), do: :primary

  defp forward(line, state) do
    {header, bytes} =
      if state.deflate, do: Deflate.pack(%{"deflate" => true}, line), else: {%{}, line}

    :ok = Relay.send_line(state.relay, state.channel, header, bytes)
    {:cont, hello_version(line, state)}
  end

  # The version the app's hello declared, read once.
  defp hello_version(line, %{version: nil} = state) do
    case Jason.decode(line) do
      {:ok, %{"type" => "client_hello", "protocol_version" => version} = hello}
      when is_integer(version) ->
        state |> Map.put(:version, version) |> Map.put(:coding?, hello["scope"] == "code")

      _other ->
        state
    end
  end

  defp hello_version(_line, state), do: state

  # -- the primary's lines ---------------------------------------------------------

  defp primary_line(line, state) do
    case from_primary(line, state) do
      {:pass, state} -> relay_line(line, state)
      {:rewrite, rewritten, state} -> relay_line(rewritten, state)
      {:drop, state} -> {:noreply, state}
    end
  end

  defp relay_line(line, state) do
    case :gen_tcp.send(state.socket, [line, "\n"]) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, close(state)}
    end
  end

  # The answer to a Code hello says whether the primary reads packed lines
  # (moduledoc).
  defp from_primary(line, %{coding?: true, deflate: false} = state),
    do: {:pass, %{state | deflate: code_hello?(line)}}

  # Two more of the primary's lines are this tunnel's to read (moduledoc):
  # its own Always On notice, dropped, and its hello to a version 6 app,
  # which gains this computer's inbox for a version 7 one.
  defp from_primary(line, state) do
    case primary_type(line, state) do
      "home_status_changed" -> {:drop, server_moved(state)}
      "server_hello" -> offer_attachments(line, watch_home(state))
      _other -> {:pass, state}
    end
  end

  defp code_hello?(line),
    do:
      match?({:ok, %{"type" => "coding_hello", "coding_v" => @code_version}}, Jason.decode(line))

  defp offer_attachments(line, %{uploads: uploads, version: version} = state)
       when uploads != nil and is_integer(version) do
    with true <- version >= Protocol.client_event_version("attach_file"),
         {:ok, offer} <- Uploads.offer(uploads),
         {:ok, %{"type" => "server_hello"} = hello} <- Jason.decode(line) do
      {:rewrite, Jason.encode!(Map.put(hello, "attachments", offer)),
       %{state | attachments?: true}}
    else
      _none -> {:pass, state}
    end
  end

  defp offer_attachments(_line, state), do: {:pass, state}

  defp primary_type(line, state) do
    if String.contains?(line, "home_status_changed") or hello_due?(line, state) do
      case Jason.decode(line) do
        {:ok, %{"type" => type}} -> type
        _other -> nil
      end
    end
  end

  defp hello_due?(line, %{watching: false, attachments?: false, version: version} = state)
       when is_integer(version),
       do:
         (watch_due?(state) or (state.uploads != nil and version >= attach_version())) and
           String.contains?(line, "server_hello")

  defp hello_due?(_line, _state), do: false

  defp watch_due?(%{status_watch: watch, version: version}),
    do: watch != nil and version >= Protocol.server_event_version("home_status_changed")

  defp attach_version, do: Protocol.client_event_version("attach_file")

  # Before the hello reaches the app, so the watch's first word follows it.
  defp watch_home(%{watching: false} = state) do
    if watch_due?(state) do
      :ok = StatusWatch.subscribe(state.status_watch, self())
      %{state | watching: true}
    else
      state
    end
  end

  defp watch_home(state), do: state

  defp server_moved(%{status_watch: nil} = state), do: state

  defp server_moved(state) do
    :ok = StatusWatch.changed(state.status_watch, :server)
    state
  end

  # -- attachments (M97 §9.3) -------------------------------------------------------

  defp attach_file(payload, state) do
    :ok = Uploads.take(state.uploads, payload, self())
    {:cont, state}
  end

  defp upload_answer(attach_id, :present),
    do: {"attach_status", %{"attach_id" => attach_id, "status" => "present"}}

  defp upload_answer(attach_id, {:error, sentence}),
    do:
      {"error", %{"reason" => "request_failed", "message" => sentence, "attach_id" => attach_id}}

  # -- media ---------------------------------------------------------------------

  defp media_fetch(%{"profile_id" => @profile, "ref" => ref}, state) do
    case Relay.fetch_media(state.relay, ref) do
      :ok -> {:cont, state}
      {:error, {:unreachable, sentence}} -> write_reply(request_failed(sentence, ref), state)
      {:error, :busy} -> write_reply(request_failed(busy_sentence(), ref), state)
    end
  end

  defp media_fetch(_payload, state),
    do: write_reply({"error", %{"reason" => "unsupported_profile"}}, state)

  defp media_release(%{"profile_id" => @profile, "ref" => ref}, state) do
    :ok = state.media_grants_module.release(state.media_grants, ref, self())
    {:cont, state}
  end

  defp media_release(_payload, state),
    do: write_reply({"error", %{"reason" => "unsupported_profile"}}, state)

  defp busy_sentence, do: "Fermix is already fetching as much media as it may. Try again."

  # The relay staged the blob, or says why not: granted as any engine grants
  # it, and the staged copy goes once the grant took its own.
  defp media_answer(ref, {:ok, media}, state) do
    granted = state.media_grants_module.grant(state.media_grants, media, self())
    :ok = Media.discard(state.staging, ref)
    reply(granted_answer(granted, media), state)
  end

  defp media_answer(ref, {:error, :media_missing}, state),
    do: reply({"media_missing", %{"ref" => ref}}, state)

  defp media_answer(ref, {:error, {:unreachable, sentence}}, state),
    do: reply(request_failed(sentence, ref), state)

  defp media_answer(ref, {:error, reason}, state) do
    Logger.warning("desktop tunnel could not fetch media #{ref}: #{inspect(reason)}")
    reply(request_failed("Fermix could not fetch that file from the server.", ref), state)
  end

  defp granted_answer({:ok, path}, media) do
    {"media_path",
     %{
       "ref" => media.ref,
       "path" => path,
       "kind" => media.kind,
       "mime" => media.mime,
       "size_bytes" => media.size_bytes,
       "sha256" => media.ref
     }}
  end

  defp granted_answer({:error, :media_missing}, media),
    do: {"media_missing", %{"ref" => media.ref}}

  defp granted_answer({:error, reason}, media) do
    Logger.warning("desktop tunnel could not grant media #{media.ref}: #{inspect(reason)}")
    request_failed("Fermix could not make a file for that media.", media.ref)
  end

  defp request_failed(message, ref),
    do: {"error", %{"reason" => "request_failed", "message" => message, "ref" => ref}}

  defp reply({type, payload}, state) do
    case write(type, payload, state) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, close(state)}
    end
  end

  defp write_reply({type, payload}, state) do
    case write(type, payload, state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  # -- endings -------------------------------------------------------------------

  defp refuse(reason, message, state) do
    _ = write_error(reason, message, state)
    {:stop, :normal, close(state)}
  end

  defp write_error(reason, message, state) do
    payload =
      if message, do: %{"reason" => reason, "message" => message}, else: %{"reason" => reason}

    _ = write("error", payload, state)
    state
  end

  defp write(type, payload, state) do
    with {:ok, line} <- Protocol.encode_server_event(type, payload) do
      :gen_tcp.send(state.socket, line)
    end
  end

  # The channel ends with the connection; the relay tells the primary.
  defp close(%{channel: nil} = state), do: state

  defp close(state) do
    :ok = Relay.close_channel(state.relay, state.channel)
    %{state | channel: nil}
  end
end
