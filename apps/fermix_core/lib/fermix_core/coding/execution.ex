defmodule FermixCore.Coding.Execution do
  @moduledoc """
  Launch authority for an interactive task. Resolve handles on the executing
  computer. The caller never supplies a command, path, identity or deadline.
  A receipt is durable before a temporary driver is started.
  """
  alias FermixCore.Coding.Capacity
  alias FermixCore.Coding.ConfigReview
  alias FermixCore.Coding.Folders
  alias FermixCore.Coding.Host
  alias FermixCore.Coding.Live
  alias FermixCore.Coding.Native
  alias FermixCore.Coding.Options
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Review
  alias FermixCore.Coding.Spec
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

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

  defp admit(s, req) do
    with {:ok, limit} <-
           Capacity.limit(Keyword.get_lazy(s.opts, :total_memory_bytes, &Capacity.total/0)),
         {:ok, task} <- target(s, req),
         {:ok, task} <- location(s, task),
         :ok <- ConfigReview.before_launch(s, task),
         {:ok, task} <- Spec.link(s, task, req),
         {:ok, program} <- prepare(s, task, req),
         true <- s.authorized?.() do
      claim = claim(s, req, task, program, limit)
      reserve(s, req, claim, program)
    else
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  defp target(_s, %{"intent" => kind} = req) when kind in ["start", "build"] do
    {:ok,
     %{
       task_id: Native.id(),
       thread_id: Native.id(),
       agent: req["agent"],
       account_id: req["account_id"],
       folder_id: req["folder_id"],
       project_id: req["project_id"],
       title: "New session",
       native_id: nil
     }}
  end

  defp target(s, %{"intent" => "continue", "task_id" => id} = req) do
    with {:ok, task} <- catalog(s, {:open, s, id}) do
      cond do
        task.holder == "external" -> {:error, :external_writer}
        task.holder == "managed" -> {:error, :turn_active}
        is_nil(task.native_id) -> {:error, :missing_native_session}
        true -> Review.selection_for_send(s, task, req)
      end
    end
  end

  defp target(s, %{"intent" => "review_once"} = req), do: Review.confirm(s, req)

  defp target(_s, _), do: {:error, :unsupported_operation}

  defp location(s, task) do
    id = task.folder_id

    with {:ok, folder} <- catalog(s, {:folder, s, id}),
         true <- folder.approved,
         {:ok, %{folder_id: ^id} = confirmed} <- Folders.folder(folder.cwd, s, s.opts),
         :ok <- same_destination(task, confirmed, folder, s),
         {:ok, profile} <- catalog(s, {:profile, s, task.agent, task.account_id}),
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

  # The isolated reviewer already verified the account and its tool-free
  # profile. Running an ordinary probe here could start a user's MCP server.
  defp account(s, task) do
    opts = Keyword.put(Keyword.get(s.opts, :vendor_opts, []), :expected_account, task.account_id)

    case Keyword.get(s.opts, :check, &Host.check/2).(task.agent, opts) do
      %{ready: true, account_id: id} when id == task.account_id -> :ok
      %{ready: true} -> {:error, :account_changed}
      %{state: reason} -> {:error, reason}
    end
  end

  defp prepare(s, %{review: %{program: program}} = task, req) do
    case Keyword.fetch(s.opts, :prepare) do
      {:ok, build} -> build.(task, req, s.opts)
      :error -> {:ok, program}
    end
  end

  defp prepare(s, task, req) do
    case Keyword.fetch(s.opts, :prepare) do
      {:ok, build} ->
        with :ok <- account(s, task), do: build.(task, req, s.opts)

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
      generation: Native.id(),
      request_id: req["request_id"],
      action: req["intent"],
      digest: Protocol.digest(req),
      limit: limit,
      expected_rev: req["expected_rev"],
      turn_id: Native.id(),
      model: program[:model] || task[:model],
      permissions: program[:permissions],
      effort: program[:effort],
      mode: program[:mode_id] || task[:mode]
    })
  end

  defp reserve(s, req, c, program) do
    sup = Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)

    case DynamicSupervisor.start_child(sup, {Live, {s, c, req, program}}) do
      {:ok, _pid} ->
        receipt = %{
          task_id: c.task_id,
          thread_id: c.holder,
          turn_id: c.turn_id,
          project_id: c[:project_id],
          revision: c.expected_rev + 1
        }

        {:ok, published(s, Map.put(receipt, :action, c.action))}

      {:error, {:already_started, _}} ->
        existing(s, req)

      {:error, {:rejected, reason}} ->
        {:error, reason}

      {:error, {:duplicate, r}} ->
        {:ok, published(s, r)}

      {:error, _reason} ->
        {:error, :driver_unavailable}
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> {:error, :outcome_unknown}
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
      {:ok, Map.put(published(scope, r), :status, status)}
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
