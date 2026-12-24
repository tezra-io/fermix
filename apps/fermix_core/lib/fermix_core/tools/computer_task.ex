defmodule FermixCore.Tools.ComputerTask do
  @moduledoc """
  `computer_task` (M119 section 12, "Core"): one spoken window-control
  request, carried out on its call's scope by `ComputerTask.Executor`, and
  the short sentence its outcome is spoken as (`ComputerTask.Outcome`).

  **Operator-only and never advertised.** Its capability (`capability/0`) is
  `:gui_control`, hidden from every agent and the owner's alone, and no
  capability registry holds it: `BuiltinSeeder.builtin_tool_modules/0` lists
  it for classification coverage only, as it does a phone call's in-call
  controls. The voice call that opened the scope builds its capability and
  runs it through `Capability.execute/3`, and offers it only while
  `offered?/2` holds: Computer Use on and not looking only, in a build that
  admits a reviewed surface. The scope's handle rides the context as `:computer_task_scope`,
  never a model argument.

  **The result** is the sentence, a success only once verified, and the
  outcome's codes beside it (`:computer_task`, its `status` and `reason`,
  which the call reads for a window that went away, and the `planner` that
  read the command: `:matcher` or the planner model's entry ID, `nil` when
  the request ended before anything read it).

  **One exec event per invocation**, marked engine-dispatched, with the
  executor's counts and durations, the outcome's codes and the planner
  (`ct_planner` when anything read the command, and `ct_planner_ms` when a
  model was asked), and no content: no instruction, label, candidate, id
  from the window or image.
  Its requests to the helper are counted there, never as model calls. A
  provider is called on its path only when the planner model chosen in
  Computer Use settings reads a command the matcher refused
  (`ComputerTask.Planning`): at most one call, its own provider event under
  the delegation's `session_id`. `:computer_task_planner` in the context
  hands the planner's seams in for a test (`Executor.run/3`'s `:planner`).
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Capabilities.Capability
  alias FermixCore.ComputerTask.Executor
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse.Config
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  @name "computer_task"

  @impl true
  @spec name() :: String.t()
  def name, do: @name

  @impl true
  @spec description() :: String.t()
  def description do
    "Change named checkboxes and sections in the one window chosen for this call, as the " <>
      "owner asked in their own words: turn a checkbox on or off, open or close a section. " <>
      "Fermix reads the window, makes the changes and checks them itself, and answers with " <>
      "one short sentence to say aloud."
  end

  @impl true
  @spec parameters() :: map()
  def parameters do
    %{
      type: "object",
      required: ["instruction"],
      properties: %{
        instruction: %{
          type: "string",
          description: "The owner's whole request, as they said it."
        }
      }
    }
  end

  @impl true
  @spec when_to_use() :: String.t()
  def when_to_use,
    do:
      "When the owner asks, during a call, to change a checkbox or a section in the chosen window."

  @impl true
  @spec failure_modes() :: [map()]
  def failure_modes do
    [
      %{
        tag: "not_allowed",
        description:
          "Computer Use is off or look only, not this computer, not the owner's attended " <>
            "turn, or the input seat or permission is missing"
      },
      %{tag: "needs_owner", description: "the request is ambiguous; the sentence asks"},
      %{tag: "blocked", description: "the request or the control is outside what it may change"},
      %{tag: "partial", description: "some changes were made and checked, then it stopped"},
      %{tag: "stopped", description: "a Stop, a new request or the scope's end"},
      %{tag: "failed", description: "the window could not be read or a change not confirmed"}
    ]
  end

  @impl true
  @spec requires_setup() :: nil
  def requires_setup, do: nil

  @impl true
  @spec category() :: atom()
  def category, do: :computer

  @doc "The capability the call builds and runs; no registry holds it."
  @spec capability() :: Capability.t()
  def capability, do: Builtin.from_tool_module(__MODULE__)

  @doc """
  Whether a call may offer it: Computer Use on and not looking only (its
  `access` is not `:strict`, which refuses every change), in a build whose
  surface policy admits any window (`SurfacePolicy.admits_any?/0`; `policy`
  is a test's probe).
  """
  @spec offered?(Config.t(), module()) :: boolean()
  def offered?(%Config{} = config, policy \\ SurfacePolicy) when is_atom(policy),
    do: unoffered(config, policy) == nil

  @doc """
  Why a call may not offer it, or `nil` when it may: `:computer_use_off` when
  Computer Use is off or looks only, `:no_surface` when the build's surface
  policy admits no window. The one resolver behind `offered?/2`.
  """
  @spec unoffered(Config.t(), module()) :: nil | :computer_use_off | :no_surface
  def unoffered(%Config{} = config, policy \\ SurfacePolicy) when is_atom(policy) do
    cond do
      not config.enabled? or config.access == :strict -> :computer_use_off
      not policy.admits_any?() -> :no_surface
      true -> nil
    end
  end

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context) do
    started = System.monotonic_time(:millisecond)
    ran = recorded(args, context, started)
    duration = System.monotonic_time(:millisecond) - started
    verified? = ran.outcome.status == :verified

    ToolTelemetry.exec(@name, context, verified?, duration, metadata: metadata(ran))

    sentence = Outcome.render(ran.outcome, ran.plan, ran.choices)
    result = if verified?, do: Tool.success(sentence), else: Tool.error(sentence)
    {:ok, Map.put(result, :computer_task, codes(ran))}
  end

  # What the call reads of the outcome beside its sentence (M119 S2b): the
  # status and the reason, codes only, so a window gone can end control, and
  # who read the command (S6b).
  defp codes(%{outcome: outcome, planner: planner}),
    do: %{status: outcome.status, reason: outcome.reason, planner: planner}

  # A crash under the task still records the call's one exec event, with no
  # outcome to count, and then raises on as it was.
  defp recorded(args, context, started) do
    run(args, context)
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      duration = System.monotonic_time(:millisecond) - started
      crashed = %{dispatched_by: "engine", error_code: "crashed"}
      ToolTelemetry.exec(@name, context, false, duration, metadata: crashed)
      :erlang.raise(kind, reason, stacktrace)
  end

  defp run(%{"instruction" => instruction}, context) when is_binary(instruction) do
    config = Map.get(context, :computer_use_config) || Config.current()
    planner = Map.get(context, :computer_task_planner, [])
    Executor.run(instruction, context, config: config, planner: planner)
  end

  # Not text: nothing to read, so nothing is read from the window either.
  defp run(_args, _context) do
    %{
      outcome: Outcome.refused(:unsupported, :invalid_text),
      plan: nil,
      choices: [],
      stats: %{
        reads: 0,
        writes: 0,
        refusals: 0,
        verifications: 0,
        stops: 0,
        read_ms: 0,
        write_ms: 0
      },
      cu_session: nil,
      planner: nil,
      planner_ms: nil,
      helper_code: nil
    }
  end

  # Counts, durations and codes only (`docs/TELEMETRY_CONTRACT.md`).
  defp metadata(%{outcome: outcome, plan: plan, stats: stats} = ran) do
    %{
      dispatched_by: "engine",
      ct_status: outcome.status,
      ct_reason: outcome.reason,
      ct_goals: if(plan, do: length(plan.goals), else: 0),
      ct_done: length(outcome.goals),
      ct_reads: stats.reads,
      ct_writes: stats.writes,
      ct_refusals: stats.refusals,
      ct_verifications: stats.verifications,
      ct_stops: stats.stops,
      ct_read_ms: stats.read_ms,
      ct_write_ms: stats.write_ms,
      ct_any_input: outcome.any_input,
      ct_last_dispatch: outcome.last_dispatch
    }
    |> put_planner(ran.planner)
    |> put_planner_ms(ran.planner_ms)
    |> put_session(ran.cu_session)
    |> put_helper_code(outcome.reason, ran.helper_code)
  end

  # Who read the instruction; nobody, for a request that ended first.
  defp put_planner(metadata, nil), do: metadata
  defp put_planner(metadata, :matcher), do: Map.put(metadata, :ct_planner, "matcher")

  defp put_planner(metadata, entry) when is_binary(entry),
    do: Map.put(metadata, :ct_planner, entry)

  defp put_planner_ms(metadata, nil), do: metadata
  defp put_planner_ms(metadata, ms) when is_integer(ms), do: Map.put(metadata, :ct_planner_ms, ms)

  defp put_session(metadata, nil), do: metadata
  defp put_session(metadata, id) when is_binary(id), do: Map.put(metadata, :cu_session, id)

  # The helper's code behind the vague bucket, a fixed protocol word; on any
  # other reason the reason itself says why.
  defp put_helper_code(metadata, :helper_failed, code) when is_binary(code),
    do: Map.put(metadata, :ct_helper_code, code)

  defp put_helper_code(metadata, _reason, nil), do: metadata
end
