defmodule FermixCore.Coding.Home.Dictation do
  @moduledoc """
  One single-use recording per device on the home. The execution computer
  verifies access to an existing task but never receives audio or draft
  text. A short-lived owner holds the file through cleanup on every exit.
  """
  use GenServer, restart: :temporary
  require Logger
  alias FermixCore.Coding.Home.Clip
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Protocol
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Transcription

  @life_ms 900_000
  @spec capability(keyword()) :: map()
  def capability(opts) when is_list(opts) do
    case backend(Keyword.get(opts, :transcription, [])) do
      {:ok, name, _} ->
        Clip.limits() |> Map.merge(taker(name)) |> Map.put(:available, true)

      {:error, _} ->
        %{available: false, reason: :transcription_unavailable}
    end
  end

  # Whom a recording goes to, as an app shows it.
  defp taker(name),
    do: %{backend: name, processing: if(name == :local, do: "home", else: "provider")}

  defp backend(opts) do
    configured =
      case Keyword.fetch(opts, :backend) do
        :error -> Transcription.dictation_backend()
        {:ok, module} -> {:ok, {:custom, module}}
      end

    with {:ok, {name, module}} <- configured,
         :ok <- module.configured?(opts) do
      {:ok, name, module}
    else
      _ -> {:error, :transcription_unavailable}
    end
  end

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"type" => "coding_dictation_begin"} = req) do
    opts = Keyword.get(s.opts, :transcription, [])

    with {:ok, provider, mod} <- backend(opts),
         :ok <- access(s, req),
         {:ok, pid, id} <- start(s, req, provider, Keyword.put(opts, :backend, mod)) do
      begun = %{upload_id: id, revision: 1, offset: 0, active: is_pid(pid)}
      {:ok, Map.merge(begun, taker(provider))}
    end
  end

  # An upload this device cannot reach has ended as far as it can tell:
  # the answer is about that recording, never the device's Code access.
  def call(s, %{"upload_id" => id} = req) when is_map(s) and is_binary(id) do
    case Registry.lookup(active(s), {:dictation, id}) do
      [{pid, _}] -> GenServer.call(pid, {:input, scope_key(s), req}, @life_ms)
      [] -> {:error, :upload_closed}
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> {:error, :upload_closed}
  end

  defp active(s), do: Keyword.get(s.opts, :active, FermixCore.Coding.Active)

  defp scope_key(s),
    do: Map.take(s, [:home, :owner, :actor, :device, :executor_id, :binding_revision, :window])

  defp start(s, req, provider, opts) do
    id = Protocol.id()
    name = {:via, Registry, {active(s), {:dictation, id}}}
    sup = Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)

    case DynamicSupervisor.start_child(sup, {__MODULE__, {s, name, id, req, provider, opts}}) do
      {:ok, pid} -> {:ok, pid, id}
      {:error, why} when is_atom(why) -> {:error, why}
      {:error, _} -> {:error, :upload_unavailable}
    end
  end

  @spec start_link(tuple()) :: GenServer.on_start()
  def start_link({_, name, _, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: name)

  @impl true
  def init({s, _, id, req, provider, opts}) do
    Process.flag(:trap_exit, true)
    Process.flag(:sensitive, true)
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)

    with {:ok, _} <- Registry.register(active(s), {:microphone, s.actor}, id),
         {:ok, _} <- Registry.register(registry, :clients, s.device),
         {:ok, path} <- create(s, id, req["mime"]) do
      Process.send_after(self(), :expire, @life_ms)

      {:ok,
       %{
         s: s,
         provider: provider,
         opts: opts,
         path: path,
         request: req,
         binding: scope_key(s),
         offset: 0,
         job: nil,
         caller: nil
       }}
    else
      {:error, {:already_registered, _}} -> {:stop, :recording_active}
      {:error, why} -> {:stop, why}
    end
  end

  defp create(s, id, mime) do
    root = Keyword.get_lazy(s.opts, :home, &ConfigStore.fermix_home/0)
    dir = Path.join([root, "device", "coding-clips"])
    file = Path.join(dir, id <> if(mime == "audio/wav", do: ".wav", else: ".ogg"))

    with :ok <- File.mkdir_p(dir),
         {:ok, %{type: :directory}} <- File.lstat(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- File.write(file, "", [:exclusive]) do
      case File.chmod(file, 0o600) do
        :ok ->
          {:ok, file}

        {:error, why} ->
          delete(file)
          {:error, why}
      end
    else
      _ -> {:error, :upload_unavailable}
    end
  end

  @impl true
  def handle_call({:input, other, _}, _, s) when other != s.binding,
    do: {:reply, {:error, :upload_closed}, s}

  def handle_call({:input, _, %{"type" => "coding_dictation_cancel"}}, _, s) do
    next = cancel(s, :cancelled)
    {:stop, :normal, {:ok, %{cancelled: true}}, next}
  end

  def handle_call(_, _, %{job: job} = s) when not is_nil(job),
    do: {:reply, {:error, :already_consumed}, s}

  def handle_call({:input, _, %{"type" => "coding_dictation_chunk"} = req}, _, s) do
    with true <- s.offset == req["offset"],
         {:ok, chunk} <- Base.decode64(req["data"]),
         n = s.offset + byte_size(chunk),
         true <- n <= s.request["size"] and byte_size(chunk) > 0,
         :ok <- File.write(s.path, chunk, [:append]) do
      {:reply, {:ok, %{offset: n}}, %{s | offset: n}}
    else
      false -> {:reply, {:error, :invalid_offset}, s}
      :error -> {:reply, {:error, :invalid_chunk}, s}
      {:error, _} -> {:stop, :normal, {:error, :upload_failed}, s}
    end
  end

  def handle_call({:input, _, %{"type" => "coding_dictation_finish"}}, from, s) do
    if s.offset == s.request["size"] do
      sup = Keyword.get(s.s.opts, :task_supervisor, FermixCore.TaskSupervisor)
      job = Task.Supervisor.async_nolink(sup, fn -> transcribe(s) end)
      {:noreply, %{s | job: job, caller: from}}
    else
      {:stop, :normal, {:error, :incomplete_upload}, s}
    end
  end

  defp transcribe(s) do
    Process.flag(:sensitive, true)

    with :ok <- ready(s), :ok <- access(s.s, s.request) do
      opts =
        Keyword.merge(s.opts, agent: "code_dictation", session_id: "dictation_" <> Protocol.id())

      result = Transcription.transcribe_dictation(s.path, opts)
      with :ok <- access(s.s, s.request), do: text(result, s.request)
    end
  end

  # The clip arrived whole and the provider that took it still serves. One
  # chosen since never hears it: the app showed the other's name.
  defp ready(s) do
    with {:ok, data} <- File.read(s.path),
         :ok <- Clip.validate(data, s.request["mime"], s.request["sha256"]),
         {:ok, name, _} <- backend(Keyword.get(s.s.opts, :transcription, [])) do
      if name == s.provider, do: :ok, else: {:error, :upload_closed}
    else
      {:error, :invalid_audio} -> {:error, :invalid_audio}
      _ -> {:error, :transcription_unavailable}
    end
  end

  defp text({:ok, text}, req) when is_binary(text) and byte_size(text) in 1..24_576 do
    if String.valid?(text) and String.trim(text) != "" and not String.contains?(text, <<0>>),
      do: {:ok, %{draft_id: req["draft_id"], draft_revision: req["draft_revision"], text: text}},
      else: {:error, :invalid_transcript}
  end

  defp text(_, _), do: {:error, :transcription_failed}

  # Only a device whose Code access is gone reads not_authorized; a task
  # that cannot be written in keeps the word of its refusal. What is asked is a
  # look at the session that needs its folder approved, as the message will, and
  # opens nothing. The words go to a draft and change nothing in the task, so
  # one that moved meanwhile takes them.
  defp access(s, %{"task_id" => id}) do
    check = %{
      "type" => "coding_children",
      "limit" => 1,
      "request_id" => Protocol.id(),
      "coding_v" => Protocol.version(),
      "task_id" => id,
      "executor_id" => s.executor_id,
      "binding_revision" => s.binding_revision
    }

    with :ok <- authorized(s),
         {:ok, _task} <- Route.call(s, check),
         do: :ok
  end

  defp access(s, _), do: authorized(s)

  defp authorized(s), do: if(s.authorized?.(), do: :ok, else: {:error, :not_authorized})

  @impl true
  def handle_info({ref, value}, %{job: %{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    finish(s, value)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{job: %{ref: ref}} = s),
    do: finish(s, {:error, :transcription_failed})

  def handle_info(:coding_revoked, s), do: {:stop, :normal, cancel(s, :not_authorized)}
  def handle_info(:expire, s), do: {:stop, :normal, cancel(s, :upload_closed)}

  def handle_info(_msg, s), do: {:noreply, s}

  defp finish(s, value) do
    delete(s.path)
    GenServer.reply(s.caller, value)
    {:stop, :normal, %{s | job: nil, caller: nil, path: nil}}
  end

  defp cancel(s, reason) do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    delete(s.path)
    if s.caller, do: GenServer.reply(s.caller, {:error, reason})
    %{s | job: nil, caller: nil, path: nil}
  end

  @impl true
  def terminate(_reason, s) do
    cancel(s, :upload_closed)
    :ok
  end

  defp delete(nil), do: :empty

  defp delete(path) do
    case File.rm(path) do
      :ok -> :deleted
      {:error, :enoent} -> :absent
      {:error, why} -> Logger.error("Failed to erase a private dictation: #{inspect(why)}")
    end
  end
end
