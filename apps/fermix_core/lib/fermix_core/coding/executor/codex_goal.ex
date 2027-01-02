defmodule FermixCore.Coding.Executor.CodexGoal do
  @moduledoc """
  The goal of a Codex thread in which no turn of Fermix's runs, read and changed
  (`c:FermixCore.Coding.Harness.goal_now/3`). Codex keeps it in its own store, so the app-server
  that reads histories (`CodexReader`) can be asked. That one never opens a thread for it, and a
  goal goes on only in a process that has its thread open.
  """
  alias FermixCoding.Codex.Goal
  alias FermixCore.Coding.Executor.CodexReader

  @doc "The goal that Codex has of the thread, nil for none."
  @spec now(map(), Path.t(), keyword()) :: {:ok, Goal.shown() | nil} | {:error, term()}
  def now(%{native_id: thread}, program, opts) when is_binary(thread),
    do: thread |> Goal.read_call() |> asked(program, opts)

  @doc "The same, once Codex paused it or cleared it."
  @spec change(map(), Path.t(), String.t(), keyword()) ::
          {:ok, Goal.shown() | nil} | {:error, term()}
  def change(%{native_id: thread}, program, action, opts) when is_binary(thread),
    do: thread |> Goal.rest(action) |> asked(program, opts)

  defp asked({method, params}, program, opts) do
    case CodexReader.call(program, method, params, opts) do
      {:ok, %{"goal" => goal}} -> {:ok, Goal.shown(goal)}
      {:ok, %{"cleared" => _}} -> {:ok, nil}
      {:ok, _other} -> {:error, :unexpected_answer}
      {:error, reason} -> {:error, reason}
    end
  end
end
