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
      the list is set when the engine is compiled, and the test build knows three
      harnesses more (`config/test.exs`). No setting reaches it.
  """

  alias FermixCore.Coding.Harness

  # The actions of a session's row that only some harnesses can take, each with the callback
  # that takes it. Every other is Fermix's own to do, whatever the harness.
  @some_can %{
    "fork" => :fork,
    "compact" => :compact,
    "restore_files" => :rewind_files,
    "goal" => :goal
  }

  # The one of these of which a program says itself whether it can. Of the others it has no word
  # to say, so its silence is no answer.
  @said ~w(fork)

  # All there were when the first app, the first home and the first linked computer shipped.
  @first ~w(codex claude)

  @shipped [Harness.Codex, Harness.Claude, Harness.Antigravity]
  @known @shipped ++ Application.compile_env(:fermix_core, :test_harnesses, [])

  @doc "The names of the harnesses this computer offers, in their order."
  @spec names(keyword()) :: [String.t()]
  def names(opts \\ []) when is_list(opts),
    do: opts |> Keyword.get(:harnesses, @shipped) |> Enum.map(& &1.name())

  @doc """
  The harnesses that an app, a home or a linked computer knows which says nothing of any
  other. One that knows more says so: an app in its hello (`Home.Service`), a home and a
  computer over their link (`Executor.Link`), whose offer has these two in this order.
  """
  @spec first() :: [String.t(), ...]
  def first, do: @first

  @doc "Every known harness's module, for a rule that holds for them all."
  @spec all() :: [module(), ...]
  def all, do: @known

  @doc "The settings that are a known harness's own (`c:FermixCore.Coding.Harness.settings/0`)."
  @spec settings() :: [{atom(), :folder | :switch}]
  def settings do
    for harness <- @known,
        can?(harness.name(), :settings),
        setting <- harness.settings(),
        do: setting
  end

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

  @doc """
  That name, where it is a known harness's, for a caller that passes it on and asks the
  harness nothing. Any other name raises.
  """
  @spec known!(term()) :: String.t()
  def known!(name), do: fetch!(name).name()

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
  Whether an app may ask for `action`, a word of `allowed_actions` in coding.schema.json, on a
  session of the harness of that name. What offers an action and what takes the request both
  ask here, so none is offered that would be refused.

  `can` is what the harness's program on that computer said it can do, of the actions a program
  has a word for (`reported/1`): one it left out is not offered, though the harness can. nil is
  for a program that says nothing: the harness alone decides, as it does of every action that no
  program has a word for.
  """
  @spec offers?(term(), String.t(), [String.t()] | nil) :: boolean()
  def offers?(name, action, can \\ nil)
      when is_binary(action) and (is_nil(can) or is_list(can)) do
    question = @some_can[action]
    is_nil(question) or (can?(name, question) and not denied?(action, can))
  end

  defp denied?(action, can) when is_list(can) and action in @said, do: action not in can
  defp denied?(_action, _can), do: false

  @doc """
  Which of the actions a program has a word for it says it can do, by its driver's words for
  what it does with its sessions (`can`).
  """
  @spec reported([String.t()]) :: [String.t()]
  def reported(can) when is_list(can), do: Enum.filter(@said, &(&1 in can))

  @doc """
  Whether the harness of that name works on the files of its session's folder
  (`c:FermixCore.Coding.Harness.works_in_folder?/0`). Any other name raises.
  """
  @spec works_in_folder?(term()) :: boolean()
  def works_in_folder?(name), do: fetch!(name).works_in_folder?()

  @doc """
  How a session of the harness of that name calls the tools Fermix gives it
  (`c:FermixCore.Coding.Harness.tools/0`), nil where it has no way to. Any other name raises.
  """
  @spec tools(term()) :: :driver | :address | nil
  def tools(name), do: if(can?(name, :tools), do: fetch!(name).tools())

  @doc """
  What holds for the sessions the harness of that name lists, nil where it lists none
  of its own. Any other name raises.
  """
  @spec source(term()) :: Harness.source() | nil
  def source(name), do: if(can?(name, :source), do: fetch!(name).source())

  @doc """
  What a session's row says of `set`, permissions in the words of the harness of that name:
  the value of the part that is for the row (`c:FermixCore.Coding.Harness.permission_fields/0`),
  nil where it has none. Any other name raises.
  """
  @spec mode(term(), Harness.permissions() | nil) :: String.t() | nil
  def mode(name, set) when is_map(set) or is_nil(set) do
    if can?(name, :permission_fields) do
      [first | _] = fields = fetch!(name).permission_fields()
      set[Enum.find(fields, first, & &1[:row]).id]
    end
  end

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

  @doc """
  How the owner can ask the harness of that name to shorten a session
  (`c:FermixCore.Coding.Harness.compact/0`), nil where they can't. Any other name raises.
  """
  @spec compact(term()) :: %{words: boolean()} | nil
  def compact(name), do: if(can?(name, :compact), do: fetch!(name).compact())

  @doc """
  How a session of the harness of that name can be given more folders than its own
  (`c:FermixCore.Coding.Harness.extra_folders/0`), nil where it can't. Any other name raises.
  """
  @spec extra_folders(term()) :: %{remove: boolean()} | nil
  def extra_folders(name),
    do: if(can?(name, :extra_folders), do: fetch!(name).extra_folders())

  @doc """
  What a session of the harness of that name takes back when its owner goes back to an earlier
  message (`c:FermixCore.Coding.Harness.rewind/0`), nil where it can't. Any other name raises.
  """
  @spec rewind(term()) :: %{files: boolean()} | nil
  def rewind(name), do: if(can?(name, :rewind), do: fetch!(name).rewind())

  @doc """
  How a session of the harness of that name can be given a goal
  (`c:FermixCore.Coding.Harness.goal/0`), nil where it can't. Any other name raises.
  """
  @spec goal(term()) :: %{not_with: Harness.permissions()} | nil
  def goal(name), do: if(can?(name, :goal), do: fetch!(name).goal())

  @doc "What people call the harness of that name. Any other name raises."
  @spec label(term()) :: String.t()
  def label(name), do: fetch!(name).label()

  @doc """
  The harnesses this computer offers (`names/1`), as a sentence has them where any one will
  do: "A or B".
  """
  @spec one_of(keyword()) :: String.t()
  def one_of(opts \\ []) when is_list(opts) do
    {others, [last]} = opts |> names() |> Enum.map(&label/1) |> Enum.split(-1)
    if others == [], do: last, else: "#{Enum.join(others, ", ")} or #{last}"
  end
end
