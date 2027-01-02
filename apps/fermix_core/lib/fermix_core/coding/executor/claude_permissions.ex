defmodule FermixCore.Coding.Executor.ClaudePermissions do
  @moduledoc """
  The permission modes of Claude Code: those a turn can have, as it says of itself
  (`FermixCore.Coding.Executor.ClaudeHost.probe/3`), and the one another app ran a session
  with, as Claude Code wrote it with that session's newest prompt. Its Bash sandbox is set in
  its own settings, and only shown.
  """
  alias FermixCoding.Claude
  alias FermixCore.Coding.Executor.SessionFile
  alias FermixCore.Coding.Harness

  @words %{
    "manual" => "Manual",
    "acceptEdits" => "Accept edits",
    "plan" => "Plan",
    "auto" => "Auto",
    # What only another app may run a session with.
    "bypassPermissions" => "Bypass permissions",
    "dontAsk" => "Don't ask",
    "custom" => "Custom"
  }

  @doc "The parts of a set, in the order they are shown."
  @spec fields() :: [Harness.permission_field()]
  def fields do
    [
      %{id: "mode", label: "Mode", words: @words, set_by: :choice},
      %{id: "bash_sandbox", label: "Bash sandbox", words: %{}, set_by: :settings}
    ]
  end

  @doc "What the settings say, and the modes, Auto among them where a model here has it."
  @spec choices(Harness.facts()) :: Harness.permission_choices()
  def choices(%{config: config, auto: auto}) do
    modes = if auto, do: ~w(manual acceptEdits auto plan), else: ~w(manual acceptEdits plan)
    sets = [%{} | Enum.map(modes, &%{"mode" => &1})]
    choices = for set <- sets, do: %{sets: set, brings: %{}}
    %{own: Map.take(config, ~w(mode bash_sandbox)), choices: choices}
  end

  @doc "Whether a turn on `model` may run with `set`: Auto is for the models that have it."
  @spec permits?(Harness.facts(), Harness.permissions(), String.t() | nil) :: boolean()
  def permits?(%{config: config} = facts, set, model) when is_map(set) do
    if (set["mode"] || config["mode"]) == "auto",
      do: auto?(facts, model || facts.default_model),
      else: true
  end

  # That ask the owner less than the one Claude Code goes back to by itself.
  @after_plan ~w(acceptEdits auto)

  @doc "The modes of the menu that a plan can be approved into, in a turn on `model`."
  @spec after_plan(Harness.facts(), String.t() | nil) :: [String.t()]
  def after_plan(facts, model) do
    offered = for %{sets: %{"mode" => mode}} <- choices(facts).choices, do: mode
    for mode <- @after_plan, mode in offered, permits?(facts, %{"mode" => mode}, model), do: mode
  end

  defp auto?(facts, model) do
    row = Enum.find(facts.models, &(&1.model == model or &1[:resolved] == model))
    if row, do: Map.get(row, :auto, facts.auto), else: false
  end

  @doc """
  The sets for a turn on `model` with nobody there, the best first. A mode that the owner set is
  left as it is, and where a turn on that model may not run in it there is none. The one Claude
  Code reports does not tell: it reports one where none is set too.
  """
  @spec unattended(Harness.facts(), String.t() | nil) :: [Harness.permissions()]
  def unattended(%{config: %{"set_mode" => mode}} = facts, model) when is_binary(mode),
    do: if(permits?(facts, %{"mode" => mode}, model), do: [%{}], else: [])

  def unattended(facts, model) do
    for mode <- ~w(auto acceptEdits),
        set = %{"mode" => mode},
        permits?(facts, set, model),
        do: set
  end

  @doc "What people call a set: its mode."
  @spec label(Harness.permissions()) :: String.t()
  def label(%{"mode" => mode}), do: Map.get(@words, mode, mode)

  @doc "What another app ran the newest turn of `session` with, by the session's own file."
  @spec ran_with(map(), map()) :: {:ok, Harness.permissions() | nil} | {:error, term()}
  def ran_with(source, %{native_id: id} = session),
    do: SessionFile.back(source, session, &look(&1, id, &2))

  defp look(line, id, met) do
    if :binary.match(line, ~s("permissionMode")) != :nomatch,
      do: line |> Jason.decode() |> newest(id, met),
      else: {:cont, met}
  end

  # A prompt says it, unless the last mode written behind it is another: one the
  # owner changed there since, or that of a process of Fermix's which ended late.
  # Neither row says which, so then it is not known.
  defp newest({:ok, %{"sessionId" => id, "permissionMode" => mode} = row}, id, met) do
    case {row, met} do
      {%{"type" => "permission-mode"}, nil} -> {:cont, {:behind, mode(mode)}}
      {%{"isSidechain" => true}, _met} -> {:cont, met}
      {%{"type" => "user"}, _met} -> {:halt, values(mode(mode), met)}
      _other -> {:cont, met}
    end
  end

  defp newest(_other, _id, met), do: {:cont, met}

  defp mode(mode), do: if(is_binary(mode), do: Claude.mode(mode) || word(mode))

  defp values(nil, _met), do: nil
  defp values(mode, met) when met in [nil, {:behind, mode}], do: %{"mode" => mode}
  defp values(_mode, _another), do: nil

  # Claude Code's own word, and one of ours for what is no word.
  defp word(""), do: nil
  defp word(text) when byte_size(text) <= 48, do: text
  defp word(_long), do: "custom"
end
