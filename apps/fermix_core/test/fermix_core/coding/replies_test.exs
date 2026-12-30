defmodule FermixCore.Coding.RepliesTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Replies

  # Each step of a turn in the order it came: a reply of a native turn, or a
  # message read.
  defp answers(steps) do
    steps
    |> Enum.reduce(Replies.new(), fn
      {:said, turn, text}, replies -> Replies.said(replies, turn, text)
      {:read, id}, replies -> Replies.read(replies, id)
    end)
    |> Replies.answers()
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

  test "a turn that read no message answers none" do
    assert answers([{:said, nil, "Done."}]) == %{}
  end
end
