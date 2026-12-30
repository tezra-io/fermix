defmodule FermixChannels.Companion.ApprovalBackfillTest do
  @moduledoc """
  The user's rows that answered a skill proposal's card before a row kept the
  card it answered are given that card (`Companion.ApprovalBackfill`), and
  every other row is left as it was. Every value is invented.
  """

  use ExUnit.Case, async: true

  alias FermixChannels.Companion.ApprovalBackfill
  alias FermixChannels.Companion.Output
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo
  alias FermixCore.SkillCuration.Proposals

  @now ~U[2031-03-04 07:10:00Z]

  setup do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("approval-backfill")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
    repo = :"approval_backfill_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Repo, name: repo, enabled: true, database_path: Path.join(dir, "memory.db")}
    )

    %{repo: repo}
  end

  test "an answer whose proposal ended as it says is given its card, once", %{repo: repo} do
    approved = proposal!(repo, "tide_tables")
    declined = proposal!(repo, "invoice_chaser")

    yes = said!(repo, "/skills approve #{approved.token}")
    no = said!(repo, "/skills deny #{declined.token}")
    settle!(repo, approved, "approved")
    settle!(repo, declined, "declined")

    assert {:ok, 2} = run(repo)
    assert_received {:announced, "main", %{"t" => "row_updated", "server_seq" => ^yes}}
    assert_received {:announced, "main", %{"t" => "row_updated", "server_seq" => ^no}}

    assert kept(repo, yes) == %{
             "approval_id" => Output.approval_id(:skill, approved.token),
             "kind" => "skill",
             "text" => "Add the skill tide_tables?",
             "detail" => "Why: You ask for it often.",
             "outcome" => "approved"
           }

    assert %{"text" => "Add the skill invoice_chaser?", "outcome" => "denied"} = kept(repo, no)
    assert {:ok, 0} = run(repo)
    refute_received {:announced, _profile, _event}
  end

  # Refused, then carried out, then sent once more with its token spent: the
  # second is the one that settled the proposal, today as before.
  test "only the answer that settled the proposal is given its card", %{repo: repo} do
    row = proposal!(repo, "tide_tables")
    answer = "/skills approve #{row.token}"
    [refused, settled] = for _ <- 1..2, do: said!(repo, answer)
    settle!(repo, row, "approved")
    spent = said!(repo, answer)

    assert {:ok, 1} = run(repo)
    assert %{"outcome" => "approved"} = kept(repo, settled)
    for seq <- [refused, spent], do: assert(kept(repo, seq) == nil)
    assert {:ok, 0} = run(repo)
  end

  test "a row that does not say how its card ended is left as it was", %{repo: repo} do
    waiting = proposal!(repo, "tide_tables")
    declined = proposal!(repo, "invoice_chaser")
    failed = proposal!(repo, "broken_draft")

    left =
      for content <- [
            "/skills approve #{waiting.token}",
            # Not how it ended: the proposal was declined.
            "/skills approve #{declined.token}",
            "/skills approve #{failed.token}",
            "/skills approve NOSUCHTOKEN",
            "/skills list",
            "why did you ask about #{declined.token}?"
          ],
          do: said!(repo, content)

    {:ok, reply} =
      Timeline.append("main", %{role: "assistant", content: "/skills deny #{declined.token}"},
        repo: repo
      )

    settle!(repo, declined, "declined")
    settle!(repo, failed, "approved")
    {:ok, _row} = Proposals.fail(failed.token, DateTime.utc_now(), repo: repo)

    assert {:ok, 0} = run(repo)
    for seq <- [reply.server_seq | left], do: assert(kept(repo, seq) == nil)
  end

  test "a pass is bounded, and the next one carries on", %{repo: repo} do
    [first, second] =
      for name <- ["tide_tables", "invoice_chaser"] do
        row = proposal!(repo, name)
        seq = said!(repo, "/skills approve #{row.token}")
        settle!(repo, row, "approved")
        seq
      end

    assert {:ok, 1} = run(repo, limit: 1)
    assert kept(repo, first) != nil
    assert kept(repo, second) == nil

    assert {:ok, 1} = run(repo, limit: 1)
    assert kept(repo, second) != nil
  end

  test "with memory off there is nothing to give" do
    repo = :"approval_backfill_off_#{System.unique_integer([:positive])}"
    start_supervised!({Repo, name: repo, enabled: false}, id: repo)
    assert {:ok, 0} = run(repo)
  end

  defp run(repo, opts \\ []) do
    test = self()

    announce = fn profile_id, event ->
      send(test, {:announced, profile_id, event})
      :ok
    end

    ApprovalBackfill.run([repo: repo, announce: announce] ++ opts)
  end

  defp settle!(repo, row, "approved"),
    do: {:ok, _row} = Proposals.approve(row.token, DateTime.utc_now(), repo: repo)

  defp settle!(repo, row, "declined"),
    do: {:ok, _row} = Proposals.decline(row.token, DateTime.utc_now(), repo: repo)

  defp proposal!(repo, name) do
    {:ok, row} =
      Proposals.insert(
        %{
          cycle_session_id: "skill_curation:test",
          kind: "new_skill",
          skill_name: name,
          task_signature: "sig-#{name}",
          summary: "Skill proposal: #{name} (new skill)\nWhy: You ask for it often.",
          status: "pending",
          created_at: @now
        },
        repo: repo
      )

    row
  end

  defp said!(repo, content) do
    {:ok, row} = Timeline.append("main", %{role: "user", content: content}, repo: repo)
    row.server_seq
  end

  defp kept(repo, seq) do
    {:ok, %{messages: [row]}} =
      Timeline.history_page("main", repo: repo, after_seq: seq - 1, limit: 1)

    {:ok, message} = Output.timeline_message(row)
    message["answers_approval"]
  end
end
