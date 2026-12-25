defmodule FermixCore.Coding.Home.Projects do
  @moduledoc """
  The home's project requests: list, create, attach and change a project,
  and record a folder grant's project, asking the executing computer for
  the folder where a request names one. The records are
  `Coding.Store.Projects`, reached through `Memory.Repo`. A project's page is
  `Coding.Home.Status`.
  """
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Coding.Protocol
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

  def call(s, %{"type" => "coding_project_" <> _} = req), do: home(s, {:write, s, req, nil})

  # --- the project's page -----------------------------------------------------

  defp page(project),
    do: Map.update!(project, :sessions, fn sessions -> Enum.map(sessions, &session/1) end)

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
