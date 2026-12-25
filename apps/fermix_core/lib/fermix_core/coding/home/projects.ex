defmodule FermixCore.Coding.Home.Projects do
  @moduledoc """
  The home's project requests: list, create, attach and change a project,
  and record a folder grant's project, asking the executing computer for
  the folder where a request names one. The records are
  `Coding.Store.Projects`, reached through `Memory.Repo`. A project's page is
  `Coding.Home.Status`, and an item added there is `Coding.Home.Backlog`'s.
  """
  alias FermixCore.Checklists.Ops
  alias FermixCore.Coding.Home.Backlog
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Coding.Protocol
  alias FermixCore.Kept.Access
  alias FermixCore.Memory.Repo

  @page 20

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"type" => "coding_projects"} = req) do
    home(s, {:list, s, req["cursor"], Map.get(req, "limit", 50)})
  end

  def call(s, %{"type" => "coding_grant"} = req) do
    with {:ok, approved} <- Route.call(s, req),
         {:ok, _} <- home(s, {:discover, s, normalize(approved)}) do
      {:ok, approved}
    end
  end

  def call(s, %{"type" => op} = req)
      when op in ["coding_project_create", "coding_project_attach"] do
    lookup =
      Map.take(req, ~w(coding_v request_id executor_id binding_revision folder_id))
      |> Map.put("type", "coding_destination")

    with {:ok, folder} <- Route.call(s, lookup) do
      home(s, {:write, s, req, normalize(folder)})
    end
  end

  def call(s, %{"type" => "coding_project_status", "project_id" => id} = req) do
    limit = Map.get(req, "limit", @page)

    with {:ok, project} <- Status.project(s, id, req["cursor"], limit, s.opts),
         do: {:ok, page(project)}
  end

  def call(s, %{"type" => "coding_project_item"} = req), do: Backlog.add(s, req)

  # A project can be pointed at any of the owner's lists that is there.
  def call(s, %{"type" => "coding_project_list", "list_id" => list} = req) do
    with :ok <- there(s, list), do: home(s, {:write, s, req, nil})
  end

  def call(s, %{"type" => "coding_project_" <> _} = req), do: home(s, {:write, s, req, nil})

  defp there(_s, nil), do: :ok

  defp there(s, list) do
    %{memory_owner_id: owner, memory_agent_id: agent} = Access.device_context()

    case Repo.checklists_call({:list_by_id, owner, agent, list, false}, server: s.repo) do
      {:ok, %{list: %{removed_at: nil}}} -> :ok
      {:ok, _removed} -> {:error, :unknown_list}
      {:error, {:no_such_list, ^list}} -> {:error, :unknown_list}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- the project's page -----------------------------------------------------

  # The list goes by its ID and counts: an app draws the list itself as it
  # draws any of the owner's lists, and is told as it changes.
  defp page(project) do
    %{project | list: project.list && counted(project.list)}
    |> Map.update!(:sessions, fn sessions -> Enum.map(sessions, &session/1) end)
  end

  defp counted(%{list: list, rows: rows}) do
    {open, done} = Ops.counts(rows)
    %{list_id: list.id, title: list.title, rev: list.rev, open: open, done: done}
  end

  defp session(s) do
    s
    |> Map.take(~w(executor_id computer task_id title agent branch working outdated)a)
    |> Map.merge(%{
      outcome: Protocol.outcome(s.outcome),
      used_at: s.turn_at,
      recap: s.text && %{text: s.text, next_step: s.next_step, at: s.made_at}
    })
  end

  @doc """
  The home's names of its projects, by their IDs: a computer keeps only the
  IDs of the ones its sessions are in.
  """
  @spec labels(map()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def labels(%{repo: _} = s), do: home(s, {:labels, s})

  defp home(s, op), do: Repo.coding({:projects, op}, server: s.repo)

  # The folder fields the home records, read from the computer's answer,
  # which has the wire shape (`Route.call/2`).
  defp normalize(row) do
    for key <- ~w(project_id name worktree_name folder_revision folder_id)a,
        into: %{},
        do: {key, row[Atom.to_string(key)]}
  end
end
