defmodule FermixCore.ComputerTask.SurfacePolicy do
  @moduledoc """
  The reviewed surfaces window control may change (M119 section 06, "The
  proposed extra boundary"): a small, versioned policy naming, per app, the
  controls whose effect is view-only and can be undone, each by its exact
  role, label and ancestor path and the one operation it takes. A control's
  role cannot say that: a checkbox can publish a document. So a control no
  policy lists is never offered, whatever it is called. (A policy is not one
  of compux's "surfaces", its menus and dialogs.)

  **The app** is the name the helper reports for the bound window (`app` in
  compux's `select_target` reply, the window server's owner name), compared
  exactly: feed `for_target/1` the reply itself, not a label made from it.
  That is no signed identity: it is evidence enough for the disposable fixture
  and for nothing else. The paired compux change has landed (protocol 13: the
  `identity` a window's process proves, on `windows` rows and the selection),
  but no policy matches on it yet, so no real app is listed until one does
  (design step 5).

  **The window's title.** The title never picks a policy. It does reach the
  paths: the helper carries the walk root's own label, the window's title, as
  the outermost ancestor of every control within three labels of it (compux
  `tree.rs`), so the fixture's paths start with "Window Control Fixture" and
  match only while the title is that. The fixture's title never changes; a
  real app's does, and step 5 needs a rule for that element before one is
  listed.

  **Sections and their checkboxes.** A control may name a `parent`: the label
  of a section of the same policy (`section?/1`), after whose opening it is
  expected. One level only. The parent relation is the policy's own: it says
  what has to be open for the control to be seen, which an ancestor path need
  not show.

  **The build decides first.** The only policy today is the M119 fixture
  window's (`benchmark/fixtures/window_control/`), and it is compiled into the
  `:dev` and `:test` builds only (`Mix.env/0` at compile time). A build
  compiled for anything else, which every release is, holds no policy at all:
  `admits_any?/0` is false there, so no release offers window control until a
  reviewed app is added (design section 08, "Before a real app is
  qualified"). No setting and no environment variable reach this decision.
  """

  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation

  # The policy's own version: a change to what any policy admits moves it.
  @version 1
  @compiled_env Mix.env()
  @fixture_builds [:dev, :test]
  # What the helper carries (compux `tree.rs`, `ax.rs`): a label of at most 80
  # characters on one line, and at most three ancestor labels, 60 in all.
  @max_label 80
  @max_path 3
  @max_path_chars 60

  @enforce_keys [:id, :app, :controls]
  defstruct [:id, :app, :controls]

  @type control :: %{
          role: String.t(),
          label: String.t(),
          path: [String.t()],
          operation: Operation.kind(),
          parent: String.t() | nil
        }

  @type t :: %__MODULE__{id: String.t(), app: String.t(), controls: [control()]}

  @typedoc "Why a policy could not pass review; a control is named by its position, from 0."
  @type fault ::
          :malformed_policy
          | {:malformed_control, non_neg_integer()}
          | {:beyond_helper_bounds, non_neg_integer()}
          | {:unnameable_label, non_neg_integer()}
          | {:off_sense_label, non_neg_integer()}
          | {:clashing_label, non_neg_integer()}
          | {:duplicate_control, non_neg_integer()}
          | {:unknown_parent, non_neg_integer()}

  @doc "The policy's version."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc """
  Whether this build admits any surface at all: the fourth condition of the
  offer of window control (design section 08).
  """
  @spec admits_any?() :: boolean()
  def admits_any?, do: not Enum.empty?(reviewed())

  @doc """
  The reviewed policy for a bound window, from the `select_target` reply the
  helper answered (string keys, as compux sends them): the policy of exactly
  the app it names, or `:none`.
  """
  @spec for_target(map()) :: {:ok, t()} | :none
  def for_target(%{"app" => app}) when is_binary(app) do
    case Enum.find(reviewed(), &(&1.app == app)) do
      nil -> :none
      policy -> {:ok, policy}
    end
  end

  def for_target(target) when is_map(target), do: :none

  @doc "Every policy this build admits."
  @spec reviewed() :: [t()]
  if @compiled_env in @fixture_builds do
    def reviewed, do: [fixture()]
  else
    def reviewed, do: []
  end

  @doc "Whether a control is a section: top level, and opened or closed."
  @spec section?(control()) :: boolean()
  def section?(%{parent: parent, operation: operation}),
    do: parent == nil and operation == :disclosure

  @doc """
  Whether a policy could have passed review. Each control, in turn:

  - is a control: a role its operation allows and UTF-8 text, a label with
    something besides whitespace (`:malformed_control`);
  - is one the helper could report: label and every ancestor label on one
    line as the helper flattens it, the label at most 80 characters, at most
    three ancestors of 60 characters in all (`:beyond_helper_bounds`);
  - can be named apart from an instruction: a label with a word that is not
    the matcher's own (`Matcher.vocabulary/0`) and no question mark
    (`:unnameable_label`), that does not start by turning something off, so
    "show" can never hide (`:off_sense_label`), and that is neither another
    label in other letters nor a state word before another label
    (`:clashing_label`);
  - is listed once (`:duplicate_control`), and names as parent a section of
    the same policy (`:unknown_parent`).

  The test that holds every reviewed policy runs it, and so does each app's
  review.
  """
  @spec validate(t()) :: :ok | {:error, fault()}
  def validate(%__MODULE__{id: id, app: app, controls: controls})
      when is_binary(id) and id != "" and is_binary(app) and app != "" and
             is_list(controls) and controls != [] do
    # In order: each check runs over every control only once all of them
    # passed the one before, so a later check may rely on an earlier one.
    checks = [
      malformed_control: &malformed?/1,
      beyond_helper_bounds: &beyond_helper?/1,
      unnameable_label: &unnameable?/1,
      off_sense_label: &off_sense?/1,
      clashing_label: &clashing?(&1, controls),
      duplicate_control: &repeated?(&1, controls),
      unknown_parent: &orphaned?(&1, controls)
    ]

    Enum.find_value(checks, :ok, fn {fault, broken?} -> first_fault(controls, fault, broken?) end)
  end

  def validate(%__MODULE__{}), do: {:error, :malformed_policy}

  # Each check is given a control and its position.
  defp first_fault(controls, fault, broken?) do
    case controls |> Enum.with_index() |> Enum.find_index(broken?) do
      nil -> nil
      index -> {:error, {fault, index}}
    end
  end

  defp malformed?(
         {%{role: role, label: label, path: path, operation: operation, parent: parent}, _index}
       )
       when is_binary(label) and is_list(path) and (is_nil(parent) or is_binary(parent)) do
    texts = [label | path] ++ List.wrap(parent)

    not (operation in Operation.kinds() and role in Operation.roles(operation) and
           Enum.all?(texts, &(is_binary(&1) and String.valid?(&1))) and String.trim(label) != "")
  end

  defp malformed?(_control), do: true

  defp beyond_helper?({%{label: label, path: path}, _index}) do
    not (one_line?(label) and length(String.codepoints(label)) <= @max_label and
           length(path) <= @max_path and Enum.all?(path, &one_line?/1) and
           path |> Enum.map(&length(String.codepoints(&1))) |> Enum.sum() <= @max_path_chars)
  end

  # The text the helper would carry for it, unchanged: no whitespace at either
  # end, no run of it and no control character inside (compux `one_line`).
  defp one_line?(text),
    do: text != "" and text |> String.replace(~r/[\s\p{Cc}]+/u, " ") |> String.trim(" ") == text

  defp unnameable?({%{label: label}, _index}) do
    tokens = Matcher.tokens(label)
    words = Enum.filter(tokens, &is_binary/1)

    words == [] or {:mark, "?"} in tokens or Enum.all?(words, &(&1 in Matcher.vocabulary()))
  end

  defp off_sense?({%{label: label}, _index}) do
    case Enum.filter(Matcher.tokens(label), &is_binary/1) do
      [first | _rest] -> first in Operation.off_words()
      [] -> false
    end
  end

  # Another label once read, or a state word before another label: "Grid"
  # beside "grid", or "Show grid" beside "Grid".
  defp clashing?({%{label: label}, _index}, controls) do
    others = for other <- controls, other.label != label, do: Matcher.tokens(other.label)

    case Matcher.tokens(label) do
      [first | rest] = tokens ->
        tokens in others or (first in Operation.state_words() and rest in others)

      [] ->
        false
    end
  end

  defp repeated?({control, index}, controls),
    do: controls |> Enum.take(index) |> Enum.any?(&same_control?(&1, control))

  defp orphaned?({%{parent: nil}, _index}, _controls), do: false

  defp orphaned?({%{parent: parent}, _index}, controls),
    do: Enum.count(controls, &(section?(&1) and &1.label == parent)) != 1

  defp same_control?(a, b), do: {a.role, a.label, a.path} == {b.role, b.label, b.path}

  if @compiled_env in @fixture_builds do
    # The M119 fixture window (benchmark/fixtures/window_control/WindowControlFixture.swift),
    # built by benchmark/bin/build_window_control_fixture.sh under the name below.
    # Its passcode field and its Publish button are deliberately absent: nothing
    # here may ever reach them.
    defp fixture do
      window = "Window Control Fixture"
      view = [window, "View"]
      layout = view ++ ["Layout"]

      %__MODULE__{
        id: "m119_window_control_fixture",
        app: "WindowControlFixture",
        controls: [
          control("disclosure", "Layout", view, :disclosure),
          control("checkbox", "Grid", layout, :toggle, "Layout"),
          control("checkbox", "Guides", layout, :toggle, "Layout"),
          control("checkbox", "Rulers", layout, :toggle, "Layout"),
          control("checkbox", "Sidebar", view, :toggle),
          control("checkbox", "Snapping", view, :toggle),
          control("checkbox", "Previews", [window, "Personal"], :toggle),
          control("checkbox", "Previews", [window, "Shared"], :toggle)
        ]
      }
    end

    defp control(role, label, path, operation, parent \\ nil),
      do: %{role: role, label: label, path: path, operation: operation, parent: parent}
  end
end
