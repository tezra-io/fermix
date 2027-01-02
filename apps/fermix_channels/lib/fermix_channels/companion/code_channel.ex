defmodule FermixChannels.Companion.CodeChannel do
  @moduledoc """
  Dedicated first-party companion scope. No chat subscription, gateway
  dispatch, general RPC, proposal inbox or arbitrary command surface. The
  connection owns its socket and subscriptions, never a paid turn.

  The sessions the app has open are kept with the binding they were opened
  under, so a connection that ends, however it ends, closes each one: no
  tail or live-list read outlives the app that asked for it. While one is
  open it is named in the Code registry, which makes its alerts wait
  (`Home.Sync`).

  What the app was last told is kept too: the computers Code can run on, and
  its place in each inbox it read. A signal starts one look, and one more
  when another came during it, and a frame goes out only for a difference.
  """
  require Logger

  alias FermixChannels.Companion.Inbox
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Home.Alert
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Usage

  @in_flight 8
  @budget 4_194_304
  # Leave space for the longest line before handing more bytes to the
  # socket, so no write waits on the reader. A stalled reader can
  # resubscribe from its durable cursor.
  @send_limit @budget - Protocol.line_bytes()

  @doc "Capability discovery alone starts no store, watcher or provider."
  @spec advertise(map(), map(), pos_integer(), term()) :: map()
  def advertise(
        %{"role" => "primary"} = hello,
        %{caller: :independent, scope: :all, code_device: {:desktop, _}} = state,
        version,
        caps
      )
      when is_integer(version) do
    if Protocol.offered?(caps, :companion, version) and Protocol.available?(state.coding_opts) and
         state.move_in_progress.() == :none do
      taken =
        for key <- ["notices_v", "agents_v" | AppWords.names()],
            caps["coding"][key] == 1,
            into: %{"version" => Protocol.version()},
            do: {key, 1}

      Map.put(hello, "caps", %{"coding" => taken})
    else
      hello
    end
  end

  def advertise(hello, _, _, _) when is_map(hello), do: hello

  @doc """
  Open the scope for the app whose hello is `asked`: with alerts where it has `notices_v`,
  with every harness there is where its `agents_v` says it can start a session of any
  (`Home.Service`), and with each thing that it says it draws (`Coding.AppWords`).
  """
  @spec open(map(), pos_integer(), pos_integer(), map()) :: {:ok, map()} | {:error, term()}
  def open(%{caller: :independent, code_device: {client, id}} = state, version, epoch, asked)
      when client in [:phone, :desktop] and is_binary(id) and version >= 8 and is_integer(epoch) and
             is_map(asked) do
    identity = %{device: id, client: client, role: :primary, owner: "main", caller: :independent}
    said = [epoch: epoch, every_harness: asked["agents_v"] == 1] ++ AppWords.options(asked)
    opts = state.coding_opts |> Keyword.merge(said) |> attachments(state)

    # A computer that comes or goes while the hello is made is looked at after.
    with true <- Protocol.available?(opts),
         {:ok, _} <- Registry.register(registry(state), :code_targets, nil),
         {:ok, pairing} <- pairing(state, asked["notices_v"]),
         {:ok, scope, hello} <-
           Service.open(identity, Keyword.put(opts, :notice_pairing, pairing)),
         hello = if(pairing, do: Map.put(hello, :notices_v, 1), else: hello),
         :ok <- :inet.setopts(state.socket, high_watermark: @budget, low_watermark: 131_072),
         :ok <- subscribe(scope, state),
         code = started(scope, Map.take(hello, [:targets, :unavailable])),
         state = continue(%{state | version: version, scope: :code, code: code}, hello.targets),
         view = offered(state.code),
         hello = Map.merge(hello, view),
         :ok <- send_frame(state, Map.merge(hello, %{type: "coding_hello", primary_epoch: epoch})) do
      {:ok, put_in(state.code.told, %{routes: scope.routes, view: view})}
    else
      false -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  def open(_, _, _, _), do: {:error, :not_authorized}

  # `seen` is what the last look found. `tried` has the link the home last continued
  # each computer over, and `taken` what each that took it is held by, until a look
  # begun since says how it stands.
  defp started(scope, seen) do
    code = %{scope: scope, pending: %{}, opened: %{}, watches: %{}, inboxes: %{}}
    told = %{routes: %{}, view: %{targets: [], unavailable: []}}
    Map.merge(code, %{seen: seen, told: told, stale: false, looks: %{}, tried: %{}, taken: %{}})
  end

  # Files a Code message names come from the owner's media store, the one
  # the chat's attachments use, only while it runs and only from an app on
  # this computer. History reads the names of the store's copies on every
  # channel from the computer's own copies folder, so no app is sent their
  # paths.
  defp attachments(opts, %{inbox: nil}), do: opts
  defp attachments(opts, %{takes_files: false}), do: opts

  defp attachments(opts, %{inbox: inbox}) do
    case Inbox.offer(inbox) do
      {:ok, %{"max_bytes" => max}} ->
        Keyword.put(opts, :attachments, %{max_bytes: max, copy: &Inbox.copy(inbox, &1)})

      {:error, :store_not_running} ->
        opts
    end
  end

  defp pairing(_, nil), do: {:ok, nil}
  defp pairing(%{code_device: {:desktop, id}}, 1), do: {:ok, Protocol.digest(%{desktop: id})}

  defp pairing(%{code_device: {:phone, _}, code_pairing: value}, 1) when is_binary(value),
    do: {:ok, value}

  defp pairing(_, _), do: {:error, :unsupported_notice_version}

  defp registry(state),
    do: Keyword.get(state.coding_opts, :registry, FermixCore.Coding.Registry)

  defp subscribe(scope, state) do
    registry = registry(state)

    with :ok <- Alert.subscribe(scope),
         {:ok, _} <- Registry.register(state.registry, {:code, scope.owner}, scope.actor),
         {:ok, _} <- Registry.register(registry, :clients, scope.device),
         {:ok, _} <- Registry.register(registry, {:index, scope.home, scope.owner}, scope.client),
         do: TerminalRequests.listen(scope, registry: registry)
  end

  @spec request(binary(), map()) :: {:cont | :stop, map()}
  def request(line, %{code: code} = state) when is_binary(line) do
    with :none <- state.move_in_progress.(),
         {:ok, %{"type" => "coding_" <> _} = msg} <- Jason.decode(line),
         :ok <- Protocol.validate(msg) do
      dispatch(code, state, msg)
    else
      _ -> close(state, :invalid_request)
    end
  end

  defp dispatch(code, state, %{"type" => "coding_open", "request_id" => id} = msg) do
    key = {msg["executor_id"], msg["task_id"]}

    readers =
      for {_, %{"type" => "coding_open", "executor_id" => host, "task_id" => id} = req} <-
            code.pending,
          not Map.get(req, :detached, false),
          into: MapSet.new(Map.keys(code.opened)),
          do: {host, id}

    if MapSet.size(readers) >= 8 and not MapSet.member?(readers, key) do
      case send_frame(state, Protocol.error(id, :too_many_followed)) do
        :ok -> {:cont, state}
        {:error, _} -> {:stop, state}
      end
    else
      task(code, state, msg)
    end
  end

  defp dispatch(
         code,
         state,
         %{"type" => "coding_close", "executor_id" => host, "task_id" => id} = msg
       ) do
    pending =
      Map.new(code.pending, fn
        {ref, %{"type" => type, "task_id" => ^id, "executor_id" => ^host} = r}
        when type in ~w(coding_open coding_live coding_history coding_decision coding_preview coding_blob) ->
          {ref, Map.put(r, :detached, true)}

        entry ->
          entry
      end)

    state = shut(%{state | code: %{code | pending: pending}}, [{host, id}])
    task(state.code, state, msg)
  end

  defp dispatch(code, state, msg), do: task(code, state, msg)

  defp task(%{pending: pending}, state, msg) when map_size(pending) >= @in_flight do
    case send_frame(state, Protocol.error(msg["request_id"], :busy)) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  defp task(code, state, msg) do
    scope = owing(code, msg)
    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> Service.call(scope, msg) end)
    info = Map.take(msg, ~w(type executor_id task_id request_id binding_revision before cursor))
    {:cont, put_in(state.code.pending[task.ref], info)}
  end

  # A question can pass the request it is about. The home is told while this
  # stream still owes that one its reply, so it never takes it for lost.
  defp owing(%{scope: scope, pending: pending}, %{"original_request_id" => id}),
    do: Map.put(scope, :owed, Enum.any?(pending, fn {_, r} -> r["request_id"] == id end))

  defp owing(%{scope: scope}, _), do: scope

  @spec handle_info(term(), map()) :: {:noreply, map()} | {:stop, :normal, map()}
  def handle_info({ref, result}, %{code: code} = state) when is_map_key(code.pending, ref) do
    Process.demonitor(ref, [:flush])
    complete(state, ref, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{code: code} = state)
      when is_map_key(code.pending, ref),
      do: complete(state, ref, {:error, :operation_failed})

  def handle_info({ref, result}, %{code: code} = state) when is_map_key(code.looks, ref) do
    Process.demonitor(ref, [:flush])
    looked(state, ref, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{code: code} = state)
      when is_map_key(code.looks, ref),
      do: looked(state, ref, {:error, :operation_failed})

  def handle_info(:coding_targets, state), do: {:noreply, look(state, :targets)}

  def handle_info({:coding_cursor, host, cursor}, %{code: code} = state) do
    case code.inboxes[host] do
      %{cursor: seen} when cursor > seen -> {:noreply, look(state, host)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:coding_delayed, host}, state), do: {:noreply, look(state, host)}

  def handle_info({:coding_notice, %{executor_id: host} = event}, %{code: %{scope: s}} = state)
      when is_binary(s.pairing) do
    if Service.permitted?(s, host, "coding_notice") and state.move_in_progress.() == :none do
      emit(state, Map.put(event, :type, "coding_notice"))
    else
      {:noreply, state}
    end
  end

  # A tail is one connection's: only the connection whose stream it is
  # hears where it stands or that it ended.
  def handle_info(
        {:coding_tail, host, task, stream, seq},
        %{code: %{scope: %{stream: stream}}} = state
      )
      when is_integer(seq),
      do: progressed(state, host, task, seq)

  def handle_info(
        {:coding_tail, host, task, stream, :ended},
        %{code: %{scope: %{stream: stream}}} = state
      ),
      do: status(state, host, task, :tail_ended)

  def handle_info({:coding_tail, _, _, _, _}, state), do: {:noreply, state}

  def handle_info({:coding_progress, host, task, seq}, state),
    do: progressed(state, host, task, seq)

  def handle_info({:coding_activity, host, task, status}, state),
    do: status(state, host, task, status)

  def handle_info({:coding_terminal_request, %{executor_id: host} = told}, state) do
    if permitted?(state, host),
      do: changed(state, host, card(told)),
      else: {:noreply, state}
  end

  def handle_info({:coding_index, host}, %{code: code} = state) do
    cond do
      not permitted?(state, host) -> {:noreply, state}
      Map.has_key?(code.watches, host) -> signalled(state, host)
      true -> changed(state, host, %{})
    end
  end

  def handle_info({:coding_options, host, agent, folder}, state) do
    if permitted?(state, host) do
      frame = %{type: "coding_options_changed", executor_id: host}
      emit(state, Map.merge(frame, %{agent: agent, folder_id: folder}))
    else
      {:noreply, state}
    end
  end

  def handle_info({:coding_commands, host, agent, folder}, %{code: %{scope: scope}} = state) do
    if AppWords.draws?(scope, :commands) and permitted?(state, host) do
      frame = %{type: "coding_commands_changed", executor_id: host}
      emit(state, Map.merge(frame, %{agent: agent, folder_id: folder}))
    else
      {:noreply, state}
    end
  end

  # It changes no choice, so an app that does not draw it is told of nothing.
  def handle_info({:coding_usage, host, agent, usage}, %{code: %{scope: scope}} = state) do
    if Usage.told_to?(scope) and permitted?(state, host) do
      frame = %{type: "coding_usage_changed", executor_id: host, agent: agent}
      emit(state, if(usage, do: Map.put(frame, :usage, usage), else: frame))
    else
      {:noreply, state}
    end
  end

  def handle_info({:coding_refresh, host}, %{code: code} = state) do
    cond do
      not permitted?(state, host) -> {:noreply, state}
      Map.has_key?(code.watches, host) -> resync(outrun(state, host), host)
      true -> {:noreply, outrun(state, host)}
    end
  end

  def handle_info(:coding_revoked, state), do: {:stop, :normal, state}
  def handle_info(_unrelated, state), do: {:noreply, state}

  defp complete(state, ref, result) do
    {request, remaining} = Map.pop(state.code.pending, ref)
    state = put_in(state.code.pending, remaining)
    finish(state, request, result)
  end

  # A place that moved meanwhile answers another read of the app's own: what
  # this one is for is in that answer or in the read after it (`outrun/2`).
  defp finish(state, %{rows_for: host, from: from}, result) do
    case state.code.watches[host] do
      %{cursor: ^from} = watch -> deliver_rows(state, host, watch, result)
      _ -> {:noreply, state}
    end
  end

  defp finish(state, %{"request_id" => id, detached: true}, _),
    do: emit(state, Protocol.error(id, :detached))

  defp finish(state, request, result) do
    id = request["request_id"]

    with {:ok, view} <- result, :ok <- answerable(state, request) do
      state
      |> track(request, view)
      |> emit(%{type: "coding_result", request_id: id, result: view})
      |> again(request)
    else
      {:error, reason} -> emit(state, Protocol.error(id, reason))
    end
  end

  defp again({:noreply, state}, %{"executor_id" => host, late: true}), do: wake(state, host)
  defp again(reply, _), do: reply

  defp answerable(state, request) do
    if state.move_in_progress.() == :none,
      do: Service.permit(state.code.scope, request["executor_id"], request["type"]),
      else: {:error, :executor_unavailable}
  end

  defp track(state, %{"type" => "coding_open", "task_id" => task, "executor_id" => host} = r, _) do
    key = {host, task}

    if not is_map_key(state.code.opened, key),
      do: {:ok, _} = Registry.register(registry(state), open_key(state, key), nil)

    put_in(state.code.opened[key], r["binding_revision"])
  end

  # An older page is no place of its own. After any other the inbox is
  # looked at once more, for what changed while its reply was made.
  defp track(state, %{"type" => "coding_inbox", "before" => _}, _), do: state

  defp track(state, %{"type" => "coding_inbox", "executor_id" => host}, %{"reload" => true}),
    do: update_in(state.code.inboxes, &Map.delete(&1, host))

  defp track(state, %{"type" => "coding_inbox", "executor_id" => host} = r, view) do
    inbox = %{
      binding: r["binding_revision"],
      cursor: view["notice_cursor"],
      delayed: view["delayed"],
      stale: false
    }

    look(put_in(state.code.inboxes[host], inbox), host)
  end

  # The app's place in a list is its first page's, whatever pages follow.
  defp track(state, %{"type" => "coding_list", "cursor" => _, "executor_id" => host}, _)
       when is_map_key(state.code.watches, host),
       do: state

  # An answer with no news leaves the place, and the read under way from it.
  defp track(state, %{"type" => type, "executor_id" => host, "binding_revision" => binding}, view)
       when type in ["coding_list", "coding_changes"] do
    cursor = view["change_cursor"]
    rev = view["revision"]
    previous = state.code.watches[host]

    if is_binary(cursor) and
         (is_nil(previous) or (previous.rev <= rev and previous.cursor != cursor)) do
      put_in(state.code.watches[host], %{
        binding: binding,
        cursor: cursor,
        rev: rev,
        busy: false,
        dirty: false
      })
    else
      state
    end
  end

  defp track(state, _, _), do: state

  defp permitted?(state, host),
    do: state.move_in_progress.() == :none and Service.permitted?(state.code.scope, host)

  defp signalled(state, host), do: state |> outrun(host) |> wake(host)

  # A change may be newer than an answer to the app's own read of the list that
  # is still to come, the first one too: the list is read again after it. Where
  # access changed, that read finds the answer's place void, and the app is told
  # to list again.
  defp outrun(state, host) do
    update_in(state.code.pending, fn pending ->
      Map.new(pending, fn
        {ref, %{"type" => type, "executor_id" => ^host} = request}
        when type in ["coding_list", "coding_changes"] ->
          {ref, Map.put(request, :late, true)}

        entry ->
          entry
      end)
    end)
  end

  # An observer holds one cursor and at most one read per executor. A busy
  # app gets an explicit resync instead of queuing one task per file event.
  defp wake(%{code: code} = state, host) do
    case code.watches[host] do
      nil -> {:noreply, state}
      %{busy: true} -> {:noreply, put_in(state.code.watches[host].dirty, true)}
      _ when map_size(code.pending) >= @in_flight -> resync(state, host)
      watch -> read_rows(state, host, watch)
    end
  end

  defp read_rows(state, host, watch) do
    scope = state.code.scope

    msg = %{
      "type" => "coding_changes",
      "coding_v" => Protocol.version(),
      "cursor" => watch.cursor,
      "executor_id" => host,
      "binding_revision" => watch.binding,
      "request_id" => "subscription"
    }

    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> Service.call(scope, msg) end)
    state = put_in(state.code.pending[task.ref], %{rows_for: host, from: watch.cursor})
    {:noreply, put_in(state.code.watches[host].busy, true)}
  end

  # A page has the wire shape, as every `Service.call/2` answer does, and
  # its frame adds two fields in that shape.
  defp deliver_rows(state, host, watch, {:ok, page}) do
    cursor = page["change_cursor"]
    more = page["more"]

    if is_binary(cursor) and permitted?(state, host) do
      rev = page["revision"]
      next = %{watch | cursor: cursor, rev: rev, busy: false, dirty: false}
      state = put_in(state.code.watches[host], next)
      frame = Map.merge(page, %{"type" => "coding_rows", "from_cursor" => watch.cursor})

      follow_rows(emit(state, frame), host, watch.dirty and more != true)
    else
      resync(state, host)
    end
  end

  defp deliver_rows(state, host, _, {:error, _reason}), do: resync(state, host)

  defp follow_rows({:noreply, state}, host, true), do: wake(state, host)
  defp follow_rows(reply, _, _), do: reply

  defp resync(state, host) do
    state = update_in(state.code.watches, &Map.delete(&1, host))
    emit(state, %{type: "coding_changed", executor_id: host, resync: true})
  end

  # One look at a time at the computers and at each inbox: what comes
  # meanwhile makes it one more.
  defp look(%{code: code} = state, :targets) do
    if looking?(code, :targets),
      do: put_in(state.code.stale, true),
      else: start_look(state, :targets, fn -> Service.targets(code.scope) end)
  end

  defp look(%{code: code} = state, host) do
    inbox = code.inboxes[host]

    cond do
      is_nil(inbox) -> state
      looking?(code, host) -> put_in(state.code.inboxes[host].stale, true)
      true -> start_look(state, host, fn -> Service.call(code.scope, since(host, inbox)) end)
    end
  end

  # What is in reach, as the app is told it. A linked computer in reach has its
  # own switch on, so the owner's desktop app is not asked about it again: the home
  # continues it (`Service.continue/2`), and until that ends the computer is one
  # that has yet to say what it offers, not one that waits for the owner.
  defp offered(%{seen: view} = code) do
    {waiting, targets} =
      view.targets
      |> Enum.map(&taken(&1, code))
      |> Enum.split_with(&(waits?(&1) and looking?(code, {:continue, &1.executor_id})))

    waiting =
      for t <- waiting do
        t |> Map.take([:name, :online, :executor_id]) |> Map.put(:reason, :executor_unavailable)
      end

    %{view | targets: targets, unavailable: view.unavailable ++ waiting}
  end

  # A look can have begun before the computer took the home's Continue.
  defp taken(%{executor_id: id} = target, %{taken: taken, scope: %{routes: routes}})
       when is_map_key(taken, id) and is_map_key(routes, id) do
    if taken[id] == Route.held(routes[id]), do: %{target | continued: true}, else: target
  end

  defp taken(target, _code), do: target

  defp waits?(target), do: target.online and not target.continued

  # A connection tries each once per link of that computer: what fails is not
  # asked on and on, and the app's own Continue is there then.
  defp continue(%{code: %{scope: %{client: :desktop} = scope} = code} = state, targets) do
    ids = for t <- targets, t |> taken(code) |> waits?(), do: t.executor_id

    ids
    |> Enum.reject(&(&1 == scope.local_id or code.tried[&1] == scope.routes[&1]))
    |> Enum.reject(&continuing?(code, &1))
    |> Enum.reduce(state, fn id, state ->
      state = put_in(state.code.tried[id], scope.routes[id])
      start_look(state, {:continue, id}, fn -> Service.continue(scope, id) end)
    end)
  end

  defp continue(state, _targets), do: state

  # One on its way, the home's or the owner's own, is enough.
  defp continuing?(%{pending: pending} = code, host) do
    pressed = &match?(%{"type" => "coding_continue", "executor_id" => ^host}, &1)
    looking?(code, {:continue, host}) or Enum.any?(Map.values(pending), pressed)
  end

  defp looking?(code, subject), do: Enum.any?(code.looks, fn {_ref, {s, _}} -> s == subject end)

  defp start_look(state, subject, run) do
    task = Task.Supervisor.async_nolink(state.task_supervisor, run)
    put_in(state.code.looks[task.ref], {subject, state.code.inboxes[subject]})
  end

  defp since(host, inbox) do
    %{
      "type" => "coding_inbox",
      "coding_v" => Protocol.version(),
      "request_id" => "subscription",
      "executor_id" => host,
      "binding_revision" => inbox.binding,
      "after" => inbox.cursor
    }
  end

  defp looked(state, ref, result) do
    {{subject, from}, looks} = Map.pop(state.code.looks, ref)
    state = put_in(state.code.looks, looks)

    if state.move_in_progress.() == :none,
      do: answered(state, subject, from, result),
      else: {:noreply, state}
  end

  defp answered(%{code: %{stale: stale}} = state, :targets, _, result) do
    with {:noreply, state} <- reached(put_in(state.code.stale, false), result, stale),
         do: {:noreply, if(stale, do: look(state, :targets), else: state)}
  end

  # The app is told how the computer stands at once, whatever comes of the look after
  # it. One that did not take it, and whose link came anew meanwhile, is tried over that.
  defp answered(state, {:continue, host}, _, result) do
    state = ended(state, host, result)
    it = Enum.filter(state.code.seen.targets, &(&1.executor_id == host))

    with {:noreply, state} <- state |> continue(it) |> tell(),
         do: {:noreply, look(state, :targets)}
  end

  # A place that moved meanwhile answers another read of the app's own; its
  # look starts anew from there.
  defp answered(state, host, from, result) do
    case state.code.inboxes[host] do
      nil ->
        {:noreply, state}

      %{cursor: cursor, stale: stale} = inbox when cursor == from.cursor ->
        state = put_in(state.code.inboxes[host].stale, false)

        with {:noreply, state} <- moved(state, host, inbox, result),
             do: {:noreply, if(stale, do: look(state, host), else: state)}

      _moved ->
        {:noreply, look(put_in(state.code.inboxes[host].stale, false), host)}
    end
  end

  # `older?` says that another look follows this one, which may have begun before
  # what it is for.
  defp reached(state, {:ok, %{routes: routes}, view}, older?) do
    state = put_in(state.code.scope.routes, routes)
    taken = if older?, do: state.code.taken, else: %{}
    state = %{state | code: %{state.code | seen: view, taken: taken}}
    state |> continue(view.targets) |> tell()
  end

  defp reached(state, {:error, reason}, _older?) do
    Logger.warning("Code could not look at its computers again: #{inspect(reason)}")
    {:noreply, state}
  end

  defp ended(state, host, {:ok, _view}),
    do: put_in(state.code.taken[host], Route.held(state.code.tried[host]))

  defp ended(state, host, {:error, reason}) do
    Logger.info("Code on #{host} waits for Continue in the app: #{inspect(reason)}")
    state
  end

  defp tell(%{code: %{told: told, opened: opened, scope: scope} = code} = state) do
    %{local_id: local, routes: routes} = scope
    now = %{routes: routes, view: offered(code)}

    if told == now do
      {:noreply, state}
    else
      # What was open on a computer ended with its link.
      gone? = fn {host, _} -> host != local and routes[host] != told.routes[host] end
      state = shut(state, Enum.filter(Map.keys(opened), gone?))
      state = put_in(state.code.told, now)

      with {:noreply, state} <- emit(state, Map.put(now.view, :type, "coding_targets")),
           do: {:noreply, Enum.reduce(Map.keys(state.code.inboxes), state, &look(&2, &1))}
    end
  end

  defp moved(state, host, inbox, result) do
    case result do
      {:ok, %{"reload" => true} = view} ->
        restart(state, host, view["delayed"])

      {:ok, %{"notice_cursor" => cursor, "delayed" => delayed}}
      when cursor == inbox.cursor and delayed == inbox.delayed ->
        {:noreply, state}

      {:ok, view} ->
        place = Map.merge(inbox, %{cursor: view["notice_cursor"], delayed: view["delayed"]})
        state = put_in(state.code.inboxes[host], %{place | stale: false})
        emit(state, Map.merge(view, %{"type" => "coding_inbox_changed", "executor_id" => host}))

      {:error, reason} ->
        Logger.info("Code inbox of #{host} is read anew: #{inspect(reason)}")
        restart(state, host, inbox.delayed)
    end
  end

  # The app reads the first page again, and is told of changes from there.
  defp restart(state, host, delayed) do
    state = update_in(state.code.inboxes, &Map.delete(&1, host))

    if Service.permitted?(state.code.scope, host, "coding_inbox") do
      emit(state, %{
        type: "coding_inbox_changed",
        executor_id: host,
        reload: true,
        delayed: delayed
      })
    else
      {:noreply, state}
    end
  end

  defp open_key(%{code: %{scope: s}}, {host, task}), do: {:open, s.home, s.owner, host, task}

  defp shut(state, keys) do
    for key <- keys,
        is_map_key(state.code.opened, key),
        do: :ok = Registry.unregister(registry(state), open_key(state, key))

    update_in(state.code.opened, &Map.drop(&1, keys))
  end

  @doc """
  The connection ended: close every session its app had open, as the app's
  own Close would, in a task of its own so an unanswering computer delays no
  exit. A close that fails is logged; that session's reads end at their lease.
  """
  @spec release(map()) :: :ok
  def release(%{code: %{opened: opened}}) when map_size(opened) == 0, do: :ok

  def release(%{code: %{scope: scope, opened: opened}, task_supervisor: tasks}) do
    closes = for {{host, task}, binding} <- opened, do: close_request(host, task, binding)
    run = fn -> Enum.each(closes, &close_one(scope, &1)) end

    case Task.Supervisor.start_child(tasks, run) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.info("Code sessions left open at disconnect: #{inspect(reason)}")
    end
  end

  defp close_request(host, task, binding) do
    %{
      "type" => "coding_close",
      "coding_v" => Protocol.version(),
      "request_id" => "release",
      "executor_id" => host,
      "binding_revision" => binding,
      "task_id" => task
    }
  end

  defp close_one(scope, request) do
    case Service.call(scope, request) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.info("Code session left open at disconnect: #{inspect(reason)}")
    end
  end

  defp close(state, reason) do
    _written = send_frame(state, Protocol.error(nil, reason))
    {:stop, state}
  end

  defp emit(state, frame) do
    case send_frame(state, frame) do
      :ok -> {:noreply, state}
      {:error, :frame_too_large} -> oversized(state, frame)
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  defp oversized(state, %{"type" => "coding_rows"} = frame),
    do: resync(state, frame["executor_id"])

  defp oversized(state, %{type: "coding_result", request_id: id}),
    do: emit(state, Protocol.error(id, :frame_too_large))

  defp oversized(state, _), do: {:stop, :normal, state}

  defp send_frame(state, frame) do
    with {:ok, line} <- Protocol.encode_event(frame),
         {:ok, [send_pend: queue]} <- :inet.getstat(state.socket, [:send_pend]),
         true <- queue + byte_size(line) <= @send_limit do
      :gen_tcp.send(state.socket, line)
    else
      false -> {:error, :reader_stalled}
      {:error, reason} -> {:error, reason}
    end
  end

  defp progressed(%{code: code} = state, host, task, seq) do
    if Map.has_key?(code.opened, {host, task}) and permitted?(state, host) do
      emit(state, %{
        type: "coding_changed",
        executor_id: host,
        task_id: task,
        seq: seq,
        status: "progress"
      })
    else
      {:noreply, state}
    end
  end

  defp status(state, host, task, status) do
    if permitted?(state, host),
      do: changed(state, host, %{task_id: task, status: Protocol.changed_status(status)}),
      else: {:noreply, state}
  end

  # A card of the owner's terminal: it opened, was answered, or ended. Only its one
  # ending names it, with what came of it and, where somebody decided, who.
  defp card(%{task_id: task, waiting: waiting} = told) do
    what = %{task_id: task, status: if(waiting, do: "needs_input", else: "resolved")}

    case told do
      %{state: :ended, by: nil} -> Map.merge(what, Map.take(told, [:decision_id, :outcome]))
      %{state: :ended} -> Map.merge(what, Map.take(told, [:decision_id, :outcome, :by]))
      _it_waits_on -> what
    end
  end

  defp changed(state, host, what) do
    frame = Map.merge(%{type: "coding_changed", executor_id: host}, what)
    with {:noreply, next} <- emit(state, frame), do: signalled(next, host)
  end
end
