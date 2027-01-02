defmodule FermixCore.Coding.Executor.Preview do
  @moduledoc """
  At most one bounded immutable preview per client and executor, served in
  steps an app may ask for in any order and several at once. Check the
  current grant and the file's stamp on every step, and what a stamp does
  not show with the step that completes the preview, which ends it. No
  preview survives an explicit close, device revocation, or expiry.

  `opts` takes `:now_s` and `:find_executable` (`Checkout`).
  """
  use GenServer, restart: :temporary
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Protocol

  # What each step holds but the last. A phone's fits one part of its
  # connection with its envelope, so live text and a call's audio pass
  # between two of them.
  @step %{phone: 45_000, desktop: 524_288}

  @spec open(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def open(s, task, %{"file_id" => id, "view" => view}) when is_map(s) and is_map(task) do
    read_at = Keyword.get(s.opts, :now_s, fn -> System.os_time(:second) end).()

    with {:ok, ctx} <- Reference.context(s, task),
         {:ok, file} <- content(s, task, id, view),
         :ok <- close(s, :all),
         true <- s.authorized?.() do
      start(s, task, ctx.aad, Map.put(file, :settled?, settled?(file, read_at)))
    else
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  # Whether the stamp shows every edit made after the file was read.
  defp settled?(%{stamp: [_device, _inode, _size, mtime, ctime]}, read_at),
    do: max(mtime, ctime) < read_at - Files.racy_s()

  defp settled?(_no_working_file, _read_at), do: true

  defp content(s, t, id, "output") do
    with {:ok, ctx} <- Reference.context(s, t),
         do: History.output(t, ctx, id, history_opts(s))
  end

  defp content(s, t, id, "file"), do: Files.get(s, t, id)

  defp content(s, t, id, "diff") do
    with {:ok, ctx} <- Reference.context(s, t),
         {:ok, ref} <- Reference.open(ctx, id),
         do: diff(s, t, id, ref)
  end

  # A step's file is told by its agent's record of the step, never by the
  # working file, which may have changed since.
  defp diff(s, t, id, %{"position" => _, "file" => _}) do
    with {:ok, ctx} <- Reference.context(s, t),
         do: History.change(t, ctx, id, history_opts(s))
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

  # A harness that reads a step again by starting its program in the session's folder asks
  # first whether one may start there, as a turn does (`ReplayHistory`).
  defp history_opts(s) do
    s.opts
    |> Keyword.get(:vendor_opts, [])
    |> Keyword.put(:before_launch, &ConfigReview.before_launch(s, &1))
  end

  defp start(s, t, aad, file) do
    id = Protocol.id()
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)
    sessions = Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)
    name = {:via, Registry, {active(s), key(s)}}
    step = Map.fetch!(@step, s.client)
    args = {name, registry, s.device, t.task_id, id, aad, file, step}

    with {:ok, _} <- DynamicSupervisor.start_child(sessions, {__MODULE__, args}) do
      {:ok,
       %{blob_id: id, sha256: file.sha256, size: file.size, mime: file.mime, chunk_bytes: step}}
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
  def start_link({name, _, _, _, _, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: name)

  @impl true
  def init({_, registry, device, task, id, aad, file, step}) do
    Process.flag(:sensitive, true)
    {:ok, _} = Registry.register(registry, :clients, device)
    Process.send_after(self(), :expire, 180_000)
    left = MapSet.new(0..max(file.size - 1, 0)//step)
    {:ok, %{task: task, id: id, aad: aad, file: file, step: step, left: left}}
  end

  @impl true
  def handle_call({:close, target}, _, s) when target in [:all, s.task, {s.task, s.id}],
    do: {:stop, :normal, :ok, s}

  def handle_call({:close, _}, _, s), do: {:reply, :ok, s}

  def handle_call({:fetch, aad, scope, t, %{"offset" => at} = req}, _, s) do
    left = MapSet.delete(s.left, at)

    cond do
      aad != s.aad or req["blob_id"] != s.id -> {:reply, {:error, :expired_blob}, s}
      req["sha256"] != s.file.sha256 -> {:reply, {:error, :wrong_digest}, s}
      not step?(s, at) -> {:reply, {:error, :invalid_offset}, s}
      true -> served(%{s | left: left}, at, current(s.file, MapSet.size(left) == 0, t, scope))
    end
  end

  defp step?(s, at), do: rem(at, s.step) == 0 and at <= max(s.file.size - 1, 0)

  # A step is served only from the file the preview opened. A changed file
  # ends the preview, and so does a fault that kept the check from answering.
  defp served(s, at, :current), do: step(s, at)
  defp served(s, _at, :changed), do: {:stop, :normal, {:error, :file_changed}, s}
  defp served(s, _at, {:error, reason}), do: {:stop, :normal, {:error, reason}, s}

  defp current(%{native_id: id}, _completes?, task, _scope),
    do: if(id == task.native_id, do: :current, else: :changed)

  defp current(%{deleted: rel} = file, completes?, task, scope) do
    with :current <- base(file, completes?, task, scope),
         do: Changes.still_deleted(scope, task, rel)
  end

  defp current(file, completes?, task, scope) do
    with :current <- base(file, completes?, task, scope),
         do: working(file, completes?, task, scope)
  end

  # A diff names the commit it compared with: the checkout moving off it
  # changes the diff, and a checkout Git cannot read is that fault.
  defp base(%{base: commit}, true, t, scope) do
    case Checkout.head(t.root, Keyword.take(scope.opts, [:find_executable])) do
      {:ok, ^commit} -> :current
      {:ok, _moved} -> :changed
      {:error, reason} -> {:error, reason}
    end
  end

  defp base(_file, _completes?, _t, _scope), do: :current

  defp working(%{settled?: false} = file, true, t, scope) do
    expected = Map.get(file, :content_hash, file.sha256)
    reopened(Files.get(scope, t, file.file_id), expected)
  end

  defp working(file, _completes?, t, scope), do: Files.current(scope, t, file)

  # `fetch/3` checked the grant just before (the preview's aad), so here
  # `access_required` names the file's path, gone or no longer a file Code
  # may open, as `invalid_reference` names a folder now in its place.
  defp reopened({:ok, %{sha256: same}}, same), do: :current
  defp reopened({:ok, _other_bytes}, _expected), do: :changed

  defp reopened({:error, reason}, _expected)
       when reason in [:file_changed, :access_required, :invalid_reference],
       do: :changed

  defp reopened({:error, reason}, _expected), do: {:error, reason}

  defp step(s, at) do
    size = min(s.file.size - at, s.step)
    next = at + size
    done = next == s.file.size

    page = %{
      blob_id: s.id,
      sha256: s.file.sha256,
      offset: at,
      data: Base.encode64(binary_part(s.file.bytes, at, size)),
      next_offset: if(not done, do: next),
      done: done
    }

    if MapSet.size(s.left) == 0,
      do: {:stop, :normal, {:ok, page}, s},
      else: {:reply, {:ok, page}, s}
  end

  @impl true
  def handle_info(msg, s) when msg in [:expire, :coding_revoked], do: {:stop, :normal, s}
end
