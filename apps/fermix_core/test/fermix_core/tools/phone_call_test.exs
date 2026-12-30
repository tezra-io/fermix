defmodule FermixCore.Tools.PhoneCallTest do
  # The tool is called through `execute/2` directly, against a stand-in
  # Manager process of the test's own, and through `Capability.execute/3` for
  # the access gate's half. Every global it reads is a context seam, and every
  # exec event assertion pins the test's own session id.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Agents.RequestIdentity
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.AccessGate.Pending
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.Manager
  alias FermixCore.PhoneCalls.Prompt
  alias FermixCore.PhoneCalls.Readiness
  alias FermixCore.PhoneCalls.Report
  alias FermixCore.Tools.PhoneCall
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry
  alias FermixTestSupport.TelemetryCapture

  # Every name, number and id here is invented.
  @t0 ~U[2031-03-04 15:00:00.000000Z]
  @caller "+14155550142"
  # The tool's schema as the model is offered it, measured (the budget test).
  @schema_budget_bytes 3_709
  @token "TOKEN-PC"

  # A stand-in for `PhoneCalls.Manager`: it answers the two calls the tool
  # makes and tells the test what it was asked.
  defmodule StubManager do
    use GenServer

    def start_link({test, reply}), do: GenServer.start_link(__MODULE__, {test, reply})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:start_call, request}, _from, {test, reply} = state) do
      send(test, {:start_call, request})
      {:reply, reply, state}
    end

    def handle_call({:cancel, call_id, owner_id}, _from, {test, _reply} = state) do
      send(test, {:cancel, call_id, owner_id})
      {:reply, {:ok, :stopping}, state}
    end
  end

  # A Manager that exits under the call, as one that crashed does: it has a
  # clause for no request the tool makes, and its supervisor restarts it.
  defmodule ExitingManager do
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(:never_asked, _from, state), do: {:reply, :ok, state}
  end

  # A worker no test here starts: the real Manager below only boots.
  defmodule NeverStarted do
    def start_link(_args), do: {:error, :never_started_here}
    def cancel(_pid, _why), do: :ok
    def prompt_version(_profile), do: "phone-test-1"
  end

  # A store that tells the test it was asked, and answers that it is off.
  defmodule TrapRepo do
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_call(request, _from, test) do
      send(test, {:repo_asked, request})
      {:reply, {:error, :disabled}, test}
    end
  end

  setup do
    sid = "main-phone-#{System.unique_integer([:positive])}"
    TelemetryCapture.attach([[:fermix, :tool, :exec]], session_id: sid)

    started = {:ok, %{call_id: "pc_0a1b2c3d4e5f", state: "admitted", reused: false}}
    manager = start_supervised!({StubManager, {self(), started}})

    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-phone-tool-#{unique}.db")
    repo = :"phone_tool_repo_#{unique}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{sid: sid, request_id: RequestIdentity.mint(), manager: manager, repo: repo}
  end

  defp enabled, do: %Config{enabled: true, voice: "marin", caller_number: @caller}
  defp disabled, do: %Config{enabled: false, voice: "marin", caller_number: @caller}

  defp owner_turn(ctx, extra \\ %{}) do
    Map.merge(
      %{
        agent_name: "main",
        session_id: ctx.sid,
        request_id: ctx.request_id,
        conversation_key: {"telegram", "40017", :root},
        source_trust: :operator,
        computer_use_origin: :interactive,
        chat_type: "private",
        outside_sources: MapSet.new(),
        memory_owner_id: "default",
        memory_repo: ctx.repo,
        phone_call_manager: ctx.manager,
        phone_call_readiness: fn -> :ready end,
        phone_call_config: &enabled/0,
        phone_call_now: fn -> @t0 end
      },
      extra
    )
  end

  defp brief(overrides) do
    Map.merge(
      %{
        "destination" => "+12125550101",
        "destination_kind" => "business",
        "number_source" => "The bistro's own website.",
        "contact_name" => "Calloway Bistro",
        "timezone" => "America/New_York",
        "goal" => "Ask for a table for two on Saturday at 19:30.",
        "completion_criteria" => ["The host confirms a table for two at 19:30."]
      },
      overrides
    )
  end

  defp start_args(overrides \\ %{}), do: %{"action" => "start", "brief" => brief(overrides)}

  defp decoded({:ok, %{success: true, output: output}}), do: Jason.decode!(output)
  defp refusal({:ok, %{success: false, error: error}}), do: error

  describe "start" do
    test "hands the Manager the brief and the server's own evidence; accepted, not answered",
         ctx do
      result = PhoneCall.execute(start_args(), owner_turn(ctx))

      assert_receive {:start_call, request}
      assert %Brief{contact_name: "Calloway Bistro", caller_number: @caller} = request.brief
      assert request.brief_hash == Brief.hash(request.brief)
      assert request.request_id == ctx.request_id
      assert request.parent_session == ctx.sid
      assert request.owner_id == "default"
      assert request.operation == "phone_call.start"
      assert request.authorization == "direct"
      assert request.snapshot.origin_kind == "chat"
      assert request.snapshot.destination == "40017"

      assert %{"call_id" => "pc_0a1b2c3d4e5f", "status" => "accepted", "state" => "admitted"} =
               body = decoded(result)

      assert body["detail"] =~ "has not been answered"
      assert body["detail"] =~ "comes back into this conversation"
    end

    test "a turn with no request identity of its own dials nothing", ctx do
      for request_id <- [nil, ctx.sid, "req_0a1b"] do
        turn = owner_turn(ctx, %{request_id: request_id})

        assert refusal(PhoneCall.execute(start_args(), turn)) =~
                 "no request identity to authorize a call"
      end

      refute_received {:start_call, _request}
    end

    test "a call the owner confirmed through the access gate is recorded as confirmed", ctx do
      context = owner_turn(ctx, %{access_gate: "confirmed", access_intent: "intent-41"})
      PhoneCall.execute(start_args(), context)

      assert_receive {:start_call, %{authorization: "confirmed", access_intent: "intent-41"}}
    end

    test "a voice turn's result goes to the owner's own inbox, frozen before admission", ctx do
      inbox = [owner_inbox: [jobs_config: [], configured_owners: %{"telegram" => "40017"}]]

      context =
        owner_turn(ctx, %{computer_use_origin: :voice, phone_call_snapshot_opts: inbox})

      body = decoded(PhoneCall.execute(start_args(), context))

      assert_receive {:start_call, %{snapshot: %{origin_kind: "voice", delivery_mode: "channel"}}}
      assert body["detail"] =~ "private inbox"
    end

    test "a voice turn with no owner inbox is refused before admission", ctx do
      none = [owner_inbox: [jobs_config: [], configured_owners: %{}]]

      context =
        owner_turn(ctx, %{computer_use_origin: :voice, phone_call_snapshot_opts: none})

      assert refusal(PhoneCall.execute(start_args(), context)) =~ "private chat"
      refute_received {:start_call, _request}
    end

    test "a private individual is refused, says why, and uses no attempt", ctx do
      text =
        refusal(
          PhoneCall.execute(
            start_args(%{"destination_kind" => "private_individual"}),
            owner_turn(ctx)
          )
        )

      assert text =~ "private"
      assert text =~ "no attempt was used"
      refute_received {:start_call, _request}
    end

    test "a brief carrying a server-owned field is refused, never taken as proof", ctx do
      text = refusal(PhoneCall.execute(start_args(%{"approved" => true}), owner_turn(ctx)))

      assert text =~ "server_owned_field"
      refute_received {:start_call, _request}
    end

    test "a missing brief, setup or switch is refused before the Manager", ctx do
      assert refusal(PhoneCall.execute(%{"action" => "start"}, owner_turn(ctx))) =~
               "brief: missing"

      needs =
        owner_turn(ctx, %{phone_call_readiness: fn -> {:needs_setup, [:sip_password_missing]} end})

      assert refusal(PhoneCall.execute(start_args(), needs)) =~
               "password of the Telnyx connection"

      off = owner_turn(ctx, %{phone_call_readiness: fn -> :disabled end})

      assert refusal(PhoneCall.execute(start_args(), off)) =~
               "Phone calls are turned off in Settings, Phone calls."

      refute_received {:start_call, _request}
    end

    # A holder whose row is not read names no bound of its own.
    test "the Manager's refusal is named", ctx do
      held = {:error, {:slot_held, "pc_ffffffffffff"}}
      busy = start_supervised!({StubManager, {self(), held}}, id: :busy_manager)

      {text, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          refusal(PhoneCall.execute(start_args(), owner_turn(ctx, %{phone_call_manager: busy})))
        end)

      assert text =~ "pc_ffffffffffff"
      assert text =~ "until the owner confirms it ended. Check it with status."
      assert text =~ "Nothing was dialed"
    end

    # The call holding the slot is said by its own row's bound
    # (`Report.slot_limit/1`), never the engine the section names now.
    test "the call holding the slot names its own bound", ctx do
      for {profile_id, bound} <- [
            {"telnyx_credential_v1", "OpenAI's own limit on a call passes"},
            {"telnyx_credential_grok_v1", "Telnyx's own limit on a call with no sound passes"}
          ] do
        holder = seed_call!(ctx, "default", CarrierProfile.fetch!(profile_id))
        held = {:error, {:slot_held, holder}}
        busy = start_supervised!({StubManager, {self(), held}}, id: {:held_by, profile_id})
        turn = owner_turn(ctx, %{phone_call_manager: busy})

        assert refusal(PhoneCall.execute(start_args(), turn)) ==
                 "Another call, #{holder}, holds the one call Fermix places at a time until it " <>
                   "ends, or, if its termination is unconfirmed, until the owner confirms it " <>
                   "ended or #{bound}. Check it with status. Nothing was dialed and no attempt " <>
                   "was used."

        {:ok, _row} = Ledger.terminalize(holder, "failed", %{ended_at: @t0}, server: ctx.repo)
      end
    end

    # The tool's own check judges the wiring the call manager hands its
    # calls (`Manager.transport_opts/1`), as admission does.
    @tag :tmp_dir
    test "a start is checked with the helper of the manager's own wiring", ctx do
      helper = Path.join(ctx.tmp_dir, "fermix-sip")
      File.write!(helper, "#!/bin/sh\n")

      grok = fn ->
        %Config{enabled: true, engine: "xai_realtime", voice: "eve", caller_number: @caller}
      end

      sentence = Readiness.sentence(:phone_helper_missing)

      for {path, missing?} <- [{helper, false}, {Path.join(ctx.tmp_dir, "none-here"), true}] do
        manager =
          boot_manager!(ctx, "wiring", call_args: %{transport_opts: [sip_helper_path: path]})

        turn =
          ctx
          |> owner_turn(%{phone_call_manager: manager, phone_call_config: grok})
          |> Map.delete(:phone_call_readiness)

        text = refusal(PhoneCall.execute(start_args(), turn))
        assert text =~ "Phone calls need setup: "
        assert String.contains?(text, sentence) == missing?, text
      end
    end

    # What the owner reads once they confirmed a start (`AccessGate`) is read
    # from the start's own answer, so it is tested on that answer.
    test "the owner who confirmed a start reads its answer in words, never its JSON", ctx do
      {:ok, accepted} = PhoneCall.execute(start_args(), owner_turn(ctx))

      assert PhoneCall.confirmed(accepted) ==
               {:ok,
                "The call was accepted as pc_0a1b2c3d4e5f, and Fermix is placing it now. Its " <>
                  "result will follow in the chat that asked for it."}

      again = {:ok, %{call_id: "pc_0a1b2c3d4e5f", state: "ringing", reused: true}}
      reused = start_supervised!({StubManager, {self(), again}}, id: :reused_manager)

      {:ok, repeat} =
        PhoneCall.execute(start_args(), owner_turn(ctx, %{phone_call_manager: reused}))

      assert PhoneCall.confirmed(repeat) ==
               {:ok,
                "This request had already started call pc_0a1b2c3d4e5f; no second call was placed."}

      held = {:error, {:slot_held, "pc_ffffffffffff"}}
      busy = start_supervised!({StubManager, {self(), held}}, id: :taken_meanwhile)

      {:ok, refused} =
        PhoneCall.execute(start_args(), owner_turn(ctx, %{phone_call_manager: busy}))

      assert PhoneCall.confirmed(refused) == {:error, refused.error}
      assert refused.error =~ "Nothing was dialed"
    end

    test "a brief too large for the call's prompt is refused with its size and the bound", ctx do
      bound = Prompt.bounds(CarrierProfile.default()).input
      big = {:error, {:prompt_too_large, :input, 30_123, bound}}
      large = start_supervised!({StubManager, {self(), big}}, id: :large_manager)

      text =
        refusal(PhoneCall.execute(start_args(), owner_turn(ctx, %{phone_call_manager: large})))

      assert text =~ "too long to give the call whole"
      assert text =~ "30123 bytes, past the #{bound}"
      assert text =~ "no attempt was used"
    end

    test "a start while Fermix is stopping is refused in words of its own", ctx do
      stopping =
        start_supervised!({StubManager, {self(), {:error, :engine_stopping}}}, id: :stopping)

      text =
        refusal(PhoneCall.execute(start_args(), owner_turn(ctx, %{phone_call_manager: stopping})))

      assert text =~ "Fermix is stopping"
      assert text =~ "Nothing was dialed"
    end
  end

  describe "the brief's schema" do
    # The brief's own fields: the struct's keys but the server's caller number.
    defp brief_fields,
      do: (Map.keys(Map.from_struct(Brief.__struct__())) -- [:caller_number]) |> Enum.sort()

    test "names exactly the brief's model-supplied fields, so the two cannot drift" do
      %{properties: %{brief: brief}} = PhoneCall.parameters()

      assert brief.properties |> Map.keys() |> Enum.sort() == brief_fields()
      assert brief.additionalProperties == false
    end

    test "requires exactly what the brief requires" do
      {:error, {:invalid_brief, problems}} =
        Brief.new(%{}, caller_number: @caller, now: @t0)

      missing = for {field, :missing} <- problems, do: Atom.to_string(field)
      %{properties: %{brief: brief}} = PhoneCall.parameters()

      assert Enum.sort(brief.required) == Enum.sort(missing)
    end

    test "states the brief's own bounds" do
      b = Brief.bounds()
      %{properties: %{brief: %{properties: p}}} = PhoneCall.parameters()

      assert p.goal.maxLength == b.goal_bytes
      assert p.contact_name.maxLength == b.contact_name_bytes
      assert p.on_behalf_of.maxLength == b.on_behalf_of_bytes
      assert p.number_source.maxLength == b.number_source_bytes
      assert p.timezone.maxLength == b.timezone_bytes
      assert p.opening_language.maxLength == b.language_bytes

      assert {p.completion_criteria.minItems, p.completion_criteria.maxItems} ==
               {1, b.completion_criteria}

      assert p.completion_criteria.items.maxLength == b.item_bytes
      assert p.must_not_commit.maxItems == b.list_items
      assert p.alternatives.maxItems == b.list_items
      assert p.shareable_facts.maxItems == b.shareable_facts
      assert p.shareable_facts.items.properties.label.maxLength == b.label_bytes
      assert p.shareable_facts.items.properties.value.maxLength == b.fact_value_bytes
      assert p.tool_grants.maxItems == b.tool_grants
      assert p.times.maxItems == b.times
      assert p.times.items.properties.label.maxLength == b.label_bytes
    end

    # The brief states the result, never a script: the call's own instructions
    # (`PhoneCalls.Prompt`) own how it opens and closes, so a brief that also
    # scripts them is heard twice on the line.
    test "the goal's description says what a goal is not, and who owns the rest" do
      %{properties: %{brief: %{properties: p}}} = PhoneCall.parameters()

      assert p.goal.description =~ "never what to say or in what order"

      for owned <- ["greet", "AI assistant", "whom it calls for", "right party", "goodbye"],
          do: assert(p.goal.description =~ owned, owned)

      assert p.goal.description =~ "none of that belongs here"
    end

    test "a criterion is one fact the person states, never a step or a note to the report" do
      %{properties: %{brief: %{properties: p}}} = PhoneCall.parameters()
      assert p.completion_criteria.description =~ "one fact per item"
      assert p.completion_criteria.description =~ "never a step"
      assert p.completion_criteria.description =~ "how to record"
    end

    test "whom the call is for has its own field, and the brief keeps every fact" do
      %{properties: %{brief: brief}} = PhoneCall.parameters()
      assert brief.properties.on_behalf_of.description =~ "Without it the call names no one"
      assert brief.properties.on_behalf_of.description =~ "never in the goal"
      assert brief.description =~ "every fact the call needs, each in the field that owns it"
    end

    test "the tool's schema stays inside its measured budget" do
      encoded =
        Jason.encode!(%{
          name: PhoneCall.name(),
          description: PhoneCall.description(),
          parameters: PhoneCall.parameters()
        })

      # Measured at 3,183 bytes before the brief's fields said what each is
      # not; that guidance (the goal is the result, never a script, a criterion
      # one fact, the calling-for name its own field, every fact in the field
      # that owns it) measured 526 bytes more: 3,709.
      assert byte_size(encoded) <= @schema_budget_bytes
    end

    test "a brief naming whom the call is for reaches the Manager", ctx do
      PhoneCall.execute(start_args(%{"on_behalf_of" => "Ada Quill"}), owner_turn(ctx))
      assert_receive {:start_call, %{brief: %Brief{on_behalf_of: "Ada Quill"}}}
    end
  end

  describe "who may use it" do
    test "only the owner's attended, top-level turn", ctx do
      for extra <- [
            %{source_trust: :guest},
            %{subagent_depth: 1},
            %{skill_depth: 1},
            %{computer_use_origin: :unattended},
            %{harness_continuation_depth: 1},
            %{conversation_key: {:scheduled_job, "job_1", "run_1"}, computer_use_origin: nil}
          ] do
        for args <- [start_args(), %{"action" => "status", "call_id" => "pc_0a1b2c3d4e5f"}] do
          text = refusal(PhoneCall.execute(args, owner_turn(ctx, extra)))
          assert text =~ "only when the owner asks", inspect(extra)
        end
      end

      refute_received {:start_call, _request}
    end
  end

  describe "status and cancel" do
    test "status reads the owner's own call; another owner's is not found", ctx do
      call_id = seed_call!(ctx, "default")

      body =
        decoded(PhoneCall.execute(%{"action" => "status", "call_id" => call_id}, owner_turn(ctx)))

      assert body["call_id"] == call_id
      assert body["state"] == "admitted"
      # Not yet dialed, so it claims no charge.
      assert body["placed"] == "no"
      assert is_nil(body["usage"]["carrier_charges"])

      other = owner_turn(ctx, %{memory_owner_id: "someone-else"})

      assert refusal(PhoneCall.execute(%{"action" => "status", "call_id" => call_id}, other)) =~
               "No phone call"
    end

    # The stop's one sentence set (`PhoneCalls.Report`), the apps' too, by the
    # call's row as it reads after the stop.
    test "cancel asks the Manager to stop and says what happened at the call's stage", ctx do
      for {session, said} <- [
            {"sess_invented_tool_1", "Fermix asked OpenAI to end the call."},
            {nil, "The call is still being placed, so Fermix ends it as soon as OpenAI"}
          ] do
        id = seed_call!(ctx, "default")
        {:ok, _row} = Ledger.claim_dispatch(id, CarrierProfile.default(), @t0, server: ctx.repo)
        if session, do: {:ok, _row} = Ledger.record_session(id, session, @t0, server: ctx.repo)

        body =
          decoded(PhoneCall.execute(%{"action" => "cancel", "call_id" => id}, owner_turn(ctx)))

        assert_receive {:cancel, ^id, "default"}
        assert body["status"] == "stopping"
        assert String.starts_with?(body["detail"], said), body["detail"]
        refute body["detail"] =~ "provider"
        # One call at a time: this one ends before the next is seeded.
        {:ok, _row} = Ledger.terminalize(id, "failed", %{ended_at: @t0}, server: ctx.repo)
      end
    end

    # The Manager finds the call over; one whose end is unresolved says so and
    # names both ways out, as the apps' Stop says for it.
    test "cancel of an unresolved call says its end is unresolved, not that it ended", ctx do
      id = seed_unresolved!(ctx)
      manager = boot_manager!(ctx, "cancel")
      turn = owner_turn(ctx, %{phone_call_manager: manager, phone_call_now: fn -> @t0 end})

      text = refusal(PhoneCall.execute(%{"action" => "cancel", "call_id" => id}, turn))
      {:ok, row} = Ledger.get(id, server: ctx.repo)

      assert text == Report.stop_refusal(row, @t0)
      assert text =~ "whether it was placed is unknown"
      assert text =~ "It holds the call slot until it is confirmed ended"
      refute text =~ "already ended"
    end

    # The owner's word that it ended is not taken while the call it dialed
    # could still be placed: what the tool says of the call says not yet, and
    # from when, and stops saying it once that has passed.
    test "an unresolved call that could still be placed says not yet, and from when", ctx do
      id = seed_unresolved!(ctx)
      manager = boot_manager!(ctx, "not-yet")
      opens_at = DateTime.add(@t0, Limits.max_create_wait_ms(), :millisecond)
      not_yet = " " <> Report.release_not_yet(opens_at)
      turn = &owner_turn(ctx, %{phone_call_manager: manager, phone_call_now: fn -> &1 end})
      status = &decoded(PhoneCall.execute(%{"action" => "status", "call_id" => id}, &1))
      cancel = &refusal(PhoneCall.execute(%{"action" => "cancel", "call_id" => id}, &1))

      early = turn.(DateTime.add(@t0, 10, :second))
      assert String.ends_with?(status.(early)["uncertainty"], not_yet)
      assert String.ends_with?(cancel.(early), not_yet)

      later = turn.(opens_at)
      refute status.(later)["uncertainty"] =~ "Not yet"
      refute cancel.(later) =~ "Not yet"
    end

    # A call that was placed cannot still be placed, so nothing the tool says
    # of it says not yet, whether or not the store kept its session's id.
    for {kept?, said} <- [{true, "recorded"}, {false, "refused by the store"}] do
      test "a placed call whose end is unconfirmed, its session id #{said}, never says not yet",
           ctx do
        id = seed_call!(ctx, "default")
        opts = [server: ctx.repo]
        {:ok, _row} = Ledger.claim_dispatch(id, CarrierProfile.default(), @t0, opts)
        if unquote(kept?), do: {:ok, _row} = Ledger.record_session(id, "sess_placed_2", @t0, opts)
        {:ok, _row} = Ledger.terminalize(id, "closure_unconfirmed", %{ended_at: @t0}, opts)

        manager = boot_manager!(ctx, "placed")
        early = DateTime.add(@t0, 10, :second)
        turn = owner_turn(ctx, %{phone_call_manager: manager, phone_call_now: fn -> early end})
        status = decoded(PhoneCall.execute(%{"action" => "status", "call_id" => id}, turn))
        cancel = refusal(PhoneCall.execute(%{"action" => "cancel", "call_id" => id}, turn))

        assert status["holds_call_slot"]
        assert status["uncertainty"] =~ "confirmed ended from the Telnyx portal"
        refute status["uncertainty"] =~ "Not yet"
        assert cancel =~ "holds the call slot"
        refute cancel =~ "Not yet"
      end
    end

    test "status and cancel need a call id and a known action", ctx do
      assert refusal(PhoneCall.execute(%{"action" => "status"}, owner_turn(ctx))) =~ "call_id"

      assert refusal(PhoneCall.execute(%{"action" => "redial"}, owner_turn(ctx))) =~
               "start, status or cancel"
    end
  end

  # A Manager that times out, restarts or crashed under the call exits its
  # caller: the tool answers in words, so the turn goes on, and the call is
  # still exactly one exec event. The log names the exit by its shape alone,
  # a crash's frames by arity, since the start's request carries the brief.
  describe "a Manager that exits under the call" do
    test "a start is answered as an error that says asking again is safe", ctx do
      gone = start_supervised!(ExitingManager, id: :exiting_on_start)
      turn = owner_turn(ctx, %{phone_call_manager: gone})

      {result, log} = with_log(fn -> PhoneCall.execute(start_args(), turn) end)

      assert {:ok, %{success: false, error: text}} = result
      assert text =~ "did not answer"
      assert text =~ "Asking again is safe"
      refute text =~ "Nothing was dialed"
      assert_exec_once("start")
      assert log =~ ~r/phone_call start: the call manager exited: \{:function_clause, /
      assert log =~ ":handle_call, 3,"
    end

    test "a cancel is answered as an error that says the call may still be going", ctx do
      gone = start_supervised!(ExitingManager, id: :exiting_on_cancel)
      turn = owner_turn(ctx, %{phone_call_manager: gone})
      args = %{"action" => "cancel", "call_id" => "pc_0a1b2c3d4e5f"}

      {result, log} = with_log(fn -> PhoneCall.execute(args, turn) end)

      assert {:ok, %{success: false, error: text}} = result
      assert text =~ "did not answer"
      assert text =~ "may not have been stopped"
      assert_exec_once("cancel")
      assert log =~ "phone_call cancel: the call manager exited"
    end
  end

  defp assert_exec_once(action) do
    assert_receive {:telemetry, [:fermix, :tool, :exec], _m,
                    %{tool: "phone_call", success: false, action: ^action}}

    refute_received {:telemetry, [:fermix, :tool, :exec], _m, _meta}
  end

  describe "telemetry" do
    test "one exec event per model call under the tool's name, refusals included", ctx do
      PhoneCall.execute(start_args(), owner_turn(ctx))

      assert_receive {:telemetry, [:fermix, :tool, :exec], _m,
                      %{tool: "phone_call", success: true} = meta}

      assert meta.action == "start"

      PhoneCall.execute(start_args(), owner_turn(ctx, %{source_trust: :guest}))

      assert_receive {:telemetry, [:fermix, :tool, :exec], _m,
                      %{tool: "phone_call", success: false}}

      refute_received {:telemetry, [:fermix, :tool, :exec], _m, _meta}
    end

    test "no number or brief reaches the exec metadata", ctx do
      PhoneCall.execute(start_args(), owner_turn(ctx))
      assert_receive {:telemetry, [:fermix, :tool, :exec], _m, meta}

      # The session's id is this test's own, whose digits can hold any three.
      printed = inspect(Map.drop(meta, [:output, :input, :session_id]))
      refute printed =~ "555"
      refute printed =~ "Calloway"
    end
  end

  describe "what the turn is offered" do
    test "advertised on the owner's attended turn while phone calls are on", ctx do
      assert PhoneCall.advertise?(owner_turn(ctx))
      refute PhoneCall.advertise?(owner_turn(ctx, %{source_trust: :guest}))
      refute PhoneCall.advertise?(owner_turn(ctx, %{harness_continuation_depth: 1}))
    end

    # Exactly while a call holds the one-call slot, as the Manager publishes
    # it at boot: an uncertain call holds it until its slot expires.
    test "while off, offered only while a call holds the slot, and never start", ctx do
      empty = boot_manager!(ctx, "empty")
      off = off_turn(ctx, empty, @t0)
      refute PhoneCall.advertise?(off)

      seed_unresolved!(ctx)
      held = boot_manager!(ctx, "held")
      assert PhoneCall.advertise?(off_turn(ctx, held, @t0))

      expires = DateTime.add(@t0, Limits.slot_hold_ms(CarrierProfile.default()), :millisecond)
      assert PhoneCall.advertise?(off_turn(ctx, held, DateTime.add(expires, -1, :second)))
      refute PhoneCall.advertise?(off_turn(ctx, held, expires))

      assert %{properties: %{action: %{enum: ["status", "cancel"]}} = props} =
               PhoneCall.dynamic_parameters(off)

      refute Map.has_key?(props, :brief)

      assert %{properties: %{action: %{enum: ["start", "status", "cancel"]}}} =
               PhoneCall.dynamic_parameters(owner_turn(ctx))
    end

    test "deciding whether to offer it never asks the store", ctx do
      {:ok, trap} = start_supervised({TrapRepo, self()})
      turn = owner_turn(ctx, %{phone_call_config: &disabled/0, memory_repo: trap})

      refute PhoneCall.advertise?(turn)
      assert PhoneCall.advertise?(owner_turn(ctx, %{memory_repo: trap}))
      refute_received {:repo_asked, _request}
    end
  end

  describe "the access gate" do
    setup ctx do
      registry = :"phone_caps_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: registry})
      pending = :"phone_pending_#{System.unique_integer([:positive])}"
      start_supervised!({Pending, name: pending})

      capability = %{Builtin.from_tool_module(PhoneCall) | executor: {__MODULE__, :ran, [self()]}}
      :ok = CapabilityRegistry.register(registry, capability)
      test = self()

      gate = %{
        capability_registry: registry,
        access_pending: pending,
        reply_fn: fn part -> send(test, {:reply, part}) end,
        approval_fn: fn request ->
          send(test, {:approval, request})
          {:ok, @token, :new}
        end
      }

      Map.merge(ctx, %{capability: capability, gate: gate})
    end

    test "the built-in is an effect outside the machine, never a host command", ctx do
      assert ctx.capability.metadata.external_effect?
      refute Map.has_key?(ctx.capability.metadata, :host_command?)
      assert AccessGate.gate_kind(ctx.capability, start_args()) == :external_effect
      assert ctx.capability.owner_only?
    end

    test "a start after outside content waits for the owner's confirmation of its brief", ctx do
      tainted =
        ctx |> owner_turn(Map.put(ctx.gate, :outside_sources, MapSet.new([{:tool, "web_fetch"}])))

      assert {:ok, %{success: false}} = Capability.execute(ctx.capability, start_args(), tainted)
      refute_received {:ran, _args}
      assert_received {:reply, {:approval_prompt, %{text: prompt, token: @token, ttl_s: 300}}}

      assert String.starts_with?(
               prompt,
               ~s|Call "Calloway Bistro" (a business) at +12125550101?\n|
             )

      assert prompt =~ ~s(\nTask: "Ask for a table for two on Saturday at 19:30."\n)
      assert prompt =~ ~s("Calloway Bistro")
    end

    test "the confirmation asks to call whom, at which number, and promises exactly that call",
         ctx do
      tainted =
        owner_turn(ctx, Map.put(ctx.gate, :outside_sources, MapSet.new([{:tool, "web_fetch"}])))

      Capability.execute(ctx.capability, start_args(), tainted)
      assert_received {:reply, {:approval_prompt, %{text: prompt}}}

      assert prompt =~ ~s|Call "Calloway Bistro" (a business) at +12125550101?\n|
      # The caller number is the owner's own, the same on every call: never a row.
      refute prompt =~ @caller
      assert String.ends_with?(prompt, "Once you confirm, Fermix places exactly this call.")
      refute prompt =~ "command"
    end

    test "a confirmation sent to the owner's inbox is marked as a call's", ctx do
      test = self()

      inbox = fn request ->
        send(test, {:inbox, request})
        {:ok, @token, :new}
      end

      gate =
        ctx.gate
        |> Map.delete(:approval_fn)
        |> Map.merge(%{
          owner_inbox_approval_fn: inbox,
          outside_sources: MapSet.new([{:tool, "web_fetch"}])
        })

      Capability.execute(ctx.capability, start_args(), owner_turn(ctx, gate))
      assert_received {:inbox, %{prompt: prompt, ttl_ms: 300_000} = request}
      assert request.after_confirm == "Once you confirm, Fermix places exactly this call."
      assert prompt =~ ~s|Call "Calloway Bistro" (a business) at +12125550101?\n|
      refute_received {:ran, _args}
    end

    test "a brief granting a tool a call cannot use says so, and dials nothing", ctx do
      refusal = {:error, {:tools_not_grantable, [{"shell", :not_grantable}]}}
      refusing = start_supervised!({StubManager, {self(), refusal}}, id: :refusing_manager)
      args = start_args(%{"tool_grants" => ["shell"]})

      assert {:ok, %{success: false, error: error}} =
               PhoneCall.execute(args, owner_turn(ctx, %{phone_call_manager: refusing}))

      assert error =~ "grants tools a phone call cannot use (shell: not_grantable)"
      assert error =~ "Nothing was dialed and no attempt was used."
    end

    test "the owner's confirm runs exactly the parked call, once, labelled confirmed", ctx do
      tainted =
        owner_turn(ctx, Map.put(ctx.gate, :outside_sources, MapSet.new([{:tool, "web_fetch"}])))

      Capability.execute(ctx.capability, start_args(), tainted)
      assert_received {:approval, %{access_sensitive: intent}}
      refute_received {:ran, _args}

      assert {:ok, text} = AccessGate.confirm(intent, ctx.gate.access_pending)

      assert text ==
               "The call was accepted as pc_0a1b2c3d4e5f, and Fermix is placing it now. Its " <>
                 "result will follow in the chat that asked for it."

      assert_received {:ran, args}
      assert args == start_args()
      # Still the request that asked: the gate keeps its identity.
      assert_received {:ran_request, request_id}
      assert request_id == ctx.request_id
      assert {:error, _expired} = AccessGate.confirm(intent, ctx.gate.access_pending)
      refute_received {:ran, _again}
    end

    test "checking or stopping a call never waits, and a clean owner turn dials directly", ctx do
      tainted =
        owner_turn(ctx, Map.put(ctx.gate, :outside_sources, MapSet.new([{:tool, "web_fetch"}])))

      for args <- [
            %{"action" => "status", "call_id" => "pc_1"},
            %{"action" => "cancel", "call_id" => "pc_1"}
          ] do
        assert {:ok, %{success: true}} = Capability.execute(ctx.capability, args, tainted)
        assert_received {:ran, ^args}
      end

      clean = owner_turn(ctx, ctx.gate)
      assert {:ok, %{success: true}} = Capability.execute(ctx.capability, start_args(), clean)
      assert_received {:ran, _args}
      refute_received {:approval, _request}
    end

    test "a status relays what the person called said; starting or stopping does not", ctx do
      assert UntrustedContent.outside_source(ctx.capability, %{"action" => "status"}) ==
               {:tool, "phone_call"}

      assert is_nil(UntrustedContent.outside_source(ctx.capability, %{"action" => "start"}))
      assert is_nil(UntrustedContent.outside_source(ctx.capability, %{"action" => "cancel"}))
    end
  end

  # The access gate's stand-in executor: the run the gate let through.
  def ran(args, context, test) do
    send(test, {:ran, args})
    send(test, {:ran_request, Map.get(context, :request_id)})
    ToolTelemetry.exec("phone_call", context, true, 0)
    # A start's own answer, with the facts the owner's line after a confirm is
    # read from (`effect`).
    answer = %{call_id: "pc_0a1b2c3d4e5f", status: "accepted", state: "admitted", reused: false}
    facts = %{call_id: "pc_0a1b2c3d4e5f", reused: false}
    {:ok, %{success: true, output: Jason.encode!(answer), error: nil, effect: facts}}
  end

  defp off_turn(ctx, manager, now),
    do:
      owner_turn(ctx, %{
        phone_call_config: &disabled/0,
        phone_call_manager: manager,
        phone_call_now: fn -> now end
      })

  # A real Manager on this test's ledger, booted: its boot has read whether a
  # call holds the slot once `:sys.get_state/1` answers.
  defp boot_manager!(ctx, label, extra \\ []) do
    name = :"phone_tool_manager_#{label}_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Manager,
       name: name,
       call_module: NeverStarted,
       hangup: fn _row -> {:error, :never_hung_up_here} end,
       repo: ctx.repo,
       now_fn: fn -> @t0 end,
       timer_enabled: false}
      |> then(fn {module, opts} -> {module, Keyword.merge(opts, extra)} end),
      id: name
    )

    _booted = :sys.get_state(name)
    name
  end

  # A call whose dispatch answer was lost: terminal, uncertain, holding the
  # slot until its expiry.
  defp seed_unresolved!(ctx) do
    id = seed_call!(ctx, "default")
    {:ok, _row} = Ledger.claim_dispatch(id, CarrierProfile.default(), @t0, server: ctx.repo)
    {:ok, _row} = Ledger.terminalize(id, "dispatch_unknown", %{ended_at: @t0}, server: ctx.repo)
    id
  end

  defp seed_call!(ctx, owner_id, profile \\ CarrierProfile.default()) do
    attrs = %{
      request_id: "main-seed-#{System.unique_integer([:positive])}",
      owner_id: owner_id,
      authorization: "direct",
      origin_kind: "chat",
      delivery_mode: "origin",
      platform: "telegram",
      destination: "40017",
      mandate: %{"contact_name" => "Calloway Bistro"},
      mandate_hash: String.duplicate("c3", 32),
      model: profile.model,
      voice: Config.default_voice(profile),
      prompt_version: "phone-test-1",
      carrier_profile: profile.id
    }

    {:ok, {:admitted, row}} = Ledger.admit(attrs, @t0, server: ctx.repo)
    row.id
  end
end
