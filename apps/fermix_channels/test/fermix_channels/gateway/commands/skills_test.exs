defmodule FermixChannels.Gateway.Commands.SkillsTest do
  # async: false — flips the global skill_curation/memory config gates.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Output
  alias FermixChannels.Gateway.Authorization
  alias FermixChannels.Gateway.Commands
  alias FermixChannels.Gateway.Message
  alias FermixCore.Memory.Repo
  alias FermixCore.SkillCuration.Proposals

  @stamped ~U[2026-07-01 11:00:00Z]

  defmodule MinerStub do
    def chat(_messages, [], _opts) do
      {:ok,
       %{
         content: Jason.encode!(%{"cycle_summary" => "window summary", "candidates" => []}),
         tool_calls: [],
         usage: %{},
         model: "stub-model"
       }}
    end
  end

  defmodule DraftStub do
    def chat(_messages, [], opts) do
      {:ok,
       %{
         content:
           Jason.encode!(%{
             "description" => "Chase unpaid invoices.",
             "body_md" => "# Steps\n\nChase them."
           }),
         tool_calls: [],
         usage: %{},
         model: Keyword.get(opts, :model, "stub-model")
       }}
    end
  end

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    suffix = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-skills-cmd-#{suffix}.db")
    repo = :"skills_cmd_repo_#{suffix}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

    skills_root = Path.join(System.tmp_dir!(), "fermix-skills-cmd-root-#{suffix}")
    File.mkdir_p!(skills_root)

    # The command gates on the global config; tests establish their own
    # baseline (enabled, telegram owner configured) and restore the prior env.
    skill_curation = Application.get_env(:fermix_core, :skill_curation, [])
    memory = Application.get_env(:fermix_core, :memory, [])
    telegram = Application.get_env(:fermix_channels, :telegram, [])
    Application.put_env(:fermix_core, :skill_curation, enabled: true)
    Application.put_env(:fermix_core, :memory, Keyword.put(memory, :enabled, true))
    Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")

    on_exit(fn ->
      Application.put_env(:fermix_core, :skill_curation, skill_curation)
      Application.put_env(:fermix_core, :memory, memory)
      Application.put_env(:fermix_channels, :telegram, telegram)
      FermixTestSupport.SafeRm.rm_rf!(skills_root)

      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], fn path ->
        FermixTestSupport.SafeRm.rm(path)
      end)
    end)

    %{repo: repo, skills_root: skills_root}
  end

  defp dispatch(content, ctx, opts \\ []) do
    test_pid = self()

    context =
      %{
        conversation_key: {"telegram", "chat-1", :root},
        authorization: authorization(Keyword.get(opts, :role, :operator)),
        skill_curation_opts:
          [
            repo: ctx.repo,
            skills_root: ctx.skills_root,
            main_agent_server: nil,
            adapter: Keyword.get(opts, :adapter, DraftStub),
            configured_owners: %{"telegram" => "owner-1"},
            jobs_config: []
          ] ++ registry_opt(opts)
      }
      |> maybe_put_defer(Keyword.get(opts, :defer_command_fn))

    message = message(content, opts)
    # A skill proposal's answer says more than its card's end (what is drafted,
    # how to undo it), so it never names the card; a reply that did is told
    # apart, for the tests to refuse.
    reply_fn = fn
      {:text, text} -> send(test_pid, {:skills_reply, text})
      {:approval_echo, approval_id, _text} -> send(test_pid, {:skills_echo, approval_id})
    end

    Commands.dispatch(Commands.parse(message), reply_fn, context)
  end

  defp next_command_event do
    receive do
      {:skills_reply, text} -> {:reply, text}
      {:command_terminal, outcome} -> {:terminal, outcome}
    after
      2_000 -> flunk("the command said nothing more")
    end
  end

  defp defer_to(test_pid) do
    fn ->
      send(test_pid, :command_deferred)
      fn outcome -> send(test_pid, {:command_terminal, outcome}) end
    end
  end

  defp maybe_put_defer(context, nil), do: context
  defp maybe_put_defer(context, defer), do: Map.put(context, :defer_command_fn, defer)

  # Present only when a test provides one: a `skill_registry: nil` entry would
  # override the facade's module default.
  defp registry_opt(opts) do
    case Keyword.get(opts, :skill_registry) do
      nil -> []
      registry -> [skill_registry: registry]
    end
  end

  defp authorization(:operator), do: %Authorization{role: :operator, trust: :operator}
  defp authorization(:guest), do: %Authorization{role: :guest, trust: :guest}

  defp message(content, opts) do
    Message.new!(%{
      id: "msg-#{System.unique_integer([:positive])}",
      content: content,
      sender: "alice",
      channel: Keyword.get(opts, :channel, "telegram"),
      chat_id: Keyword.get(opts, :chat_id, "chat-1"),
      reply_target: Keyword.get(opts, :chat_id, "chat-1"),
      metadata: %{user_id: "owner-1"}
    })
  end

  defp insert_proposal!(ctx, overrides) do
    defaults = %{
      cycle_session_id: "skill_curation:test",
      kind: "new_skill",
      skill_name: "invoice_chase",
      task_signature: "chase unpaid invoices",
      summary: "Skill proposal: invoice_chase",
      outline_json: Jason.encode!(["trigger"]),
      evidence_json: Jason.encode!([%{"ref" => "m1", "quote" => "chase"}]),
      status: "pending",
      created_at: ~U[2026-07-01 10:00:00Z]
    }

    {:ok, row} = Proposals.insert(Map.merge(defaults, overrides), repo: ctx.repo)
    row
  end

  test "every subcommand is operator-only", ctx do
    for content <- ["/skills proposals", "/skills approve ABC23456", "/skills deny ABC23456"] do
      assert {:error, :unauthorized} = dispatch(content, ctx, role: :guest)
      assert_receive {:skills_reply, reply}
      assert reply =~ "owner permissions"
    end
  end

  test "bare /skills prints usage", ctx do
    assert :ok = dispatch("/skills", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "/skills review"
    assert reply =~ "/skills restore"
  end

  test "approving a new-skill proposal acks drafting and delivers the outcome", ctx do
    row = insert_proposal!(ctx, %{})

    assert :ok = dispatch("/skills approve #{row.token}", ctx)

    assert_receive {:skills_reply, ack}
    assert ack =~ "drafting invoice_chase"

    assert_receive {:skills_reply, outcome}, 2_000
    assert outcome =~ "invoice_chase is live"
    assert outcome =~ "/skills restore invoice_chase"

    assert File.exists?(Path.join([ctx.skills_root, "invoice_chase", "SKILL.md"]))
    assert {:ok, ledger} = Repo.get_skill_curation_ledger("invoice_chase", server: ctx.repo)
    assert ledger.status == "active"
  end

  # R2-1: the drafting outcome arrives after the command returned, so the
  # command stays open until it is delivered, and the outcome follows its ack.
  test "approving a new-skill proposal settles the command only after its outcome", ctx do
    row = insert_proposal!(ctx, %{})

    assert :ok =
             dispatch("/skills approve #{row.token}", ctx, defer_command_fn: defer_to(self()))

    assert_received :command_deferred

    # In the order they happened: the ack, the outcome, then the settlement.
    assert {:reply, ack} = next_command_event()
    assert ack =~ "drafting invoice_chase"
    assert {:reply, outcome} = next_command_event()
    assert outcome =~ "invoice_chase is live"
    assert {:terminal, :completed} = next_command_event()
  end

  test "an approve that drafts nothing settles its command at once", ctx do
    row = insert_proposal!(ctx, %{})
    {:ok, _declined} = Proposals.decline(row.token, ~U[2026-07-02 10:00:00Z], repo: ctx.repo)

    assert :ok =
             dispatch("/skills approve #{row.token}", ctx, defer_command_fn: defer_to(self()))

    assert_received {:skills_reply, refusal}
    assert refusal =~ "no longer pending"
    assert_received {:command_terminal, :completed}
  end

  test "tokens are single-use through the command path", ctx do
    row = insert_proposal!(ctx, %{})

    assert :ok = dispatch("/skills approve #{row.token}", ctx)
    assert_receive {:skills_reply, _ack}
    assert_receive {:skills_reply, _outcome}, 2_000

    assert :ok = dispatch("/skills approve #{row.token}", ctx)
    assert_receive {:skills_reply, refusal}
    assert refusal =~ "no longer pending"
  end

  test "a button-delivered proposal is origin-checked; listing re-stamps it here", ctx do
    row = insert_proposal!(ctx, %{})

    {:ok, _} =
      Proposals.stamp_origin(row.token, "telegram", "chat-2", ~U[2026-07-01 11:00:00Z],
        repo: ctx.repo
      )

    assert :ok = dispatch("/skills deny #{row.token}", ctx, chat_id: "chat-1")
    assert_receive {:skills_reply, refusal}
    assert refusal =~ "different chat"

    # The token survived the refused action.
    assert {:ok, alive} = Repo.get_skill_curation_proposal(row.token, server: ctx.repo)
    assert alive.status == "pending"

    # Listing from the owner DM re-stamps origin there (§6.7), so the action
    # now works from the listing conversation.
    assert :ok = dispatch("/skills proposals", ctx, chat_id: "owner-1")
    assert_receive {:skills_reply, _listing}

    assert :ok = dispatch("/skills deny #{row.token}", ctx, chat_id: "owner-1")
    assert_receive {:skills_reply, denied}
    assert denied =~ "won't suggest that again"
    assert denied =~ "/skills unpark #{row.token}"
  end

  # M106 §8: with a phone paired a proposal is delivered to the Fermix app's
  # chat, one conversation the Mac chat and the phone share: an answer typed
  # on either is the owner's, by the one rule for an answer typed in the app.
  test "a proposal delivered to the app is answered from the Mac chat or a paired phone", ctx do
    for {stamped, answered} <- [{"companion", "mobile"}, {"mobile", "companion"}] do
      row = insert_proposal!(ctx, %{skill_name: "tide_#{stamped}", task_signature: stamped})

      {:ok, _} =
        Proposals.stamp_origin(row.token, stamped, "main", ~U[2026-07-01 11:00:00Z],
          repo: ctx.repo
        )

      assert :ok = dispatch("/skills deny #{row.token}", ctx, channel: answered, chat_id: "main")
      assert_receive {:skills_reply, denied}
      assert denied =~ "won't suggest that again"
    end

    # Any other chat is still another place.
    row = insert_proposal!(ctx, %{skill_name: "tide_dm", task_signature: "dm"})

    {:ok, _} =
      Proposals.stamp_origin(row.token, "companion", "main", ~U[2026-07-01 11:00:00Z],
        repo: ctx.repo
      )

    assert :ok = dispatch("/skills deny #{row.token}", ctx, chat_id: "owner-1")
    assert_receive {:skills_reply, refusal}
    assert refusal =~ "different chat"
  end

  test "deny then unpark clears the disposition", ctx do
    row = insert_proposal!(ctx, %{})

    assert :ok = dispatch("/skills deny #{row.token}", ctx)
    assert_receive {:skills_reply, _denied}

    assert :ok = dispatch("/skills unpark #{row.token}", ctx)
    assert_receive {:skills_reply, unparked}
    assert unparked =~ "may re-propose once"
  end

  test "approving an archive proposal archives synchronously", ctx do
    File.mkdir_p!(Path.join(ctx.skills_root, "dusty"))

    File.write!(
      Path.join([ctx.skills_root, "dusty", "SKILL.md"]),
      "---\nname: dusty\ndescription: d\n---\n\nbody\n"
    )

    {:ok, _} =
      Repo.insert_skill_curation_ledger(
        %{
          skill_name: "dusty",
          task_signature: "dusty sig",
          status: "active",
          created_proposal_id: 1,
          created_at: ~U[2026-06-01 10:00:00Z]
        },
        server: ctx.repo
      )

    row =
      insert_proposal!(ctx, %{
        kind: "archive_skill",
        skill_name: "dusty",
        task_signature: "archive:dusty"
      })

    assert :ok = dispatch("/skills approve #{row.token}", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "Archived dusty"
    assert reply =~ "/skills restore dusty"
    refute File.exists?(Path.join(ctx.skills_root, "dusty"))
  end

  # A proposal says the skill is unused. One made before a job was bound to
  # the skill, or before bindings were read at all, is no longer true.
  test "approving an archive proposal for a skill a job still uses is refused, naming the job",
       ctx do
    row = archive_proposal!(ctx, "weekly_review")
    bound_job!(ctx, "weekly", "weekly_review", %{})
    bound_job!(ctx, "parked", "weekly_review", %{enabled?: false, state: "paused"})

    assert :ok = dispatch("/skills approve #{row.token}", ctx)
    assert_receive {:skills_reply, reply}

    assert reply ==
             ~s(Not archived: weekly_review is the skill of the scheduled jobs "Job parked" ) <>
               ~s(and "Job weekly". `/skills archive weekly_review` archives it anyway.)

    assert File.dir?(Path.join(ctx.skills_root, "weekly_review"))

    assert {:ok, %{status: "active"}} =
             Repo.get_skill_curation_ledger("weekly_review", server: ctx.repo)

    # The approval is spent: the proposal does not stay open to be tapped again.
    assert {:ok, %{status: "failed"}} =
             Repo.get_skill_curation_proposal(row.token, server: ctx.repo)
  end

  test "the refusal names one job alone, and three of many with the rest counted", ctx do
    one = archive_proposal!(ctx, "one_job")
    bound_job!(ctx, "solo", "one_job", %{})

    many = archive_proposal!(ctx, "many_jobs")
    for id <- ~w(a b c d e), do: bound_job!(ctx, id, "many_jobs", %{})

    assert :ok = dispatch("/skills approve #{one.token}", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ ~s(one_job is the skill of the scheduled job "Job solo". )

    assert :ok = dispatch("/skills approve #{many.token}", ctx)
    assert_receive {:skills_reply, reply}

    assert reply =~
             ~s(many_jobs is the skill of the scheduled jobs "Job a", "Job b", "Job c" and 2 more. )
  end

  test "a job that is over does not hold its skill: the archive proposal is approved", ctx do
    row = archive_proposal!(ctx, "finished_once")

    bound_job!(ctx, "once", "finished_once", %{
      enabled?: false,
      state: "completed",
      next_run_at: nil
    })

    assert :ok = dispatch("/skills approve #{row.token}", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "Archived finished_once"
    refute File.exists?(Path.join(ctx.skills_root, "finished_once"))
  end

  # A curation-made skill on disk and in the ledger, with its archive proposal.
  defp archive_proposal!(ctx, skill_name) do
    File.mkdir_p!(Path.join(ctx.skills_root, skill_name))

    File.write!(
      Path.join([ctx.skills_root, skill_name, "SKILL.md"]),
      "---\nname: #{skill_name}\ndescription: d\n---\n\nbody\n"
    )

    {:ok, _} =
      Repo.insert_skill_curation_ledger(
        %{
          skill_name: skill_name,
          task_signature: "#{skill_name} sig",
          status: "active",
          created_proposal_id: System.unique_integer([:positive]),
          created_at: ~U[2026-06-01 10:00:00Z]
        },
        server: ctx.repo
      )

    insert_proposal!(ctx, %{
      kind: "archive_skill",
      skill_name: skill_name,
      task_signature: "archive:#{skill_name}"
    })
  end

  defp bound_job!(ctx, id, skill_name, overrides) do
    job =
      Map.merge(
        %{
          id: id,
          name: "Job #{id}",
          schedule_kind: "cron",
          schedule_expr: "0 9 * * 1",
          timezone: "UTC",
          next_run_at: ~U[2026-08-03 09:00:00Z],
          task_prompt: "Run.",
          skill_name: skill_name,
          memory_source_id: "job:#{id}",
          created_by_trust: "operator"
        },
        overrides
      )

    source = %{
      id: "job:#{id}",
      source_type: "scheduled_job",
      name: "Job #{id}",
      description: "A job bound to #{skill_name}.",
      memory_scope: "job:#{id}",
      output_scope: "cron:#{id}",
      metadata: %{"job_id" => id}
    }

    {:ok, _job} = Repo.create_job_with_source(job, source, server: ctx.repo)
  end

  test "proposals lists actionable, declined, and parked entries", ctx do
    insert_proposal!(ctx, %{})
    declined = insert_proposal!(ctx, %{task_signature: "declined sig", skill_name: "declined_x"})
    {:ok, _} = Proposals.decline(declined.token, ~U[2026-07-02 10:00:00Z], repo: ctx.repo)

    # Two aged-out proposals for one signature -> parked.
    for _round <- 1..2 do
      insert_proposal!(ctx, %{
        task_signature: "buried sig",
        skill_name: "buried_x",
        created_at: ~U[2026-05-01 10:00:00Z]
      })

      {:ok, _} = Proposals.sweep(~U[2026-07-01 10:00:00Z], 15, repo: ctx.repo)
    end

    assert :ok = dispatch("/skills proposals", ctx, chat_id: "owner-1")
    assert_receive {:skills_reply, reply}
    assert reply =~ "Actionable:"
    assert reply =~ "chase unpaid invoices"
    assert reply =~ "Declined:"
    assert reply =~ "declined sig"
    assert reply =~ "Parked (ignored twice):"
    assert reply =~ "buried sig (expired 2x"
  end

  test "review acks immediately and delivers the cycle outcome in the background", ctx do
    assert :ok = dispatch("/skills review", ctx, chat_id: "owner-1", adapter: MinerStub)

    assert_receive {:skills_reply, ack}
    assert ack =~ "results will land here"

    assert_receive {:skills_reply, outcome}, 2_000
    assert outcome =~ "Nothing new"
  end

  test "review defers the command and settles after its final outcome reply", ctx do
    test_pid = self()

    defer = fn ->
      send(test_pid, :command_deferred)
      fn outcome -> send(test_pid, {:command_terminal, outcome}) end
    end

    assert :ok =
             dispatch("/skills review", ctx,
               chat_id: "owner-1",
               adapter: MinerStub,
               defer_command_fn: defer
             )

    assert_receive :command_deferred
    assert_receive {:skills_reply, ack}
    assert ack =~ "results will land here"
    assert_receive {:skills_reply, outcome}, 2_000
    assert outcome =~ "Nothing new"
    assert_receive {:command_terminal, :completed}
  end

  test "content-bearing subcommands refuse non-private conversations", ctx do
    insert_proposal!(ctx, %{})

    for content <- ["/skills proposals", "/skills review"] do
      assert :ok = dispatch(content, ctx, chat_id: "group-77")
      assert_receive {:skills_reply, reply}
      assert reply =~ "private history"
    end
  end

  defp start_registry!(ctx, skills) do
    registry_dir = Path.join(ctx.skills_root, "registry")

    for {name, body} <- skills do
      dir = Path.join(registry_dir, name)
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, "SKILL.md"),
        "---\nname: #{name}\ndescription: d\n---\n\n#{body}\n"
      )
    end

    start_supervised!(
      {FermixCore.Agents.SkillRegistry,
       name: :"skills_cmd_registry_#{System.unique_integer([:positive])}",
       skills_dir: registry_dir,
       core_dir: nil,
       plugin_skill_dirs: [],
       seed_defaults: false}
    )
  end

  test "list groups managed and other skills with tight usage lines", ctx do
    registry = start_registry!(ctx, [{"hand_made", "body"}])

    {:ok, _} =
      Repo.insert_skill_curation_ledger(
        %{
          skill_name: "rubric_reply_judge",
          task_signature: "judge replies",
          status: "active",
          created_proposal_id: 1,
          created_at: ~U[2026-08-01 10:00:00Z]
        },
        server: ctx.repo
      )

    assert :ok =
             Repo.record_skill_usage("rubric_reply_judge", :run, ~U[2026-08-02 10:00:00Z],
               server: ctx.repo
             )

    assert :ok = dispatch("/skills list", ctx, chat_id: "owner-1", skill_registry: registry)
    assert_receive {:skills_reply, reply}
    assert reply =~ "Curation-managed:"
    assert reply =~ "- rubric_reply_judge (active) · runs 1 · last 2026-08-02"
    assert reply =~ "Skills:"
    assert reply =~ "- hand_made · unused"
  end

  test "list excludes pre-bundled skills, even as seeded copies", ctx do
    # Seeding copies bundled skills into the operator dir, where trust and
    # source_path look hand-authored — the shipped frontmatter NAME is the
    # identity that keeps them out of the listing.
    registry =
      start_registry!(ctx, [{"self-knowledge", "seeded copy"}, {"hand_made", "body"}])

    assert :ok = dispatch("/skills list", ctx, chat_id: "owner-1", skill_registry: registry)
    assert_receive {:skills_reply, reply}
    assert reply =~ "hand_made"
    refute reply =~ "self-knowledge"
  end

  test "list with nothing installed says so", ctx do
    registry = start_registry!(ctx, [])

    assert :ok = dispatch("/skills list", ctx, chat_id: "owner-1", skill_registry: registry)
    assert_receive {:skills_reply, reply}
    assert reply =~ "No skills installed."
  end

  test "archive then restore round-trips a curation-made skill", ctx do
    File.mkdir_p!(Path.join(ctx.skills_root, "fresh_skill"))

    File.write!(
      Path.join([ctx.skills_root, "fresh_skill", "SKILL.md"]),
      "---\nname: fresh_skill\ndescription: d\n---\n\nbody\n"
    )

    {:ok, _} =
      Repo.insert_skill_curation_ledger(
        %{
          skill_name: "fresh_skill",
          task_signature: "fresh sig",
          status: "active",
          created_proposal_id: 1,
          created_at: ~U[2026-08-03 04:00:00Z]
        },
        server: ctx.repo
      )

    assert :ok = dispatch("/skills archive fresh_skill", ctx)
    assert_receive {:skills_reply, archived}
    assert archived =~ "Archived fresh_skill"
    assert archived =~ "/skills restore fresh_skill"
    refute File.exists?(Path.join(ctx.skills_root, "fresh_skill"))

    assert {:ok, ledger} = Repo.get_skill_curation_ledger("fresh_skill", server: ctx.repo)
    assert ledger.status == "archived"

    assert :ok = dispatch("/skills restore fresh_skill", ctx)
    assert_receive {:skills_reply, restored}
    assert restored =~ "Restored fresh_skill from the archive"
    assert File.exists?(Path.join([ctx.skills_root, "fresh_skill", "SKILL.md"]))
  end

  test "archive refuses hand-authored skills", ctx do
    assert :ok = dispatch("/skills archive hand_made", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "not curation-managed"
  end

  test "an unknown token replies loudly", ctx do
    assert :ok = dispatch("/skills approve ZZZZ9999", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "Unknown proposal token"
  end

  test "bare restore reports nothing to restore", ctx do
    assert :ok = dispatch("/skills restore", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "Nothing to restore"
  end

  test "disabled config blocks review and approve but never deny", ctx do
    Application.put_env(:fermix_core, :skill_curation, enabled: false)
    row = insert_proposal!(ctx, %{})

    assert :ok = dispatch("/skills review", ctx)
    assert_receive {:skills_reply, review_reply}
    assert review_reply =~ "disabled in config"

    assert :ok = dispatch("/skills approve #{row.token}", ctx)
    assert_receive {:skills_reply, approve_reply}
    assert approve_reply =~ "disabled in config"

    assert :ok = dispatch("/skills deny #{row.token}", ctx)
    assert_receive {:skills_reply, deny_reply}
    assert deny_reply =~ "won't suggest that again"
  end

  test "memory off names the dependency", ctx do
    memory = Application.get_env(:fermix_core, :memory, [])
    Application.put_env(:fermix_core, :memory, Keyword.put(memory, :enabled, false))

    assert :ok = dispatch("/skills review", ctx)
    assert_receive {:skills_reply, reply}
    assert reply =~ "requires memory persistence"
  end

  # M106 §8: a proposal bound to the Fermix app waits on an approval card
  # there (`SkillCuration.AppCard`), which a tap answers by these commands. An
  # app keeps an answered card waiting until it is told how it ended, so every
  # answer typed in the app ends its card, on the Mac and the phones.
  describe "a proposal's card in the Fermix app" do
    setup do
      test_pid = self()
      previous = Application.fetch_env(:fermix_channels, :companion_approvals)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:fermix_channels, :companion_approvals, value)
          :error -> Application.delete_env(:fermix_channels, :companion_approvals)
        end
      end)

      store =
        start_supervised!(
          {Approvals,
           name: nil,
           schedule: fn _message, _delay_ms -> make_ref() end,
           announce: fn profile, event, audience ->
             send(test_pid, {:announced, profile, event, audience})
             :ok
           end}
        )

      Application.put_env(:fermix_channels, :companion_approvals, store)
      :ok
    end

    test "an answer in the app ends its card on the Mac and the phones", ctx do
      approved = app_proposal!(ctx, "companion", %{})

      assert :ok =
               dispatch("/skills approve #{approved.token}", ctx,
                 channel: "mobile",
                 chat_id: "main"
               )

      assert_receive {:skills_reply, ack}
      assert ack =~ "drafting invoice_chase"
      assert_card_ended(approved.token, "approved")
      assert_receive {:skills_reply, _outcome}, 2_000

      denied = app_proposal!(ctx, "mobile", %{skill_name: "tide_tables"})

      assert :ok =
               dispatch("/skills deny #{denied.token}", ctx,
                 channel: "companion",
                 chat_id: "main"
               )

      assert_receive {:skills_reply, _noted}
      assert_card_ended(denied.token, "denied")
      refute_received {:skills_echo, _approval_id}
    end

    test "an answer the engine refuses ends the card too, as what became of the proposal", ctx do
      answered = app_proposal!(ctx, "companion", %{})
      {:ok, _row} = Proposals.decline(answered.token, DateTime.utc_now(), repo: ctx.repo)

      assert :ok =
               dispatch("/skills approve #{answered.token}", ctx,
                 channel: "mobile",
                 chat_id: "main"
               )

      assert_receive {:skills_reply, refusal}
      assert refusal =~ "no longer pending"
      assert_card_ended(answered.token, "denied")

      assert :ok = dispatch("/skills deny NOSUCHTOKEN", ctx, channel: "mobile", chat_id: "main")
      assert_receive {:skills_reply, "Unknown proposal token."}
      assert_card_ended("NOSUCHTOKEN", "expired")

      # Not answered at all (curation is off): the card ends, and comes again
      # after the next hello while its proposal waits.
      Application.put_env(:fermix_core, :skill_curation, enabled: false)
      waiting = app_proposal!(ctx, "companion", %{skill_name: "quay_lights"})

      assert :ok =
               dispatch("/skills approve #{waiting.token}", ctx,
                 channel: "mobile",
                 chat_id: "main"
               )

      assert_receive {:skills_reply, disabled}
      assert disabled =~ "disabled in config"
      assert_card_ended(waiting.token, "expired")

      assert {:ok, %{status: "pending"}} =
               Repo.get_skill_curation_proposal(waiting.token, server: ctx.repo)
    end

    # An approval the engine took and then could not carry out leaves the
    # proposal failed: its card ends as an answer the engine did not take,
    # which the reply explains, never as approved.
    test "an approval that fails ends its card as expired, never as approved", ctx do
      in_use = archive_proposal!(ctx, "weekly_review")

      {:ok, _} =
        Proposals.stamp_origin(in_use.token, "companion", "main", @stamped, repo: ctx.repo)

      bound_job!(ctx, "weekly", "weekly_review", %{})

      gone = archive_proposal!(ctx, "gone_skill")
      {:ok, _} = Proposals.stamp_origin(gone.token, "mobile", "main", @stamped, repo: ctx.repo)
      FermixTestSupport.SafeRm.rm_rf!(Path.join(ctx.skills_root, "gone_skill"))

      for {row, said} <- [
            {in_use, "Not archived: weekly_review is the skill of the scheduled job"},
            {gone, "Approve failed: not_found"}
          ] do
        assert :ok =
                 dispatch("/skills approve #{row.token}", ctx, channel: "mobile", chat_id: "main")

        assert_receive {:skills_reply, reply}
        assert reply =~ said
        assert_card_ended(row.token, "expired")

        assert {:ok, %{status: "failed"}} =
                 Repo.get_skill_curation_proposal(row.token, server: ctx.repo)
      end
    end

    test "an answer typed in a chat tells the app nothing", ctx do
      row = insert_proposal!(ctx, %{})
      {:ok, _} = Proposals.stamp_origin(row.token, "telegram", "chat-1", @stamped, repo: ctx.repo)

      assert :ok = dispatch("/skills deny #{row.token}", ctx)
      assert_receive {:skills_reply, denied}
      assert denied =~ "won't suggest that again"
      refute_received {:announced, _profile, _event, _audience}
    end
  end

  defp app_proposal!(ctx, stamped_on, overrides) do
    row =
      insert_proposal!(
        ctx,
        Map.put_new(overrides, :task_signature, "sig-#{System.unique_integer([:positive])}")
      )

    {:ok, _} = Proposals.stamp_origin(row.token, stamped_on, "main", @stamped, repo: ctx.repo)
    row
  end

  defp assert_card_ended(token, outcome) do
    approval_id = Output.approval_id(:skill, token)

    assert_receive {:announced, "main",
                    %{
                      "t" => "approval_resolved",
                      "approval_id" => ^approval_id,
                      "outcome" => ^outcome
                    }, :all},
                   2_000
  end
end
