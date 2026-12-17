defmodule FermixCore.Coding.BriefRecallTest do
  use ExUnit.Case, async: true
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Coding.BriefBatch
  alias FermixCore.Coding.BriefRecall
  alias FermixCore.Tools.CodingBrief
  import FermixTestSupport.CodeBriefs

  setup do
    c = start!() |> select()
    observe(c, 1)
    assert {:ok, %{saved: 1}} = BriefBatch.run(at(c, 500))

    context = %{
      source_trust: :operator,
      agent_name: "main",
      channel: "mobile",
      computer_use_origin: :interactive,
      harness_continuation_depth: 0,
      memory_repo: c.s.repo,
      ordered_routes: [{c.key, []}],
      outside_sources: MapSet.new(),
      session_id: "brief_#{System.unique_integer([:positive])}"
    }

    msg = %{
      app_owner: {:phone, "phone"},
      channel: "mobile",
      content: "Where did Checkout land?",
      metadata: %{mobile_request_type: "msg"}
    }

    Map.merge(c, %{ctx: context, msg: msg})
  end

  test "only a verified private first-party turn with every provider approved can see a brief",
       c do
    other = %{c.key | base_url: "https://unapproved.invalid"}

    for override <- [
          %{source_trust: :guest},
          %{chat_type: "group"},
          %{computer_use_origin: :voice},
          %{computer_use_origin: :unattended},
          %{subagent_depth: 1},
          %{skill_depth: 1},
          %{harness_continuation_depth: 1},
          %{agent_name: "worker"},
          %{channel: "telegram"},
          %{ordered_routes: [{c.key, []}, {other, []}]},
          %{ordered_routes: []}
        ] do
      context = Map.merge(c.ctx, override)
      assert {nil, ^context} = BriefRecall.prepare(c.msg, context, c.opts)
      refute CodingBrief.advertise?(context)
      assert {:ok, %{success: false}} = CodingBrief.execute(%{}, context)
    end

    for message <- [
          Map.delete(c.msg, :app_owner),
          %{c.msg | metadata: %{}},
          %{c.msg | channel: "discord"}
        ] do
      assert {nil, ctx} = BriefRecall.prepare(message, c.ctx, c.opts)
      refute CodingBrief.advertise?(ctx)
    end

    desktop = %{
      channel: "companion",
      app_owner: :desktop,
      metadata: %{companion_request_type: "msg", caller: :independent},
      content: "Checkout"
    }

    assert {note, _} = BriefRecall.prepare(desktop, %{c.ctx | channel: "companion"}, c.opts)
    assert note =~ "Delay the rollout."
    refute inspect(note) =~ c.dir

    assert {nil, _} =
             BriefRecall.prepare(
               put_in(desktop.metadata.caller, :daemon_descendant),
               %{c.ctx | channel: "companion"},
               c.opts
             )
  end

  test "a shared label in an ordinary personal request does not disable tools or expose a brief",
       c do
    for text <- [
          "Remind me to ask for late checkout.",
          "Buy some milk at checkout.",
          "When is hotel checkout?"
        ] do
      assert {nil, ctx} = BriefRecall.prepare(%{c.msg | content: text}, c.ctx, c.opts)
      refute BriefRecall.exposed?(ctx)
      assert CodingBrief.advertise?(ctx)
    end
  end

  test "brief reads run with their own deadline outside the owner turn", c do
    owner = self()

    assert {note, _} =
             BriefRecall.prepare(
               c.msg,
               c.ctx,
               Keyword.put(c.opts, :enabled?, fn ->
                 send(owner, {:lookup_pid, self()})
                 true
               end)
             )

    assert note =~ "Delay the rollout."
    assert_receive {:lookup_pid, pid}
    refute pid == owner
  end

  test "the note is bounded and attributed, unrelated questions get no note and no outside content",
       c do
    assert {note, ctx} = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    assert String.length(note) <= 1200 and UntrustedContent.framed?(note)
    assert note =~ "Delay the rollout." and note =~ "Agent"
    assert BriefRecall.exposed?(ctx)

    assert {nil, unrelated} =
             BriefRecall.prepare(%{c.msg | content: "Who is coming to lunch?"}, c.ctx, c.opts)

    refute BriefRecall.exposed?(unrelated)
    assert CodingBrief.advertise?(unrelated)
    capability = Builtin.from_tool_module(CodingBrief)
    assert capability.policy_class == :read_only
    assert capability.metadata.private_result?
    assert Builtin.private_result?("coding_brief")
    refute Builtin.private_result?("memory_recall")
    refute Builtin.private_turn?(unrelated)
    assert Builtin.private_turn?(ctx)
    assert UntrustedContent.external?(capability)
    assert UntrustedContent.outside_source(capability) == {:tool, "coding_brief"}
    assert {:ok, %{success: true, output: text}} = CodingBrief.execute(%{}, unrelated)
    assert text =~ "Delay the rollout."
    refute text =~ c.source.account_id
    assert {:ok, %{success: false}} = CodingBrief.execute(%{"path" => "/tmp"}, unrelated)
  end

  test "a correction or forgetting during a personal turn invalidates the in-flight answer", c do
    {_, ctx} = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    assert {:ok, %{rows: [row]}} = call(c, "list")

    edit = %{
      "task_id" => row["task_id"],
      "expected_rev" => row["revision"],
      "text" => "We will decide on Friday."
    }

    assert {:ok, %{revision: rev}} = call(c, "correct", edit)

    assert {:error, :brief_revoked} =
             BriefRecall.finish(ctx, %{outside_sources: ctx.outside_sources})

    {latest, ctx} = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    assert latest =~ "We will decide on Friday."
    assert {:ok, _} = call(c, "forget", %{"task_id" => row["task_id"], "expected_rev" => rev})
    assert {:error, :brief_revoked} = BriefRecall.authorize(ctx)
  end

  test "sensitive provider options discard streaming and prevent an unapproved actual endpoint",
       c do
    {_, ctx} = BriefRecall.prepare(c.msg, c.ctx, c.opts)

    assert {:error, :brief_revoked} =
             BriefRecall.provider_options(ctx, %{c.key | model: "another"}, [])

    assert {:ok, opts} =
             BriefRecall.provider_options(ctx, c.key,
               conversation_ref: "prev",
               stream_callback: fn _ -> :ok end
             )

    assert opts == [agent: "code_brief_reply"]
    refute CodingBrief.advertise?(%{ctx | channel: "discord"})
  end

  test "asking what the owner decided for a named project recalls the correction even when it is settled",
       c do
    assert {:ok, %{rows: [row]}} = call(c, "list")

    correction = %{
      "task_id" => row["task_id"],
      "expected_rev" => row["revision"],
      "text" => "Hold report exports for five days to check the archive."
    }

    assert {:ok, _} = call(c, "correct", correction)

    question = %{c.msg | content: "What did I decide for Checkout and why? Use the Code update."}
    assert {note, ctx} = BriefRecall.prepare(question, c.ctx, c.opts)
    assert BriefRecall.exposed?(ctx)
    assert note =~ correction["text"]
    refute note =~ "Delay the rollout."
  end

  test "an outstanding decision can surface on a general project follow-up, without flooding unrelated chat",
       c do
    assert {:ok, %{rows: [row]}} = call(c, "list")

    edit = %{
      "task_id" => row["task_id"],
      "expected_rev" => row["revision"],
      "text" => "Need to choose the rollout date."
    }

    assert {:ok, _} = call(c, "correct", edit)

    assert {note, _} =
             BriefRecall.prepare(
               %{c.msg | content: "Which project decisions are waiting for me?"},
               c.ctx,
               c.opts
             )

    unrelated = %{c.msg | content: "What did I decide about the dress code for lunch?"}
    assert {nil, ctx} = BriefRecall.prepare(unrelated, c.ctx, c.opts)
    refute BriefRecall.exposed?(ctx)

    assert note =~ "Need to choose the rollout date."

    assert {nil, _} =
             BriefRecall.prepare(%{c.msg | content: "What is the weather?"}, c.ctx, c.opts)
  end

  test "a stale snapshot grants no lookup after revocation or a later re-enable", c do
    assert {_, ctx} = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    assert :ok = BriefRecall.authorize(ctx)
    assert {:ok, _} = call(c, "exclude", %{"expected_rev" => 1})
    assert {:error, :brief_revoked} = BriefRecall.authorize(ctx)
    refute CodingBrief.advertise?(ctx)
    assert {:ok, %{success: false}} = CodingBrief.execute(%{}, ctx)
    _ = select(c, 2)
    assert {:error, :brief_revoked} = BriefRecall.authorize(ctx)
  end
end
