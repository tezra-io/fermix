defmodule FermixCore.Coding.BriefRecall do
  @moduledoc """
  Owner-only, read-only project context for one authenticated app turn.
  Freeze the allowed set once. Revalidation can take access away but can
  never add a project or a provider to this turn.
  """
  require Logger
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Coding.BriefEvidence
  alias FermixCore.Coding.BriefLink
  alias FermixCore.Coding.Briefs
  alias FermixCore.Coding.Service

  @source {:tool, "coding_brief"}
  @kinds %{"observed" => "Observed", "agent" => "Agent report", "owner" => "Owner"}
  @marker "Private project update. Ask again for current details."

  @spec marker() :: String.t()
  def marker, do: @marker

  @spec prepare(map(), map(), keyword()) :: {String.t() | nil, map()}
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
      |> inject(UntrustedContent.owner_text(msg))
    else
      _ -> {nil, ctx}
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
      result = query(ctx, project, :lookup)
      with :ok <- authorize(ctx), do: {:ok, result}
    end
  end

  defp inject(ctx, text) when is_binary(text) and text != "" do
    case query(ctx, text, :note) do
      "" ->
        {nil, ctx}

      content ->
        framed = UntrustedContent.frame("coding_brief", String.slice(content, 0, 1024))
        {framed, Map.update!(ctx, :outside_sources, &MapSet.put(&1, @source))}
    end
  end

  defp inject(ctx, _), do: {nil, ctx}

  defp query(%{brief_scope: share}, filter, mode) do
    named = Enum.filter(share.grants, fn {_, g} -> matches?(g, filter, mode) end)

    {projects, mode} =
      if mode == :note and named == [] and pending_question?(filter),
        do: {share.grants, :decisions},
        else: {named, mode}

    limit = if mode == :lookup, do: 8, else: 2

    projects
    |> Enum.take(4)
    |> fetch_rows(share.opts, mode)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.take(limit)
    |> Enum.map_join("\n", &elem(&1, 1))
  end

  # The four reads share a wall-clock budget. An unavailable computer
  # cannot stall personal chat behind its normal remote request timeout.
  defp fetch_rows([], _, _), do: []

  defp fetch_rows(projects, opts, mode) do
    supervisor = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)

    supervisor
    |> Task.Supervisor.async_stream_nolink(projects, &rows(&1, opts, mode),
      max_concurrency: 4,
      timeout: 1_500,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, rows} ->
        rows

      {:exit, _} ->
        Logger.warning("A project brief was unavailable within the owner turn budget")
        []
    end)
  end

  defp pending_question?(text) do
    Regex.match?(
      ~r/\b(coding|projects?|builds?|code (tasks?|sessions?|reviews?)|in code)\b/iu,
      text
    ) and
      Regex.match?(
        ~r/\b(pending|waiting|outstanding|unresolved|need to (decide|choose))\b/iu,
        text
      )
  end

  defp pending?(facts) do
    Enum.any?(facts, fn
      %{"text" => text} when is_binary(text) ->
        Regex.match?(
          ~r/\b(requested a decision|need to (choose|decide)|awaiting|waiting for|pending)\b/iu,
          text
        )

      _ ->
        false
    end)
  end

  defp matches?(_, nil, :lookup), do: true

  defp matches?(g, text, mode) do
    name = String.downcase(g.label)
    query = String.downcase(text)

    cond do
      mode == :lookup ->
        name == query

      String.contains?(query, g.project_id) ->
        true

      String.length(name) < 3 ->
        false

      String.trim(query) != name and not project_question?(query) ->
        false

      true ->
        Regex.match?(~r/(?:^|[^\p{L}\p{N}])#{Regex.escape(name)}(?:$|[^\p{L}\p{N}])/u, query)
    end
  end

  defp project_question?(text) do
    Regex.match?(
      ~r/\b(projects?|coding|code (tasks?|sessions?|reviews?|updates?)|builds?|commits?|pull requests?|what (?:did (?:we|i) decide|changed)|where did .{1,128} land)\b/u,
      text
    )
  end

  defp rows({binding, g}, opts, mode) do
    with {:ok, s} <- Service.resume(binding, opts),
         :ok <- Briefs.current(s, g),
         {:ok, %{"rows" => rows}} when is_list(rows) and length(rows) <= 4 <-
           BriefLink.call(s, g, "recent"),
         :ok <- Briefs.current(s, g) do
      for %{"updated_at" => at, "facts" => facts} <- rows,
          is_integer(at),
          is_list(facts),
          mode != :decisions or pending?(facts),
          {:ok, date} <- [DateTime.from_unix(at)],
          line = render(g.label, date, facts),
          is_binary(line),
          do: {at, line}
    else
      _ ->
        Logger.warning("A selected project's current brief is unavailable")
        []
    end
  end

  defp render(label, date, facts) do
    lines =
      for %{"kind" => k, "text" => text} <- Enum.take(facts, 6),
          is_map_key(@kinds, k),
          BriefEvidence.safe?(text),
          do: "#{@kinds[k]} — #{text}"

    if lines != [] and BriefEvidence.safe?(label) do
      "#{label} · #{DateTime.to_iso8601(date)} · " <> String.slice(Enum.join(lines, " "), 0, 420)
    end
  end
end
