defmodule FermixChannels.Companion.SkillCardTest do
  @moduledoc """
  M106 §8 with MILESTONE_26 §6.6: with a phone paired the Fermix app is the
  owner's inbox, and a skill proposal sent there is a row of one line that
  names the skill and the approval card every app draws (kind `skill`), never
  a message that ends with commands to type. The card goes to the Mac and the phones,
  comes again from the proposal's record after every hello and restart while
  it waits, and ends when the cycle's sweep expires its proposal.

  Run through the real timeline and proposal store on a throwaway repo; the
  adapter reads its stores from the shared app env, so the tests run alone.
  Every value is invented.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Output
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo
  alias FermixCore.SkillCuration.AppCard
  alias FermixCore.SkillCuration.Delivery
  alias FermixCore.SkillCuration.Proposals
  alias FermixTestSupport.AppInbox

  @repo :skill_card_test_repo
  @now ~U[2031-03-04 07:10:00Z]
  @summary "Skill proposal: tide_tables (new skill)\n" <>
             "Repeated task: read the harbour tide table — asked 4x in the last month.\n" <>
             "Why: You ask for this before every sail."

  # The timeline on this module's repo.
  defmodule RepoTimeline do
    @opts [repo: :skill_card_test_repo]

    def append(p, a, o), do: Timeline.append(p, a, o ++ @opts)
    def append_proactive(p, key, a, o), do: Timeline.append_proactive(p, key, a, o ++ @opts)
    def history_page(p, o), do: Timeline.history_page(p, o ++ @opts)

    def advance_push_cursor(p, seq, o),
      do: Timeline.advance_push_cursor(p, seq, o ++ @opts)
  end

  @app_env ~w(companion_store companion_approvals mobile_event_sink mobile_push_launcher
              link_preview_launcher)a

  setup do
    test_pid = self()
    previous = Map.new(@app_env, &{&1, Application.fetch_env(:fermix_channels, &1)})
    on_exit(fn -> Enum.each(previous, &restore_env/1) end)

    dir = FermixTestSupport.SafeRm.make_tmp_dir!("skill-card")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)

    start_supervised!(
      {Repo, name: @repo, enabled: true, database_path: Path.join(dir, "memory.db")}
    )

    store = start_store!(&Approvals.waiting_cards(&1, repo: @repo, now: @now))

    Application.put_env(:fermix_channels, :companion_store, RepoTimeline)
    Application.put_env(:fermix_channels, :companion_approvals, store)
    Application.put_env(:fermix_channels, :mobile_push_launcher, fn _task -> :ok end)
    Application.put_env(:fermix_channels, :link_preview_launcher, fn _task -> :ok end)

    Application.put_env(:fermix_channels, :mobile_event_sink, fn profile, event ->
      send(test_pid, {:mobile_event, profile, event})
      :ok
    end)

    %{store: store}
  end

  test "a proposal sent to the app is a row of one line, and a card for both" do
    assert :ok = Companion.send_proposal(%{chat_id: "main"}, @summary, "TOK12345")

    assert [%{content: row}] = history()
    assert row == "A skill I could add: tide_tables"

    assert_received {:announced, "main", card, :all}

    assert %{
             "t" => "approval",
             "kind" => "skill",
             "token" => "TOK12345",
             "text" => "Add the skill tide_tables?",
             "approve_command" => "/skills approve TOK12345",
             "deny_command" => "/skills deny TOK12345",
             "ttl_s" => 1_296_000
           } = card

    assert card["detail"] =~ "Why: You ask for this before every sail."
    refute Map.has_key?(card, "always_command")
  end

  test "a row that cannot be written sends no card" do
    assert {:error, :unsupported_profile} =
             Companion.send_proposal(%{chat_id: "elsewhere"}, @summary, "TOK12345")

    refute_received {:announced, _profile, _event, _audience}
  end

  test "the cycle's delivery takes the card's road, and binds the proposal to the app" do
    row = insert!(%{})

    assert {:ok, :delivered} =
             Delivery.deliver(
               [row],
               @now,
               AppInbox.opts() ++ [repo: @repo, channel_adapter: Companion]
             )

    token = row.token
    assert_received {:announced, "main", %{"kind" => "skill", "token" => ^token}, :all}
    assert [%{content: text}] = history()
    refute text =~ "/skills approve"

    assert {:ok, %{origin_channel: "companion", origin_chat_id: "main", status: "pending"}} =
             Repo.get_skill_curation_proposal(token, server: @repo)
  end

  test "it comes again after a hello on either transport and a restart, while it waits",
       ctx do
    row = insert!(%{})
    stamp!(row, "companion", "main")
    elsewhere = insert!(%{})
    stamp!(elsewhere, "telegram", "40017")
    approval_id = Output.approval_id(:skill, row.token)

    for transport <- [:companion, :mobile] do
      assert [%{"approval_id" => ^approval_id, "kind" => "skill", "ttl_s" => 1_296_000}] =
               Approvals.pending(ctx.store, "main", transport)
    end

    # The engine restarts: the store comes back empty, the record does not.
    stop_supervised!(:skill_card_store)
    store = start_store!(&Approvals.waiting_cards(&1, repo: @repo, now: @now))
    assert [%{"approval_id" => ^approval_id}] = Approvals.pending(store, "main", :mobile)

    # Answered, it is offered to nobody again.
    {:ok, _declined} = Proposals.decline(row.token, @now, repo: @repo)
    assert [] = Approvals.pending(store, "main", :mobile)
  end

  # The cards are read in the phone session's or the Mac connection's own
  # process at every hello, so one proposal no card can be made of must cost
  # only its own card.
  test "a proposal no card can be made of is left out and logged, and the rest still come" do
    blank = insert!(%{summary: ""})
    stamp!(blank, "companion", "main")
    row = insert!(%{})
    stamp!(row, "mobile", "main")
    approval_id = Output.approval_id(:skill, row.token)

    log =
      capture_log(fn ->
        assert {:ok, [%{"approval_id" => ^approval_id, "kind" => "skill"}]} =
                 Approvals.waiting_cards("main", repo: @repo, now: @now)
      end)

    assert log =~ blank.token
  end

  test "a proposal the sweep expires ends its card on the Mac and the phones" do
    row = insert!(%{created_at: ~U[2031-02-01 07:00:00Z]})
    stamp!(row, "mobile", "main")
    {:ok, waiting} = AppCard.waiting(repo: @repo)
    {:ok, %{expired_pending: 1}} = Proposals.sweep(@now, 15, repo: @repo)

    assert :ok =
             AppCard.tell_expired(waiting,
               repo: @repo,
               app_card_listener: &Approvals.skill_card_ended/3
             )

    approval_id = Output.approval_id(:skill, row.token)

    assert_received {:announced, "main",
                     %{
                       "t" => "approval_resolved",
                       "approval_id" => ^approval_id,
                       "outcome" => "expired"
                     }, :all}
  end

  # --- helpers -------------------------------------------------------------------------

  defp insert!(overrides) do
    defaults = %{
      cycle_session_id: "skill_curation:test",
      kind: "new_skill",
      skill_name: "tide_tables",
      task_signature: "sig-#{System.unique_integer([:positive])}",
      summary: @summary,
      status: "pending",
      created_at: ~U[2031-03-04 07:00:00Z]
    }

    {:ok, row} = Proposals.insert(Map.merge(defaults, overrides), repo: @repo)
    row
  end

  defp stamp!(row, channel, chat_id) do
    {:ok, _stamped} = Proposals.stamp_origin(row.token, channel, chat_id, @now, repo: @repo)
    :ok
  end

  defp start_store!(durable) do
    test_pid = self()

    start_supervised!(
      {Approvals,
       name: nil,
       schedule: fn _message, _delay_ms -> make_ref() end,
       announce: fn profile, event, audience ->
         send(test_pid, {:announced, profile, event, audience})
         :ok
       end,
       durable: durable},
      id: :skill_card_store
    )
  end

  defp history do
    {:ok, %{messages: rows}} = RepoTimeline.history_page("main", limit: 10)
    rows
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:fermix_channels, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:fermix_channels, key)
end
