defmodule FermixCore.Coding.BriefRecallTest do
  use ExUnit.Case, async: true
  alias FermixCore.AgentLoop
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Coding.Home.BriefBatch
  alias FermixCore.Coding.Home.BriefRecall
  alias FermixCore.Tools.CodingBrief
  import FermixTestSupport.CodeBriefs

  @read {:tool, "coding_brief"}

  setup do
    c = start!() |> select()
    observe(c, 1)
    assert {:ok, %{saved: 1}} = BriefBatch.run(at(c, 500))
    Map.merge(c, turn(c))
  end

  defp turn(c) do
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

    %{ctx: context, msg: msg}
  end

  # The turn as the agent loop leaves it once the lookup's result entered it.
  defp read(ctx), do: Map.update!(ctx, :outside_sources, &MapSet.put(&1, @read))

  defp lookup(ctx, args \\ %{}) do
    assert {:ok, %{success: true, output: text}} = CodingBrief.execute(args, ctx)
    text
  end

  test "only a verified private first-party turn with every provider approved can read a brief",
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
      assert ^context = BriefRecall.prepare(c.msg, context, c.opts)
      refute CodingBrief.advertise?(context)
      assert {:ok, %{success: false}} = CodingBrief.execute(%{}, context)
    end

    for message <- [
          Map.delete(c.msg, :app_owner),
          %{c.msg | metadata: %{}},
          %{c.msg | channel: "discord"}
        ] do
      refute CodingBrief.advertise?(BriefRecall.prepare(message, c.ctx, c.opts))
    end

    desktop = %{
      channel: "companion",
      app_owner: :desktop,
      metadata: %{companion_request_type: "msg", caller: :independent},
      content: "Checkout"
    }

    ctx = BriefRecall.prepare(desktop, %{c.ctx | channel: "companion"}, c.opts)
    text = lookup(ctx, %{"project" => "Checkout"})
    assert text =~ "Delay the rollout."
    refute text =~ c.dir

    daemon = put_in(desktop.metadata.caller, :daemon_descendant)

    refute CodingBrief.advertise?(
             BriefRecall.prepare(daemon, %{c.ctx | channel: "companion"}, c.opts)
           )
  end

  test "naming a shared project never makes a turn private before the agent reads a summary",
       c do
    for text <- [
          "Remind me Friday to review the Checkout build.",
          "Where did Checkout land?",
          "Which project decisions are waiting for me?",
          "Buy some milk at checkout."
        ] do
      ctx = BriefRecall.prepare(%{c.msg | content: text}, c.ctx, c.opts)
      refute BriefRecall.exposed?(ctx)
      refute Builtin.private_turn?(ctx)
      assert CodingBrief.advertise?(ctx)
    end
  end

  defmodule NoCall do
    def chat(_, _, opts) do
      send(Keyword.fetch!(opts, :test), :provider_called)
      {:ok, %{content: "", tool_calls: [], provider_state: %{}, usage: %{}, model: "fixture"}}
    end

    def supports_streaming?, do: false
  end

  test "a turn holding a summary without its provider check never reaches a provider", c do
    context = Map.merge(read(c.ctx), %{agent_name: "main", conversation_key: :brief})

    assert {:error, reason} =
             AgentLoop.run(
               messages: [%{role: "user", content: "Where did Checkout land?"}],
               routes: [{c.key, [adapter: NoCall, test: self()]}],
               context: context
             )

    assert inspect(reason) =~ "private_scope_missing"
    refute_received :provider_called
  end

  test "brief reads run with their own deadline outside the owner turn", c do
    owner = self()

    enabled = fn ->
      send(owner, {:lookup_pid, self()})
      true
    end

    ctx = BriefRecall.prepare(c.msg, c.ctx, Keyword.put(c.opts, :enabled?, enabled))
    assert lookup(ctx) =~ "Delay the rollout."
    assert_receive {:lookup_pid, pid}
    refute pid == owner
  end

  test "the lookup is attributed and marks what it read as private outside content", c do
    ctx = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    text = lookup(ctx)
    assert text =~ "Delay the rollout." and text =~ "Agent"
    refute text =~ c.source.account_id
    capability = Builtin.from_tool_module(CodingBrief)
    assert capability.policy_class == :read_only
    assert capability.metadata.private_result?
    assert Builtin.private_result?("coding_brief")
    refute Builtin.private_result?("memory_recall")
    refute Builtin.private_turn?(ctx)
    assert Builtin.private_turn?(read(ctx))
    assert UntrustedContent.external?(capability)
    assert UntrustedContent.outside_source(capability) == @read
    assert {:ok, %{success: false}} = CodingBrief.execute(%{"path" => "/tmp"}, ctx)
  end

  test "a correction or forgetting during a personal turn invalidates the in-flight answer", c do
    ctx = read(BriefRecall.prepare(c.msg, c.ctx, c.opts))
    assert {:ok, %{"rows" => [row]}} = call(c, "list")

    edit = %{
      "task_id" => row["task_id"],
      "expected_rev" => row["revision"],
      "text" => "We will decide on Friday."
    }

    assert {:ok, %{"revision" => rev}} = call(c, "correct", edit)

    assert {:error, :brief_revoked} =
             BriefRecall.finish(ctx, %{outside_sources: ctx.outside_sources})

    ctx = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    assert lookup(ctx) =~ "We will decide on Friday."
    assert {:ok, _} = call(c, "forget", %{"task_id" => row["task_id"], "expected_rev" => rev})
    assert {:error, :brief_revoked} = BriefRecall.authorize(ctx)
  end

  test "sensitive provider options discard streaming and prevent an unapproved actual endpoint",
       c do
    ctx = read(BriefRecall.prepare(c.msg, c.ctx, c.opts))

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

  test "asking for a named project recalls the owner's correction in place of the older brief",
       c do
    assert {:ok, %{"rows" => [row]}} = call(c, "list")

    correction = %{
      "task_id" => row["task_id"],
      "expected_rev" => row["revision"],
      "text" => "Hold report exports for five days to check the archive."
    }

    assert {:ok, _} = call(c, "correct", correction)
    text = lookup(BriefRecall.prepare(c.msg, c.ctx, c.opts), %{"project" => "checkout"})
    assert text =~ correction["text"]
    refute text =~ "Delay the rollout."
  end

  test "a dated brief stays visible, with its gap shown, while newer activity waits for a summary",
       c do
    observe(c, 1, "Ship the March build.", c.now + 600)
    text = lookup(BriefRecall.prepare(c.msg, c.ctx, c.opts))
    assert text =~ "Delay the rollout."
    assert text =~ DateTime.to_iso8601(DateTime.from_unix!(c.now + 500))
    assert text =~ "Newer activity is not summarized yet."
    refute text =~ "Ship the March build."
  end

  test "a lookup across more shared projects than it reads names the ones it left out" do
    labels = ~w(Checkout Alder Birch Cedar Larch Rowan)
    c = start!(labels)

    for {label, n} <- Enum.with_index(labels, 1) do
      p = project(c, label) |> select()
      observe(p, n, "Plan the #{label} launch.")
    end

    assert {:ok, %{saved: 4}} = BriefBatch.run(at(c, 900))
    assert {:ok, %{saved: 2}} = BriefBatch.run(at(c, 1_000))
    c = Map.merge(c, turn(c))
    text = lookup(BriefRecall.prepare(c.msg, c.ctx, c.opts))
    shown = Enum.filter(labels, &(text =~ "Plan the #{&1} launch."))
    left = labels -- shown
    assert length(shown) == 4
    assert text =~ "Not read in this lookup: " <> Enum.join(Enum.sort(left), ", ")

    for label <- left do
      assert lookup(BriefRecall.prepare(c.msg, c.ctx, c.opts), %{"project" => label}) =~
               "Plan the #{label} launch."
    end
  end

  test "a stale snapshot grants no lookup after revocation or a later re-enable", c do
    ctx = BriefRecall.prepare(c.msg, c.ctx, c.opts)
    assert :ok = BriefRecall.authorize(ctx)
    assert {:ok, _} = call(c, "exclude", %{"expected_rev" => 1})
    assert {:error, :brief_revoked} = BriefRecall.authorize(ctx)
    refute CodingBrief.advertise?(ctx)
    assert {:ok, %{success: false}} = CodingBrief.execute(%{}, ctx)
    _ = select(c, 2)
    assert {:error, :brief_revoked} = BriefRecall.authorize(ctx)
  end
end
