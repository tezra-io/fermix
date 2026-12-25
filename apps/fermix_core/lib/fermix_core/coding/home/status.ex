defmodule FermixCore.Coding.Home.Status do
  @moduledoc """
  What the home knows of its coding projects: the recaps their sessions'
  agents gave, and the lines those settled (`Memory.Repo.CodingRecaps`), read
  by the agent's `coding_brief`. An answer that stops before the end says
  `more`, and what comes after a row is asked for with its `place`; `start` is
  false for an answer that goes on after one.

  The records are the home's own, so they answer while a computer is away.
  Which session is at work or waits for the owner, and what it is called now,
  only its computer knows: each one that is there is asked, all at once and for a moment, and
  one that does not say in time leaves its sessions as they were last told.
  """
  require Logger

  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Memory.Repo

  @owner "main"
  @answer_ms 1_500
  @computers 8
  # The most sessions one question to a computer names (`Executor.Sync`).
  @named 50

  @type who :: %{home: String.t(), owner: String.t()}
  # Where a project or a session stands in its list.
  @type place :: [term()]

  @doc "The owner whose projects this home keeps."
  @spec who(keyword()) :: {:ok, who()} | {:error, term()}
  def who(opts) when is_list(opts) do
    with {:ok, home} <- Repo.coding(:home_id, server: repo(opts)),
         do: {:ok, %{home: home, owner: @owner}}
  end

  @doc """
  Up to `limit` projects after the place `from`, the one worked on last first:
  each with its last used session, how many it keeps, `day`, its other
  sessions used since `at`, up to `each`, and `unshown`, how many more of those
  there are.
  """
  @spec projects(who(), place() | nil, pos_integer(), {integer(), pos_integer()}, keyword()) ::
          {:ok, %{projects: [map()], more: boolean(), start: boolean()}} | {:error, term()}
  def projects(%{home: _, owner: _} = who, from, limit, {at, each}, opts)
      when limit in 1..50 and is_integer(at) and is_list(opts) do
    with {:ok, page} <- recaps({:projects, who, from, limit}, opts),
         ids = Enum.map(page.projects, & &1.project_id),
         {:ok, day} <- recaps({:since, who, ids, at, each + 1}, opts) do
      live = live(day ++ for(%{last: %{} = last} <- page.projects, do: last), opts)
      day = day |> Enum.map(&seen(&1, live)) |> Enum.group_by(& &1.project_id)
      projects = Enum.map(page.projects, &with_day(&1, day, each, live))
      {:ok, Map.merge(page, %{projects: projects, start: is_nil(from)})}
    end
  end

  defp with_day(%{last: nil} = project, _day, _each, _live),
    do: Map.merge(project, %{day: [], unshown: 0})

  # Its last used session is in the day as well, or the day is empty.
  defp with_day(%{last: last} = project, day, each, live) do
    all = Map.get(day, project.project_id, [])
    others = all |> Enum.reject(&(key(&1) == key(last))) |> Enum.take(each)
    used = if all == [], do: 1, else: hd(all).used
    Map.merge(project, %{last: seen(last, live), day: others, unshown: used - 1 - length(others)})
  end

  defp key(session), do: {session.executor_id, session.task_id}

  @doc """
  The project that is `called` so, which is its name, or the start of its ID
  where two share one, and when none is, those of that name however it is
  written in capitals, each with its `place`. And every project's name, the one
  worked on last first.
  """
  @spec named(who(), String.t(), keyword()) ::
          {:ok, %{found: [map()], labels: [String.t()]}} | {:error, term()}
  def named(%{home: _, owner: _} = who, name, opts) when is_binary(name) and is_list(opts) do
    with {:ok, all} <- recaps({:labels, who.owner}, opts) do
      {:ok, %{found: found(all, name), labels: Enum.map(all, & &1.label)}}
    end
  end

  defp found(all, name) do
    case Enum.filter(all, &(&1.called == name)) do
      [] -> Enum.filter(all, &(folded(&1.label) == folded(name)))
      called -> called
    end
  end

  defp folded(name), do: name |> String.trim() |> String.downcase()

  @doc """
  What the projects are called, the one worked on last first, a name two have
  once. One read, since each of the owner's private turns waits for it.
  """
  @spec names(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def names(opts) when is_list(opts) do
    with {:ok, all} <- recaps({:labels, @owner}, opts),
         do: {:ok, all |> Enum.map(& &1.label) |> Enum.uniq()}
  end

  @doc "One project, and up to `limit` of its sessions after `from`, the last used first."
  @spec project(who(), String.t(), place() | nil, pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def project(%{home: _, owner: _} = who, id, from, limit, opts)
      when is_binary(id) and limit in 1..50 and is_list(opts) do
    with {:ok, project} <- Repo.coding({:projects, {:get, who, id}}, server: repo(opts)),
         {:ok, page} <- recaps({:sessions, who, id, from, limit}, opts) do
      live = live(page.sessions, opts)
      sessions = Enum.map(page.sessions, &seen(&1, live))
      facts = Map.take(project, [:project_id, :label, :recaps])
      {:ok, Map.merge(facts, %{sessions: sessions, more: page.more, start: is_nil(from)})}
    end
  end

  @doc "Up to `limit` sessions whose ID begins with `start`, each with its project."
  @spec starting(who(), String.t(), pos_integer(), keyword()) ::
          {:ok, %{sessions: [map()], more: boolean()}} | {:error, term()}
  def starting(%{home: _, owner: _} = who, start, limit, opts)
      when is_binary(start) and limit in 1..50 and is_list(opts) do
    with {:ok, page} <- recaps({:starting, who, start, limit}, opts) do
      live = live(page.sessions, opts)
      {:ok, %{page | sessions: Enum.map(page.sessions, &seen(&1, live))}}
    end
  end

  @doc """
  What one session settled, the newest line first, from before the line `from`:
  `total` counts every line its recaps brought, `gone` the oldest ones, which
  are kept no longer.
  """
  @spec settled(who(), map(), pos_integer() | nil, pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def settled(%{home: _, owner: _} = who, %{executor_id: _, task_id: _} = s, from, limit, opts)
      when limit in 1..200 and is_list(opts) do
    with {:ok, page} <- recaps({:settled, who, s.executor_id, s.task_id, from, limit}, opts),
         do: {:ok, Map.put(page, :start, is_nil(from))}
  end

  # --- the sessions as their computers have them now --------------------------

  # What a computer said of a session goes over what the home was last told:
  # `state` (`Store.Pages.states/0`) is nil while its computer has not said.
  defp seen(session, live) do
    {computer, names} = Map.get(live, session.executor_id, {nil, %{}})
    now = Map.get(names, session.task_id, %{})

    Map.merge(session, %{
      computer: computer,
      title: now[:title] || session.title,
      state: now[:state]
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
         {:ok, names} <- called(s, Enum.chunk_every(ids, @named), %{}) do
      [{binding.executor_id, {computer(s, opts), names}}]
    else
      {:error, reason} ->
        Logger.info(
          "Code sessions of #{binding.executor_id} are shown as told: #{inspect(reason)}"
        )

        []
    end
  end

  defp called(_s, [], names), do: {:ok, names}

  defp called(s, [ids | rest], names) do
    with {:ok, more} <- Sync.names(s, ids), do: called(s, rest, Map.merge(names, more))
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
