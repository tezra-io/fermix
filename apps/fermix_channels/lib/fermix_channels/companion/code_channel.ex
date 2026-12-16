defmodule FermixChannels.Companion.CodeChannel do
  @moduledoc """
  Dedicated first-party companion scope. No chat subscription, gateway
  dispatch, general RPC, proposal inbox or arbitrary command surface. The
  connection owns its socket and subscriptions, never a paid turn.
  """
  alias FermixCore.Coding.Alert
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Service
  alias FermixCore.Companion.Protocol, as: Companion

  @in_flight 8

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
      offer = %{"version" => Protocol.version()}

      offer =
        if get_in(caps, ["coding", "notices_v"]) == 1,
          do: Map.put(offer, "notices_v", 1),
          else: offer

      Map.put(hello, "caps", %{"coding" => offer})
    else
      hello
    end
  end

  def advertise(hello, _, _, _) when is_map(hello), do: hello

  @spec open(map(), pos_integer(), pos_integer(), term()) :: {:ok, map()} | {:error, term()}
  def open(%{caller: :independent, code_device: {client, id}} = state, version, epoch, notices)
      when client in [:phone, :desktop] and is_binary(id) and version >= 8 and is_integer(epoch) do
    identity = %{device: id, client: client, role: :primary, owner: "main", caller: :independent}
    opts = Keyword.put(state.coding_opts, :epoch, epoch)

    with true <- Protocol.available?(opts),
         {:ok, pairing} <- pairing(state, notices),
         {:ok, scope, hello} <-
           Service.open(identity, Keyword.put(opts, :notice_pairing, pairing)),
         hello = if(pairing, do: Map.put(hello, :notices_v, 1), else: hello),
         :ok <- subscribe(scope, state),
         :ok <- send_frame(state, Map.merge(hello, %{type: "coding_hello", primary_epoch: epoch})) do
      code = %{scope: scope, pending: %{}, opened: MapSet.new(), watches: %{}}
      {:ok, %{state | version: version, scope: :code, code: code}}
    else
      false -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  def open(_, _, _, _), do: {:error, :not_authorized}

  defp pairing(_, nil), do: {:ok, nil}
  defp pairing(%{code_device: {:desktop, id}}, 1), do: {:ok, Protocol.digest(%{desktop: id})}

  defp pairing(%{code_device: {:phone, _}, code_pairing: value}, 1) when is_binary(value),
    do: {:ok, value}

  defp pairing(_, _), do: {:error, :unsupported_notice_version}

  defp subscribe(scope, state) do
    registry = Keyword.get(state.coding_opts, :registry, FermixCore.Coding.Registry)

    with :ok <- Alert.subscribe(scope),
         {:ok, _} <- Registry.register(state.registry, {:code, scope.owner}, scope.actor),
         {:ok, _} <- Registry.register(registry, :clients, scope.device),
         {:ok, _} <- Registry.register(registry, {:index, scope.home, scope.owner}, scope.client) do
      :ok
    end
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

    if MapSet.size(code.opened) >= 8 and not MapSet.member?(code.opened, key) do
      case send_frame(state, error(id, :too_many_followed)) do
        :ok -> {:cont, state}
        {:error, _} -> {:stop, state}
      end
    else
      task(code, state, msg)
    end
  end

  defp dispatch(code, state, msg), do: task(code, state, msg)

  defp task(%{pending: pending}, state, msg) when map_size(pending) >= @in_flight do
    case send_frame(state, error(msg["request_id"], :busy)) do
      :ok -> {:cont, state}
      {:error, _reason} -> {:stop, state}
    end
  end

  defp task(code, state, msg) do
    scope = code.scope
    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> Service.call(scope, msg) end)
    info = Map.take(msg, ~w(type executor_id task_id request_id binding_revision))
    {:cont, put_in(state.code.pending[task.ref], info)}
  end

  @spec handle_info(term(), map()) :: {:noreply, map()} | {:stop, :normal, map()}
  def handle_info({ref, result}, %{code: code} = state) when is_map_key(code.pending, ref) do
    Process.demonitor(ref, [:flush])
    complete(state, ref, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{code: code} = state)
      when is_map_key(code.pending, ref),
      do: complete(state, ref, {:error, :operation_failed})

  def handle_info({:coding_cursor, host, cursor}, %{code: %{scope: s}} = state)
      when is_binary(s.pairing) do
    if Service.permitted?(s, host, "coding_events") and state.move_in_progress.() == :none do
      emit(state, %{type: "coding_inbox_changed", executor_id: host, notice_cursor: cursor})
    else
      {:noreply, state}
    end
  end

  def handle_info({:coding_notice, %{executor_id: host} = event}, %{code: %{scope: s}} = state)
      when is_binary(s.pairing) do
    if Service.permitted?(s, host, "coding_notice") and state.move_in_progress.() == :none do
      emit(state, Map.put(event, :type, "coding_notice"))
    else
      {:noreply, state}
    end
  end

  def handle_info({:coding_progress, host, task, seq}, %{code: code} = state) do
    if MapSet.member?(code.opened, {host, task}) and permitted?(state, host) do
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

  def handle_info({:coding_activity, host, task, status}, %{code: code} = state) do
    visible = status != :progress or MapSet.member?(code.opened, {host, task})

    if visible and permitted?(state, host) do
      frame = %{type: "coding_changed", executor_id: host, task_id: task, status: status}
      with {:noreply, next} <- emit(state, frame), do: wake(next, host)
    else
      {:noreply, state}
    end
  end

  def handle_info({:coding_index, host}, %{code: code} = state) do
    cond do
      not permitted?(state, host) -> {:noreply, state}
      Map.has_key?(code.watches, host) -> wake(state, host)
      true -> emit(state, %{type: "coding_changed", executor_id: host})
    end
  end

  def handle_info({:coding_refresh, host}, %{code: code} = state) do
    if Map.has_key?(code.watches, host) and permitted?(state, host),
      do: resync(state, host),
      else: {:noreply, state}
  end

  def handle_info(:coding_revoked, state), do: {:stop, :normal, state}
  def handle_info(_unrelated, state), do: {:noreply, state}

  defp complete(state, ref, result) do
    {request, remaining} = Map.pop(state.code.pending, ref)
    state = put_in(state.code.pending, remaining)
    finish(state, request, result)
  end

  defp finish(state, %{rows_for: host, from: from}, result) do
    case state.code.watches[host] do
      %{cursor: ^from} = watch -> deliver_rows(state, host, watch, result)
      _ -> {:noreply, state}
    end
  end

  defp finish(state, request, result) do
    id = request["request_id"]

    case result do
      {:ok, view} ->
        if Service.permitted?(state.code.scope, request["executor_id"], request["type"]) and
             state.move_in_progress.() == :none,
           do:
             emit(track(state, request, view), %{
               type: "coding_result",
               request_id: id,
               result: view
             }),
           else: emit(state, error(id, :not_authorized))

      {:error, reason} ->
        emit(state, error(id, reason))
    end
  end

  defp track(state, %{"type" => type, "task_id" => id, "executor_id" => host}, _view)
       when type in ["coding_open", "coding_close"] do
    set = state.code.opened
    key = {host, id}
    next = if type == "coding_open", do: MapSet.put(set, key), else: MapSet.delete(set, key)
    put_in(state.code.opened, next)
  end

  defp track(state, %{"type" => type, "executor_id" => host, "binding_revision" => binding}, view)
       when type in ["coding_list", "coding_changes"] do
    cursor = view[:change_cursor] || view["change_cursor"]
    rev = view[:revision] || view["revision"]
    previous = state.code.watches[host]

    if is_binary(cursor) and (is_nil(previous) or previous.rev <= rev) do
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

  defp deliver_rows(state, host, watch, {:ok, page}) do
    cursor = page[:change_cursor] || page["change_cursor"]
    more = page[:more] || page["more"]

    if is_binary(cursor) and permitted?(state, host) do
      rev = page[:revision] || page["revision"]
      next = %{watch | cursor: cursor, rev: rev, busy: false, dirty: false}
      state = put_in(state.code.watches[host], next)
      frame = Map.merge(page, %{type: "coding_rows", from_cursor: watch.cursor})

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

  defp close(state, reason) do
    _written = send_frame(state, error(nil, reason))
    {:stop, state}
  end

  defp error(id, {:linked, code}) when is_binary(code),
    do: %{type: "coding_error", request_id: id, code: code}

  defp error(id, {:stale_revision, n}), do: Map.put(error(id, :stale_revision), :revision, n)

  defp error(id, reason) when is_atom(reason),
    do: %{type: "coding_error", request_id: id, code: Atom.to_string(reason)}

  defp error(id, _reason), do: error(id, :operation_failed)

  defp emit(state, frame) do
    case send_frame(state, frame) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  defp send_frame(state, frame) do
    with {:ok, json} <- Jason.encode(Map.put(frame, :coding_v, Protocol.version())),
         true <- byte_size(json) <= Companion.max_line_bytes() do
      :gen_tcp.send(state.socket, [json, "\n"])
    else
      _ -> {:error, :invalid_output}
    end
  end
end
