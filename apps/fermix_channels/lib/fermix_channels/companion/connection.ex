defmodule FermixChannels.Companion.Connection do
  @moduledoc """
  One client connection on `companion.sock`.

  The endpoint starts it and hands it the accepted socket; from then on this
  process owns the socket, so the fd closes the instant it exits, however it
  exits. It reads newline-delimited JSON through `FermixCore.Companion.Protocol`,
  enforces the mandatory hello handshake exactly as the Realtime socket does,
  and serves the chat vocabulary through the request path the phone shares
  (`Companion.Requests`).

  A `msg` or `command` runs in one supervised worker at a time, so this process
  stays free for `cancel`, history and search while a request is claimed and
  ingested; the worker is not linked, because a claimed request must settle
  whether or not its client stays. Everything the turn says afterwards arrives
  here from `Channels.Companion` through the registry this connection joins
  after its handshake.

  A protocol violation (a malformed or oversized line, an unknown event, an
  event before the handshake, a second hello) is answered with one `error` and
  the connection closes. A request that fails is answered with one `error` and
  the connection stays open.

  The version its hello declared is the connection's value in that registry,
  or this daemon's newest where a newer client still speaks it
  (`client_hello.min_protocol_version`, M97 §3.4), which the `server_hello`
  names as `protocol_version`; it is never sent a server event a later
  version brought
  (`Protocol.server_event_version/1`): a version 2 client never sees
  `row_updated`, `media_path` or `media_missing`. A client event a later
  version brought (`Protocol.client_event_version/1`) is refused as unknown.
  Whoever asks whether a turn may end with no reply reads the versions
  attached there (M56 §6).

  ## Media (version 3, M66)

  A `media_fetch` is served only for a ref a row of the profile names, read
  with the query the phone's own `media_fetch` uses
  (`Timeline.media_descriptor/3`), and granted as a managed file through
  `Companion.MediaGrants` (`:media_grants`), which holds it for this process
  until a `media_release` for the ref or this process's exit. Nothing to grant
  is answered `media_missing`; a failure of the daemon's own is answered
  `request_failed` naming the ref, and the connection stays open.

  ## Proposals (version 4, M60 app surface §3.7)

  A mandate's proposals reach only a connection on version 4 that was placed
  as the owner's (`:independent`): `proposal` and `proposal_resolved`
  (`Protocol.owner_server_events/0`) are written to no other, as an event a
  later version brought is not (a watcher's follow-up card needs version 5,
  `Protocol.server_payload_version/2`), and the card of every proposal still waiting
  follows the `server_hello` in the step that joined the registry, read from
  `cue_proposals` (`Companion.Proposals.waiting/1`), so it survives a restart.
  A `proposal_answer` is served in the step that read it (one or two Repo
  calls; a confirmed call runs in a task of core's): `accepted` once the
  decision is recorded, then `proposal_resolved` when core announces the end,
  or `error: request_failed` with core's sentence. From a connection placed
  otherwise it is refused, and nothing runs. `:proposal_opts` are core's
  `Cues.Proposals` options (a test's repo and seams).

  ## Always On (version 6, M75 lean v1 §7)

  A connection whose hello declared version 6 subscribes to the Always On
  watch (`FermixCore.Home.StatusWatch`, `:status_watch`, nil for none) in the
  step that joins the registry, before its `server_hello` is written, and
  writes `home_status_changed` each time the watch tells it: once after the
  hello unless Always On is off, then at each change. The app reads
  `home.status` itself. A connection on version 5 never subscribes.

  ## Lists (version 6, M85 §07)

  The owner's lists, for a connection on version 6 placed as the owner's
  (`FermixCore.Checklists.Registry` refuses any other with its sentence):
  `checklists_pull` is answered `checklists`, the index, and from then on
  this connection hears every change as the index again; `checklist_pull` is
  answered `checklist`, the whole list (with the rows removed in the last 30
  days when it says `removed`), and the connection holds the list, at most 16
  (`Companion.Kept`). A `checklist_edit` runs in the step that read it,
  through the same transaction as the model's, answered `accepted` (a
  `client_msg_id` already applied is `duplicate: true` and changes nothing) or
  `error: request_failed` with the engine's sentence; a `create` holds the
  list it made. Pulls are answered in the step that read them, as pages are.

  Every committed change, whoever made it, reaches this process as
  `{:checklists_changed, lists}` (`Companion.ChecklistNotifier`); what it
  holds is marked pending, and when its window ends (`:checklist_window_ms`,
  100 ms) each pending list goes out once, whole, with `made`, then the index.
  A connection that never pulled is sent nothing, and a version 5 one cannot
  pull. A turn this connection carries says it draws lists
  (`metadata.draws_lists`) once it has pulled the index. `:checklist_opts` are
  the Registry's options (a test's repo and notifier).

  The pull, edit and flush plumbing is one for every kind of thing Fermix
  keeps (M89 §07): what the connection holds of a kind is `Companion.Kept`,
  and what the kind is on the wire, its store calls, events and shapes, is
  its `Companion.KeptKind` module (`Companion.Checklists` for the lists,
  `Companion.Trips` for the trips).

  ## Trips (version 8, M89 §06)

  The owner's trips are the lists' family again, under the lists' rules:
  `trips_pull`, `trip_pull` and `trip_edit` are served as the lists' events
  are, by the same plumbing, for a connection on version 8 placed as the
  owner's (`FermixCore.Trips.Registry` refuses any other with its sentence),
  and a version 7 one is refused each as unknown. The connection holds at
  most 16 trips apart from its lists, and their changes,
  `{:trips_changed, trips}` from the same notifier, wait in a window of their
  own (`:trip_window_ms`, 100 ms) before each pending trip goes out whole,
  with `made`, then the index; a day's turn that moves the index (D14,
  `{:trips_changed, []}`) sends the index alone. A `trip_share` is neither a
  pull nor an edit: it is answered `trip_shared`, the trip's shared form, in
  the step that read it, or `error: request_failed` with the share's
  `client_msg_id`. A turn this connection carries says it draws trips
  (`metadata.draws_trips`) once it has pulled the trips index. `:trip_opts`
  are the Registry's options. A phone's list channel serves them too (below).

  ## Blocks under a reply (version 8)

  Every line is encoded after the one filter a reply's blocks leave by
  (`FermixCore.ReplyBlocks.for_session/5`): a `text_done`, a `row` and each
  message of a `history_page` keep only the block types this connection's
  version carries, so a version 7 client is sent no `events` block. The
  block types sent by name (`choices`, `email_drafts`) are kept from
  version 8 only for a connection whose hello named them
  (`client_hello.draws`, read by `ReplyBlocks.hello_draws/1` and kept for
  the connection's life as `ReplyBlocks.named_types/1` gives them), and a
  row with drafts reaches it with its text cut to the reply's sentence. A
  turn this connection carries says what it draws by the same answer
  (`ReplyBlocks.drawn_types/4`), one stamp a type
  (`ReplyBlocks.draws_stamps/1`): lists and trips once it pulled their
  index, events from version 8 (`metadata.draws_events`), and each type
  sent by name it named (`draws_choices`, `draws_email_drafts`). A phone's
  list channel (below) carries no reply and names none.

  ## A phone's list channel (M85 E4)

  A phone's list channel (`Desktop.Companion`) runs this connection in the
  lists scope (`scope: :lists`): it takes `client_hello`, `checklists_pull`,
  `checklist_pull` and `checklist_edit`, on version 8 the trips' four
  (`trips_pull`, `trip_pull`, `trip_edit` and `trip_share`, M89 §06) and on
  version 9 dictation's four, with version 10's two (below), and refuses every
  other client event as `unknown_event`, closing, as an event newer than its
  version is refused.
  It joins no timeline: it registers under `{:lists, profile}`, which only the
  list notifier reaches, never under the profile its turns' rows, read state
  and streams go to; no waiting approval or proposal follows its hello and it
  subscribes to no Always On watch. Its edits are made via `:made_via`
  (`"phone"`; a connection of the Mac's is `"mac"`), and the process
  `:draws_to` names (the phone's session) is told `:list_channel_draws` once,
  when the channel first pulls the index, so the phone's turns say they draw
  lists, and `:trip_channel_draws` once, when it first pulls the trips index.

  ## Files (version 7)

  The hello tells the owner's connection (`:independent`) where to hand the
  daemon a file, `attachments: {dir, max_bytes}`, read from
  `Companion.Inbox` (`:inbox`) while the media store runs; any other
  connection, a connection with no inbox (`nil`), one that takes no files
  (`takes_files: false`, as a tunnel on the primary is started, since the
  app is on another computer, though Code still reads the inbox's copies
  folder) and a hello while the store is down get none. Every hello
  carries `commands`, the slash commands of
  `Gateway.Commands.Registry.catalog/0`, the phone's list.

  An `attach_file` from a version 7 owner's connection is served in the step
  that read it, as a grant is: the inbox reads the file into the media store
  and removes it, and the answer is `attach_status` (`present`) or
  `error: request_failed` with the inbox's sentence and the `attach_id`. From
  any other connection it is refused the same way and its file removed
  unread, and with no inbox or no intake it is refused too (an engine in
  the device role refuses it as every write, naming the `attach_id`). A
  `msg` that names an
  attachment is taken only from a
  version 7 owner's connection, and refused `attachments_unsupported` (and the
  connection closed) from any other; one whose attachment the store no longer
  holds fails after `accepted` with its sentence, the connection kept.

  ## Dictation (version 9)

  A connection on version 9 placed as the owner's may dictate, a phone's list
  channel among them, one dictation at a time (`Companion.Dictation`); from
  any other the four events are
  refused as unknown, closing. This process only passes the sound on and
  writes what comes back, so the chat on this connection waits for no
  provider, and a dictation for no answer of the chat's. A `dictation_start`
  while another runs is ended `busy` in the step that read it, one for the
  dictation that runs is ignored, and so are sound, finish and cancel for an
  id that does not run. A cancelled dictation is forgotten at once: what it
  had already sent here is dropped unread. One that crashed is ended `failed`.
  `:dictation_opts` are `Dictation.start/2`'s.

  On version 10 a client can say that a dictation may be near
  (`dictation_prepare`) or no longer is (`dictation_release`), refused where the
  four are. The first starts the dictation's process with no dictation in it, at
  most one a connection, and the next `dictation_start` is given to that one;
  what it does meanwhile is its own (`Companion.Dictation`, before the
  dictation), and it tells this process nothing. Neither is ever answered, and
  both are nothing while a dictation runs, or on an engine in the device role.

  Nothing of it needs the chat but the hello, so a client may keep a
  connection for dictation alone. An engine in the device role has no provider
  to ask and ends a start `failed` with the sentence that refuses a write.

  ## The primary epoch (M75 D14)

  The hello carries the home's primary epoch, read through
  `Mobile.Identity.primary_epoch/1` when the hello arrives (`:primary_epoch`, a
  test's stand-in), since no process holds the identity for this socket. Only
  a home that never booted as the primary has none, which a device-role
  desktop can be, and announces none. The primary refuses a client that has
  seen a higher one (`stale_primary`) and joins nothing. A device-role engine
  (`FermixCore.Home.Role`, `:engine_role` in `:request_opts` its stand-in, as
  for `Companion.Requests`) refuses no client for it: its home is a retired
  copy, and refusing a lower primary is the client's rule. Every hello names
  the engine's role (`server_hello.role`), so a client compares a primary's
  epoch only.

  While this home moves away (`FermixCore.Home.Move.moving_to/1`,
  `:move_in_progress` a test's stand-in), a device-role refusal is
  `primary_unreachable` with the sentence that the message is kept until the
  move is done, and the connection is closed, as a desktop's is while its
  server is unreachable: the app keeps the message and sends it again once
  the engine is back. A device with no move under way keeps `request_failed`. An epoch that cannot be read refuses the hello
  (`primary_epoch_unavailable`).

  ## Who is on the other end (SIDE-V1)

  When the socket is handed over, before any line is read, the connection
  places the process that connected (`FermixCore.SocketPeer`, the resolver the
  daemon control socket and the ACP socket use) and hands the answer with every
  `msg` and `command` it queues, for `Channels.Companion` to stamp on the turn as
  `metadata.caller`. A client started by the daemon's own shell command is the
  agent, not the Mac app, so its turns are unattended, as are a detached
  client's. A connection that cannot be placed is refused with one `error`
  (`unidentified_client`) and closed.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Checklists
  alias FermixChannels.Companion.CodeChannel
  alias FermixChannels.Companion.Dictation
  alias FermixChannels.Companion.DictationEnd
  alias FermixChannels.Companion.Fanout
  alias FermixChannels.Companion.Inbox
  alias FermixChannels.Companion.Kept
  alias FermixChannels.Companion.MediaGrants
  alias FermixChannels.Companion.Output
  alias FermixChannels.Companion.Proposals
  alias FermixChannels.Companion.Requests
  alias FermixChannels.Companion.Trips
  alias FermixChannels.Companion.Turns
  alias FermixChannels.Gateway.Commands.Registry, as: CommandRegistry
  alias FermixChannels.Mobile.Identity
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol, as: CodingProtocol
  alias FermixCore.Companion.Protocol
  alias FermixCore.Companion.Timeline
  alias FermixCore.Home.Move
  alias FermixCore.Home.Role
  alias FermixCore.Home.StatusWatch
  alias FermixCore.ReplyBlocks
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.SocketPeer
  alias FermixCore.Text
  alias FermixCore.Transcription.Support, as: TranscriptionSupport

  @profile "main"
  @code_version CodingProtocol.version()
  @max_pending_requests 32
  @max_tracked_streams 8
  # One `history_page` is one line; the rows are cut to fit under the 64 KiB
  # line a client reads.
  @max_page_bytes 60 * 1_024
  @handover_timeout_ms 5_000
  @task_not_running_message "No task of that call is still running under that revision."
  @checklist_window_ms 100
  @trip_window_ms 100
  @max_error_message_bytes 512
  @attachment_gone_message "Fermix no longer has a file this message names. Attach it again."

  # The closed vocabulary of `error.reason` this socket sends, besides
  # `unsupported_protocol_version`, `max_clients_reached` (the endpoint's),
  # `unidentified_client` (the handover's), the field and event errors that name
  # what they refused, and `request_failed`, which every other failure becomes.
  @named_reasons ~w(
    invalid_json invalid_event missing_type attachments_unsupported missing_protocol_version
    invalid_protocol_version line_too_large handshake_required unexpected_client_hello
    client_message_conflict unsupported_profile request_backlog_full stale_primary
    primary_epoch_unavailable primary_unreachable
  )a

  @type state :: map()

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Every `error.reason` this socket can send."
  @spec error_reasons() :: [String.t()]
  def error_reasons do
    Enum.map(@named_reasons, &Atom.to_string/1) ++
      ~w(missing_field invalid_field unknown_event unsupported_protocol_version
         max_clients_reached unidentified_client request_failed)
  end

  @doc """
  Recover one stored companion request at boot. Nobody is waiting for its
  `accepted`; its turn speaks to every connection that has joined by then.
  """
  @spec recover_request(map(), map(), keyword()) :: :ok | {:error, term()}
  def recover_request(row, %{transport: :companion}, opts) when is_map(row) and is_list(opts) do
    sink = &sink(Companion.registry(), &1, &2)

    opts =
      [agent: Turns, settlement_owner: Turns]
      |> Keyword.merge(opts)
      |> Keyword.put(:event_sink, sink)

    Requests.recover(row, transport(nil), opts)
  end

  @impl true
  def init(opts) do
    state = %{
      socket: Keyword.fetch!(opts, :socket),
      buffer: "",
      version: nil,
      streams: %{},
      pending: [],
      worker: nil,
      registry: Keyword.get(opts, :registry, Companion.registry()),
      approvals: Keyword.get(opts, :approvals, Approvals.server()),
      task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      request_opts: Keyword.get(opts, :request_opts, []),
      # The grants server, and the module that speaks to it (a test's stand-in).
      media_grants: Keyword.get(opts, :media_grants, MediaGrants),
      media_grants_module: Keyword.get(opts, :media_grants_module, MediaGrants),
      # The attachment inbox (version 7), nil for none, and whether this
      # app hands it files: an app on another computer does not.
      inbox: Keyword.get(opts, :inbox),
      takes_files: Keyword.get(opts, :takes_files, true),
      proposal_opts: Keyword.get(opts, :proposal_opts, []),
      # The dictation that runs (moduledoc): its id, process and monitor.
      dictation_opts: Keyword.get(opts, :dictation_opts, []),
      dictation: nil,
      # The process that has none yet and awaits one: it and its monitor.
      awaiting_dictation: nil,
      dictated?: false,
      # The Always On watch a version 6 connection subscribes to.
      status_watch: Keyword.get(opts, :status_watch, StatusWatch),
      # What Fermix keeps (moduledoc), by kind: what this connection holds of
      # each, the kind's store options, and how long a change waits to go out.
      kept: %{
        Checklists =>
          Kept.new(
            Keyword.get(opts, :checklist_opts, []),
            Keyword.get(opts, :checklist_window_ms, @checklist_window_ms)
          ),
        Trips =>
          Kept.new(
            Keyword.get(opts, :trip_opts, []),
            Keyword.get(opts, :trip_window_ms, @trip_window_ms)
          )
      },
      # A phone's list channel (moduledoc): the scope it serves, who its edits
      # are made via, and the session told when it draws lists.
      scope: scope!(Keyword.get(opts, :scope, :all)),
      coding_opts: Keyword.get(opts, :coding, []),
      code_pairing: Keyword.get(opts, :code_pairing),
      code_device: Keyword.get(opts, :code_device, {:desktop, Service.local_desktop()}),
      code: nil,
      made_via: made_via!(Keyword.get(opts, :made_via, "mac")),
      draws_to: Keyword.get(opts, :draws_to),
      # The block types sent by name its hello named (moduledoc).
      named_draws: [],
      # Placed once at handover, before any line is read (moduledoc); the
      # daemon's process and platform are seams a test stands in for.
      daemon_os_pid: Keyword.get(opts, :daemon_os_pid, String.to_integer(System.pid())),
      os: Keyword.get(opts, :os, :os.type()),
      primary_epoch: Keyword.get(opts, :primary_epoch, fn -> Identity.primary_epoch() end),
      move_in_progress:
        Keyword.get(opts, :move_in_progress, fn -> Move.moving_to(ConfigStore.fermix_home()) end),
      caller: nil
    }

    {:ok, state, @handover_timeout_ms}
  end

  # However the connection ends, the Code sessions its app had open close.
  @impl true
  def terminate(_reason, %{scope: :code, code: code} = state) when not is_nil(code),
    do: CodeChannel.release(state)

  def terminate(_reason, _state), do: :ok

  @impl true
  def handle_info(:socket_handover, state) do
    case SocketPeer.classify(state.socket, state.daemon_os_pid, state.os) do
      {:ok, caller} -> arm(%{state | caller: caller})
      # Nobody is left to read a refusal, as when the socket reads closed.
      {:error, :peer_closed} -> {:stop, :normal, state}
      {:error, reason} -> refuse_unplaced(reason, state)
    end
  end

  # The endpoint died between starting this process and handing it the socket.
  def handle_info(:timeout, %{version: nil, buffer: ""} = state),
    do: {:stop, {:shutdown, :handover_timeout}, state}

  def handle_info({:tcp, socket, bytes}, %{socket: socket} = state) do
    case drain_lines(%{state | buffer: state.buffer <> bytes}) do
      {:cont, state} -> rearm(state)
      {:stop, state} -> {:stop, :normal, state}
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state) do
    Logger.debug("companion connection read error: #{inspect(reason)}")
    {:stop, :normal, state}
  end

  def handle_info(message, %{scope: :code, code: code} = state) when not is_nil(code),
    do: CodeChannel.handle_info(message, state)

  def handle_info({:companion_event, event}, state),
    do: write_event(event, forget_stream(event, state))

  def handle_info({:companion_stream, turn_id, update}, state),
    do: write_stream(turn_id, update, state)

  # Always On changed (version 6): the client reads `home.status` itself.
  def handle_info(:home_status_changed, state),
    do: write_event(%{"t" => "home_status_changed"}, state)

  def handle_info({:checklists_changed, changes}, state),
    do: {:noreply, kept_changed(Checklists, changes, state)}

  def handle_info(:checklists_flush, state), do: flush_kept(Checklists, state)

  def handle_info({:trips_changed, changes}, state),
    do: {:noreply, kept_changed(Trips, changes, state)}

  def handle_info(:trips_flush, state), do: flush_kept(Trips, state)

  def handle_info({:companion_dictation, pid, event}, %{dictation: %{pid: pid}} = state),
    do: dictated(event, state)

  # Of a dictation that was cancelled.
  def handle_info({:companion_dictation, _gone, _event}, state), do: {:noreply, state}

  # Why it crashed is not looked at: that can hold what was said.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{dictation: %{ref: ref}} = state) do
    event = DictationEnd.event(state.dictation.id, :crashed)
    write_event(event, %{state | dictation: nil})
  end

  # It had no dictation, so there is no end to write. The next one starts afresh.
  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{awaiting_dictation: %{ref: ref}} = state
      ),
      do: {:noreply, %{state | awaiting_dictation: nil}}

  def handle_info({:companion_request_failed, client_msg_id, reason}, state),
    do: write_request_error(while_moving(reason, state), client_msg_id, state)

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{worker: {ref, client_msg_id}} = state) do
    state = %{state | worker: nil}

    with {:noreply, state} <- worker_exit(reason, client_msg_id, state) do
      start_next_request(state)
    end
  end

  def handle_info(message, state) do
    Logger.debug("companion connection ignored #{inspect(message)}")
    {:noreply, state}
  end

  # A crash report of a connection that dictated shows none of it.
  @impl true
  def format_status(%{state: %{dictated?: true}} = status),
    do: TranscriptionSupport.private_status(status)

  def format_status(status), do: status

  defp arm(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, reason} -> {:stop, {:shutdown, {:socket_arm_failed, reason}}, state}
    end
  end

  defp refuse_unplaced(reason, state) do
    Logger.warning(
      "companion connection refusing a client the daemon could not identify: #{inspect(reason)}"
    )

    _ = send_event("error", error_payload({:unidentified_client, reason}, nil), state)
    {:stop, :normal, state}
  end

  defp rearm(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  defp drain_lines(%{buffer: buffer} = state) do
    case :binary.split(buffer, "\n") do
      [line, rest] -> process_line(line, %{state | buffer: rest})
      [_partial] -> partial_line(state)
    end
  end

  defp partial_line(state) do
    if byte_size(state.buffer) > Protocol.max_line_bytes(),
      do: refuse(:line_too_large, state),
      else: {:cont, state}
  end

  defp process_line(line, state) do
    cond do
      byte_size(line) > Protocol.max_line_bytes() -> refuse(:line_too_large, state)
      String.trim(line) == "" -> drain_lines(state)
      true -> line |> String.trim() |> handle_line(state) |> continue_draining()
    end
  end

  defp continue_draining({:cont, state}), do: drain_lines(state)
  defp continue_draining({:stop, state}), do: {:stop, state}

  defp handle_line(line, %{scope: :code, code: code} = state) when not is_nil(code),
    do: CodeChannel.request(line, state)

  defp handle_line(line, state) do
    case Protocol.decode_client_event(line) do
      {:ok, event} -> dispatch(event, state)
      {:error, reason} -> refuse(reason, state)
    end
  end

  defp dispatch(%{type: "client_hello", payload: payload}, state), do: hello(payload, state)
  defp dispatch(_event, %{version: nil} = state), do: refuse(:handshake_required, state)

  # An event a later version brought is not in the vocabulary of a connection
  # whose hello declared an older one.
  defp dispatch(%{type: type} = event, state) do
    cond do
      Protocol.client_event_version(type) > state.version -> refuse({:unknown_event, type}, state)
      not in_scope?(type, state) -> refuse({:unknown_event, type}, state)
      not dictation_admitted?(type, state) -> refuse({:unknown_event, type}, state)
      not attachments_admitted?(event, state) -> refuse(:attachments_unsupported, state)
      true -> serve_admitted(event, state)
    end
  end

  # A `msg` names an attachment only on the version that brought
  # `attach_file`, from the owner's connection, the only one an `attach_file`
  # is taken from (moduledoc).
  defp attachments_admitted?(%{type: "msg", payload: %{"attach_ids" => [_ | _]}}, state) do
    state.version >= Protocol.client_event_version("attach_file") and
      state.caller == :independent
  end

  defp attachments_admitted?(_event, _state), do: true

  @ahead_events ~w(dictation_prepare dictation_release)
  @dictation_events ~w(dictation_start dictation_audio dictation_finish dictation_cancel) ++
                      @ahead_events

  # Only the owner's connection dictates (moduledoc).
  defp dictation_admitted?(type, state),
    do: type not in @dictation_events or state.caller == :independent

  @list_events ~w(checklists_pull checklist_pull checklist_edit trips_pull trip_pull trip_edit
                  trip_share)

  # A phone's list channel serves the lists, the trips and dictation alone
  # (moduledoc).
  defp in_scope?(type, %{scope: :lists}),
    do: type in @list_events or type in @dictation_events

  defp in_scope?(_type, %{scope: :all}), do: true

  defp scope!(scope) when scope in [:all, :lists, :code], do: scope
  defp made_via!(via) when via in ["mac", "phone"], do: via

  # The events that read or write the home's store, or start what asks a
  # provider, besides a `msg` or `command`, which `Requests.request/3` refuses
  # itself before it claims anything.
  @store_events ~w(cancel read_state proposal_answer checklist_edit attach_file history_pull
                   history_search checklists_pull checklist_pull trips_pull trip_pull trip_edit
                   trip_share dictation_start dictation_prepare)

  # A device-role engine runs a retired copy of a moved home (M75) and opens
  # no database and asks no provider: every event that would is refused by
  # name, before anything is read, with the sentence `Requests.request/3`
  # gives a `msg`.
  defp serve_admitted(%{type: type} = event, state) when type in @store_events do
    role = Keyword.get_lazy(state.request_opts, :engine_role, &Role.recorded/0)

    case Role.admit(role) do
      :ok -> serve(event, state)
      {:error, refusal} -> refuse_write(event, refusal, state)
    end
  end

  defp serve_admitted(event, state), do: serve(event, state)

  # A proposal answer, a list's or a trip's edit and a share name themselves,
  # so the refusal carries the id; a cancel's id names the request it would
  # stop, which has not failed.
  defp refuse_write(%{type: type, payload: payload}, refusal, state)
       when type in ["proposal_answer", "checklist_edit", "trip_edit", "trip_share"] do
    refusal = while_moving(refusal, state)

    case send_event("error", error_payload(refusal, payload["client_msg_id"]), state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  # A file's refusal names it, and the file goes unread.
  defp refuse_write(%{type: "attach_file", payload: %{"attach_id" => id}}, refusal, state) do
    :ok = discard_attachment(id, state)
    error = refusal |> while_moving(state) |> error_payload(nil) |> Map.put("attach_id", id)
    written(send_event("error", error, state), state)
  end

  # A dictation always has an end, and this is it.
  defp refuse_write(%{type: "dictation_start", payload: %{"dictation_id" => id}}, refusal, state),
    do: end_dictation(id, refusal, state)

  # Never answered, and there is nothing to connect to from here.
  defp refuse_write(%{type: "dictation_prepare"}, _refusal, state), do: {:cont, state}

  defp refuse_write(_event, refusal, state) do
    case while_moving(refusal, state) do
      {:primary_unreachable, _sentence} = moving -> refuse(moving, state)
      refusal -> answer({:error, refusal}, state)
    end
  end

  # A device-role refusal while this home moves away: the message waits, as
  # for an unreachable server.
  defp while_moving({:device_role, _sentence} = refusal, state) do
    case state.move_in_progress.() do
      {:ok, name} ->
        {:primary_unreachable,
         "Fermix is moving this home to #{name}; your message is kept until it is done."}

      :none ->
        refusal
    end
  end

  defp while_moving(reason, _state), do: reason

  defp serve(%{type: type} = event, state) when type in ["msg", "command"],
    do: queue_request(event, state)

  defp serve(%{type: "cancel", payload: payload}, state),
    do: answer(Requests.cancel(payload, request_opts(state)), state)

  defp serve(%{type: "history_pull", payload: payload}, state),
    do: answer(Requests.history(payload, transport(self()), read_opts(state)), state)

  defp serve(%{type: "history_search", payload: payload}, state),
    do: answer(Requests.search(payload, transport(self()), read_opts(state)), state)

  defp serve(%{type: "read_state", payload: payload}, state),
    do: answer(Requests.read_state(payload, request_opts(state)), state)

  defp serve(%{type: "media_fetch", payload: payload}, state), do: media_fetch(payload, state)
  defp serve(%{type: "media_release", payload: payload}, state), do: media_release(payload, state)

  defp serve(%{type: "proposal_answer", payload: payload}, state),
    do: proposal_answer(payload, state)

  defp serve(%{type: "checklists_pull", payload: payload}, state),
    do: pull_index(Checklists, payload, state)

  defp serve(%{type: "checklist_pull", payload: payload}, state),
    do: pull_one(Checklists, payload, state)

  defp serve(%{type: "checklist_edit", payload: payload}, state),
    do: kept_edit(Checklists, payload, state)

  defp serve(%{type: "trips_pull", payload: payload}, state),
    do: pull_index(Trips, payload, state)

  defp serve(%{type: "trip_pull", payload: payload}, state),
    do: pull_one(Trips, payload, state)

  defp serve(%{type: "trip_edit", payload: payload}, state),
    do: kept_edit(Trips, payload, state)

  defp serve(%{type: "trip_share", payload: payload}, state), do: share_trip(payload, state)

  defp serve(%{type: "attach_file", payload: payload}, state), do: attach_file(payload, state)

  defp serve(%{type: type, payload: payload}, state) when type in @dictation_events,
    do: dictation(type, payload, state)

  # A repeat hello is a protocol violation: the handshake is one transition.
  defp hello(_payload, %{version: version} = state) when is_integer(version),
    do: refuse(:unexpected_client_hello, state)

  defp hello(
         %{"scope" => "code", "coding_v" => @code_version, "protocol_version" => version} =
           payload,
         state
       )
       when state.scope in [:all, :code] do
    with {:ok, served} when served >= 8 <-
           Protocol.negotiate(version, payload["min_protocol_version"]),
         :primary <- engine_role(state),
         :none <- state.move_in_progress.(),
         {:ok, epoch} <- state.primary_epoch.(),
         true <- is_nil(payload["primary_epoch"]) or payload["primary_epoch"] <= epoch,
         {:ok, ready} <- CodeChannel.open(state, served, epoch, payload["notices_v"]) do
      {:cont, ready}
    else
      _ -> refuse({:invalid_field, "scope"}, state)
    end
  end

  defp hello(%{"scope" => _}, state), do: refuse({:invalid_field, "scope"}, state)
  defp hello(_payload, %{scope: :code} = state), do: refuse({:invalid_field, "scope"}, state)

  # A newer client that still speaks this daemon's newest version is served
  # it, and the hello says so (M97 §3.4: the window runs both ways).
  defp hello(%{"protocol_version" => version} = payload, state) do
    state = %{state | named_draws: named_draws(payload, state)}

    case Protocol.negotiate(version, payload["min_protocol_version"]) do
      {:ok, ^version} ->
        primary_hello(version, payload, %{}, state)

      {:ok, served} ->
        primary_hello(served, payload, served_field(served), state)

      {:error, direction} ->
        refuse_version(direction, version, state)
    end
  end

  defp served_field(served), do: %{"protocol_version" => served}

  # The block types sent by name the hello's `draws` named, read by the one
  # rule both wires read such a list by; a phone's list channel carries no
  # reply and names none (moduledoc).
  defp named_draws(_payload, %{scope: :lists}), do: []

  defp named_draws(payload, %{scope: :all}),
    do: ReplyBlocks.named_types(ReplyBlocks.hello_draws(payload["draws"]))

  # The client's highest-seen epoch against the home's (moduledoc). The hello
  # names the engine's role, so a client compares a primary's epoch only.
  defp primary_hello(version, payload, served, state) do
    role = engine_role(state)
    named = Map.put(served, "role", Atom.to_string(role))

    case state.primary_epoch.() do
      {:ok, mine} ->
        view = CodeChannel.advertise(named, state, version, payload["caps"])
        epoch_hello(version, {role, mine}, {payload["primary_epoch"], view}, state)

      :absent ->
        join(version, named, state)

      {:error, reason} ->
        refuse_unread_epoch(reason, state)
    end
  end

  # Only the primary refuses a client that has met a later primary.
  defp epoch_hello(version, {role, mine}, {theirs, named}, state) do
    if role == :primary and is_integer(theirs) and theirs > mine,
      do: refuse_stale_primary(mine, theirs, state),
      else: join(version, Map.put(named, "primary_epoch", mine), state)
  end

  defp engine_role(state) do
    %{role: role} = Keyword.get_lazy(state.request_opts, :engine_role, &Role.recorded/0)
    role
  end

  defp join(version, epoch, state) do
    {min, max} = Protocol.supported_version_range()

    server_hello =
      %{"min_version" => min, "max_version" => max, "commands" => CommandRegistry.catalog()}
      |> Map.merge(epoch)
      |> offer_attachments(state)

    with {:ok, _owner} <- Registry.register(state.registry, registry_key(state), version),
         :ok <- watch_home(version, state),
         :ok <- send_event("server_hello", server_hello, state),
         :ok <- send_pending_approvals(state),
         state = %{state | version: version},
         :ok <- send_waiting_proposals(state) do
      {:cont, state}
    else
      _failed -> {:stop, state}
    end
  end

  # A phone's list channel joins no timeline: only the list notifier reaches
  # its key (moduledoc).
  defp registry_key(%{scope: :lists}), do: {:lists, @profile}
  defp registry_key(%{scope: :all}), do: @profile

  # The inbox and the largest file it takes, for the owner's connection alone
  # and only while the store runs (moduledoc).
  defp offer_attachments(hello, %{caller: :independent, inbox: inbox, takes_files: true})
       when inbox != nil do
    case Inbox.offer(inbox) do
      {:ok, offer} -> Map.put(hello, "attachments", offer)
      {:error, :store_not_running} -> hello
    end
  end

  defp offer_attachments(hello, _state), do: hello

  # Before the hello is written, so the watch's first word follows it.
  defp watch_home(_version, %{scope: :lists}), do: :ok

  defp watch_home(version, %{status_watch: watch}) do
    if watch != nil and Protocol.server_event_version("home_status_changed") <= version,
      do: StatusWatch.subscribe(watch, self()),
      else: :ok
  end

  # Every proposal still waiting follows the server_hello, oldest first, for
  # the owner's connection on version 4 alone (moduledoc); one that arrives
  # meanwhile may come twice, and the client keys cards by `proposal_id`.
  defp send_waiting_proposals(%{scope: :lists}), do: :ok

  defp send_waiting_proposals(state) do
    state.proposal_opts
    |> Proposals.waiting()
    |> Enum.filter(fn %{"t" => type} = event -> owner_reads?(type, event, state) end)
    |> write_all(state)
  end

  defp write_all(events, state) do
    Enum.reduce_while(events, :ok, fn %{"t" => type} = event, :ok ->
      case send_event(type, Map.delete(event, "t"), state) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A proposal event is written to a connection on its version (a follow-up's
  # card, on version 5), placed as the owner's; every other event only needs
  # the version.
  defp owner_reads?(type, event, state) do
    Protocol.server_payload_version(type, event) <= state.version and
      (type not in Protocol.owner_server_events() or state.caller == :independent)
  end

  # An approval still waiting for the owner is written right after the
  # server_hello, in the step that joined the registry, so a client that was
  # not connected when it went out shows it, and its resolution can only
  # arrive after it. Only a card raised here: a phone's resolves only there.
  defp send_pending_approvals(%{scope: :lists}), do: :ok

  defp send_pending_approvals(state) do
    state.approvals
    |> Approvals.pending(@profile, :companion)
    |> Enum.reduce_while(:ok, fn approval, :ok ->
      case write_pending_approval(approval, state) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A card this wire has no shape for is a daemon bug, reported and skipped;
  # a socket that cannot be written ends the connection.
  defp write_pending_approval(%{"t" => type} = approval, state) do
    case encode(type, Map.delete(approval, "t"), state) do
      {:ok, line} ->
        :gen_tcp.send(state.socket, line)

      {:error, reason} ->
        Logger.error("companion connection dropped a waiting approval: #{inspect(reason)}")
        :ok
    end
  end

  defp refuse_stale_primary(mine, theirs, state) do
    Logger.warning(
      "companion hello refused as a stale primary: this engine is at epoch #{mine}, " <>
        "the client has seen epoch #{theirs}"
    )

    payload = %{
      "reason" => "stale_primary",
      "message" =>
        "This engine is at epoch #{mine}; you have seen epoch #{theirs}: " <>
          "the primary moved, reconnect to the current one"
    }

    _ = send_event("error", payload, state)
    {:stop, state}
  end

  defp refuse_unread_epoch(reason, state) do
    Logger.error("companion hello refused: the primary epoch cannot be read: #{inspect(reason)}")

    payload = %{
      "reason" => "primary_epoch_unavailable",
      "message" => Output.error_message({:primary_epoch_unavailable, reason})
    }

    _ = send_event("error", payload, state)
    {:stop, state}
  end

  defp refuse_version(direction, client_version, state) do
    {min, max} = Protocol.supported_version_range()

    payload = %{
      "reason" => "unsupported_protocol_version",
      "direction" => Atom.to_string(direction),
      "client_version" => client_version,
      "min_version" => min,
      "max_version" => max
    }

    _ = send_event("error", payload, state)
    {:stop, state}
  end

  defp answer(:ok, state), do: {:cont, state}

  defp answer({:error, reason}, state) do
    case send_event("error", error_payload(reason, nil), state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  # The grant is answered in the step that made it, as a page is (moduledoc).
  defp media_fetch(%{"profile_id" => @profile, "ref" => ref}, state) do
    {type, payload} = ref |> grant_media(state) |> media_answer(ref)

    case send_event(type, payload, state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  defp media_fetch(_payload, state), do: answer({:error, :unsupported_profile}, state)

  # Never answered: releasing a ref this connection does not hold changes
  # nothing.
  defp media_release(%{"profile_id" => @profile, "ref" => ref}, state) do
    :ok = state.media_grants_module.release(state.media_grants, ref, self())
    {:cont, state}
  end

  defp media_release(_payload, state), do: answer({:error, :unsupported_profile}, state)

  # Answered in the step that read it (moduledoc): `accepted` once core
  # recorded the decision, or core's sentence as `request_failed`.
  defp proposal_answer(%{"profile_id" => @profile, "client_msg_id" => id} = payload, state) do
    {type, reply} =
      case Proposals.answer(payload, state.caller, state.proposal_opts) do
        {:ok, _record} ->
          {"accepted", %{"client_msg_id" => id, "duplicate" => false}}

        {:error, sentence} ->
          {"error", %{"reason" => "request_failed", "message" => sentence, "client_msg_id" => id}}
      end

    case send_event(type, reply, state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  defp proposal_answer(%{"client_msg_id" => id}, state) do
    case send_event("error", error_payload(:unsupported_profile, id), state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  # --- files (moduledoc) ------------------------------------------------------------

  # Answered in the step that read it, as a grant is: `attach_status` once the
  # store holds the file, or the inbox's sentence naming the attach id.
  defp attach_file(%{"attach_id" => id} = payload, state) do
    {type, answer} = payload |> take_attachment(state) |> attachment_answer(id)
    written(send_event(type, answer, state), state)
  end

  defp take_attachment(%{"attach_id" => id}, %{caller: caller} = state)
       when caller != :independent do
    :ok = discard_attachment(id, state)
    {:error, :not_owner}
  end

  defp take_attachment(_payload, %{inbox: nil}), do: {:error, :no_inbox}
  defp take_attachment(_payload, %{takes_files: false}), do: {:error, :no_inbox}
  defp take_attachment(payload, state), do: Inbox.take(state.inbox, payload)

  defp discard_attachment(_attach_id, %{inbox: nil}), do: :ok
  defp discard_attachment(_attach_id, %{takes_files: false}), do: :ok
  defp discard_attachment(attach_id, state), do: Inbox.discard(state.inbox, attach_id)

  defp attachment_answer({:ok, :present}, id),
    do: {"attach_status", %{"attach_id" => id, "status" => "present"}}

  defp attachment_answer({:error, reason}, id) do
    Logger.warning("companion connection refused attachment #{id}: #{inspect(reason)}")

    {"error",
     %{"reason" => "request_failed", "message" => Inbox.describe_error(reason), "attach_id" => id}}
  end

  # --- kept things: the lists (moduledoc) ---------------------------------------------

  # The index, answered in the step that read it; from then on the connection
  # hears every change of the kind as the index again.
  defp pull_index(kind, %{"profile_id" => @profile}, state) do
    kept = kept(state, kind)

    case kind.index(state.caller, kept.opts) do
      {:ok, entries} ->
        :ok = tell_draws(kind, state)
        state = put_kept(state, kind, Kept.index_pulled(kept))

        written(
          send_event(kind.index_event(), kind.index_payload(@profile, entries), state),
          state
        )

      {:error, reason} ->
        kept_refusal(kind, reason, nil, state)
    end
  end

  defp pull_index(_kind, _payload, state), do: answer({:error, :unsupported_profile}, state)

  # The session a phone's list channel serves hears it draws the kind once, at
  # the first index this connection pulls (moduledoc).
  defp tell_draws(kind, %{draws_to: pid} = state) when is_pid(pid) do
    unless Kept.draws?(kept(state, kind)), do: send(pid, kind.draws_message())
    :ok
  end

  defp tell_draws(_kind, _state), do: :ok

  defp pull_one(kind, %{"profile_id" => @profile} = payload, state) do
    case Map.fetch(payload, kind.id_field()) do
      {:ok, id} -> pull_held(kind, id, payload["removed"] == true, state)
      :error -> answer({:error, :unsupported_profile}, state)
    end
  end

  defp pull_one(_kind, _payload, state), do: answer({:error, :unsupported_profile}, state)

  # One thing, whole, answered in the step that read it; the connection holds it.
  defp pull_held(kind, id, removed?, state) do
    kept = kept(state, kind)

    case kind.object(id, removed?, state.caller, kept.opts) do
      {:ok, snapshot} ->
        state = put_kept(state, kind, Kept.hold(kept, id, removed?))
        event = kind.object_payload(@profile, snapshot, removed?, %{})
        written(send_event(kind.object_event(), event, state), state)

      {:error, reason} ->
        kept_refusal(kind, reason, nil, state)
    end
  end

  defp kept_edit(kind, %{"profile_id" => @profile, "client_msg_id" => id} = payload, state) do
    opts = Keyword.put(kept(state, kind).opts, :made_via, state.made_via)

    case kind.edit(payload, state.caller, opts) do
      {:ok, %{duplicate: duplicate?} = done} ->
        state = edited(kind, payload, done, state)
        accepted = %{"client_msg_id" => id, "duplicate" => duplicate?}
        written(send_event("accepted", accepted, state), state)

      {:error, reason} ->
        kept_refusal(kind, reason, id, state)
    end
  end

  defp kept_edit(_kind, %{"client_msg_id" => id}, state) do
    case send_event("error", error_payload(:unsupported_profile, id), state) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  # A thing a device made is one it is drawing. A duplicate changed nothing, so
  # nobody else hears of it; the device that sent it again gets the thing once
  # more, with what its add had made.
  defp edited(kind, %{"op" => %{"op" => "create"}}, %{duplicate: false, id: id}, state),
    do: put_kept(state, kind, Kept.hold(kept(state, kind), id, false))

  defp edited(_kind, _payload, %{duplicate: false}, state), do: state

  defp edited(kind, payload, %{duplicate: true, id: id, made: made}, state) do
    kept = kept(state, kind)

    if Kept.held?(kept, id) do
      {kept, pending?} = Kept.redeliver(kept, id, payload["client_msg_id"], made)
      arm_window(kind, kept, pending?, state)
    else
      state
    end
  end

  defp kept_refusal(kind, reason, client_msg_id, state) do
    message = reason |> kind.describe_error() |> Text.truncate_utf8(@max_error_message_bytes)

    payload =
      maybe_put(
        %{"reason" => "request_failed", "message" => message},
        "client_msg_id",
        client_msg_id
      )

    written(send_event("error", payload, state), state)
  end

  # A trip's shared form, answered in the step that read it; it is neither a
  # pull nor an edit, so nothing is held and nothing changes (moduledoc).
  defp share_trip(%{"profile_id" => @profile, "client_msg_id" => id} = payload, state) do
    opts = Keyword.put(kept(state, Trips).opts, :made_via, state.made_via)

    case Trips.share(payload["trip_id"], state.caller, opts) do
      {:ok, shared} ->
        written(
          send_event("trip_shared", Trips.shared_payload(@profile, id, shared), state),
          state
        )

      {:error, reason} ->
        kept_refusal(Trips, reason, id, state)
    end
  end

  defp share_trip(%{"client_msg_id" => id}, state),
    do: written(send_event("error", error_payload(:unsupported_profile, id), state), state)

  # Dictation (moduledoc): the sound goes on to the dictation's own process,
  # and what it sends back is written here.
  defp dictation("dictation_start", %{"dictation_id" => id}, %{dictation: nil} = state) do
    running = Map.put(dictation_process(id, state), :id, id)
    {:cont, %{state | dictation: running, awaiting_dictation: nil, dictated?: true}}
  end

  defp dictation(type, _payload, state) when type in @ahead_events,
    do: {:cont, ahead(type, state)}

  defp dictation(type, %{"dictation_id" => id} = payload, %{dictation: %{id: id}} = state),
    do: {:cont, dictate(type, payload, state)}

  defp dictation("dictation_start", %{"dictation_id" => id}, state),
    do: end_dictation(id, :busy, state)

  defp dictation(_type, _not_running, state), do: {:cont, state}

  # The one that awaits it, or one of its own.
  defp dictation_process(id, %{awaiting_dictation: nil} = state) do
    {:ok, pid} = Dictation.start(id, state.dictation_opts)
    %{pid: pid, ref: Process.monitor(pid)}
  end

  defp dictation_process(id, %{awaiting_dictation: awaiting}) do
    :ok = Dictation.begin(awaiting.pid, id)
    awaiting
  end

  defp ahead("dictation_prepare", %{dictation: nil, awaiting_dictation: nil} = state) do
    {:ok, pid} = Dictation.prepare(state.dictation_opts)
    %{state | awaiting_dictation: %{pid: pid, ref: Process.monitor(pid)}}
  end

  # One runs, or none was asked for ahead of time.
  defp ahead(_type, %{awaiting_dictation: nil} = state), do: state

  defp ahead("dictation_prepare", state) do
    :ok = Dictation.prepare_again(state.awaiting_dictation.pid)
    state
  end

  defp ahead("dictation_release", state) do
    :ok = Dictation.release(state.awaiting_dictation.pid)
    state
  end

  defp dictate("dictation_start", _again, state), do: state

  defp dictate("dictation_audio", %{"audio" => audio}, state) do
    :ok = Dictation.audio(state.dictation.pid, audio)
    state
  end

  defp dictate("dictation_finish", _payload, state) do
    :ok = Dictation.finish(state.dictation.pid)
    state
  end

  defp dictate("dictation_cancel", _payload, state) do
    :ok = Dictation.cancel(state.dictation.pid)
    forget_dictation(state)
  end

  defp dictated(%{"t" => "dictation_text"} = event, state) do
    with {:noreply, state} <- write_event(event, state) do
      :ok = Dictation.written(state.dictation.pid)
      {:noreply, state}
    end
  end

  defp dictated(%{"t" => "dictation_ended"} = event, state),
    do: write_event(event, forget_dictation(state))

  defp dictated(event, state), do: write_event(event, state)

  defp forget_dictation(state) do
    Process.demonitor(state.dictation.ref, [:flush])
    %{state | dictation: nil}
  end

  # The end of a dictation that never ran here.
  defp end_dictation(id, why, state) do
    {"dictation_ended", payload} = id |> DictationEnd.event(why) |> Map.pop!("t")
    written(send_event("dictation_ended", payload, state), state)
  end

  defp written(:ok, state), do: {:cont, state}
  defp written({:error, _reason}, state), do: {:stop, state}

  # Every committed change, whoever made it: what this connection holds is
  # marked pending, and the window armed.
  defp kept_changed(kind, changes, state) do
    {kept, pending?} = Kept.changed(kept(state, kind), changes)
    arm_window(kind, kept, pending?, state)
  end

  defp arm_window(kind, %{timer: nil} = kept, true, state) do
    timer = Process.send_after(self(), kind.flush_message(), kept.window_ms)
    put_kept(state, kind, Kept.armed(kept, timer))
  end

  defp arm_window(kind, kept, _pending?, state), do: put_kept(state, kind, kept)

  # The window ended: each pending thing once, whole, then the index.
  defp flush_kept(kind, state) do
    kept = kept(state, kind)
    if kept.timer, do: Process.cancel_timer(kept.timer)
    {due, index?, kept} = Kept.take_due(kept)
    state = put_kept(state, kind, kept)

    with {:ok, state} <- push_due(kind, due, state),
         {:ok, state} <- push_index(kind, index?, state) do
      {:noreply, state}
    else
      {:stop, state} -> {:stop, :normal, state}
    end
  end

  defp push_due(kind, due, state) do
    Enum.reduce_while(due, {:ok, state}, fn object, {:ok, state} ->
      case push_object(kind, object, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:stop, state} -> {:halt, {:stop, state}}
      end
    end)
  end

  defp push_object(kind, {id, removed?, made}, state) do
    case kind.object(id, removed?, state.caller, kept(state, kind).opts) do
      {:ok, snapshot} ->
        event = kind.object_payload(@profile, snapshot, removed?, made)
        pushed(send_event(kind.object_event(), event, state), state)

      {:error, reason} ->
        unpushed(kind, id, reason, state)
    end
  end

  # Gone for good since it was pulled: nothing is left to hold.
  defp unpushed(kind, id, reason, state) do
    if kind.gone?(reason) do
      {:ok, put_kept(state, kind, Kept.let_go(kept(state, kind), id))}
    else
      Logger.warning(
        "companion connection could not push #{kind.object_event()} #{id}: #{inspect(reason)}"
      )

      {:ok, state}
    end
  end

  defp push_index(_kind, false, state), do: {:ok, state}

  defp push_index(kind, true, state) do
    case kind.index(state.caller, kept(state, kind).opts) do
      {:ok, entries} ->
        event = kind.index_payload(@profile, entries)
        pushed(send_event(kind.index_event(), event, state), state)

      {:error, reason} ->
        Logger.warning(
          "companion connection could not push the #{kind.index_event()} index: " <>
            inspect(reason)
        )

        {:ok, state}
    end
  end

  defp pushed(:ok, state), do: {:ok, state}
  defp pushed({:error, _reason}, state), do: {:stop, state}

  defp kept(state, kind), do: Map.fetch!(state.kept, kind)
  defp put_kept(state, kind, kept), do: %{state | kept: Map.put(state.kept, kind, kept)}

  defp grant_media(ref, state) do
    with {:ok, descriptor} <- media_descriptor(ref, state),
         {:ok, media} <- Timeline.normalize_media_descriptor(descriptor, ref),
         grant = Map.take(media, [:ref, :kind, :mime, :size_bytes]),
         {:ok, path} <- state.media_grants_module.grant(state.media_grants, grant, self()) do
      {:ok, path, media}
    end
  end

  defp media_descriptor(ref, state) do
    store = Keyword.get(state.request_opts, :store, Timeline)
    store.media_descriptor(@profile, ref, Keyword.get(state.request_opts, :store_opts, []))
  end

  defp media_answer({:ok, path, media}, ref) do
    {"media_path",
     %{
       "ref" => ref,
       "path" => path,
       "kind" => media.kind,
       "mime" => media.mime,
       "size_bytes" => media.size_bytes,
       "sha256" => ref
     }}
  end

  # No row names the ref, or the grant found nothing to copy.
  defp media_answer({:error, reason}, ref) when reason in [:not_found, :media_missing],
    do: {"media_missing", %{"ref" => ref}}

  defp media_answer({:error, reason}, ref) do
    Logger.warning("companion connection could not grant media #{ref}: #{inspect(reason)}")

    {"error",
     %{"reason" => "request_failed", "message" => Output.error_message(reason), "ref" => ref}}
  end

  defp queue_request(_event, %{pending: pending} = state)
       when length(pending) >= @max_pending_requests,
       do: answer({:error, :request_backlog_full}, state)

  # The caller rides with the request, outside the client's payload, for
  # `Channels.Companion` to stamp on the turn (moduledoc), and what this
  # connection draws: the one answer that also decides what it is sent
  # (`ReplyBlocks.drawn_types/4`): each kept kind once it pulled its index
  # (its lists, `draws_lists`; its trips, `draws_trips`), its events from
  # version 8, and from version 8 each type sent by name its hello named
  # (`draws_choices`, `draws_email_drafts`), each as its stamp.
  defp queue_request(event, state) do
    drawn =
      ReplyBlocks.drawn_types(:companion, state.version, pulled_kinds(state), state.named_draws)

    event =
      event
      |> Map.put(:caller, state.caller)
      |> Map.merge(ReplyBlocks.draws_stamps(drawn))

    case start_next_request(%{state | pending: state.pending ++ [event]}) do
      {:noreply, state} -> {:cont, state}
      {:stop, _reason, state} -> {:stop, state}
    end
  end

  defp pulled_kinds(state),
    do: for({kind, kept} <- state.kept, Kept.draws?(kept), do: kind.drawn_kind())

  defp start_next_request(%{worker: {_ref, _id}} = state), do: {:noreply, state}
  defp start_next_request(%{pending: []} = state), do: {:noreply, state}

  defp start_next_request(%{pending: [event | rest]} = state) do
    client_msg_id = event.payload["client_msg_id"]

    case Task.Supervisor.start_child(state.task_supervisor, request_job(event, state)) do
      {:ok, pid} ->
        {:noreply, %{state | pending: rest, worker: {Process.monitor(pid), client_msg_id}}}

      {:error, reason} ->
        {:stop, {:shutdown, {:request_worker_unavailable, reason}}, state}
    end
  end

  defp request_job(event, state) do
    connection = self()
    transport = transport(connection)
    opts = request_opts(state)
    client_msg_id = event.payload["client_msg_id"]

    fn ->
      case Requests.request(event, transport, opts) do
        :ok -> :ok
        {:error, reason} -> send(connection, {:companion_request_failed, client_msg_id, reason})
      end
    end
  end

  defp worker_exit(:normal, _client_msg_id, state), do: {:noreply, state}

  defp worker_exit(reason, client_msg_id, state),
    do: write_request_error({:request_failed, reason}, client_msg_id, state)

  defp write_request_error(reason, client_msg_id, state) do
    case {send_event("error", error_payload(reason, client_msg_id), state), reason} do
      {:ok, {:primary_unreachable, _sentence}} -> {:stop, :normal, state}
      {:ok, _reason} -> {:noreply, state}
      {{:error, _reason}, _refusal} -> {:stop, :normal, state}
    end
  end

  defp write_event(%{"t" => type} = event, state) do
    case encode(type, Map.delete(event, "t"), state) do
      {:ok, line} -> write_in_version(type, event, line, state)
      {:error, reason} -> drop_event(type, reason, state)
    end
  end

  # Every line this connection writes is encoded here, after the one filter a
  # reply's blocks leave by: its `text_done`, its `row` and a history page's
  # messages keep only the block types this connection's version carries and
  # those its hello named (`ReplyBlocks.for_session/5`; version 7 is sent no
  # `events`, and none that is sent by name).
  defp encode(type, payload, state) do
    Protocol.encode_server_event(
      type,
      ReplyBlocks.for_session(type, payload, :companion, state.version, state.named_draws)
    )
  end

  # An event a later version brought is not this client's to read, nor a
  # proposal event a connection not placed as the owner's: it is not sent, and
  # is no error.
  defp write_in_version(type, event, line, state) do
    if owner_reads?(type, event, state),
      do: write_line(line, state),
      else: {:noreply, state}
  end

  defp write_line(line, state) do
    case :gen_tcp.send(state.socket, line) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  # An event this wire has no shape for is a daemon bug, reported where the
  # daemon's operator reads, never forwarded half-formed to the client.
  defp drop_event(type, reason, state) do
    Logger.error("companion connection dropped a #{type} event: #{inspect(reason)}")
    {:noreply, state}
  end

  defp write_stream(turn_id, :reset, state),
    do: {:noreply, %{state | streams: track(state.streams, turn_id, "")}}

  defp write_stream(turn_id, {:snapshot, text}, state) do
    sent = Map.get(state.streams, turn_id, "")
    state = %{state | streams: track(state.streams, turn_id, text)}

    case unsent_suffix(sent, text) do
      "" -> {:noreply, state}
      suffix -> write_event(%{"t" => "text_delta", "turn_id" => turn_id, "text" => suffix}, state)
    end
  end

  # A snapshot that does not extend what was written restarted its text, so it
  # is sent whole.
  defp unsent_suffix(sent, text) do
    if String.starts_with?(text, sent),
      do: binary_part(text, byte_size(sent), byte_size(text) - byte_size(sent)),
      else: text
  end

  # Turns run one at a time per conversation, so only a turn whose terminal
  # event never arrived (its queue died) can linger; the bound drops those.
  defp track(streams, turn_id, text) do
    streams =
      if Map.has_key?(streams, turn_id) or map_size(streams) < @max_tracked_streams,
        do: streams,
        else: %{}

    Map.put(streams, turn_id, text)
  end

  defp forget_stream(%{"t" => type, "turn_id" => turn_id}, state)
       when type in ["text_done", "turn_error", "turn_done"],
       do: %{state | streams: Map.delete(state.streams, turn_id)}

  defp forget_stream(_event, state), do: state

  defp refuse(reason, state) do
    _ = send_event("error", error_payload(reason, nil), state)
    {:stop, state}
  end

  defp send_event(type, payload, state) do
    with {:ok, line} <- encode(type, payload, state) do
      :gen_tcp.send(state.socket, line)
    end
  end

  defp error_payload(reason, client_msg_id) do
    reason
    |> error_fields()
    |> maybe_put("client_msg_id", client_msg_id)
  end

  defp error_fields({field_error, field}) when field_error in [:missing_field, :invalid_field],
    do: %{"reason" => Atom.to_string(field_error), "field" => field}

  defp error_fields({:unknown_event, type}), do: %{"reason" => "unknown_event", "event" => type}

  defp error_fields({:unidentified_client, cause}),
    do: %{
      "reason" => "unidentified_client",
      "message" =>
        "the daemon could not identify the process on this connection: " <>
          Output.error_message(cause)
    }

  defp error_fields(reason) when reason in @named_reasons,
    do: %{"reason" => Atom.to_string(reason)}

  # A cancel by `task_ref` that names no GPT-Live task still running under
  # exactly those ids (M56 §4.6): its own sentence, the connection kept.
  defp error_fields(:task_not_running),
    do: %{"reason" => "request_failed", "message" => @task_not_running_message}

  # A device-role engine's refusal (`FermixCore.Home.Role`) is a sentence for
  # the person, written as it is.
  defp error_fields({:device_role, sentence}) when is_binary(sentence),
    do: %{"reason" => "request_failed", "message" => sentence}

  defp error_fields({:primary_unreachable, sentence}) when is_binary(sentence),
    do: %{"reason" => "primary_unreachable", "message" => sentence}

  # A `msg` naming a file the store no longer holds (version 7): its id expired
  # or was never taken.
  defp error_fields({:attachment_unavailable, _attach_id, _reason}),
    do: %{"reason" => "request_failed", "message" => @attachment_gone_message}

  # A failure reason can carry an exception and its stacktrace: the message is
  # bounded so the error that reports it can always be written.
  defp error_fields({:request_failed, cause}),
    do: %{"reason" => "request_failed", "message" => Output.error_message(cause)}

  defp error_fields(reason),
    do: %{"reason" => "request_failed", "message" => Output.error_message(reason)}

  @doc """
  What this socket hands the shared request path (`t:Companion.Requests.transport/0`),
  with `reply_to` the connection whose client asked: its own pid, or `nil` at
  boot recovery, when nobody is waiting.
  """
  @spec transport(pid() | nil) :: Requests.transport()
  def transport(reply_to) when is_pid(reply_to) or is_nil(reply_to) do
    %{
      name: :companion,
      channel: Companion,
      claimant: [],
      ingress_context: %{transport: :companion},
      reply_to: reply_to,
      report_failure: request_failure_reporter(reply_to),
      attempt_key: :companion_attempt,
      max_page_bytes: @max_page_bytes,
      after_user_append: &announce_user_row/4,
      after_settle: nil
    }
  end

  # A request that fails after its worker returned is written as a failed
  # worker's is (`{:companion_request_failed, ...}`), by the connection that
  # took it.
  defp request_failure_reporter(nil), do: fn _client_msg_id, _cause -> :ok end

  defp request_failure_reporter(connection) do
    fn client_msg_id, cause ->
      send(connection, {:companion_request_failed, client_msg_id, {:request_failed, cause}})
      :ok
    end
  end

  # A user's row is announced to every client watching the profile as it is
  # written, this sender's own connection and the phones included, carrying its
  # `client_msg_id`, each wire in its own shape.
  defp announce_user_row(profile, row, _text, opts),
    do: Keyword.fetch!(opts, :event_sink).({:profile, profile}, Output.row(profile, row))

  defp request_opts(state) do
    registry = state.registry
    Keyword.put(state.request_opts, :event_sink, &sink(registry, &1, &2))
  end

  # A page or a search answer is written to the socket in the step that read
  # it, the way `server_hello` is, never through this process's mailbox: a live
  # event for a row written after the read can then only reach the socket after
  # the page, so every row is in the page or announced after it.
  defp read_opts(state) do
    Keyword.put(state.request_opts, :event_sink, fn _reply_to, %{"t" => type} = event ->
      send_event(type, Map.delete(event, "t"), state)
    end)
  end

  defp sink(_registry, pid, event) when is_pid(pid) do
    send(pid, {:companion_event, event})
    :ok
  end

  defp sink(registry, {:profile, profile_id}, event),
    do: Fanout.announce(profile_id, event, companion_registry: registry)

  # A turn's ending, for every connection of this socket and no phone.
  defp sink(registry, {:companion, profile_id}, event),
    do: Fanout.announce(profile_id, event, audience: :companion, companion_registry: registry)

  defp sink(_registry, nil, _event), do: :ok

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
