defmodule FermixCore.Coding.Executor.Preview do
  @moduledoc """
  At most one bounded immutable preview per client and executor.
  Check the current grant and revision on every chunk. No stream survives
  an explicit close, device revocation, or expiry.
  """
  use GenServer, restart: :temporary
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Protocol

  @chunk 18_432
  @spec open(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def open(s, task, %{"file_id" => id, "view" => view}) when is_map(s) and is_map(task) do
    with {:ok, ctx} <- Reference.context(s, task),
         {:ok, file} <- content(s, task, id, view),
         :ok <- close(s, :all),
         true <- s.authorized?.() do
      start(s, task, ctx.aad, file)
    else
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  defp content(s, t, id, "output") do
    with {:ok, ctx} <- Reference.context(s, t),
         do: History.output(t, ctx, id, Keyword.get(s.opts, :vendor_opts, []))
  end

  defp content(s, t, id, "file"), do: Files.get(s, t, id)

  defp content(s, t, id, "diff") do
    with {:ok, ctx} <- Reference.context(s, t),
         {:ok, ref} <- Reference.open(ctx, id),
         do: diff(s, t, id, ref)
  end

  # A change list's deleted file has no working file: its diff removes
  # every line of the committed blob the list named while nothing is back
  # in its place. A renamed file compares with the committed blob it was.
  defp diff(s, t, _id, %{"deleted" => rel, "blob" => blob}) when is_binary(rel) do
    case Changes.still_deleted(s, t, rel) do
      :current -> Checkout.removal(t, rel, blob)
      :changed -> {:error, :file_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp diff(s, t, id, ref) do
    with {:ok, file} <- Files.get(s, t, id), do: Checkout.diff(t, file, ref["blob"])
  end

  defp start(s, t, aad, file) do
    id = Protocol.id()
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)
    sessions = Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)
    name = {:via, Registry, {active(s), key(s)}}
    args = {name, registry, s.device, t.task_id, id, aad, file}

    with {:ok, _} <- DynamicSupervisor.start_child(sessions, {__MODULE__, args}) do
      {:ok,
       %{blob_id: id, sha256: file.sha256, size: file.size, mime: file.mime, chunk_bytes: @chunk}}
    end
  end

  @spec fetch(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def fetch(s, t, req) when is_map(s) and is_map(t) and is_map(req) do
    with {:ok, ctx} <- Reference.context(s, t),
         [{pid, _}] <- Registry.lookup(active(s), key(s)) do
      GenServer.call(pid, {:fetch, ctx.aad, s, t, req}, 10_000)
    else
      [] -> {:error, :expired_blob}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> {:error, :expired_blob}
  end

  @spec close(map(), term()) :: :ok | {:error, term()}
  def close(s, selector) when is_map(s) do
    case Registry.lookup(active(s), key(s)) do
      [{pid, _}] -> GenServer.call(pid, {:close, selector})
      [] -> :ok
    end
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {_, {GenServer, :call, _}} -> {:error, :close_failed}
  end

  defp active(s), do: Keyword.get(s.opts, :active, FermixCore.Coding.Active)
  defp key(s), do: {:preview, s.home, s.actor, s.executor_id}

  @spec start_link(tuple()) :: GenServer.on_start()
  def start_link({name, _, _, _, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: name)

  @impl true
  def init({_, registry, device, task, id, aad, file}) do
    Process.flag(:sensitive, true)
    {:ok, _} = Registry.register(registry, :clients, device)
    Process.send_after(self(), :expire, 180_000)
    {:ok, %{task: task, id: id, aad: aad, file: file, offset: 0}}
  end

  @impl true
  def handle_call({:close, target}, _, s) when target in [:all, s.task, {s.task, s.id}],
    do: {:stop, :normal, :ok, s}

  def handle_call({:close, _}, _, s), do: {:reply, :ok, s}

  def handle_call({:fetch, aad, scope, t, req}, _, s) do
    cond do
      aad != s.aad or req["blob_id"] != s.id -> {:reply, {:error, :expired_blob}, s}
      req["sha256"] != s.file.sha256 -> {:reply, {:error, :wrong_digest}, s}
      req["offset"] != s.offset -> {:reply, {:error, :invalid_offset}, s}
      true -> served(s, current(s, t, scope))
    end
  end

  # A chunk is served only from the file the preview opened. A changed file
  # ends the stream, and so does a fault that kept the check from answering.
  defp served(s, :current), do: chunk(s)
  defp served(s, :changed), do: {:stop, :normal, {:error, :file_changed}, s}
  defp served(s, {:error, reason}), do: {:stop, :normal, {:error, reason}, s}

  defp current(%{file: %{native_id: id}}, task, _),
    do: if(id == task.native_id, do: :current, else: :changed)

  defp current(%{file: %{deleted: rel}} = s, task, scope) do
    with :current <- base(s.file.base, task), do: Changes.still_deleted(scope, task, rel)
  end

  defp current(s, t, scope) do
    with :current <- base(s.file[:base], t), do: content(s, t, scope)
  end

  # A diff names the commit it compared with: the checkout moving off it
  # changes the diff, and a checkout Git cannot read is that fault.
  defp base(nil, _t), do: :current

  defp base(commit, t) do
    case Checkout.head(t.root) do
      {:ok, ^commit} -> :current
      {:ok, _moved} -> :changed
      {:error, reason} -> {:error, reason}
    end
  end

  defp content(s, t, scope) do
    if s.offset == 0 or s.offset + @chunk >= s.file.size or s.file.size <= 131_072 do
      expected = Map.get(s.file, :content_hash, s.file.sha256)
      reopened(Files.get(scope, t, s.file.file_id), expected)
    else
      Files.current(scope, t, s.file)
    end
  end

  # `fetch/3` checked the grant just before (the stream's aad), so here
  # `access_required` names the file's path, gone or no longer a file Code
  # may open, as `invalid_reference` names a folder now in its place.
  defp reopened({:ok, %{sha256: same}}, same), do: :current
  defp reopened({:ok, _other_bytes}, _expected), do: :changed

  defp reopened({:error, reason}, _expected)
       when reason in [:file_changed, :access_required, :invalid_reference],
       do: :changed

  defp reopened({:error, reason}, _expected), do: {:error, reason}

  defp chunk(s) do
    size = min(s.file.size - s.offset, @chunk)
    bytes = binary_part(s.file.bytes, s.offset, size)
    after_chunk = s.offset + size
    done = after_chunk == s.file.size

    page = %{
      blob_id: s.id,
      sha256: s.file.sha256,
      offset: s.offset,
      data: Base.encode64(bytes),
      next_offset: if(not done, do: after_chunk),
      done: done
    }

    if done,
      do: {:stop, :normal, {:ok, page}, s},
      else: {:reply, {:ok, page}, %{s | offset: after_chunk}}
  end

  @impl true
  def handle_info(msg, s) when msg in [:expire, :coding_revoked], do: {:stop, :normal, s}
end
