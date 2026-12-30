defmodule FermixCore.Tools.MemoryRecall do
  @moduledoc """
  Recall a previously stored fact from memory.
  If key is omitted, returns all memories for the conversation, or for the job in
  a scheduled run.

  Lexical recall intentionally defaults to `scope: "current"` and
  `source: "memories"` so agent tool calls stay local and fact-focused unless
  they explicitly request owner/global scope or message history. This is
  narrower than `FermixCore.Memory.Search.query/2`, whose raw API defaults are
  broad for internal callers.

  The `scope` argument is a *request*, not an authorization: `caller_scope/2`
  resolves the effective scope from the caller and the model's argument can only
  narrow within it. A scheduled job always reads its own job memory and a guest
  always reads the conversation it is in, whatever `scope` the model names —
  otherwise the isolation would be conditioned on the very input it is meant to
  constrain. Operators and internal callers are unaffected.

  A run a cue woke reads only its task's own notes, framed (`Cues.TaskNotes`,
  M60 §9.10). A task's notes are framed on every other path that returns them
  too (`UntrustedContent.untrusted_source_type?/1`), and the `all` scope leaves
  them out (`Memory.Search`).
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Cues.TaskNotes
  alias FermixCore.Memory.Config
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Search
  alias FermixCore.Memory.Store
  alias FermixCore.Tools.MemorySupport
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  @no_job_memories "No memories stored for this job."

  # The most keys a job's recall that misses names.
  @miss_keys_max 20

  @impl true
  @spec name() :: String.t()
  def name, do: "memory_recall"

  @impl true
  @spec description() :: String.t()
  def description do
    "Recall a previously stored fact from the agent's long-term memory."
  end

  @impl true
  @spec parameters() :: map()
  def parameters do
    %{
      type: "object",
      properties: %{
        key: %{
          type: "string",
          description: "The key of the memory to recall. If omitted, returns all memories."
        },
        search: %{
          type: "string",
          description: "Keyword or phrase search over durable memories and/or history."
        },
        scope: %{
          type: "string",
          enum: ["current", "owner", "all"],
          description:
            "Search scope. current (default): this conversation's notes. owner: the user's " <>
              "profile. all: every memory. Results show each memory's id."
        },
        source: %{
          type: "string",
          enum: ["memories", "history", "all"],
          description:
            "Which durable source to search. Defaults to memories; raw Search.query/2 defaults to all."
        }
      }
    }
  end

  @impl true
  def when_to_use do
    "Before answering anything that may depend on stored user or project facts, check memory rather than assuming. Recall durable facts or run lexical search."
  end

  @impl true
  def examples do
    [%{args: %{"search" => "project preferences"}, note: "search durable memories"}]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "not_found", description: "a specific memory key does not exist"},
      %{tag: "missing_context", description: "conversation context is unavailable"},
      %{tag: "search_failed", description: "lexical search rejected invalid options"}
    ]
  end

  @impl true
  def requires_setup, do: nil

  @impl true
  def category, do: :memory

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context) do
    start = System.monotonic_time(:millisecond)
    result = do_execute(args, context)
    duration = System.monotonic_time(:millisecond) - start
    success = match?({:ok, %{success: true}}, result)

    ToolTelemetry.exec("memory_recall", context, success, duration, input: args, result: result)

    result
  end

  # A cue run reads only its task's own notes, whatever scope it names (M60 §9.10).
  defp do_execute(args, %{trigger: "cue"} = context), do: TaskNotes.recall(args, context)

  defp do_execute(%{"search" => search} = args, context) when is_binary(search) do
    lexical_search(search, args, context)
  end

  # A scheduled run's key names no conversation: by key or all, it reads the
  # job's own memory, as its search does.
  defp do_execute(args, %{conversation_key: {:scheduled_job, _job_id, _run_id}} = context) do
    case job_selector(context) do
      {:ok, selector} -> recall_job(Map.get(args, "key"), selector, context)
      {:error, sentence} -> {:ok, Tool.error(sentence)}
    end
  end

  defp do_execute(%{"key" => key}, context) when is_binary(key) do
    case Map.fetch(context, :conversation_key) do
      {:ok, conv_key} ->
        server = Map.get(context, :memory_store, Store)

        case Store.recall(conv_key, key, server: server) do
          {:ok, value} -> {:ok, Tool.success(value)}
          {:error, :not_found} -> {:ok, Tool.error("No memory found for key: #{key}")}
        end

      :error ->
        {:ok, Tool.error("Missing conversation context")}
    end
  end

  defp do_execute(_args, context) do
    case Map.fetch(context, :conversation_key) do
      {:ok, conv_key} -> recall_all(conv_key, context)
      :error -> {:ok, Tool.error("Missing conversation context")}
    end
  end

  defp recall_all(conv_key, context) do
    server = Map.get(context, :memory_store, Store)
    memories = Store.recall_all(conv_key, server: server)

    if map_size(memories) == 0 do
      {:ok, Tool.success("No memories stored for this conversation.")}
    else
      output = Enum.map_join(memories, "\n", fn {k, v} -> "#{k}: #{v}" end)
      {:ok, Tool.success(output)}
    end
  end

  defp recall_job(key, selector, context) when is_binary(key) do
    case Repo.get_memory(Map.put(selector, :key, key), server: memory_repo(context)) do
      {:ok, memory} -> {:ok, Tool.success(render_memory_value(memory))}
      {:error, :not_found} -> job_miss("No memory found for key: #{key}.", selector, context)
      {:error, reason} -> {:ok, Tool.error(MemorySupport.refusal(reason))}
    end
  end

  defp recall_job(_no_key, selector, context) do
    case Repo.get_memories(selector, server: memory_repo(context)) do
      {:ok, []} -> {:ok, Tool.success(@no_job_memories)}
      {:ok, memories} -> {:ok, Tool.success(Enum.map_join(memories, "\n", &job_line/1))}
      {:error, reason} -> {:ok, Tool.error(MemorySupport.refusal(reason))}
    end
  end

  defp job_line(memory), do: "#{memory.key}: #{render_memory_value(memory)}"

  defp memory_repo(context), do: Map.get(context, :memory_repo, Repo)

  defp lexical_search(search, args, context) do
    case caller_scope(args, context) do
      :job -> scheduled_job_memory_search(search, args, context)
      scope -> general_lexical_search(search, Map.put(args, "scope", scope), context)
    end
  end

  # The data scope of a read is a property of the CALLER, never of the model's
  # arguments. A scheduled job is pinned to its own job memory and a guest to the
  # conversation it is actually in, no matter what `scope` the model names.
  #
  # Matching `:guest` explicitly — rather than "anything that is not
  # `:operator`" — is load-bearing: subagent workers have `:source_trust`
  # stripped (`subagents.ex`), and internal callers may carry no trust at all.
  # Those keep the model-chosen scope, exactly as before.
  defp caller_scope(_args, %{conversation_key: {:scheduled_job, _job_id, _run_id}}), do: :job
  defp caller_scope(_args, %{source_trust: :guest}), do: "current"
  defp caller_scope(args, _context), do: Map.get(args, "scope", "current")

  defp general_lexical_search(search, args, context) do
    opts =
      [
        repo: Map.get(context, :memory_repo, Repo),
        source: Map.get(args, "source", "memories"),
        scope: Map.get(args, "scope", "current"),
        limit: 10,
        agent_id: Map.get(context, :memory_agent_id, Config.agent_id()),
        owner_id: Map.get(context, :memory_owner_id, Config.owner_id())
      ]
      |> maybe_put_conversation_key(context)

    case run_search(search, opts) do
      {:ok, []} ->
        {:ok, Tool.success("No lexical matches found for: #{search}")}

      {:ok, results} ->
        {:ok, Tool.success(Enum.map_join(results, "\n", &format_search_result/1))}

      {:error, message} ->
        {:ok, Tool.error(message)}
    end
  end

  defp scheduled_job_memory_search(search, args, context) do
    with :ok <- job_source(Map.get(args, "source", "memories")),
         {:ok, selector} <- job_selector(context) do
      search_scheduled_job_memories(search, selector, context)
    else
      {:error, sentence} -> {:ok, Tool.error(sentence)}
    end
  end

  defp job_source(source) when source in ["history", "all"] do
    {:error,
     "Scheduled jobs cannot access conversation history; use source=memories scoped to job:self."}
  end

  defp job_source(_source), do: :ok

  # The live rows a scheduled run may read: its own job's.
  defp job_selector(context) do
    if "job:self" in Map.get(context, :memory_read_scopes, []) do
      with {:ok, scope} <- MemorySupport.job_scope(context),
           do: {:ok, Map.put(scope, :archived?, false)}
    else
      {:error, "Scheduled job memory scope is not configured."}
    end
  end

  defp search_scheduled_job_memories(search, selector, context) do
    case Repo.search_memories(search,
           server: memory_repo(context),
           selector: selector,
           limit: 10
         ) do
      {:ok, []} ->
        job_miss("No lexical matches found for: #{search}.", selector, context)

      {:ok, results} ->
        results = Enum.map(results, &Map.put(&1, :source, :memories))
        {:ok, Tool.success(Enum.map_join(results, "\n", &format_search_result/1))}

      {:error, reason} ->
        {:ok, Tool.error("memory search failed: #{inspect(reason)}")}
    end
  end

  # A run does not know the key an earlier run saved under, so its key or search
  # is a guess. The miss names what the job holds, so it is not read as "nothing
  # saved"; and it is an answer, not a failed call, since a first run always misses.
  defp job_miss(sentence, selector, context) do
    case Repo.get_memories(selector, server: memory_repo(context)) do
      {:ok, []} -> {:ok, Tool.success(@no_job_memories)}
      {:ok, memories} -> {:ok, Tool.success(sentence <> " " <> held(memories))}
      {:error, reason} -> {:ok, Tool.error(MemorySupport.refusal(reason))}
    end
  end

  defp held(memories) do
    {named, rest} = memories |> Enum.map(& &1.key) |> Enum.split(@miss_keys_max)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    "This job's memory holds: #{Enum.join(named, ", ")}#{more}. Recall one by its key, or " <>
      "all with no search and no key."
  end

  defp run_search(search, opts) do
    {:ok, Search.query(search, opts)}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
    error in RuntimeError -> {:error, Exception.message(error)}
  end

  defp maybe_put_conversation_key(opts, context) do
    case Map.fetch(context, :conversation_key) do
      {:ok, conversation_key} -> Keyword.put(opts, :conversation_key, conversation_key)
      :error -> opts
    end
  end

  defp format_search_result(%{source: :memories} = result) do
    "[memories rank=#{format_rank(result.rank)}] id=#{result.id} scope=#{result.scope_type} " <>
      "key=#{result.key} category=#{result.category} #{source_metadata(result)} " <>
      "value=#{render_memory_value(result)}"
  end

  defp format_search_result(%{source: :messages} = result) do
    "[history rank=#{format_rank(result.rank)}] channel=#{result.channel} " <>
      "thread=#{result.thread_scope} role=#{result.role} kind=#{result.kind} " <>
      "content=#{result.content}"
  end

  defp format_rank(rank) when is_float(rank) do
    :erlang.float_to_binary(rank, decimals: 4)
  end

  # A recalled memory whose provenance marks it as attacker-controllable content
  # (a coding-harness run summary derives from untrusted repo/issue/web text,
  # §10.3) renders its VALUE inside the untrusted-content frame instead of raw
  # interpolation. Ordinary owner/agent facts are untouched (byte-identical).
  defp render_memory_value(%{source_type: source_type} = result) do
    if UntrustedContent.untrusted_source_type?(source_type) do
      UntrustedContent.frame(memory_source_label(result), result.value)
    else
      result.value
    end
  end

  defp render_memory_value(result), do: result.value

  defp memory_source_label(%{source_name: name}) when is_binary(name) and name != "", do: name

  defp memory_source_label(%{source_type: source_type}) when is_binary(source_type),
    do: source_type

  defp memory_source_label(_result), do: "untrusted"

  defp source_metadata(result) do
    [
      {"source_id", result.source_id || "main"},
      {"source_type", result.source_type || "main_agent"},
      {"source_name", result.source_name || "Main Agent"},
      {"source_description", result.source_description},
      {"session_id", result.session_id},
      {"run_id", result.run_id}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{format_metadata_value(value)}" end)
  end

  defp format_metadata_value(value) when is_binary(value) do
    if String.contains?(value, " ") do
      inspect(value)
    else
      value
    end
  end

  defp format_metadata_value(value), do: inspect(value)
end
