defmodule FermixTestSupport.CatalogStub do
  @moduledoc """
  A machine ledger that answers each operation with the test's own function,
  so a test can make one lookup fail as the store would. A catalog operation
  reaches the function without its `{:catalog, _}` wrapper.
  """
  use GenServer

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @spec start!((tuple() | atom() -> term())) :: pid()
  def start!(answer) when is_function(answer, 1),
    do: start_supervised!(Supervisor.child_spec({__MODULE__, answer}, id: make_ref()))

  @spec start_link((tuple() | atom() -> term())) :: GenServer.on_start()
  def start_link(answer) when is_function(answer, 1), do: GenServer.start_link(__MODULE__, answer)

  @impl true
  def init(answer), do: {:ok, answer}

  @impl true
  def handle_call({:sql, :operation, [{:catalog, op}]}, _from, answer),
    do: {:reply, answer.(op), answer}

  def handle_call({:sql, :operation, [op]}, _from, answer), do: {:reply, answer.(op), answer}
end
