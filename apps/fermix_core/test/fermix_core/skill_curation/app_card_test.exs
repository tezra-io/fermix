defmodule FermixCore.SkillCuration.AppCardTest do
  # A skill proposal in the Fermix app (M106 §8): its message is a row of one
  # line that names the skill, and its card is the approval card every app
  # draws, read again from the proposal's record for as long as it waits there.
  use ExUnit.Case, async: true

  alias FermixCore.Memory.Repo
  alias FermixCore.SkillCuration
  alias FermixCore.SkillCuration.AppCard
  alias FermixCore.SkillCuration.Delivery
  alias FermixCore.SkillCuration.Proposals

  @summary """
  Skill proposal: invoice_chase (new skill)
  Repeated task: chase unpaid invoices — asked 4x in the last month.
  > "chase the unpaid invoices again"
  Outline: Find what is overdue; Draft the reminder
  Why: You ask for this every Monday.\
  """

  setup do
    suffix = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-skill-app-card-#{suffix}.db")
    repo = :"skill_app_card_repo_#{suffix}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], fn path ->
        FermixTestSupport.SafeRm.rm(path)
      end)
    end)

    %{repo: repo}
  end

  defp insert!(repo, overrides) do
    defaults = %{
      cycle_session_id: "skill_curation:test",
      kind: "new_skill",
      skill_name: "invoice_chase",
      task_signature: "sig-#{System.unique_integer([:positive])}",
      summary: @summary,
      status: "pending",
      created_at: ~U[2026-07-01 10:00:00Z]
    }

    {:ok, row} = Proposals.insert(Map.merge(defaults, overrides), repo: repo)
    row
  end

  defp stamp!(repo, row, channel, chat_id) do
    {:ok, stamped} =
      Proposals.stamp_origin(row.token, channel, chat_id, ~U[2026-07-01 10:05:00Z], repo: repo)

    stamped
  end

  describe "the row and the card" do
    test "the row is one line that names the skill and what would be done with it" do
      assert AppCard.row_text(@summary) == "A skill I could add: invoice_chase"

      assert AppCard.row_text("Skill update proposal: invoice_chase\nWhy: It changed.") ==
               "A skill I could update: invoice_chase"

      assert AppCard.row_text("Skill archive proposal: old_notes\nUnused for 90 days.") ==
               "A skill I could archive: old_notes"
    end

    test "the card asks by the skill's name, its detail the rest, for as long as a cycle" do
      spec = AppCard.spec(@summary, "TOK12345")

      assert %{kind: :skill, token: "TOK12345", text: @summary} = spec
      assert spec.lines == ["Add the skill invoice_chase?"]
      assert spec.ttl_s == SkillCuration.cycle_days() * 86_400
      assert spec.ttl_s == AppCard.ttl_s()

      # A card's detail is drawn as plain text, so a quoted message loses its
      # quote mark and keeps its quotation marks.
      assert spec.detail == """
             Repeated task: chase unpaid invoices — asked 4x in the last month.
             "chase the unpaid invoices again"
             Outline: Find what is overdue; Draft the reminder
             Why: You ask for this every Monday.\
             """
    end

    # The question and the row are read from the summary's first line, so
    # they are held to the lines `Delivery.render_summary/1` writes.
    test "each kind of proposal the cycle writes is asked by its name" do
      mined = %{task_signature: "read the tide table", evidence: [], outline: [], rationale: ""}
      new = Delivery.render_summary(Map.merge(mined, %{kind: "new_skill", name: "tide_tables"}))

      update =
        Delivery.render_summary(Map.merge(mined, %{kind: "update_skill", name: "tide_tables"}))

      archive =
        Delivery.render_summary(%{
          kind: "archive_skill",
          skill_name: "old_notes",
          rationale: "Unused for 90 days."
        })

      assert AppCard.spec(new, "TOK12345").lines == ["Add the skill tide_tables?"]
      assert AppCard.spec(update, "TOK12345").lines == ["Update the skill tide_tables?"]
      assert AppCard.spec(archive, "TOK12345").lines == ["Archive the skill old_notes?"]
      assert AppCard.row_text(archive) == "A skill I could archive: old_notes"
    end

    test "a first line of no known shape is its own question and its own row" do
      assert AppCard.spec("Something new: tide_tables\nWhy: x", "TOK12345").lines ==
               ["Something new: tide_tables"]

      assert AppCard.row_text("Something new: tide_tables\nWhy: x") ==
               "Something new: tide_tables"
    end

    test "a proposal of one line has no detail" do
      spec = AppCard.spec("Skill proposal: tide_tables", "TOK12345")

      assert spec.lines == ["Add the skill tide_tables?"]
      refute Map.has_key?(spec, :detail)
    end
  end

  describe "waiting/1" do
    test "lists the pending proposals bound to the app, oldest first, by their chat", ctx do
      newer = insert!(ctx.repo, %{created_at: ~U[2026-07-02 10:00:00Z]})
      older = insert!(ctx.repo, %{created_at: ~U[2026-07-01 10:00:00Z]})
      stamp!(ctx.repo, newer, "mobile", "main")
      stamp!(ctx.repo, older, "companion", "main")

      assert {:ok, [first, second]} = AppCard.waiting(repo: ctx.repo)
      assert {first.token, second.token} == {older.token, newer.token}
      assert {first.profile, second.profile} == {"main", "main"}
      assert first.summary == @summary
    end

    test "leaves out a proposal bound to another chat, unsent, deferred or answered", ctx do
      telegram = insert!(ctx.repo, %{})
      stamp!(ctx.repo, telegram, "telegram", "owner-1")
      _unsent = insert!(ctx.repo, %{})
      _deferred = insert!(ctx.repo, %{status: "deferred"})
      declined = insert!(ctx.repo, %{})
      stamp!(ctx.repo, declined, "companion", "main")
      {:ok, _row} = Proposals.decline(declined.token, ~U[2026-07-02 10:00:00Z], repo: ctx.repo)

      assert {:ok, []} = AppCard.waiting(repo: ctx.repo)
    end

    test "a store that is not running is an error to say, never an exit" do
      assert {:error, :repo_not_running} = AppCard.waiting(repo: :no_such_skill_repo)
    end

    test "leaves out a proposal no card can be made of, and logs which", ctx do
      blank = insert!(ctx.repo, %{summary: ""})
      stamp!(ctx.repo, blank, "companion", "main")
      kept = insert!(ctx.repo, %{created_at: ~U[2026-07-02 10:00:00Z]})
      stamp!(ctx.repo, kept, "companion", "main")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, [%{token: token}]} = AppCard.waiting(repo: ctx.repo)
          assert token == kept.token
        end)

      assert log =~ "Skill proposal #{blank.token}"
      assert log =~ "no card"
    end
  end

  describe "tell_expired/2" do
    test "tells the app of each card whose proposal the sweep expired, and of no other", ctx do
      test_pid = self()

      listener = fn profile, token, outcome ->
        send(test_pid, {:ended, profile, token, outcome})
      end

      aged = insert!(ctx.repo, %{created_at: ~U[2026-06-01 10:00:00Z]})
      fresh = insert!(ctx.repo, %{created_at: ~U[2026-07-30 10:00:00Z]})
      stamp!(ctx.repo, aged, "companion", "main")
      stamp!(ctx.repo, fresh, "companion", "main")
      {:ok, waiting} = AppCard.waiting(repo: ctx.repo)

      assert {:ok, %{expired_pending: 1}} =
               Proposals.sweep(~U[2026-08-01 10:00:00Z], 15, repo: ctx.repo)

      assert :ok = AppCard.tell_expired(waiting, repo: ctx.repo, app_card_listener: listener)

      token = aged.token
      assert_received {:ended, "main", ^token, :expired}
      refute_received {:ended, _profile, _token, _outcome}
    end

    test "with nobody listening it tells nobody, and a listener that fails is logged", ctx do
      row = insert!(ctx.repo, %{created_at: ~U[2026-06-01 10:00:00Z]})
      stamp!(ctx.repo, row, "companion", "main")
      {:ok, waiting} = AppCard.waiting(repo: ctx.repo)
      {:ok, _counts} = Proposals.sweep(~U[2026-08-01 10:00:00Z], 15, repo: ctx.repo)

      assert :ok = AppCard.tell_expired(waiting, repo: ctx.repo, app_card_listener: nil)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok =
                   AppCard.tell_expired(waiting,
                     repo: ctx.repo,
                     app_card_listener: fn _profile, _token, _outcome -> raise "no app" end
                   )
        end)

      assert log =~ "was not told its card ended"
    end
  end
end
