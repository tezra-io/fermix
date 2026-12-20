defmodule FermixCore.ComputerUse.Primitive do
  @moduledoc """
  One computer-use request through a session, the one way both tools send
  one (M119 section 12, "Single dispatch"): `Session.classify/2` (validation,
  the budget, the access posture), the turn stamped on the request
  (`ComputerDriver.with_turn/2`), and `Session.execute/2` (the session's own
  admission again, the human-idle wait, the fence of a scope's session, the
  driver).

  `Tools.ComputerUse` sends each model call through it; the window-control
  executor (`ComputerTask.Executor`) sends each of its reads and writes
  through it, on the scope's own session. Neither invokes the other, and
  there is no second input queue: a session runs one request at a time.

  `:deadline` is the caller's one deadline (`ComputerUse.TaskDeadline`). It
  rides the request to the session, which reads what is left of it after the
  wait for the person, on the dispatch path, and passes that down as the
  driver's budget; nothing else reads it.
  """

  alias FermixCore.ComputerUse.ComputerDriver
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.TaskDeadline

  @type outcome ::
          {:refused, term()}
          | {:executed, map(), {:ok, Session.action_result()} | {:error, term()}}

  @doc """
  Classify `params` on `session`, stamp `context`'s turn, and execute it.
  `{:refused, reason}` when classification refused it (nothing reached the
  helper); `{:executed, request, result}` with the request as sent otherwise.
  """
  @spec run(GenServer.server(), map(), map(), keyword()) :: outcome()
  def run(session, params, context, opts \\ [])
      when is_map(params) and is_map(context) and is_list(opts) do
    case Session.classify(session, params) do
      {:ok, :auto, request} ->
        request =
          request
          |> ComputerDriver.with_turn(context)
          |> put_deadline(Keyword.get(opts, :deadline))

        {:executed, request, Session.execute(session, request)}

      {:error, reason} ->
        {:refused, reason}
    end
  end

  defp put_deadline(request, nil), do: request
  defp put_deadline(request, deadline), do: TaskDeadline.put(request, deadline)
end
