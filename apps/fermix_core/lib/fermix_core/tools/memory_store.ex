defmodule FermixCore.Tools.MemoryStore do
  @moduledoc """
  Save something to memory.

  With a `category` the fact becomes long-term memory (`Memory.LongTerm`): a
  row USER.md or MEMORY.md renders into every conversation. With an `id` it
  corrects a row already there. With neither it is a note kept for the current
  conversation (`Memory.Store`), or, in a scheduled run, for the job's later
  runs. The result says which of those happened and whether it is durable —
  never "stored" for a write that did not land.

  In a run a cue woke it writes only the task's own notes (`Cues.TaskNotes`,
  M60 §9.10): no category, at most 50 notes, and only while the watcher's task
  notes are on.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Cues.TaskNotes
  alias FermixCore.Memory.Admission
  alias FermixCore.Memory.LongTerm
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Store
  alias FermixCore.Tools.MemorySupport
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  @note_category "fact"

  # The keys Fermix writes in a job's memory itself: the last run's summary
  # (`Jobs.Runner`) and a coding run's write-back (`Harness.MemoryWriteback`).
  # A note under one would be replaced at the end of the run.
  @job_record_keys ~w(latest harness_latest)

  @impl true
  @spec name() :: String.t()
  def name, do: "memory_store"

  @impl true
  @spec description() :: String.t()
  def description do
    "Save to memory. With a category: long-term, present in every future conversation. " <>
      "Without: a note for this conversation only. With an id: correct an existing memory. " <>
      "Never a secret, a credential or a precise address."
  end

  @impl true
  @spec parameters() :: map()
  def parameters do
    %{
      type: "object",
      required: ["value"],
      properties: %{
        key: %{
          type: "string",
          description:
            "Short stable name, e.g. 'report_format'; saving a key again replaces its value. " <>
              "Required unless id is given."
        },
        value: %{
          type: "string",
          description: "One short self-contained sentence."
        },
        category: %{
          type: "string",
          enum: Admission.categories(),
          description:
            "Makes it long-term. About the user: identity, preference, interest, goal. " <>
              "About their work: context (a durable fact), directive (a standing rule they set)."
        },
        id: %{
          type: "integer",
          description: "Id of an existing memory (from memory_recall) whose value this replaces."
        }
      }
    }
  end

  @impl true
  def when_to_use do
    "Save what the user asks you to remember or correct; give a category for anything " <>
      "meant to outlast this conversation."
  end

  @impl true
  def examples do
    [
      %{
        args: %{
          "key" => "timezone",
          "value" => "Works in America/New_York",
          "category" => "identity"
        },
        note: "remember a fact about the user in every conversation"
      },
      %{
        args: %{"id" => 12, "value" => "Works in Europe/Lisbon"},
        note: "correct an existing memory by its id"
      },
      %{
        args: %{"key" => "draft_title", "value" => "Q3 plan"},
        note: "keep a note for this conversation only"
      }
    ]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "missing_parameters", description: "value is absent, or key with no id"},
      %{tag: "missing_context", description: "conversation context is unavailable"},
      %{tag: "not_found", description: "no memory has the given id"},
      %{tag: "value_too_long", description: "a long-term value is over the one-sentence limit"},
      %{tag: "store_failed", description: "memory backend rejected the write"}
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
    result = args |> given() |> do_execute(context)
    duration = System.monotonic_time(:millisecond) - start
    success = match?({:ok, %{success: true}}, result)

    ToolTelemetry.exec("memory_store", context, success, duration, input: args, result: result)

    result
  end

  # A model that fills every schema property sends the optional ones as null;
  # an absent argument and a null one are the same request.
  defp given(args), do: Map.reject(args, fn {_name, value} -> is_nil(value) end)

  # A cue run keeps only its task's notes, whatever the call asks for (M60 S7).
  defp do_execute(args, %{trigger: "cue"} = context), do: TaskNotes.store(args, context)

  defp do_execute(%{"value" => value, "id" => id}, context) when is_binary(value) do
    case MemorySupport.parse_id(id) do
      {:ok, id} -> replace(id, value, context)
      :error -> {:ok, Tool.error("id must be a positive integer")}
    end
  end

  defp do_execute(%{"value" => value, "key" => key, "category" => category}, context)
       when is_binary(value) and is_binary(key) and is_binary(category) do
    category
    |> LongTerm.save(key, value, MemorySupport.long_term_context(context))
    |> report(&saved/1)
  end

  defp do_execute(%{"value" => value, "key" => key}, context)
       when is_binary(value) and is_binary(key) do
    case Map.fetch(context, :conversation_key) do
      {:ok, conv_key} -> note(conv_key, key, value, context)
      :error -> {:ok, Tool.error("Missing conversation context")}
    end
  end

  defp do_execute(_args, _context) do
    {:ok, Tool.error("Missing required parameters: value, and key unless id is given")}
  end

  defp replace(id, value, context) do
    id
    |> LongTerm.replace(value, MemorySupport.long_term_context(context))
    |> report(&replaced/1)
  end

  # A scheduled run has no conversation of its own; the note is its job's.
  defp note({:scheduled_job, _job_id, _run_id}, key, value, context) do
    with :ok <- free_job_key(key),
         {:ok, scope} <- MemorySupport.job_scope(context) do
      job_note(scope, key, value, context)
    else
      {:error, sentence} -> {:ok, Tool.error(sentence)}
    end
  end

  defp note(conv_key, key, value, context) do
    server = Map.get(context, :memory_store, Store)

    case Store.store(conv_key, key, value, server: server) do
      {:ok, :durable} ->
        {:ok,
         Tool.success(
           "Saved as a note for this conversation only: #{key}. It is not long-term " <>
             "memory; give a category to keep something across conversations."
         )}

      {:ok, :session_only} ->
        {:ok,
         Tool.success(
           "Durable memory is turned off, so this note is kept only until Fermix " <>
             "restarts: #{key}."
         )}

      {:error, reason} ->
        {:ok, Tool.error(MemorySupport.refusal(reason))}
    end
  end

  defp free_job_key(key) when key in @job_record_keys do
    {:error, "The key #{key} holds Fermix's own record for this job; pick another key."}
  end

  defp free_job_key(_key), do: :ok

  defp job_note(scope, key, value, context) do
    attrs =
      Map.merge(scope, %{
        category: @note_category,
        key: key,
        value: value,
        source_id: scope.scope_id,
        source_type: "scheduled_job",
        source_name: Map.get(context, :memory_source_name),
        session_id: Map.get(context, :session_id),
        run_id: Map.get(context, :run_id)
      })

    case Repo.upsert_memory(attrs, server: Map.get(context, :memory_repo, Repo)) do
      {:ok, _memory} ->
        {:ok,
         Tool.success(
           "Saved as a note for this job only: #{key}. Its later runs can recall it. It is " <>
             "not long-term memory; give a category to keep something for every conversation."
         )}

      {:error, reason} ->
        {:ok, Tool.error(MemorySupport.refusal(reason))}
    end
  end

  defp report({:ok, receipt}, describe), do: {:ok, Tool.success(describe.(receipt))}
  defp report({:error, reason}, _describe), do: {:ok, Tool.error(MemorySupport.refusal(reason))}

  defp saved(%{memory: memory} = receipt) do
    "Saved to long-term memory: id=#{memory.id} #{memory.category} #{memory.key}." <>
      MemorySupport.published_note(receipt)
  end

  defp replaced(%{memory: memory} = receipt) do
    "Updated memory id=#{memory.id} (#{memory.category}): #{memory.value}" <>
      MemorySupport.published_note(receipt)
  end
end
