defmodule FermixCore.ComputerUse.TaskDeadline do
  @moduledoc """
  A window-control task's one deadline (M119 section 05, "Limits for the
  first trial": one monotonic deadline, the remaining time computed before
  every request and passed down to the driver), carried on each request the
  task sends so the session reads it where the time is spent: after the wait
  for the person, on the dispatch path.

  A deadline is an absolute time on the task's own monotonic clock, with that
  clock: `{at_ms, clock}`. `ComputerUse.Primitive` puts it on a request under
  `key/0`; the session takes it off before anything reaches the driver
  (`pop/1`). What is left of it then is the request's budget
  (`PortDriver.budget_key/0`), and a request with less than `least_ms/0` left
  is not sent (`budgeted/2`, `{:refused, :task_deadline}`). The courtesy
  step's own requests are budgeted the same way, and its wait for the person
  is cut so the request it waits for keeps its share (`wait_ms/2`).

  `least_ms/0` is above the helper's reply margin: compux keeps 250 ms of a
  request's `deadline_ms` for its reply to travel (compux `PROTOCOL.md`
  §5.1, "The request's deadline"), so a request given less could only lapse.
  """

  alias FermixCore.ComputerUse.PortDriver

  @key "fermix_deadline"
  @least_ms 500

  @typedoc "An absolute deadline in milliseconds, on the clock beside it."
  @type t :: {integer(), (-> integer())}

  @doc "The request key a task's deadline rides under, never sent to the helper."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The least time left with which a request is still sent (the moduledoc)."
  @spec least_ms() :: pos_integer()
  def least_ms, do: @least_ms

  @doc "`request` carrying `deadline`."
  @spec put(map(), t()) :: map()
  def put(request, {at, clock} = deadline)
      when is_map(request) and is_integer(at) and is_function(clock, 0),
      do: Map.put(request, @key, deadline)

  @doc "The deadline `request` carries (`nil` when none) and the request without it."
  @spec pop(map()) :: {t() | nil, map()}
  def pop(request) when is_map(request), do: Map.pop(request, @key)

  @doc "Milliseconds left before `deadline`, on its own clock (negative once passed)."
  @spec left(t()) :: integer()
  def left({at, clock}) when is_integer(at) and is_function(clock, 0), do: at - clock.()

  @doc """
  `request` with what is left of `deadline` as its budget, read now, or
  `{:error, {:refused, :task_deadline}}` when less than `least_ms/0` is left.
  A request with no deadline is returned as it is.
  """
  @spec budgeted(map(), t() | nil) :: {:ok, map()} | {:error, {:refused, :task_deadline}}
  def budgeted(request, nil) when is_map(request), do: {:ok, request}

  def budgeted(request, deadline) when is_map(request) do
    case left(deadline) do
      left when left < @least_ms -> {:error, {:refused, :task_deadline}}
      left -> {:ok, Map.put(request, PortDriver.budget_key(), left)}
    end
  end

  @doc """
  How long a wait of up to `ms` may last before `deadline`: what is left,
  less `least_ms/0` for the wait's own reply and `least_ms/0` for the request
  it waits for. `{:error, {:refused, :task_deadline}}` when that leaves no
  time to wait at all. No deadline leaves `ms` as it is.
  """
  @spec wait_ms(pos_integer(), t() | nil) ::
          {:ok, pos_integer()} | {:error, {:refused, :task_deadline}}
  def wait_ms(ms, nil) when is_integer(ms) and ms > 0, do: {:ok, ms}

  def wait_ms(ms, deadline) when is_integer(ms) and ms > 0 do
    case left(deadline) - 2 * @least_ms do
      room when room < 1 -> {:error, {:refused, :task_deadline}}
      room -> {:ok, min(ms, room)}
    end
  end
end
