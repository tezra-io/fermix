defmodule FermixCore.Coding.Home.Briefs do
  @moduledoc """
  An owner selects a project and a single summarizer. The grant names the
  exact endpoints and models that may see a brief in a private app turn.
  A changed route needs a new decision, even for the same provider name.
  """

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Home.BriefLink
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.BriefGrants
  alias FermixCore.Harness.Config
  alias FermixCore.Memory
  alias FermixCore.Memory.Repo
  alias FermixCore.Providers.Selection

  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts) when is_list(opts) do
    Keyword.get(opts, :brief_enabled?, fn ->
      Config.code_briefs?() and Memory.Config.enabled?()
    end).()
  end

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"type" => "coding_brief_" <> op, "project_id" => id} = req) do
    with :ok <- consent(s),
         {:ok, g} <- home(s.opts, {:read, s, id}) do
      perform(s, g, op, req)
    end
  end

  defp perform(s, g, "options", _) do
    with {:ok, routes} <- routes(s.opts),
         {:ok, spent} <- spend(s) do
      choices = Enum.map(routes, fn route -> choice(route, routes) end)
      allowed = Enum.any?(choices, &(&1.route_id == g.route_id))

      {:ok,
       %{
         project_id: g.project_id,
         revision: g.revision,
         enabled: allowed,
         consent_required: not is_nil(g.route_id) and not allowed,
         pending: g.dirty,
         routes: choices,
         selected: g.route_id,
         day_limit: BriefGrants.limit(),
         batch_input_tokens: 4000,
         billing:
           "Selected project text goes to this model. Normal provider charges or plan usage apply.",
         spent: spent
       }}
    end
  end

  defp perform(s, g, "select", req) do
    with {:ok, _} <- resolve(s.opts, req["route_id"]) do
      change(s, g, req["expected_rev"], req["route_id"])
    end
  end

  defp perform(s, g, "exclude", req), do: change(s, g, req["expected_rev"], nil)

  defp perform(s, g, "list", req) do
    with :ok <- current(s, g),
         {:ok, %{"rows" => rows}} <-
           BriefLink.call(s, g, "list", %{"cursor" => req["cursor"] || ""}),
         {:ok, spent} <- spend(s),
         :ok <- current(s, g) do
      after_id = if length(rows) == 4, do: List.last(rows)["task_id"]

      {:ok,
       %{
         category: "coding_task",
         rows: rows,
         project_id: g.project_id,
         revision: g.revision,
         next_cursor: after_id,
         spent: spent
       }}
    end
  end

  defp perform(s, g, op, req) when op in ~w(correct forget backfill) do
    params = Map.take(req, ~w(task_id text)) |> Map.put("revision", req["expected_rev"])
    with :ok <- current(s, g), do: BriefLink.call(s, g, op, params)
  end

  defp change(s, g, rev, id) do
    with :ok <- consent(s),
         {:ok, updated} <- home(s.opts, {:change, s, g.project_id, rev, id}),
         :ok <- sync(s, updated) do
      {:ok, %{project_id: updated.project_id, revision: updated.revision, enabled: is_binary(id)}}
    end
  end

  @spec sync(map(), map()) :: :ok | {:error, term()}
  def sync(s, %{dirty: true} = g) do
    op = if g.route_id, do: "select", else: "revoke"

    with :ok <- authorize_change(s, g),
         {:ok, %{"status" => "current"}} <- BriefLink.call(s, g, op),
         {:ok, :synced} <- home(s.opts, {:synced, s, g}),
         do: :ok
  end

  def sync(_, %{dirty: false}), do: :ok

  defp authorize_change(_, %{route_id: nil}), do: :ok
  defp authorize_change(s, g), do: current(s, g)

  @spec current(map(), map()) :: :ok | {:error, term()}
  def current(s, %{revision: gen, route_id: id, project_id: project}) when is_binary(id) do
    with :ok <- consent(s),
         {:ok, %{revision: ^gen, route_id: ^id}} <- home(s.opts, {:read, s, project}) do
      :ok
    else
      {:ok, _} -> {:error, :brief_revoked}
      {:error, reason} -> {:error, reason}
    end
  end

  def current(_, _), do: {:error, :brief_revoked}

  defp consent(s) do
    cond do
      not enabled?(s.opts) -> {:error, :briefs_disabled}
      not s.authorized?.() -> {:error, :not_authorized}
      true -> :ok
    end
  end

  defp spend(s), do: home(s.opts, {:spend, Executor.BriefLink.now(s.opts)})

  @spec resolve(keyword(), String.t()) :: {:ok, tuple()} | {:error, term()}
  def resolve(opts, id) when is_binary(id) and is_list(opts) do
    with {:ok, routes} <- routes(opts) do
      case Enum.find(routes, &(route_id(&1, routes) == id)) do
        nil -> {:error, :route_changed}
        route -> {:ok, route}
      end
    end
  end

  defp routes(opts), do: Keyword.get(opts, :brief_routes, &Selection.ordered_routes/0).()

  defp choice({key, _} = route, routes) do
    Map.merge(label(key), %{
      route_id: route_id(route, routes),
      recipients: Enum.map(routes, fn {k, _} -> label(k) end)
    })
  end

  defp label(key) do
    %{
      provider: Atom.to_string(key.provider),
      model: key.model,
      host: URI.parse(key.base_url).host
    }
  end

  @spec route_id(tuple(), list()) :: String.t()
  def route_id({key, _}, routes) when is_map(key) and is_list(routes) do
    Protocol.digest(%{summary: key, recipients: Enum.map(routes, &elem(&1, 0))})
  end

  @spec home(keyword(), tuple() | atom()) :: {:ok, term()} | {:error, term()}
  def home(opts, op) when is_list(opts),
    do: Repo.coding({:brief, op}, server: Keyword.get(opts, :repo, Repo))
end
