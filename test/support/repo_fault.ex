defmodule FermixTestSupport.RepoFault do
  @moduledoc """
  A stand-in for a `Memory.Repo` server: a process a caller is given as its
  `repo` (or `server:`), which passes every call on to the real Repo, except
  that the next call an armed matcher accepts gets the armed reply instead,
  once, and the test is told it was used (`{:repo_fault, :used, request}`).
  So a test can give one Repo read of the code under test an error the real
  store would only give under load. Start it with `start_supervised!`.
  """

  use GenServer

  @doc "Starts the stand-in under `name`, in front of the Repo `repo`."
  @spec start_link({atom(), GenServer.server()}) :: GenServer.on_start()
  def start_link({name, repo}) when is_atom(name),
    do: GenServer.start_link(__MODULE__, repo, name: name)

  @doc """
  Arms the stand-in: the next call `matches?` accepts is answered `reply`,
  and `notify` is told when it was.
  """
  @spec arm(GenServer.server(), (term() -> boolean()), term(), pid()) :: :ok
  def arm(server, matches?, reply, notify) when is_function(matches?, 1) and is_pid(notify),
    do: GenServer.call(server, {__MODULE__, :arm, matches?, reply, notify})

  @impl true
  def init(repo), do: {:ok, %{repo: repo, armed: []}}

  @impl true
  def handle_call({__MODULE__, :arm, matches?, reply, notify}, _from, state),
    do: {:reply, :ok, %{state | armed: state.armed ++ [{matches?, reply, notify}]}}

  def handle_call(request, _from, state) do
    case Enum.split_with(state.armed, fn {matches?, _reply, _notify} -> matches?.(request) end) do
      {[{_matches?, reply, notify} | others], rest} ->
        send(notify, {:repo_fault, :used, request})
        {:reply, reply, %{state | armed: others ++ rest}}

      {[], _rest} ->
        {:reply, GenServer.call(state.repo, request, :infinity), state}
    end
  end
end
