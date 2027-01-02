defmodule FermixTestSupport.PencilDriver do
  @moduledoc """
  The driver of `FermixTestSupport.PencilHarness`, whose program stays up and is spoken
  with: each side says one word a line, `do` from here and `did` from there. Pencil keeps no
  history that can be read, so no record of it shows anything.
  """

  @behaviour FermixCoding.Driver

  alias FermixCoding.Driver

  @impl true
  def new(spec), do: %{stage: :opening, chosen: Map.take(spec, ["effort", "permissions"])}

  # What it was opened with goes on to the program whole, beside what was chosen for the
  # turn, so a test sees all of it there.
  @impl true
  def control(s, %{"type" => "open"} = open) do
    with_it = open |> Map.delete("type") |> Map.merge(s.chosen)
    {:ok, s, [{:write, %{"do" => "sit", "with" => with_it}}]}
  end

  def control(s, %{"type" => "send", "text" => text}),
    do: {:ok, s, [{:write, %{"do" => "draw", "text" => text}}]}

  def control(s, %{"type" => "steer", "text" => text, "ref" => ref}),
    do: {:ok, s, [{:write, %{"do" => "add", "text" => text, "ref" => ref}}]}

  def control(s, %{"type" => "interrupt"}), do: {:ok, s, [{:write, %{"do" => "stop"}}]}

  @impl true
  # It can say which side of the paper it draws on, which is then what holds.
  def native(%{stage: :opening} = s, %{"did" => "sit", "desk" => id} = sits) do
    bound = %{"native_id" => id, "effective" => Map.take(sits, ["side"])}
    {:ok, %{s | stage: :seated}, [event("bound", bound)]}
  end

  def native(s, %{"did" => "draw", "turn" => id}),
    do: {:ok, s, [event("started", %{"native_turn" => id})]}

  def native(s, %{"did" => "add", "ref" => ref}), do: Driver.accepted(s, "steer", ref)

  def native(s, %{"did" => "list", "tricks" => listed}),
    do: {:ok, s, [Driver.commands_changed(listed)]}

  def native(s, %{"did" => "say", "text" => text}),
    do: {:ok, s, [Driver.item("reply", %{"phase" => "final", "text" => text})]}

  def native(s, %{"did" => "stop"}),
    do: {:ok, s, [event("result", %{"outcome" => "interrupted"})]}

  # One that stays has nothing left to do and takes the next message.
  def native(s, %{"did" => "done", "stays" => true}),
    do: {:ok, s, [event("result", %{"outcome" => "completed", "idle" => true})]}

  def native(s, %{"did" => "done"}), do: {:ok, s, [event("result", %{"outcome" => "completed"})]}

  def native(s, _another),
    do: Driver.refused(:unexpected_turn, "an unknown word while #{s.stage}")

  defp event(type, fields), do: {:event, Map.put(fields, "type", type)}

  @impl true
  def inline_picture_bytes, do: nil

  @impl true
  def oversized(state), do: {:ok, state, []}

  @impl true
  def exited(state), do: {:ok, state, []}

  @impl true
  def items(_record, _audience, _place), do: []

  @impl true
  def step(_record, _dir), do: nil
end
