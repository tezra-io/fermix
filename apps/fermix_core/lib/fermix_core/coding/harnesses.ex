defmodule FermixCore.Coding.Harnesses do
  @moduledoc """
  The coding harnesses Fermix knows: one module each, in the order they are
  offered. To add one, write its module (`FermixCore.Coding.Harness`) and add
  its line here. To remove one, delete both.

  Two questions are asked of the list, and they differ in a test only:

    * Which harnesses does this computer offer? `names/1` answers what Fermix
      ships, or the modules in the caller's `:harnesses` option, which goes the
      way the caller's other options go.
    * Which harness is this name? Everything else answers from every known one.
      A check on a stored or received name often has no options to look in, so
      the list is set when the engine is compiled, and the test build knows one
      harness more (`config/test.exs`). No setting reaches it.
  """

  alias FermixCore.Coding.Harness

  @shipped [Harness.Codex, Harness.Claude]
  @known @shipped ++ Application.compile_env(:fermix_core, :test_harnesses, [])

  @doc "The names of the harnesses this computer offers, in their order."
  @spec names(keyword()) :: [String.t()]
  def names(opts \\ []) when is_list(opts),
    do: opts |> Keyword.get(:harnesses, @shipped) |> Enum.map(& &1.name())

  @doc "Every known harness's module, for a rule that holds for them all."
  @spec all() :: [module(), ...]
  def all, do: @known

  @doc "The harness of that name, or `:error` for anything that is not one's name."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch(name) do
    case Enum.find(@known, &(&1.name() == name)) do
      nil -> :error
      harness -> {:ok, harness}
    end
  end

  @doc "The harness of that name. Any other name raises."
  @spec fetch!(term()) :: module()
  def fetch!(name) do
    case fetch(name) do
      {:ok, harness} -> harness
      :error -> raise ArgumentError, "there is no coding harness named #{inspect(name)}"
    end
  end

  @doc "Whether that is a known harness's name."
  @spec member?(term()) :: boolean()
  def member?(name), do: fetch(name) != :error

  @doc """
  Whether the harness of that name can do what `question` asks for: one of the
  behaviour's optional callbacks (`FermixCore.Coding.Harness`), which it answers or
  does not have. Any other name raises, and so does any other question.
  """
  @spec can?(term(), atom()) :: boolean()
  def can?(name, question) when is_atom(question) do
    harness = fetch!(name)
    arity = Keyword.fetch!(Harness.behaviour_info(:optional_callbacks), question)
    {:module, ^harness} = Code.ensure_loaded(harness)
    function_exported?(harness, question, arity)
  end

  @doc """
  What holds for the sessions the harness of that name lists, nil where it lists none
  of its own. Any other name raises.
  """
  @spec source(term()) :: Harness.source() | nil
  def source(name), do: if(can?(name, :source), do: fetch!(name).source())

  @doc """
  What the harness of that name means by `word`, its own word for where a session came
  from (`t:FermixCore.Coding.Harness.source/0`), nil where that says nothing.
  """
  @spec origin(term(), String.t() | nil) :: atom()
  def origin(name, word) do
    case source(name) do
      %{origins: %{^word => meaning}} -> meaning
      _says_nothing -> nil
    end
  end

  @doc """
  Whether a turn that runs in a session from `word` can be followed to its end, by the
  harness of that name (`t:FermixCore.Coding.Harness.source/0`).
  """
  @spec followed?(term(), String.t() | nil) :: boolean()
  def followed?(name, word) do
    case source(name) do
      %{followed: words} -> word in words
      nil -> false
    end
  end

  @doc "What people call the harness of that name. Any other name raises."
  @spec label(term()) :: String.t()
  def label(name), do: fetch!(name).label()
end
