defmodule FermixCore.Coding.Home.BriefRecall do
  @moduledoc """
  Owner-only, read-only project context for one authenticated app turn.
  Freeze the allowed set once. Revalidation can take access away but can
  never add a project or a provider to this turn.

  A summary enters a turn only through the agent's own `coding_brief`
  lookup. The turn is private from that read on: its other tools are
  refused, its later provider calls are checked here and its answer reaches
  only the requesting app. A request that never reads a summary, whatever
  project it names, keeps every tool.
  """
  require Logger
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Coding.BriefEvidence
  alias FermixCore.Coding.Executor.BriefLink
  alias FermixCore.Coding.Home.Briefs
  alias FermixCore.Coding.Home.Service

  @source {:tool, "coding_brief"}
  @kinds %{"observed" => "Observed", "agent" => "Agent report", "owner" => "Owner"}
  @marker "Private project update. Ask again for current details."
  # One lookup reads at most this many projects, in parallel, within the
  # turn's budget, and shows at most this many task briefs. It names what it
  # left out, so a partial answer never reads as a complete one.
  @projects 4
  @rows 8
  @line 1_200

  @spec marker() :: String.t()
  def marker, do: @marker

  @doc "Freeze the turn's lookup scope. Reads no summary and changes nothing else."
  @spec prepare(map(), map(), keyword()) :: map()
  def prepare(msg, ctx, opts \\ []) when is_map(msg) and is_map(ctx) and is_list(opts) do
    with true <- app?(msg, ctx) and private?(ctx) and Briefs.enabled?(opts),
         [_ | _] = routes <- ctx[:ordered_routes],
         opts = Keyword.put(opts, :repo, ctx.memory_repo),
         {:ok, work} <- Briefs.home(opts, :work),
         [_ | _] = grants <- Enum.filter(work, &permitted?(&1, routes)) do
      share = %{grants: grants, opts: opts, channel: ctx.channel, session: ctx.session_id}

      ctx
      |> Map.put(:brief_scope, share)
      |> Map.put(:private_provider_options, &__MODULE__.provider_options/3)
    else
      {:error, reason} ->
        Logger.warning("Shared project grants could not be read: #{inspect(reason)}")
        ctx

      _ ->
        ctx
    end
  end

  defp app?(
         %{channel: "mobile", app_owner: {:phone, id}, metadata: %{mobile_request_type: "msg"}},
         %{channel: "mobile"}
       ),
       do: is_binary(id) and byte_size(id) > 0

  defp app?(
         %{
           channel: "companion",
           app_owner: :desktop,
           metadata: %{companion_request_type: "msg", caller: :independent}
         },
         %{channel: "companion"}
       ),
       do: true

  defp app?(_, _), do: false

  defp private?(%{agent_name: "main", computer_use_origin: :interactive} = ctx) do
    ctx[:chat_type] in [nil, "private", "dm", "direct"] and AccessGate.owner_private_turn?(ctx)
  end

  defp private?(_), do: false

  defp permitted?({_, %{route_id: id, dirty: false}}, routes) when is_binary(id) do
    Enum.any?(routes, fn
      {%{provider: _, model: _}, _} = r -> Briefs.route_id(r, routes) == id
      _ -> false
    end)
  end

  defp permitted?(_, _), do: false

  @spec exposed?(map()) :: boolean()
  def exposed?(ctx) when is_map(ctx),
    do: MapSet.member?(Map.get(ctx, :outside_sources, MapSet.new()), @source)

  @doc "Check the actual provider for this attempt as well as the frozen recipients."
  @spec provider_options(map(), map(), keyword()) :: {:ok, keyword()} | {:error, :brief_revoked}
  def provider_options(%{brief_scope: _} = ctx, key, opts) when is_map(key) and is_list(opts) do
    if exposed?(ctx) do
      with :ok <- authorize(ctx),
           true <- Enum.any?(ctx.ordered_routes, &(elem(&1, 0) == key)) do
        {:ok,
         opts
         |> Keyword.drop([:stream_callback, :conversation_ref])
         |> Keyword.put(:agent, "code_brief_reply")}
      else
        _ -> {:error, :brief_revoked}
      end
    else
      {:ok, opts}
    end
  end

  def provider_options(ctx, _key, opts) when is_map(ctx) and is_list(opts), do: {:ok, opts}

  @spec finish(map(), map()) :: {:ok, map()} | {:error, :brief_revoked}
  def finish(ctx, %{outside_sources: _} = result) when is_map(ctx) do
    if exposed?(result) do
      with :ok <- authorize(ctx), do: {:ok, Map.put(result, :private_brief, true)}
    else
      {:ok, result}
    end
  end

  @spec authorize(map()) :: :ok | {:error, :brief_revoked}
  def authorize(%{brief_scope: %{grants: grants, opts: opts} = g} = ctx) do
    with true <- private?(ctx) and ctx.channel == g.channel and ctx.session_id == g.session,
         true <- Briefs.enabled?(opts),
         {:ok, current} <- Briefs.home(opts, :work),
         true <- Enum.all?(grants, &(&1 in current and permitted?(&1, ctx.ordered_routes))) do
      :ok
    else
      _ -> {:error, :brief_revoked}
    end
  end

  def authorize(_), do: {:error, :brief_revoked}

  @spec lookup(map(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def lookup(ctx, project) when is_map(ctx) and (is_nil(project) or is_binary(project)) do
    with :ok <- authorize(ctx) do
      result = query(ctx.brief_scope, project)
      with :ok <- authorize(ctx), do: {:ok, result}
    end
  end

  defp query(share, project) do
    {read, unread} = share.grants |> Enum.filter(&named?(&1, project)) |> Enum.split(@projects)
    {rows, unavailable} = fetch(read, share.opts)
    {shown, older} = rows |> Enum.sort_by(&elem(&1, 0), :desc) |> Enum.split(@rows)
    lines = Enum.map(shown, &elem(&1, 1)) ++ gaps(length(older), unavailable, unread)
    Enum.join(lines, "\n")
  end

  defp named?(_, nil), do: true

  defp named?({_, %{label: label}}, project) when is_binary(label),
    do: String.downcase(label) == String.downcase(project)

  defp named?(_, _), do: false

  # The reads share a wall-clock budget. An unavailable computer cannot
  # stall personal chat behind its normal remote request timeout.
  defp fetch([], _), do: {[], []}

  defp fetch(projects, opts) do
    supervisor = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)

    supervisor
    |> Task.Supervisor.async_stream_nolink(projects, &rows(&1, opts),
      max_concurrency: @projects,
      timeout: 1_500,
      on_timeout: :kill_task
    )
    |> Enum.zip(projects)
    |> Enum.reduce({[], []}, fn
      {{:ok, {:ok, rows}}, _}, {all, missing} ->
        {rows ++ all, missing}

      {{:ok, :unavailable}, {_, g}}, {all, missing} ->
        {all, [g | missing]}

      {{:exit, _}, {_, g}}, {all, missing} ->
        Logger.warning("A project brief was unavailable within the owner turn budget")
        {all, [g | missing]}
    end)
  end

  defp gaps(older, unavailable, unread) do
    [
      older > 0 && "#{older} older task updates are not shown.",
      unavailable != [] && "Could not be read now: #{names(unavailable)}.",
      unread != [] &&
        "Not read in this lookup: #{names(Enum.map(unread, &elem(&1, 1)))}. Ask about one by name."
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp names(grants) do
    {safe, other} = grants |> Enum.map(& &1.label) |> Enum.split_with(&BriefEvidence.safe?/1)
    more = if other == [], do: [], else: ["#{length(other)} unnamed"]
    Enum.join(Enum.sort(safe) ++ more, ", ")
  end

  defp rows({binding, g}, opts) do
    with {:ok, s} <- Service.resume(binding, opts),
         :ok <- Briefs.current(s, g),
         {:ok, %{"rows" => rows}} when is_list(rows) and length(rows) <= 4 <-
           BriefLink.call(s, g, "recent"),
         :ok <- Briefs.current(s, g) do
      lines =
        for %{"updated_at" => at, "facts" => facts} = row <- rows,
            is_integer(at),
            is_list(facts),
            {:ok, date} <- [DateTime.from_unix(at)],
            line = render(g.label, date, row),
            is_binary(line),
            do: {at, line}

      {:ok, lines}
    else
      _ ->
        Logger.warning("A selected project's current brief is unavailable")
        :unavailable
    end
  end

  # A brief is shown with its own date. Newer activity it does not cover yet
  # is named, never hidden behind the older brief or in place of it.
  defp render(label, date, row) do
    lines =
      for %{"kind" => k, "text" => text} <- Enum.take(row["facts"], 6),
          is_map_key(@kinds, k),
          BriefEvidence.safe?(text),
          do: "#{@kinds[k]} — #{text}"

    gap = if row["covered"] < row["revision"], do: ["Newer activity is not summarized yet."]

    if lines != [] and BriefEvidence.safe?(label) do
      "#{label} · #{DateTime.to_iso8601(date)} · " <> bounded(List.wrap(gap) ++ lines)
    end
  end

  defp bounded(lines) do
    lines
    |> Enum.reduce_while("", fn line, acc ->
      next = String.trim(acc <> " " <> line)
      if String.length(next) <= @line, do: {:cont, next}, else: {:halt, acc}
    end)
  end
end
