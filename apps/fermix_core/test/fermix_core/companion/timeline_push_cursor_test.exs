defmodule FermixCore.Companion.TimelinePushCursorTest do
  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4: each phone profile's push cursor, the
  # newest row whose push task finished, and the one read the start-up check
  # makes: the newest row a push could be for, when it is above the cursor and
  # the read frontier and younger than a day (a push's life). Which row a push
  # could be for is read from the row, as the paths that push it decide: one
  # Fermix wrote that answers nobody, or the last bubble of a phone request's
  # completed reply; never a user's row, a reply that only repeats how a card
  # ended, a call's row, or a Mac turn's reply.
  use ExUnit.Case, async: true

  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo

  @now ~U[2026-12-11 12:00:00Z]
  @day_s 86_400

  setup do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-push-cursor-#{unique}.db")
    repo = :"push_cursor_repo_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{repo: repo}
  end

  describe "the push cursor" do
    test "moves only forwards, and never past the newest row", %{repo: repo} do
      assert {:ok, 0} = Timeline.push_cursor("main", opts(repo))
      assert {:ok, 0} = Timeline.advance_push_cursor("main", 5, opts(repo))

      append(repo, 3)
      assert {:ok, 2} = Timeline.advance_push_cursor("main", 2, opts(repo))
      assert {:ok, 2} = Timeline.advance_push_cursor("main", 1, opts(repo))
      assert {:ok, 3} = Timeline.advance_push_cursor("main", 99, opts(repo))
      assert {:ok, 3} = Timeline.push_cursor("main", opts(repo))
      assert {:ok, 0} = Timeline.push_cursor("work", opts(repo))
    end

    test "refuses a number that is no row's", %{repo: repo} do
      for bad <- [0, -1, 1.5, "3"] do
        assert {:error, {:invalid_server_seq, ^bad}} =
                 Timeline.advance_push_cursor("main", bad, opts(repo))
      end
    end
  end

  describe "the profiles the start-up check looks at" do
    test "every profile with a timeline, each once, up to the limit asked", %{repo: repo} do
      assert {:ok, []} = Timeline.profiles(10, opts(repo))

      append(repo, 2)
      assert {:ok, _row} = Timeline.append("work", %{role: "assistant", content: "w"}, opts(repo))
      assert {:ok, ["main", "work"]} = Timeline.profiles(10, opts(repo))
      assert {:ok, ["main"]} = Timeline.profiles(1, opts(repo))
      assert {:ok, []} = Timeline.profiles(10, opts(repo, owner_id: "owner-b"))
    end
  end

  describe "the row the start-up check resumes" do
    test "the newest row above the cursor and the read frontier, younger than a day", %{
      repo: repo
    } do
      assert {:ok, nil} = Timeline.push_resume_row("main", opts(repo))

      append(repo, 2)
      # Two unread rows cut by one stop: only the newer is resumed (N5).
      assert {:ok, 2} = Timeline.push_resume_row("main", opts(repo))

      assert {:ok, 2} = Timeline.advance_push_cursor("main", 2, opts(repo))
      assert {:ok, nil} = Timeline.push_resume_row("main", opts(repo))

      append(repo, 1)
      assert {:ok, 3} = Timeline.push_resume_row("main", opts(repo))
      assert {:ok, 3} = Timeline.advance_read_frontier("main", 3, opts(repo))
      assert {:ok, nil} = Timeline.push_resume_row("main", opts(repo))
    end

    test "a row a day old or older is not resumed", %{repo: repo} do
      append(repo, 1, created_at: DateTime.add(@now, -@day_s, :second))
      assert {:ok, nil} = Timeline.push_resume_row("main", opts(repo))

      append(repo, 1, created_at: DateTime.add(@now, -@day_s + 1, :second))
      assert {:ok, 2} = Timeline.push_resume_row("main", opts(repo))
    end

    # N5: only the newest row is looked at. A newer row written with an older
    # time (a delivery that carries its own) does not hand the push to the
    # row below it.
    test "only the newest row is looked at, even when an older one is younger", %{repo: repo} do
      append(repo, 1)
      append(repo, 1, created_at: DateTime.add(@now, -2 * @day_s, :second))
      assert {:ok, nil} = Timeline.push_resume_row("main", opts(repo))
    end

    test "rows no push is for are passed over for the newest one that is", %{repo: repo} do
      append(repo, 1)

      write_user_row(repo, "phone-asked")
      write(repo, %{metadata: %{"echoes_approval" => "apr-1"}})
      write(repo, %{metadata: %{"call" => call("shared")}})
      write(repo, %{metadata: %{"call" => call("task_running")}})
      write(repo, %{metadata: %{"call" => call("ended")}})
      write(repo, %{in_reply_to: "phone-asked"})

      assert {:ok, 1} = Timeline.push_resume_row("main", opts(repo))
    end

    # A task that outlived its call ends in a row of its own, which
    # `Voice.Detached` pushes; the rows of a call in progress are not pushed.
    test "a task's done row after its call is resumed, as the live path pushes it", %{
      repo: repo
    } do
      append(repo, 1)
      write(repo, %{metadata: %{"call" => Map.put(call("task_done"), "state", "completed")}})
      assert {:ok, 2} = Timeline.push_resume_row("main", opts(repo))
    end

    test "a phone request's reply is resumed at its last bubble, once it completed", %{
      repo: repo
    } do
      append(repo, 1)
      start(repo, "turn-1")
      output(repo, "turn-1", "first")
      assert {:ok, 1} = Timeline.push_resume_row("main", opts(repo))

      output(repo, "turn-1", "last")
      assert {:ok, 1} = Timeline.push_resume_row("main", opts(repo))

      assert {:ok, %{status: "completed", result_server_seq: 3}} =
               Timeline.complete_client_request("main", "turn-1", 1, %{}, opts(repo))

      assert {:ok, 3} = Timeline.push_resume_row("main", opts(repo))
    end

    test "a failed phone request's bubble, and a Mac turn's reply, are not resumed", %{
      repo: repo
    } do
      append(repo, 1)
      start(repo, "turn-failed")
      output(repo, "turn-failed", "cut")

      assert {:ok, %{status: "failed"}} =
               Timeline.fail_client_request("main", "turn-failed", 1, %{}, opts(repo))

      mac = repo |> opts(transport: "companion") |> Keyword.delete(:authenticated_device_id)
      start(repo, "mac-turn", mac)
      output(repo, "mac-turn", "answer", mac)

      assert {:ok, %{status: "completed"}} =
               Timeline.complete_client_request("main", "mac-turn", 1, %{}, mac)

      assert {:ok, 1} = Timeline.push_resume_row("main", opts(repo))
    end
  end

  defp call(event),
    do: %{"uuid" => "c1", "event" => event, "task_id" => "t1", "revision" => 1}

  defp opts(repo, extra \\ []) do
    Keyword.merge(
      [
        repo: repo,
        agent_id: "agent-a",
        owner_id: "owner-a",
        transport: "mobile",
        authenticated_device_id: "device-a",
        runner_epoch: "boot-a",
        now: @now
      ],
      extra
    )
  end

  defp append(repo, count, extra \\ []) do
    Enum.each(1..count, fn index ->
      write(repo, Map.new([{:content, "row #{index}"} | extra]))
    end)
  end

  defp write(repo, attrs) do
    attrs = Map.merge(%{role: "assistant", content: "a row", created_at: @now}, attrs)
    assert {:ok, _row} = Timeline.append("main", attrs, opts(repo))
  end

  defp write_user_row(repo, client_msg_id) do
    assert {:ok, {:created, _row}} =
             Timeline.append_client_message(
               "main",
               client_msg_id,
               %{content: "asked", created_at: @now},
               opts(repo)
             )
  end

  defp start(repo, client_msg_id, request_opts \\ nil) do
    request_opts = request_opts || opts(repo)

    assert {:ok, {:claimed, _request}} =
             Timeline.claim_client_request(
               "main",
               client_msg_id,
               "msg",
               %{"content" => client_msg_id},
               request_opts
             )

    assert {:ok, {:started, %{attempt: 1}}} =
             Timeline.start_client_request("main", client_msg_id, "boot-a", request_opts)
  end

  defp output(repo, client_msg_id, key, request_opts \\ nil) do
    request_opts = request_opts || opts(repo)

    assert {:ok, {:created, _row}} =
             Timeline.append_client_output(
               "main",
               client_msg_id,
               1,
               key,
               %{content: key, created_at: @now},
               request_opts
             )
  end
end
