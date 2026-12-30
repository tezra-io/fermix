defmodule FermixTestSupport.TerminalSource do
  @moduledoc """
  A stand-in for the module that knows the CLI which asks at the terminal door, for
  a test of the door itself. It tells the test what it was asked, and says what the
  test had it say: nothing of a decision, when it had it say nothing else. With
  `:when_told` it waits for the test's `{:say, says}` first.
  """
  @behaviour FermixCore.Coding.Executor.TerminalDoorRouter

  @type says :: {:reply, map(), (:sent | :unsent -> :ok)} | :drop

  @doc "The door's `:source`: `says` is what `ask/2` returns."
  @spec new(says() | :when_told | nil) :: {module(), keyword()}
  def new(says \\ nil), do: {__MODULE__, test: self(), says: says}

  @impl true
  def ask(request, opts) do
    send(opts[:test], {:asked, self(), request})

    case opts[:says] do
      nil -> {:reply, %{}, fn _how -> :ok end}
      :when_told -> receive do: ({:say, says} -> says)
      says -> says
    end
  end

  @impl true
  def refused(reason, opts) do
    send(opts[:test], {:refused, reason})
    :ok
  end
end
