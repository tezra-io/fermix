defmodule FermixCore.Coding.Executor.Execution do
  @moduledoc """
  Launch authority for an interactive task. Resolve handles on the executing
  computer. The caller never supplies a command, path, identity or deadline.
  A receipt is durable before a temporary driver is started.
  """
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Review
  alias FermixCore.Coding.Executor.Spec
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  # How long a Send waits for a kept session to unload before it refuses.
  @unload_ms 30_000
  # The most characters a title taken from a prompt shows, "…" included.
  @title_length 80
  @untitled "New session"
  # A line has something to show when it holds a character that is not
  # whitespace, a control or a format character.
  @shown ~r/[^\s\p{Cc}\p{Cf}]/u

  @spec start(map(), map()) :: {:ok, map()} | {:error, term()}
  def start(scope, %{"type" => "coding_turn"} = req) when is_map(scope) do
    case receipt(scope, req["request_id"]) do
      {:ok, existing} -> duplicate(scope, existing, req)
      {:error, :not_found} -> admit(scope, req)
      {:error, reason} -> {:error, reason}
    end
  end

  defp duplicate(scope, record, req) do
    if Protocol.digest(req) == record.digest,
      do: {:ok, published(scope, record)},
      else: {:error, :request_conflict}
  end

  defp admit(s, req, round \\ 1) do
    with {:ok, limit} <-
           Capacity.limit(Keyword.get_lazy(s.opts, :total_memory_bytes, &Capacity.total/0)),
         {:ok, task} <- target(s, req),
         {:ok, task} <- location(s, task),
         :ok <- ConfigReview.before_launch(s, task),
         {:ok, task} <- Spec.link(s, task, req),
         {:ok, program, host, login} <- prepare(s, task, req),
         true <- s.authorized?.(),
         {:ok, attached} <- Attachments.take(s, req, task.agent) do
      extra = %{attached: attached, host: host, login: login, displace: round == 1}
      claim = Map.merge(claim(s, req, task, program, limit), extra)
      program = readable(program, claim)
      retry(s, req, round, reserve(s, req, claim, program, Live.loaded(s, task)))
    else
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  # A Send waits for at most one kept session to unload, then is admitted
  # once more from the start, displacing nothing.
  defp retry(s, req, 1, {:unload, pid, refusal}),
    do: if(unloaded?(pid), do: admit(s, req, 2), else: {:error, refusal})

  defp retry(_s, _req, _round, {:unload, _pid, refusal}), do: {:error, refusal}
  defp retry(_s, _req, _round, result), do: result

  @doc "Whether a kept session's owner `pid` ended within `ms`, the wait a Send gives it unless named."
  @spec unloaded?(pid()) :: boolean()
  @spec unloaded?(pid(), pos_integer()) :: boolean()
  def unloaded?(pid, ms \\ @unload_ms) when is_pid(pid) and is_integer(ms) and ms > 0 do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> true
    after
      ms ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  # A new session is titled from its first prompt until the agent names it
  # or the owner renames it (`Coding.Store.Inventory`). A build takes its
  # specification's name instead (`Spec.link/3`).
  defp target(_s, %{"intent" => kind} = req) when kind in ["start", "build"] do
    {:ok,
     %{
       task_id: Protocol.id(),
       thread_id: Protocol.id(),
       agent: req["agent"],
       folder_id: req["folder_id"],
       project_id: req["project_id"],
       title: prompt_title(req["text"]),
       native_id: nil
     }}
  end

  defp target(s, %{"intent" => "continue", "task_id" => id} = req) do
    with {:ok, task} <- catalog(s, {:open, s, id}) do
      cond do
        Pages.elsewhere?(task) and task.agent != "codex" -> {:error, :external_writer}
        task.holder == "managed" -> {:error, :turn_active}
        is_nil(task.native_id) -> {:error, :missing_native_session}
        true -> Review.selection_for_send(s, task, req)
      end
    end
  end

  # A fork is the first turn of a new session that starts from a copy of
  # the source's native history, which another app may still hold.
  defp target(s, %{"intent" => "fork", "task_id" => id, "expected_rev" => rev}) do
    with {:ok, source} <- catalog(s, {:open, s, id}) do
      cond do
        source.revision != rev -> {:error, {:stale_revision, source.revision}}
        source.holder == "managed" -> {:error, :turn_active}
        is_nil(source.native_id) -> {:error, :missing_native_session}
        true -> {:ok, fork(source)}
      end
    end
  end

  defp target(s, %{"intent" => "review_once"} = req), do: Review.confirm(s, req)

  defp target(_s, _), do: {:error, :unsupported_operation}

  @doc """
  The title a session Fermix starts takes from its first prompt: the first
  line with anything to show, each run of whitespace or control characters
  one space, at most #{@title_length} characters as they show. A longer
  line is cut at its last space within that, or at the limit when it has
  none, and ends in "…". A prompt with nothing to show is "New session".
  """
  @spec prompt_title(String.t()) :: String.t()
  def prompt_title(text) when is_binary(text) do
    case text |> String.split(~r/\R/u) |> Enum.find(&Regex.match?(@shown, &1)) do
      nil -> @untitled
      line -> line |> String.replace(~r/[\s\p{Cc}]+/u, " ") |> String.trim() |> shortened()
    end
  end

  @doc "The title of a session whose prompt had nothing to show, which stands in for a name."
  @spec untitled() :: String.t()
  def untitled, do: @untitled

  defp shortened(line) do
    if String.length(line) <= @title_length do
      line
    else
      room = String.slice(line, 0, @title_length)

      words =
        case :binary.matches(room, " ") do
          [] -> String.slice(room, 0, @title_length - 1)
          spaces -> binary_part(room, 0, spaces |> List.last() |> elem(0))
        end

      words <> "…"
    end
  end

  # A fork is built from its source's history, never from the spec its
  # source was built from.
  defp fork(source) do
    Map.merge(source, %{
      task_id: Protocol.id(),
      thread_id: Protocol.id(),
      native_id: nil,
      fork_of: source.native_id,
      source_task: source.task_id,
      source_revision: source.revision,
      spec_id: nil
    })
  end

  defp location(s, task) do
    id = task.folder_id

    with {:ok, folder} <- catalog(s, {:folder, s, id}),
         true <- folder.approved,
         {:ok, %{folder_id: ^id} = confirmed} <- Folders.folder(folder.cwd, s, s.opts),
         :ok <- same_destination(task, confirmed, folder, s),
         {:ok, profile} <- catalog(s, {:profile, s, task.agent}),
         {:ok, fingerprint} <- VendorConfig.project(confirmed.root, folder.cwd) do
      task =
        if is_nil(task.native_id) and is_nil(task.project_id),
          do: Map.merge(task, %{project_id: confirmed.project_id, inferred: true}),
          else: task

      {:ok,
       Map.merge(task, %{
         root: confirmed.root,
         cwd: folder.cwd,
         profile: profile,
         folder_revision: folder.revision,
         vendor_config: fingerprint,
         fingerprint: Protocol.digest(fingerprint)
       })}
    else
      false -> {:error, :access_required}
      {:ok, _} -> {:error, :folder_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp same_destination(%{root: root}, confirmed, _, _),
    do: if(root == confirmed.root, do: :ok, else: {:error, :folder_changed})

  defp same_destination(%{project_id: nil}, _, _, _), do: :ok

  defp same_destination(task, _, folder, s) do
    case s[:project_grant] do
      %{
        "project_id" => p,
        "executor_id" => e,
        "binding_revision" => b,
        "folder_id" => id,
        "folder_revision" => rev
      }
      when p == task.project_id and e == s.executor_id and b == s.binding_revision and
             id == folder.folder_id and rev == folder.revision ->
        :ok

      _ ->
        {:error, :wrong_project}
    end
  end

  # The isolated reviewer already checked the sign-in and its tool-free
  # profile. Running an ordinary probe here could start a user's MCP server.
  defp prepare(s, %{review: %{program: program}} = task, req) do
    case Keyword.fetch(s.opts, :prepare) do
      {:ok, build} -> with {:ok, plan} <- build.(task, req, s.opts), do: {:ok, plan, nil, nil}
      :error -> {:ok, program, nil, nil}
    end
  end

  defp prepare(s, task, req) do
    case Keyword.fetch(s.opts, :prepare) do
      {:ok, build} ->
        with {:ok, login, _} <- Options.account(s, task),
             {:ok, plan} <- build.(task, req, s.opts),
             do: {:ok, plan, nil, login[:account_id]}

      :error ->
        Options.prepare(task, req, s)
    end
  end

  defp claim(s, req, task, program, limit) do
    Map.merge(task, %{
      home: s.home,
      owner: s.owner,
      actor: s.actor,
      source: :code,
      roots: [task.root],
      holder: task.thread_id,
      generation: Protocol.id(),
      request_id: req["request_id"],
      action: req["intent"],
      digest: Protocol.digest(req),
      limit: limit,
      expected_rev: if(req["intent"] == "fork", do: 0, else: req["expected_rev"]),
      turn_id: Protocol.id(),
      model: program[:model] || task[:model],
      permissions: program[:permissions],
      effort: program[:effort],
      mode: program[:mode_id] || task[:mode]
    })
  end

  defp reserve(s, req, c, program, loaded) do
    if reusable?(c, loaded),
      do: reuse(s, req, %{c | generation: loaded.generation}, program, loaded.pid),
      else: launch(s, req, c, program)
  end

  # A Claude turn reads each file its message names by that file's own
  # path, without asking: Claude Code asks before it reads outside the
  # session's folders. Codex reads the copy in its sandbox as any file.
  defp rules(%{agent: "claude", attached: attached}),
    do: ClaudeHost.readable(Attachments.named(attached))

  defp rules(_c), do: []

  defp readable(program, c) do
    case rules(c) do
      [] -> program
      flags -> Map.update!(program, :argv, &(&1 ++ flags))
    end
  end

  # A follow-up runs in a kept session only with what that session was
  # loaded with, under the account the CLI was signed in to then; any other
  # choice or account, or a file its CLI must be let read, loads the
  # session afresh.
  defp reusable?(_c, nil), do: false

  defp reusable?(c, loaded) do
    c.action == "continue" and rules(c) == [] and c.permissions == loaded.permissions and
      c.effort in [nil, loaded.effort] and (is_nil(c.model) or c.model in loaded.models) and
      c.fingerprint == loaded.fingerprint and c.login == loaded.login
  end

  defp reuse(s, req, c, program, pid) do
    case Live.admit(pid, s, c, req, program) do
      {:ok, receipt} ->
        {:ok, published(s, receipt)}

      {:error, :busy} ->
        discard(c, existing(s, req))

      {:error, why} when why in [:unloading, :holder_busy] ->
        discard(c, {:unload, pid, :turn_active})

      refused ->
        discard(c, refused)
    end
  catch
    :exit, {why, {GenServer, :call, _}} when why in [:noproc, :normal] ->
      discard(c, {:unload, pid, :turn_active})

    :exit, {_, {GenServer, :call, _}} ->
      discard(c, {:error, :outcome_unknown})
  end

  defp launch(s, req, c, program) do
    sup = Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)

    case DynamicSupervisor.start_child(sup, {Live, {s, c.task_id, self()}}) do
      {:ok, pid} ->
        case Live.admit(pid, s, c, req, program) do
          {:ok, receipt} -> {:ok, published(s, receipt)}
          # The store marked one kept session releasing, still counted, and
          # asked its owner to unload it: the Send waits for that owner.
          {:error, {:displace, owner}} -> discard(c, {:unload, owner, :code_capacity_full})
          refused -> discard(c, refused)
        end

      {:error, {:already_started, pid}} ->
        discard(c, occupied(s, req, c, pid))

      {:error, _reason} ->
        discard(c, {:error, :driver_unavailable})
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> discard(c, {:error, :outcome_unknown})
  end

  # The task's owner runs a turn, or keeps another session of it loaded
  # that must unload first (a review of the task, or other choices).
  defp occupied(s, req, c, pid) do
    if Live.active?(s, c.task_id) do
      existing(s, req)
    else
      send(pid, :release)
      {:unload, pid, :turn_active}
    end
  end

  # Copies no turn took. A started turn removes its own when it ends.
  defp discard(c, result) do
    :ok = Attachments.release(c.attached)
    result
  end

  defp existing(s, req) do
    case receipt(s, req["request_id"]) do
      {:ok, r} -> duplicate(s, r, req)
      {:error, :not_found} -> {:error, :turn_active}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec status(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def status(scope, id) when is_binary(id) do
    with {:ok, r} <- receipt(scope, id), {:ok, status} <- operation(scope, {:state, r}) do
      {:ok, Map.put(published(scope, r), :status, Protocol.outcome(status))}
    end
  end

  defp published(s, %{action: "review_once"} = r) do
    published(s, Map.delete(r, :action)) |> Map.put(:review_id, r.thread_id)
  end

  defp published(s, r) do
    r
    |> Map.take([:task_id, :thread_id, :turn_id, :revision, :project_id])
    |> Map.put(:executor_id, s.executor_id)
  end

  defp receipt(s, id), do: operation(s, {:receipt, s.home, s.actor, id})
  defp operation(s, op), do: MachineStore.operation({:turn, op}, server: s.store)
  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)
end
