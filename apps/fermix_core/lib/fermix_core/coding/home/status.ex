defmodule FermixCore.Coding.Home.Status do
  @moduledoc """
  What the home knows of its coding projects: the recaps their sessions'
  agents gave (`Memory.Repo.CodingRecaps`) and each project's list. The
  apps' project page and the agent's `coding_brief` read it here.

  The records are the home's own, so they answer while a computer is away.
  Which session is at work, and what it is called now, only its computer
  knows: each one that is there is asked, all at once and for a moment, and
  one that does not say in time leaves its sessions as they were last told.
  """
  require Logger

  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Kept.Access
  alias FermixCore.Memory.Repo

  @owner "main"
  @most_projects 50
  @answer_ms 1_500
  @computers 8

  @type who :: %{home: String.t(), owner: String.t()}

  @doc "The owner whose projects this home keeps."
  @spec who(keyword()) :: {:ok, who()} | {:error, term()}
  def who(opts) when is_list(opts) do
    with {:ok, home} <- Repo.coding(:home_id, server: repo(opts)),
         do: {:ok, %{home: home, owner: @owner}}
  end

  @doc """
  The projects, the one worked on last first: each with its last used session,
  how many it keeps, and its list's counts, nil while it has none.
  """
  @spec projects(who(), keyword()) ::
          {:ok, %{projects: [map()], more: boolean()}} | {:error, term()}
  def projects(%{home: _, owner: _} = who, opts) when is_list(opts) do
    with {:ok, page} <- recaps({:projects, who, @most_projects}, opts),
         {:ok, lists} <- lists(opts) do
      last = for %{last: %{} = session} <- page.projects, do: session
      live = live(last, opts)

      projects =
        for p <- page.projects do
          {id, p} = Map.pop!(p, :list_id)
          Map.merge(p, %{list: lists[id], last: p.last && seen(p.last, live)})
        end

      {:ok, %{page | projects: projects}}
    end
  end

  @doc "The sessions of every project used since `at`, the last used first, up to `limit`."
  @spec since(who(), integer(), pos_integer(), keyword()) ::
          {:ok, %{sessions: [map()], more: boolean()}} | {:error, term()}
  def since(%{home: _, owner: _} = who, at, limit, opts)
      when is_integer(at) and limit in 1..50 and is_list(opts) do
    with {:ok, page} <- recaps({:since, who, at, limit}, opts) do
      live = live(page.sessions, opts)
      {:ok, %{page | sessions: Enum.map(page.sessions, &seen(&1, live))}}
    end
  end

  @doc """
  One project: its name, its list whole, nil while it has none, and a page of
  its sessions, the last used first, after `cursor`.
  """
  @spec project(who(), String.t(), String.t() | nil, pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def project(%{home: _, owner: _} = who, id, cursor, limit, opts)
      when is_binary(id) and limit in 1..50 and is_list(opts) do
    with {:ok, from} <- place(cursor),
         {:ok, project} <- Repo.coding({:projects, {:get, who, id}}, server: repo(opts)),
         {:ok, page} <- recaps({:sessions, who, id, from, limit}, opts),
         {:ok, list} <- list(project.list_id, opts) do
      live = live(page.sessions, opts)

      {:ok,
       %{
         project_id: id,
         label: project.label,
         revision: project.revision,
         recaps: project.recaps,
         list: list,
         sessions: Enum.map(page.sessions, &seen(&1, live)),
         next_cursor: page.next && Base.url_encode64(Jason.encode!(page.next), padding: false)
       }}
    end
  end

  defp place(nil), do: {:ok, nil}

  defp place(cursor) when is_binary(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [at, executor, task] = place} when is_integer(at) <- Jason.decode(json),
         true <- is_binary(executor) and is_binary(task) do
      {:ok, place}
    else
      _ -> {:error, :stale_page}
    end
  end

  # --- the lists --------------------------------------------------------------

  defp lists(opts) do
    with {:ok, all} <- checklists(:index, opts), do: {:ok, Map.new(all, &{&1.id, &1})}
  end

  # A list the owner removed is no backlog, though it can still come back.
  defp list(nil, _opts), do: {:ok, nil}

  defp list(id, opts) do
    case checklists({:list_by_id, id, false}, opts) do
      {:ok, %{list: %{removed_at: nil}} = found} -> {:ok, Map.take(found, [:list, :rows])}
      {:ok, _removed} -> {:ok, nil}
      {:error, {:no_such_list, ^id}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp checklists(ask, opts) do
    %{memory_owner_id: owner, memory_agent_id: agent} = Access.device_context()

    request =
      case ask do
        :index -> {:index, owner, agent}
        {:list_by_id, id, removed?} -> {:list_by_id, owner, agent, id, removed?}
      end

    Repo.checklists_call(request, server: repo(opts))
  end

  # --- the sessions as their computers have them now --------------------------

  # What a computer said of a session goes over what the home was last told:
  # `working` is nil while its computer has not said.
  defp seen(session, live) do
    {computer, names} = Map.get(live, session.executor_id, {nil, %{}})
    now = Map.get(names, session.task_id, %{})

    Map.merge(session, %{
      computer: computer,
      title: now[:title] || session.title,
      working: now[:working]
    })
  end

  defp live([], _opts), do: %{}

  defp live(sessions, opts) do
    ids = Enum.group_by(sessions, & &1.executor_id, & &1.task_id)

    case Repo.coding(:watch_bindings, server: repo(opts)) do
      {:ok, rows} ->
        rows |> Enum.filter(&is_map_key(ids, &1.executor_id)) |> ask(ids, opts)

      {:error, reason} ->
        Logger.warning("Code computers could not be read: #{inspect(reason)}")
        %{}
    end
  end

  defp ask(bindings, ids, opts) do
    supervisor = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)

    supervisor
    |> Task.Supervisor.async_stream_nolink(
      Enum.take(bindings, @computers),
      &answer(&1, Enum.uniq(ids[&1.executor_id]), opts),
      max_concurrency: @computers,
      timeout: Keyword.get(opts, :status_ms, @answer_ms),
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, answer} -> answer
      {:exit, _reason} -> []
    end)
    |> Map.new()
  end

  # `:home` takes a computer that is away as well: it still has its name.
  defp answer(binding, ids, opts) do
    with {:ok, s} <- Service.resume(binding, opts, :home),
         {:ok, names} <- Sync.names(s, ids) do
      [{binding.executor_id, {computer(s, opts), names}}]
    else
      {:error, reason} ->
        Logger.info(
          "Code sessions of #{binding.executor_id} are shown as told: #{inspect(reason)}"
        )

        []
    end
  end

  defp computer(%{peer: %{name: name}}, _opts), do: name

  defp computer(_here, opts) do
    case Service.computer_name(opts) do
      {:ok, name} -> name
      {:error, _reason} -> nil
    end
  end

  defp recaps(op, opts), do: Repo.coding({:recaps, op}, server: repo(opts))
  defp repo(opts), do: Keyword.get(opts, :repo, Repo)
end
