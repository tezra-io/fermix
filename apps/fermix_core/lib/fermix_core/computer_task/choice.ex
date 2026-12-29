defmodule FermixCore.ComputerTask.Choice do
  @moduledoc """
  The choices one window-control request offers (M119 section 05, "Worked
  request and plan"): what the reviewed surface policy allows, narrowed to
  what the window lists now, each under an id that means something only
  inside this request.

  **What a choice is.** An id (`1`, `2`, … in the policy's order) mapped
  locally to an exact role, label and ancestor path, the operation the control
  takes and the states it may be set to. It holds no native reference, no
  coordinate and no pixel, so nothing in a plan can name one: only a fresh,
  unique match at the moment of input lets the executor act. Its label is
  always the policy's own text, since a listed control is matched by exact
  equality to it, so no text the application chose reaches a choice.

  **The listing.** `offer/2` reads one reply to `listing_request/0`, the
  plain walk of the bound window (`scope: "window"`, no `query`, no
  `skeleton`, no `root`; compux `PROTOCOL.md` §2.1). The reply does not echo
  a `query`, so the request is built here and nowhere else. It refuses a
  reply that reads another scope or says the walk was cut (`truncated`), or
  carries `skeleton` or `root`. What such a listing holds is every node the
  walk read that sits inside the captured view: the helper drops a node
  placed outside the view without a mark (compux `listing.rs`, `in_view`).
  So a control missing from it may still be in the window, and the offer
  never concludes otherwise: it offers what is listed, and the matcher keeps
  a reviewed control that is not listed (`unoffered/2`) as one it cannot
  act on, never as absent.

  **What is offered:**

  - a reviewed control the listing shows, as `:present`, even when it is
    disabled or listed twice: resolving it before input is what refuses those;
  - a reviewed control inside a section the listing shows closed, as
    `:expected`, with `parent` naming that section's choice. An expected
    choice is what should appear once the section opens, never evidence that
    it exists: the executor resolves it afresh after the section opens.

  Nothing else is offered: a reviewed control not listed, one inside a section
  that reads open, or inside a section whose state the helper could not read
  or that it listed twice. An offer of more than 24 choices is refused whole.
  """

  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.SurfacePolicy

  @max_choices 24

  @enforce_keys [:id, :role, :label, :path, :operation, :states, :parent, :evidence]
  defstruct @enforce_keys

  @type id :: pos_integer()
  @type evidence :: :present | :expected
  @type offer_error :: :incomplete_view | :too_many_choices

  @type t :: %__MODULE__{
          id: id(),
          role: String.t(),
          label: String.t(),
          path: [String.t()],
          operation: Operation.kind(),
          states: [Operation.state()],
          parent: id() | nil,
          evidence: evidence()
        }

  @typedoc """
  What a sentence may say of a control: its label, the nearest ancestor label
  the policy gives it inside the window (`nil` for a control directly in it:
  the window's own text stands for a title no one reads out) and its
  operation. Policy text only,
  each label as it is said: without the colon a label may be printed with
  ("More Info:"), which no one says (the matcher reads it the same way,
  `Matcher.tokens/1`).
  """
  @type subject :: %{label: String.t(), section: String.t() | nil, operation: Operation.kind()}

  @doc "The most choices one request may offer."
  @spec max_choices() :: pos_integer()
  def max_choices, do: @max_choices

  @doc """
  The `elements` request whose reply `offer/2` reads: a plain walk of the
  bound window. The session adds the target and the request's identity.
  """
  @spec listing_request() :: %{String.t() => String.t()}
  def listing_request, do: %{"action" => "elements", "scope" => "window"}

  @doc """
  The choices `policy` offers in the window `listing` shows, numbered from 1
  in the policy's order.
  """
  @spec offer(SurfacePolicy.t(), map()) :: {:ok, [t()]} | {:error, offer_error()}
  def offer(%SurfacePolicy{} = policy, %{"elements" => elements} = listing)
      when is_list(elements) do
    with :ok <- whole_window(listing) do
      policy.controls
      |> Enum.flat_map(&placed(policy, &1, elements))
      |> numbered()
      |> capped()
    end
  end

  @doc """
  The reviewed controls of `policy` that no choice offers, in the policy's
  order: what the matcher may hear named but cannot act on.
  """
  @spec unoffered(SurfacePolicy.t(), [t()]) :: [SurfacePolicy.control()]
  def unoffered(%SurfacePolicy{controls: controls}, choices) when is_list(choices),
    do: Enum.reject(controls, fn control -> Enum.any?(choices, &same_control?(&1, control)) end)

  @doc "Each choice under its id."
  @spec by_id([t()]) :: %{id() => t()}
  def by_id(choices) when is_list(choices), do: Map.new(choices, &{&1.id, &1})

  @doc "What a sentence may say of a choice or a policy control."
  @spec subject(%{
          required(:label) => String.t(),
          required(:path) => [String.t()],
          required(:operation) => Operation.kind(),
          optional(atom()) => term()
        }) :: subject()
  def subject(%{label: label, path: path, operation: operation})
      when is_binary(label) and is_list(path),
      do: %{
        label: said(label),
        section: path |> Enum.drop(1) |> List.last() |> said(),
        operation: operation
      }

  defp said(nil), do: nil
  defp said(label), do: String.replace_suffix(label, ":", "")

  @doc """
  Whether a listed element is this control of `policy`: the same normalised
  role, the same label and the same ancestor path, exactly, but for the
  outermost label, the window's title, which the policy's title rule reads
  (`SurfacePolicy.window_title?/2`). `control` is a choice or a policy
  control.
  """
  @spec describes?(
          SurfacePolicy.t(),
          %{role: String.t(), label: String.t(), path: [String.t()]},
          map()
        ) :: boolean()
  def describes?(%SurfacePolicy{} = policy, %{role: role, label: label, path: path}, element)
      when is_list(path) and is_map(element) do
    element["role"] == role and element["label"] == label and
      in_window?(policy, element["path"], path)
  end

  defp in_window?(policy, [shown | inner], [_window | inner]) when is_binary(shown),
    do: SurfacePolicy.window_title?(policy, shown)

  defp in_window?(_policy, _listed, _reviewed), do: false

  # A plain walk of the window that says it was not cut.
  defp whole_window(%{"scope" => "window"} = listing) do
    if Enum.any?(~w(truncated skeleton root), &Map.has_key?(listing, &1)),
      do: {:error, :incomplete_view},
      else: :ok
  end

  defp whole_window(_listing), do: {:error, :incomplete_view}

  defp placed(policy, control, elements) do
    cond do
      Enum.any?(elements, &describes?(policy, control, &1)) -> [{control, :present}]
      inside_closed_section?(policy, control, elements) -> [{control, :expected}]
      true -> []
    end
  end

  defp inside_closed_section?(_policy, %{parent: nil}, _elements), do: false

  defp inside_closed_section?(policy, %{parent: parent}, elements) do
    section = Enum.find(policy.controls, &(SurfacePolicy.section?(&1) and &1.label == parent))

    case Enum.filter(elements, &describes?(policy, section, &1)) do
      [listed] -> Operation.observed(:disclosure, listed) == :collapsed
      _none_or_several -> false
    end
  end

  defp numbered(placed) do
    numbered = Enum.with_index(placed, 1)

    sections =
      for {{control, _evidence}, id} <- numbered,
          SurfacePolicy.section?(control),
          into: %{},
          do: {control.label, id}

    Enum.map(numbered, fn {{control, evidence}, id} -> choice(control, evidence, id, sections) end)
  end

  defp choice(control, evidence, id, sections) do
    %__MODULE__{
      id: id,
      role: control.role,
      label: control.label,
      path: control.path,
      operation: control.operation,
      states: Operation.states(control.operation),
      # A section the window does not show is offered no choice, and a control
      # seen without it has nothing to wait for.
      parent: if(control.parent, do: Map.get(sections, control.parent)),
      evidence: evidence
    }
  end

  defp capped(choices) when length(choices) > @max_choices, do: {:error, :too_many_choices}
  defp capped(choices), do: {:ok, choices}

  defp same_control?(a, b), do: {a.role, a.label, a.path} == {b.role, b.label, b.path}
end
