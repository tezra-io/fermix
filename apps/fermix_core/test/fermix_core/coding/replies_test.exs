defmodule FermixCore.Coding.RepliesTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Replies

  # Each step of a turn in the order it came: a reply of a native turn, or a
  # message read.
  defp answers(steps), do: steps |> replies() |> Replies.answers()

  defp replies(steps) do
    Enum.reduce(steps, Replies.new(), fn
      {:said, turn, text}, replies -> Replies.said(replies, turn, text)
      {:read, id}, replies -> Replies.read(replies, id)
    end)
  end

  test "the answer to a turn's one message is the turn's last reply" do
    steps = [{:read, "m1"}, {:said, "t1", "Looking."}, {:said, "t1", "It is done."}]
    assert answers(steps) == %{"m1" => ["It is done."]}
  end

  test "a message is answered with the last reply of each native turn since it was read" do
    steps = [
      {:read, "m1"},
      {:said, "t1", "Looking."},
      {:said, "t1", "The hull is done."},
      {:read, "m2"},
      {:said, "t2", "Reading."},
      {:said, "t2", "The mast is not."}
    ]

    assert answers(steps) == %{
             "m1" => ["The hull is done.", "The mast is not."],
             "m2" => ["The mast is not."]
           }
  end

  test "a reply written before a message was read is no answer to it" do
    assert answers([{:said, "t1", "For the owner."}, {:read, "m1"}]) == %{"m1" => []}

    read_midway = [{:said, "t1", "Before."}, {:read, "m1"}, {:said, "t1", "After."}]
    assert answers(read_midway) == %{"m1" => ["After."]}
  end

  # A turn that works toward a goal can go on over hundreds of its program's.
  test "a long turn answers with the first reply since the message and the last few" do
    many = for n <- 1..40, do: {:said, "t#{n}", "Shelf #{n} is done."}
    {before, later} = Enum.split(many, 10)
    steps = [{:read, "m1"}] ++ before ++ [{:read, "m2"}] ++ later
    assert %{"m1" => one, "m2" => two} = answers(steps)
    last = for n <- 34..40, do: "Shelf #{n} is done."
    left_out = "[Replies between the first and the last few were left out.]"
    assert one == ["Shelf 1 is done.", left_out | last]
    assert two == ["Shelf 11 is done.", left_out | last]
  end

  test "a turn keeps the replies that its answers have, and no more" do
    many = for n <- 1..400, do: {:said, "t#{n}", "Shelf #{n} is done."}
    {before, later} = Enum.split(many, 200)
    steps = [{:read, "m1"}] ++ before ++ [{:read, "m2"}] ++ later
    assert length(replies(steps).finals) == 9

    assert %{"m1" => ["Shelf 1 is done." | _], "m2" => ["Shelf 201 is done." | _]} =
             answers(steps)
  end

  test "nothing is said to be left out of an answer that has every reply" do
    steps = [{:read, "m1"} | for(n <- 1..8, do: {:said, "t#{n}", "Shelf #{n} is done."})]
    assert answers(steps) == %{"m1" => for(n <- 1..8, do: "Shelf #{n} is done.")}
    # A native turn that says more than once has one reply in the answer.
    assert answers(steps ++ [{:said, "t8", "All of them."}]) ==
             %{"m1" => for(n <- 1..7, do: "Shelf #{n} is done.") ++ ["All of them."]}
  end

  test "a turn keeps no reply while it has read no message" do
    many = for n <- 1..40, do: {:said, "t#{n}", "Shelf #{n} is done."}
    assert replies(many) == %{Replies.new() | said: 40}
    assert answers(many ++ [{:read, "m1"}, {:said, "t40", "All."}]) == %{"m1" => ["All."]}
  end

  test "a turn that read no message answers none" do
    assert answers([{:said, nil, "Done."}]) == %{}
  end
end
