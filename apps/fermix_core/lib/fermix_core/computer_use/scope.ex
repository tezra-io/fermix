defmodule FermixCore.ComputerUse.Scope do
  @moduledoc """
  What makes a `ComputerUse.Session` a window-control scope's own (M119
  section 06, "One fence for the lifetime of the request"): the scope it was
  started for, the process that owns it, the turn now named on it and that
  turn's budgets.

  **The fence.** The owner names the current revision's turn (`name/2`)
  before it dispatches anything. The session admits only a request that names
  that turn (`admit/2`), and a request it admitted is checked again on its
  serialized dispatch path, after any human-idle wait: its generation must
  still be the fence's (`current?/2`). Naming another turn, a pause and the
  session's end each move the generation on (`revoke/1`), so a request
  admitted before one of them and dispatched after it is refused, even though
  it was classified and admitted. The generation lives in an `:atomics` the
  session's worker can read while the session itself is busy.

  **One plan per revision.** The task that ran under a turn closes it when it
  ends (`close/2`), whatever its outcome, so no later request under that turn
  is admitted: not a second plan, and not a retry after an unknown dispatch.
  Naming the same turn again leaves it closed; only the next revision's turn
  admits work again.

  **The budgets are the task's.** At most 16 requests, reads included, and 4
  of them mutations, for each turn named (`max_requests/0`, `max_mutations/0`): naming a new turn starts both
  again, naming the same one changes nothing, so a turn cannot refresh its own
  budget. The bind's two requests (`windows`, `select_target`,
  `SessionManager.ensure_scope/3`) are the opening turn's and count against
  it. The session's per-conversation action budget does not apply here.
  """

  alias Compux.Protocol
  alias FermixCore.ComputerUse.ComputerDriver

  @max_requests 16
  @max_mutations 4

  @enforce_keys [:key, :owner, :monitor, :fence]
  defstruct [:key, :owner, :monitor, :fence, turn: nil, closed: false, requests: 0, mutations: 0]

  @type t :: %__MODULE__{
          key: term(),
          owner: pid(),
          monitor: reference(),
          fence: :atomics.atomics_ref(),
          turn: String.t() | nil,
          closed: boolean(),
          requests: non_neg_integer(),
          mutations: non_neg_integer()
        }

  @typedoc "Why the session refused a request at its door."
  @type refusal :: {:refused, :stale_turn | :task_budget}

  @doc "The most requests one turn may send, reads included."
  @spec max_requests() :: pos_integer()
  def max_requests, do: @max_requests

  @doc "The most mutations one turn may send."
  @spec max_mutations() :: pos_integer()
  def max_mutations, do: @max_mutations

  @doc """
  A scope keyed `key`, owned by `owner`, whose monitor is `monitor` (the
  session takes it, so the side effect is visible where it happens). No turn
  is named yet, so nothing is admitted until one is.
  """
  @spec new(term(), pid(), reference()) :: t()
  def new(key, owner, monitor) when is_pid(owner) and is_reference(monitor) do
    %__MODULE__{key: key, owner: owner, monitor: monitor, fence: :atomics.new(1, signed: false)}
  end

  @doc """
  The scope with `turn` named: the same scope when it already is (closed, if
  it was), otherwise the fence moved on and both budgets started again.
  """
  @spec name(t(), String.t()) :: t()
  def name(%__MODULE__{turn: turn} = scope, turn) when is_binary(turn), do: scope

  def name(%__MODULE__{} = scope, turn) when is_binary(turn) and turn != "" do
    revoke(scope)
    %{scope | turn: turn, closed: false, requests: 0, mutations: 0}
  end

  @doc """
  The scope with `turn` closed, when it is the turn named: the fence moves on
  and nothing more under it is admitted. A close for any other turn, such as
  a task's that ended after the next revision was named, changes nothing.
  """
  @spec close(t(), String.t()) :: t()
  def close(%__MODULE__{turn: turn} = scope, turn) when is_binary(turn) do
    revoke(scope)
    %{scope | closed: true}
  end

  def close(%__MODULE__{} = scope, turn) when is_binary(turn), do: scope

  @doc "Move the fence on, so nothing admitted before now is dispatched after it."
  @spec revoke(t()) :: t()
  def revoke(%__MODULE__{fence: fence} = scope) do
    :ok = :atomics.add(fence, 1, 1)
    scope
  end

  @doc "The fence's generation now."
  @spec generation(t()) :: non_neg_integer()
  def generation(%__MODULE__{fence: fence}), do: :atomics.get(fence, 1)

  @doc "Whether a request admitted at `generation` may still be dispatched."
  @spec current?(t(), non_neg_integer()) :: boolean()
  def current?(%__MODULE__{} = scope, generation) when is_integer(generation),
    do: generation(scope) == generation

  @doc """
  Whether `request` may be admitted: it names the turn named on the scope,
  which is not closed, and that turn has a request left, and a mutation left
  when it is one.
  """
  @spec admit(t(), map()) :: :ok | {:error, refusal()}
  def admit(%__MODULE__{} = scope, request) when is_map(request) do
    cond do
      scope.closed or is_nil(scope.turn) or ComputerDriver.turn_id(request) != scope.turn ->
        {:error, {:refused, :stale_turn}}

      scope.requests >= @max_requests ->
        {:error, {:refused, :task_budget}}

      mutation?(request) and scope.mutations >= @max_mutations ->
        {:error, {:refused, :task_budget}}

      true ->
        :ok
    end
  end

  @doc "The scope with `request` counted against its turn's budgets."
  @spec count(t(), map()) :: t()
  def count(%__MODULE__{} = scope, request) when is_map(request) do
    mutations = if mutation?(request), do: scope.mutations + 1, else: scope.mutations
    %{scope | requests: scope.requests + 1, mutations: mutations}
  end

  defp mutation?(%{"action" => action}) when is_binary(action),
    do: not Protocol.read_only?(action)
end
