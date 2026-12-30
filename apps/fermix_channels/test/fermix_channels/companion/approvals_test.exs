defmodule FermixChannels.Companion.ApprovalsTest do
  # FEAT-2: an approval card outlives the socket that was open when it went
  # out. It is kept, in memory as its token is, until it resolves or its ttl
  # runs out, and at the end of its ttl its watchers are told it expired. Its
  # token resolves only from the transport that raised it (M19 §9.5), so the
  # card, its re-send and its end reach that transport alone (R1-2).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Output
  alias FermixCore.SkillCuration.AppCard

  setup do
    test_pid = self()
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)

    server =
      start_supervised!(
        {Approvals,
         name: nil,
         clock: fn -> Agent.get(clock, & &1) end,
         schedule: fn message, delay_ms ->
           send(test_pid, {:scheduled, message, delay_ms})
           make_ref()
         end,
         announce: fn profile, event, audience ->
           send(test_pid, {:announced, profile, event, audience})
           :ok
         end}
      )

    %{server: server, clock: clock}
  end

  test "a card is kept for its own transport until it resolves there", %{server: server} do
    card = card("TOKEN")

    assert :ok = Approvals.announce(server, "main", card, :mobile)
    # The card goes out the one way its end does: the store's own announce (R4-6).
    assert_received {:announced, "main", ^card, :mobile}

    assert [%{"approval_id" => id, "t" => "approval"}] =
             Approvals.pending(server, "main", :mobile)

    assert id == card["approval_id"]
    assert Approvals.pending(server, "main", :companion) == []
    assert Approvals.pending(server, "work", :mobile) == []

    resolved = %{"t" => "approval_resolved", "approval_id" => id, "outcome" => "approved"}
    assert :ok = Approvals.resolve(server, "main", resolved, :mobile)
    assert_received {:announced, "main", ^resolved, :mobile}
    assert Approvals.pending(server, "main", :mobile) == []
  end

  # A card the store could not keep still resolves, and its resolution still
  # reaches the transport that answered it.
  test "a card never kept is still announced resolved to the transport that resolved it", %{
    server: server
  } do
    resolved = %{"t" => "approval_resolved", "approval_id" => "sandbox-x", "outcome" => "denied"}
    assert :ok = Approvals.resolve(server, "main", resolved, :companion)
    assert_received {:announced, "main", ^resolved, :companion}
  end

  test "a card kept again keeps its first deadline", %{server: server, clock: clock} do
    card = card("TOKEN")
    assert :ok = Approvals.announce(server, "main", card, :companion)
    Agent.update(clock, &(&1 + 30_000))

    assert :ok = Approvals.announce(server, "main", card, :companion)
    assert [%{"ttl_s" => 30}] = Approvals.pending(server, "main", :companion)
  end

  test "a card sent again carries the time it has left", %{server: server, clock: clock} do
    assert :ok = Approvals.announce(server, "main", card("TOKEN"), :mobile)
    Agent.update(clock, &(&1 + 20_500))

    assert [%{"ttl_s" => 40}] = Approvals.pending(server, "main", :mobile)

    Agent.update(clock, &(&1 + 40_000))
    assert Approvals.pending(server, "main", :mobile) == []
  end

  test "a card that outlives its ttl is withdrawn from its transport as expired", %{
    server: server
  } do
    card = card("TOKEN")
    assert :ok = Approvals.announce(server, "main", card, :companion)
    assert_received {:scheduled, message, 60_000}

    send(server, message)

    expired = %{
      "t" => "approval_resolved",
      "approval_id" => card["approval_id"],
      "outcome" => "expired"
    }

    assert_receive {:announced, "main", ^expired, :companion}
    assert Approvals.pending(server, "main", :companion) == []
  end

  test "a card resolved before its ttl ends is never announced as expired", %{server: server} do
    card = card("TOKEN")
    assert :ok = Approvals.announce(server, "main", card, :mobile)
    assert_received {:announced, "main", ^card, :mobile}
    assert_received {:scheduled, message, _delay_ms}

    resolved = %{
      "t" => "approval_resolved",
      "approval_id" => card["approval_id"],
      "outcome" => "denied"
    }

    assert :ok = Approvals.resolve(server, "main", resolved, :mobile)
    assert_received {:announced, "main", ^resolved, :mobile}

    send(server, message)
    _state = :sys.get_state(server)
    refute_received {:announced, _profile, _event, _audience}
  end

  test "the store is bounded: a card past its bound still goes out live, and is not kept", %{
    server: server
  } do
    for index <- 1..Approvals.max_pending() do
      assert :ok = Approvals.announce(server, "main", card("TOKEN-#{index}"), :mobile)
    end

    live = card("ONE-TOO-MANY")

    log =
      capture_log(fn ->
        assert :ok = Approvals.announce(server, "main", live, :companion)
      end)

    assert log =~ "pending_approvals_full"
    assert_received {:announced, "main", ^live, :companion}
    assert Approvals.pending(server, "main", :companion) == []
    assert length(Approvals.pending(server, "main", :mobile)) == 64
  end

  # M106 §8, D12 (stage S6): a card asked in the app with no turn is answered
  # from the Mac chat or a paired phone, so it belongs to both.
  test "a card asked in the app is kept for both transports, and resolved to both", %{
    server: server
  } do
    card = card("INBOX")

    assert :ok = Approvals.announce(server, "main", card, :all)
    assert_received {:announced, "main", ^card, :all}
    assert [%{"approval_id" => id}] = Approvals.pending(server, "main", :companion)
    assert [%{"approval_id" => ^id}] = Approvals.pending(server, "main", :mobile)

    # Answered on the phone: its end reaches both, as the card did.
    resolved = %{"t" => "approval_resolved", "approval_id" => id, "outcome" => "approved"}
    assert :ok = Approvals.resolve(server, "main", resolved, :mobile)
    assert_received {:announced, "main", ^resolved, :all}
    assert Approvals.pending(server, "main", :companion) == []
  end

  test "a heal's card is offered to both transports and never kept", %{server: server} do
    card = job_change_card("jhl_0a1b2c3d4e5f6a7b")

    assert :ok = Approvals.offer(server, "main", card)
    assert_received {:announced, "main", ^card, :all}
    refute_received {:scheduled, _message, _delay_ms}
    assert Approvals.pending(server, "main", :mobile) == []
  end

  # A clean run can close a heal while its card is on its way to the app:
  # the end the settle announces then reaches the apps before the card does.
  # Nothing of a heal's card is kept here, so the late card still goes out,
  # and nothing takes it back until its end is announced again, which the
  # heal run does once the card's send has returned (`Jobs.HealRun`).
  test "a heal's card offered after its end was announced goes out, until it is ended again",
       %{server: server} do
    heal_id = "jhl_0a1b2c3d4e5f6a7b"
    card = job_change_card(heal_id)
    ended = Output.approval_resolved(:job_change, heal_id, :expired)
    assert ended["approval_id"] == card["approval_id"]

    assert :ok = Approvals.resolve(server, "main", ended, :all)
    assert_received {:announced, "main", ^ended, :all}

    assert :ok = Approvals.offer(server, "main", card)
    assert_received {:announced, "main", ^card, :all}
    refute_received {:announced, "main", %{"t" => "approval_resolved"}, _audience}
    refute_received {:scheduled, _message, _delay_ms}

    assert :ok = Approvals.resolve(server, "main", ended, :all)
    assert_received {:announced, "main", ^ended, :all}
  end

  test "a skill proposal's card is offered to both transports and never kept", %{server: server} do
    card = skill_card("TOK12345")

    assert :ok = Approvals.offer(server, "main", card)
    assert_received {:announced, "main", ^card, :all}
    refute_received {:scheduled, _message, _delay_ms}
    assert Approvals.pending(server, "main", :companion) == []
  end

  test "a card of a kind its record does not offer again is not offered", %{server: server} do
    assert_raise FunctionClauseError, fn ->
      Approvals.offer(server, "main", card("TOKEN"))
    end
  end

  test "after a hello a heal's cards are read again, after the cards in memory", %{
    clock: clock
  } do
    heal = job_change_card("jhl_0a1b2c3d4e5f6a7b")
    server = store(clock, fn "main" -> {:ok, [heal]} end)

    assert :ok = Approvals.announce(server, "main", card("TOKEN"), :companion)

    assert [%{"kind" => "sandbox"}, ^heal] = Approvals.pending(server, "main", :companion)
    assert [^heal] = Approvals.pending(server, "main", :mobile)
  end

  test "a source that fails, or answers what is no card, still lets the cards in memory out",
       %{clock: clock} do
    kept = card("TOKEN")
    heal = job_change_card("jhl_0a1b2c3d4e5f6a7b")

    for {answer, offered} <- [
          {{:error, :repo_timeout}, []},
          {:not_a_reply, []},
          {{:ok, [%{"t" => "row"}, heal, %{"t" => "approval", "ttl_s" => 0}]}, [heal]}
        ] do
      server = store(clock, fn "main" -> answer end)
      assert :ok = Approvals.announce(server, "main", kept, :companion)

      log =
        capture_log(fn ->
          assert Approvals.pending(server, "main", :companion) ==
                   [Map.put(kept, "ttl_s", 60) | offered]
        end)

      assert log =~ "waiting card"
    end
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.2: a phone held for an approval is pushed
  # 5 s later if the card still waits for a phone. Every kind pushed today is
  # found, with what it has left, and a check that cannot read the records
  # says so instead of answering "none".
  describe "whether one card still waits for a phone" do
    test "a phone turn's card and an inbox card wait, with what they have left", %{
      server: server,
      clock: clock
    } do
      phone_turn = card("PHONE")
      inbox = card("INBOX")
      assert :ok = Approvals.announce(server, "main", phone_turn, :mobile)
      assert :ok = Approvals.announce(server, "main", inbox, :all)
      Agent.update(clock, &(&1 + 5_000))

      assert {:ok, {:waiting, 55}} =
               Approvals.waiting(server, "main", phone_turn["approval_id"])

      assert {:ok, {:waiting, 55}} = Approvals.waiting(server, "main", inbox["approval_id"])
      assert {:ok, :ended} = Approvals.waiting(server, "work", inbox["approval_id"])
    end

    test "a heal's card waits while its record offers it", %{clock: clock} do
      heal = job_change_card("jhl_0a1b2c3d4e5f6a7b")
      server = store(clock, fn "main" -> {:ok, [heal]} end)

      assert {:ok, {:waiting, 604_800}} =
               Approvals.waiting(server, "main", heal["approval_id"])
    end

    test "a card answered, expired, or the Mac's alone does not wait for a phone", %{
      server: server,
      clock: clock
    } do
      answered = card("ANSWERED")
      expired = card("EXPIRED")
      macs = card("MAC")

      assert :ok = Approvals.announce(server, "main", answered, :mobile)
      assert :ok = Approvals.announce(server, "main", macs, :companion)

      resolved = %{
        "t" => "approval_resolved",
        "approval_id" => answered["approval_id"],
        "outcome" => "approved"
      }

      assert :ok = Approvals.resolve(server, "main", resolved, :mobile)
      assert {:ok, :ended} = Approvals.waiting(server, "main", answered["approval_id"])
      assert {:ok, :ended} = Approvals.waiting(server, "main", macs["approval_id"])

      assert :ok = Approvals.announce(server, "main", expired, :mobile)
      Agent.update(clock, &(&1 + 60_000))
      assert {:ok, :ended} = Approvals.waiting(server, "main", expired["approval_id"])
    end

    test "a record source that fails is the answer, not none", %{clock: clock} do
      kept = card("TOKEN")

      for {answer, expected} <- [
            {{:error, :repo_timeout}, {:error, :repo_timeout}},
            {:not_a_reply, {:error, {:invalid_waiting_cards, :not_a_reply}}}
          ] do
        server = store(clock, fn "main" -> answer end)
        assert :ok = Approvals.announce(server, "main", kept, :mobile)
        assert ^expected = Approvals.waiting(server, "main", kept["approval_id"])
      end
    end
  end

  test "the last ends are remembered, however a card ended, and only so many", %{
    server: server
  } do
    assert Approvals.ended(server, "apr-1") == nil

    resolve = fn id, outcome, answer ->
      resolved = %{"t" => "approval_resolved", "approval_id" => id, "outcome" => outcome}
      assert :ok = Approvals.resolve(server, "main", resolved, :all, answer)
    end

    # Ended, offered again from its record, and ended the same way again: the
    # last end counts, and it is not the first one.
    resolve.("apr-1", "expired", nil)
    first = Approvals.ended(server, "apr-1")
    assert %{outcome: "expired", answer: nil} = first
    resolve.("apr-1", "expired", nil)
    assert Approvals.ended(server, "apr-1") != first
    resolve.("apr-1", "approved", {"mac-1", 1})
    assert %{outcome: "approved", answer: {"mac-1", 1}} = Approvals.ended(server, "apr-1")

    for n <- 1..Approvals.max_ends(), do: resolve.("later-#{n}", "denied", nil)
    assert Approvals.ended(server, "apr-1") == nil
    assert %{outcome: "denied"} = Approvals.ended(server, "later-1")
  end

  test "announce refuses anything but an approval card", %{server: server} do
    assert_raise FunctionClauseError, fn ->
      Approvals.announce(server, "main", %{"t" => "text_done", "text" => "hi"}, :mobile)
    end

    assert_raise FunctionClauseError, fn ->
      Approvals.announce(server, "main", card("TOKEN"), :telegram)
    end
  end

  defp card(token), do: Output.approval(%{kind: :sandbox, text: "Allow?", token: token})

  defp skill_card(token) do
    "Skill proposal: tide_tables\nWhy: asked often."
    |> AppCard.spec(token)
    |> Output.approval()
  end

  defp job_change_card(heal_id) do
    Output.approval(%{
      kind: :job_change,
      text: "the whole card",
      lines: [~s(Change job "Harbour tide table"?), ~s(- Schedule: "every 2 hours")],
      detail: "Details: each change in full",
      token: heal_id,
      ttl_s: 604_800
    })
  end

  # A store of the test's own, its heal cards read from `durable`.
  defp store(clock, durable) do
    test_pid = self()

    start_supervised!(
      {Approvals,
       name: nil,
       clock: fn -> Agent.get(clock, & &1) end,
       schedule: fn _message, _delay_ms -> make_ref() end,
       announce: fn profile, event, audience ->
         send(test_pid, {:announced, profile, event, audience})
         :ok
       end,
       durable: durable},
      id: {:durable_store, System.unique_integer([:positive])}
    )
  end
end
