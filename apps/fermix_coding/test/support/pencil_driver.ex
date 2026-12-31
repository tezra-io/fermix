defmodule FermixTestSupport.PencilDriver do
  @moduledoc """
  The driver of `FermixTestSupport.PencilHarness`, whose program stays up and is spoken
  with: each side says one word a line, `do` from here and `did` from there. Pencil keeps no
  history that can be read, so no record of it shows anything.
  """

  @behaviour FermixCoding.Driver

  alias FermixCoding.Driver

  @impl true
  def new(_spec), do: %{stage: :opening}

  # What it was opened with goes on to the program whole, so a test sees all of it there.
  @impl true
  def control(s, %{"type" => "open"} = open),
    do: {:ok, s, [{:write, %{"do" => "sit", "with" => Map.delete(open, "type")}}]}

  def control(s, %{"type" => "send", "text" => text}),
    do: {:ok, s, [{:write, %{"do" => "draw", "text" => text}}]}

  def control(s, %{"type" => "steer", "text" => text, "ref" => ref}),
    do: {:ok, s, [{:write, %{"do" => "add", "text" => text, "ref" => ref}}]}

  def control(s, %{"type" => "interrupt"}), do: {:ok, s, [{:write, %{"do" => "stop"}}]}

  @impl true
  def native(%{stage: :opening} = s, %{"did" => "sit", "desk" => id}),
    do: {:ok, %{s | stage: :seated}, [event("bound", %{"native_id" => id})]}

  def native(s, %{"did" => "draw", "turn" => id}),
    do: {:ok, s, [event("started", %{"native_turn" => id})]}

  def native(s, %{"did" => "add", "ref" => ref}), do: Driver.accepted(s, "steer", ref)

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
