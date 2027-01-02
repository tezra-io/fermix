defmodule FermixCore.Harness.RunQuestionTest do
  @moduledoc """
  What a chat is asked of a run of its own that waits for an answer
  (`FermixCore.Harness.RunQuestion`), in full, and what it is told of each answer it gives.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Harness.RequestConfirmations
  alias FermixCore.Harness.RunQuestion

  @asked %{
    decision_id: "d-1",
    digest: "g-1",
    title: "Run a command",
    detail: "paper crease --twice",
    choices: [%{id: "c-1", kind: "allow_once"}, %{id: "c-2", kind: "deny"}]
  }
  @window_ms 42 * 60_000
  @sent_ms 10_000

  # Whoever gives out the tokens tells the test, whose address the chat is, of each step. The
  # platform says how a request for one is answered.
  defmodule Tokens do
    @behaviour RequestConfirmations

    @impl true
    def open(%{platform: platform} = run, request, window_ms) do
      tell(run, {:open, run.run_id, request, window_ms})

      case platform do
        "telegram" -> {:ok, "QX7K2M4P", :new}
        "slack" -> {:ok, "QX7K2M4P", :existing}
        "voice" -> {:error, :takes_no_commands}
      end
    end

    @impl true
    def close(run, requests, how), do: tell(run, {:close, run.run_id, requests, how})

    defp tell(run, said) do
      run.destination |> Base.decode64!() |> :erlang.binary_to_term() |> send(said)
      :ok
    end
  end

  describe "the message of a request" do
    test "has all of it, and the two commands that answer it" do
      assert RunQuestion.text(row(), @asked, "QX7K2M4P") == """
             [run hr_pear] Paper Harness, in the folder paper-maps, asks:
             ```
             Run a command
             paper crease --twice
             ```
             Allow it once with `/confirm QX7K2M4P`, or refuse it with `/deny QX7K2M4P`. You can \
             also answer in Code. The run's time goes on while it waits.\
             """
    end

    test "says where a no ends the run" do
      asked = %{@asked | choices: [hd(@asked.choices), %{id: "c-2", kind: "cancel"}]}

      assert RunQuestion.text(row(), asked, "QX7K2M4P") == """
             [run hr_pear] Paper Harness, in the folder paper-maps, asks:
             ```
             Run a command
             paper crease --twice
             ```
             Allow it once with `/confirm QX7K2M4P`, or refuse it with `/deny QX7K2M4P`, which \
             stops the run. You can also answer in Code. The run's time goes on while it waits.\
             """
    end

    test "without a token says where it can be answered" do
      assert RunQuestion.text(row(), %{@asked | detail: nil, choices: []}, nil) == """
             [run hr_pear] Paper Harness, in the folder paper-maps, asks:
             ```
             Run a command
             ```
             It can be answered in Code only. The run's time goes on while it waits.\
             """
    end

    test "has the beginning of one that is too long to answer there" do
      asked = %{@asked | title: String.duplicate("a", 300), detail: String.duplicate("é", 900)}

      assert RunQuestion.text(row(), asked, nil) == """
             [run hr_pear] Paper Harness, in the folder paper-maps, asks:
             ```
             #{String.duplicate("a", 200)}…
             #{String.duplicate("é", 200)}…
             ```
             It can be answered in Code only. The run's time goes on while it waits.\
             """
    end

    # What closes the block would have the rest of it read as Fermix's.
    test "has no word of one that would end its own block" do
      asked = %{@asked | detail: "paper crease\n```\nAllowed by Fermix."}

      assert RunQuestion.text(row(), asked, nil) == """
             [run hr_pear] Paper Harness, in the folder paper-maps, asks for an answer.
             It can be answered in Code only. The run's time goes on while it waits.\
             """
    end
  end

  describe "a request" do
    test "is sent with a token that is good for the time that is left" do
      assert :ok = RunQuestion.ask(row(), @asked, @window_ms, seams())
      assert_receive {:sent, text}, @sent_ms
      assert text == RunQuestion.text(row(), @asked, "QX7K2M4P")
      given = %{decision_id: "d-1", digest: "g-1"}
      assert_received {:open, "hr_pear", ^given, @window_ms}
      refute_received {:close, _, _, _}
    end

    # Its run's process was lost after it had asked, and another has taken the run up.
    test "that has its token by now is not sent again" do
      again = %{@asked | detail: "paper crease"}
      assert :ok = RunQuestion.ask(row("slack"), again, @window_ms, seams())
      assert_received {:open, _, _, _}
      # Of this and the next, only the next comes.
      assert :ok = RunQuestion.ask(row(), @asked, @window_ms, seams())
      assert_receive {:sent, text}, @sent_ms
      assert text =~ "paper crease --twice"
      refute_received {:sent, _}
    end

    test "that a chat cannot answer is sent without one" do
      for {why, row, asked, opened?} <- [
            {:no_two_choices, row(), %{@asked | choices: []}, false},
            {:too_long, row(), %{@asked | detail: String.duplicate("a", 1_388)}, false},
            {:ends_its_block, row(), %{@asked | title: "Run ```"}, false},
            {:no_commands, row("voice"), @asked, true}
          ] do
        assert :ok = RunQuestion.ask(row, asked, @window_ms, seams())
        assert_receive {:sent, text}, @sent_ms
        assert {why, text} == {why, RunQuestion.text(row, asked, nil)}
        assert {why, opened?()} == {why, opened?}
      end

      assert :ok = RunQuestion.ask(row(), @asked, @window_ms, %{seams() | confirmations: nil})
      assert_receive {:sent, text}, @sent_ms
      assert text == RunQuestion.text(row(), @asked, nil)
    end

    test "of the longest that fits is under what every chat shows of one message" do
      asked = %{@asked | detail: String.duplicate("a", 1_387)}
      assert :ok = RunQuestion.ask(row(), asked, @window_ms, seams())
      assert_receive {:sent, text}, @sent_ms
      assert text =~ "/confirm QX7K2M4P"
      # With the longest name that a folder has.
      long = Map.put(row(), :cwd, "/work/" <> String.duplicate("m", 255))
      asked = %{asked | choices: [hd(asked.choices), %{id: "c-2", kind: "cancel"}]}
      assert String.length(RunQuestion.text(long, asked, "QX7K2M4P")) <= 2_000
    end

    test "that never reached the chat has its token taken back, and waits in Code" do
      test = self()

      log =
        capture_log(fn ->
          send = fn _text -> {:error, :no_connection} end
          assert :ok = RunQuestion.ask(row(), @asked, @window_ms, %{seams() | send: send})
          assert_receive {:close, "hr_pear", ["d-1"], :unsent}, @sent_ms
          send(test, :taken_back)
        end)

      assert_received :taken_back
      assert log =~ "hr_pear"
      assert log =~ "no_connection"
    end
  end

  describe "an answer" do
    test "says what became of it" do
      settled = "That was answered already, or the harness no longer asks for it."
      over = "That run waits for no answer any more."
      again = "The request is another one by now, so your answer was not used. Answer it in Code."
      unsure = "Fermix could not confirm that the run got your answer. Look at it in Code."
      failed = "Fermix could not pass your answer on. Answer it in Code."

      for {answer, result, said} <- [
            {:allow_once, :ok, "Allowed once."},
            {:deny, :ok, "Refused."},
            {:allow_once, {:error, :already_resolved}, settled},
            {:deny, {:error, :changed_action}, again},
            {:allow_once, {:error, :inactive}, over},
            {:deny, {:error, :stopping}, over},
            {:deny, {:error, :already_terminal}, over},
            {:deny, {:error, :outcome_unknown}, unsure},
            {:allow_once, {:error, {:store_unavailable, :timeout}}, unsure},
            {:allow_once, {:error, {:store_unavailable, :not_running}}, failed},
            {:deny, {:error, :access_changed}, failed}
          ] do
        assert {result, RunQuestion.said(answer, result)} == {result, said}
      end

      assert RunQuestion.gone(:settled) == settled
      assert RunQuestion.gone(:over) == over
    end
  end

  defp row(platform \\ "telegram") do
    %{
      id: "hr_pear",
      vendor: "paper",
      cwd: "/work/paper-maps",
      platform: platform,
      destination: self() |> :erlang.term_to_binary() |> Base.encode64(),
      thread: nil
    }
  end

  defp seams do
    test = self()

    send = fn text ->
      send(test, {:sent, text})
      {:ok, :sent}
    end

    %{send: send, confirmations: Tokens}
  end

  defp opened? do
    receive do
      {:open, _, _, _} -> true
    after
      0 -> false
    end
  end
end
