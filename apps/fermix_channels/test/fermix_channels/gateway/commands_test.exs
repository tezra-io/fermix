defmodule FermixChannels.Gateway.CommandsTest do
  use ExUnit.Case, async: false

  alias FermixChannels.CLI
  alias FermixChannels.Gateway.Authorization, as: IngressAuthorization
  alias FermixChannels.Gateway.Authorizer
  alias FermixChannels.Gateway.Commands
  alias FermixChannels.Gateway.Commands.Authorization
  alias FermixChannels.Gateway.Commands.Compact
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Source
  alias FermixCore.ComputerHistory.Taint, as: HistoryTaint
  alias FermixCore.Memory.Compactor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Trace
  alias FermixCore.Trace.TelemetryHandler
  alias FermixTestSupport.ConversationDrain
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  # A slash command never reaches the agent; this records it if one ever does.
  defmodule NoTurnAgent do
    def handle_message(message, test_pid) do
      send(test_pid, {:unexpected_turn, message})
      :ok
    end
  end

  defp operator_ctx,
    do: %{authorization: %IngressAuthorization{role: :operator, trust: :operator}}

  defp guest_ctx, do: %{authorization: %IngressAuthorization{role: :guest, trust: :guest}}

  defp context_for(%Message{} = msg, base) do
    authorization =
      case msg |> Map.from_struct() |> Source.from_message() |> Authorizer.resolve() do
        {:ok, auth} -> auth
        {:error, _reason} -> nil
      end

    Map.put(base, :authorization, authorization)
  end

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    telegram = Application.get_env(:fermix_channels, :telegram, [])

    on_exit(fn ->
      Application.put_env(:fermix_channels, :telegram, telegram)
    end)

    :ok
  end

  describe "parse/2" do
    test "recognizes leading slash commands and strips Telegram bot names" do
      assert {:command, "compact", ["now"], _message} =
               Commands.parse(message("/compact@FermixBot now"), bot_name: "fermixbot")
    end

    test "ignores non-command slash text and leading non-command content" do
      assert {:passthrough, _message} = Commands.parse(message("/Users/example/file.txt"))
      assert {:passthrough, _message} = Commands.parse(message("what does /etc/hosts do?"))
    end

    test "allows leading whitespace before commands" do
      assert {:command, "help", [], _message} = Commands.parse(message("   /help"))
    end
  end

  describe "Authorization.owner_only/3" do
    test "operator role from the ingress gateway always passes" do
      assert :ok = Authorization.owner_only(message("/new"), %{}, operator_ctx())
    end

    test "guest role passes when sender is in command_allowlist" do
      Application.put_env(:fermix_channels, :telegram, command_allowlist: ["456"])

      assert :ok = Authorization.owner_only(message("/new"), %{user_id: "456"}, guest_ctx())
      assert :ok = Authorization.owner_only(message("/new"), %{user_id: 456}, guest_ctx())
      assert :ok = Authorization.owner_only(message("/new"), %{"user_id" => "456"}, guest_ctx())
    end

    test "guest role denies when sender is not in command_allowlist" do
      Application.put_env(:fermix_channels, :telegram, command_allowlist: ["456"])

      assert {:error, :unauthorized} =
               Authorization.owner_only(message("/new"), %{user_id: "789"}, guest_ctx())
    end

    test "guest role denies when metadata has no user_id" do
      Application.put_env(:fermix_channels, :telegram, command_allowlist: ["456"])

      assert {:error, :unauthorized} =
               Authorization.owner_only(message("/new"), %{}, guest_ctx())
    end

    test "missing authorization in context denies (fail closed)" do
      assert {:error, :unauthorized} = Authorization.owner_only(message("/new"), %{}, %{})
    end

    test "fails closed for unrecognized channels even with guest authorization" do
      assert {:error, :unauthorized} =
               Authorization.owner_only(
                 message("/new", channel: "not-a-real-channel"),
                 %{user_id: "anyone"},
                 guest_ctx()
               )
    end
  end

  describe "dispatch/3" do
    test "returns unauthorized after replying to owner-only command failures" do
      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "owner-1",
        allowed_user_ids: ["owner-1", "intruder"]
      )

      test_pid = self()
      handler_id = "test-command-dispatch-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:fermix, :command, :dispatch],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      msg = message("/new", metadata: %{user_id: "intruder"})

      assert {:error, :unauthorized} =
               Commands.dispatch(
                 Commands.parse(msg),
                 reply_fn(test_pid),
                 context_for(msg, %{
                   conversation_store: self(),
                   conversation_key: {"telegram", "chat-1", :root}
                 })
               )

      assert_receive {:compact_reply, "This command requires owner permissions."}
      assert_receive {:telemetry, [:fermix, :command, :dispatch], measurements, metadata}
      assert measurements.duration_us >= 0
      assert metadata.command == "new"
      assert metadata.channel == "telegram"
      assert metadata.status == :unauthorized
    end

    test "filters help output to commands authorized for the caller" do
      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "owner-1",
        allowed_user_ids: ["owner-1", "intruder"]
      )

      test_pid = self()
      msg = message("/help", metadata: %{user_id: "intruder"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(msg),
                 reply_fn(test_pid),
                 context_for(msg, %{
                   conversation_store: self(),
                   conversation_key: {"telegram", "chat-1", :root}
                 })
               )

      assert_receive {:compact_reply, help_text}
      assert help_text =~ "/help - List available commands."
      refute help_text =~ "/compact"
      refute help_text =~ "/new"
    end

    # SIDE-V1: a `fermix ask` the daemon's own process tree sent is operator by
    # transport, but not the owner, so a command that answers an approval or
    # changes the sandbox, the persona or the skills answers with the sentence
    # naming where the owner can act, and the refusal says why in its telemetry.
    test "refuses the approval family from a process the daemon started, saying why" do
      test_pid = self()
      handler_id = "test-command-unattended-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:fermix, :command, :unauthorized],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      family = [
        {"/confirm ABC", "sandbox"},
        {"/deny ABC", "sandbox"},
        {"/grant path /tmp", "sandbox"},
        {"/revoke path /tmp", "sandbox"},
        {"/sandbox status", "sandbox"},
        {"/soul status", "soul"},
        {"/skills proposals", "skills"}
      ]

      for {content, command} <- family do
        msg = cli_message(content, :daemon_descendant)

        assert {:error, :unauthorized} =
                 Commands.dispatch(Commands.parse(msg), reply_fn(test_pid), cli_ctx(msg))

        assert_receive {:compact_reply, reply}
        assert reply =~ "in person", "#{content} was not refused: #{reply}"
        assert reply =~ "the Fermix app"

        assert_receive {:telemetry, [:fermix, :command, :unauthorized],
                        %{command: ^command, channel: "cli", reason: :unattended}}
      end
    end

    test "help from a process the daemon started lists every command but the approval family" do
      test_pid = self()
      msg = cli_message("/help", :daemon_descendant)

      assert :ok = Commands.dispatch(Commands.parse(msg), reply_fn(test_pid), cli_ctx(msg))

      assert_receive {:compact_reply, help_text}

      for command <- ~w(/help /whoami /new /compact /tasks /pause /resume /stop /background
                        /ultra /history) do
        assert help_text =~ command, "#{command} missing from: #{help_text}"
      end

      refute help_text =~ "/sandbox"
      refute help_text =~ "/confirm"
      refute help_text =~ "/soul"
      refute help_text =~ "/skills"
    end

    test "shows command aliases in help output for authorized callers" do
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      test_pid = self()
      msg = message("/help", metadata: %{user_id: "owner-1"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(msg),
                 reply_fn(test_pid),
                 context_for(msg, %{
                   conversation_store: self(),
                   conversation_key: {"telegram", "chat-1", :root}
                 })
               )

      assert_receive {:compact_reply, help_text}
      assert help_text =~ "/new (/clear) - Start a fresh conversation session."
    end

    test "owner can inspect sandbox status" do
      {home, _root} = sandbox_fixture!()
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      test_pid = self()
      msg = message("/sandbox status", metadata: %{user_id: "owner-1"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(msg),
                 reply_fn(test_pid),
                 context_for(msg, %{conversation_key: {"telegram", "chat-1", :root}})
               )

      assert_receive {:compact_reply, status}
      assert status =~ "mode: strict"

      FermixTestSupport.SafeRm.rm_rf!(home)
    end

    test "widening sandbox channel commands require same-user confirmation" do
      {home, root} = sandbox_fixture!()
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      test_pid = self()
      grant_msg = message("/grant path #{root}", metadata: %{user_id: "owner-1"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(grant_msg),
                 reply_fn(test_pid),
                 context_for(grant_msg, %{conversation_key: {"telegram", "chat-1", :root}})
               )

      assert_receive {:compact_reply, confirm_text}
      assert confirm_text =~ "/confirm "
      [token] = Regex.run(~r/\/confirm ([A-Z2-7]{8})/, confirm_text, capture: :all_but_first)
      refute PathPolicy.canonical_path(root) in SandboxConfig.current().allowed_roots

      confirm_msg = message("/confirm #{token}", metadata: %{user_id: "owner-1"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(confirm_msg),
                 reply_fn(test_pid),
                 context_for(confirm_msg, %{conversation_key: {"telegram", "chat-1", :root}})
               )

      assert_receive {:compact_reply, "Sandbox updated." <> _rest}
      assert PathPolicy.canonical_path(root) in SandboxConfig.current().allowed_roots

      FermixTestSupport.SafeRm.rm_rf!(home)
    end

    test "sandbox command preset updates use confirmation" do
      {home, _root} = sandbox_fixture!()
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      test_pid = self()
      preset_msg = message("/sandbox commands enable ai_tools", metadata: %{user_id: "owner-1"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(preset_msg),
                 reply_fn(test_pid),
                 context_for(preset_msg, %{conversation_key: {"telegram", "chat-1", :root}})
               )

      assert_receive {:compact_reply, confirm_text}
      assert confirm_text =~ "/confirm "
      assert confirm_text =~ "presets + ai_tools"

      [token] = Regex.run(~r/\/confirm ([A-Z2-7]{8})/, confirm_text, capture: :all_but_first)
      confirm_msg = message("/confirm #{token}", metadata: %{user_id: "owner-1"})

      assert :ok =
               Commands.dispatch(
                 Commands.parse(confirm_msg),
                 reply_fn(test_pid),
                 context_for(confirm_msg, %{conversation_key: {"telegram", "chat-1", :root}})
               )

      assert_receive {:compact_reply, "Sandbox updated." <> _rest}
      assert "ai_tools" in SandboxConfig.current().commands.presets

      FermixTestSupport.SafeRm.rm_rf!(home)
    end

    test "the CLI sync path receives the sandbox confirmation prompt instead of hanging" do
      {home, root} = sandbox_fixture!()

      assert {:ok, %{response: confirm_text}} =
               CLI.dispatch_input_sync("/grant path #{root}",
                 sender: "operator",
                 session_id: "cli-approval",
                 timeout_ms: 2_000,
                 agent: NoTurnAgent,
                 agent_server: self()
               )

      assert confirm_text =~ "/confirm "
      refute_received {:unexpected_turn, _message}

      FermixTestSupport.SafeRm.rm_rf!(home)
    end
  end

  describe "Compact.execute/3" do
    test "raises programming errors instead of converting them to user-facing compaction failures" do
      assert_raise KeyError, fn ->
        Compact.execute(message("/compact"), reply_fn(self()), %{})
      end
    end

    test "derives forced compaction budget from the resolved route context window" do
      Req.Test.set_req_test_to_shared()
      test_pid = self()
      handler_id = "test-forced-compaction-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:fermix, :compaction, :forced],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:summary_body, body})
        Req.Test.json(conn, summary_response_body("route-sized summary"))
      end)

      store = :"compact_route_budget_store_#{System.unique_integer([:positive])}"
      start_supervised!({ConversationStore, name: store, repo: nil})

      key = {"telegram", "chat-1", :root}

      ConversationStore.add_message(key, "user", String.duplicate("token ", 250_000),
        server: store
      )

      ConversationStore.add_message(key, "assistant", "latest assistant", server: store)

      assert :ok =
               Compact.execute(message("/compact"), reply_fn(test_pid), %{
                 conversation_key: key,
                 conversation_store: store,
                 route: route()
               })

      assert_receive {:summary_body, body}, 5_000
      assert body =~ "Summary token budget: 50000"

      assert_receive {:telemetry, [:fermix, :compaction, :forced], measurements, metadata}
      assert measurements.duration_us >= 0
      assert measurements.before_tokens > measurements.after_tokens
      assert metadata.conversation_key == key
    end

    # `/compact` runs outside any turn: its summary call carries no session,
    # so each pass it commits is a sessionless row, as a plugin
    # distribution op is.
    test "a committed pass is a sessionless trace row, as its summary call is sessionless" do
      Req.Test.set_req_test_to_shared()

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, summary_response_body("ferry timetable summary"))
      end)

      TelemetryCapture.attach([[:fermix, :provider, :call]], :emitter)
      {dir, server} = start_trace()
      store = :"compact_row_store_#{System.unique_integer([:positive])}"
      start_supervised!({ConversationStore, name: store, repo: nil})
      key = {"telegram", "chat-row-#{System.unique_integer([:positive])}", :root}

      # About 60,000 tokens: over the 50,000 a 100,000 window compacts at,
      # and within what one summary call takes.
      ConversationStore.add_message(key, "user", String.duplicate("ferry ", 40_000),
        server: store
      )

      ConversationStore.add_message(key, "assistant", "latest assistant", server: store)

      assert :ok =
               Compact.execute(message("/compact"), reply_fn(self()), %{
                 conversation_key: key,
                 conversation_store: store,
                 route: route(),
                 context_window: 100_000
               })

      assert_receive {:telemetry, [:fermix, :provider, :call], _measurements, call}
      refute Map.has_key?(call, :session_id)
      :sys.get_state(server)

      assert [row] = compaction_rows(dir, key)
      assert row["event"] == "conversation_compaction"
      assert row["agent"] == "main"
      assert row["trigger"] == "forced"
      assert row["pass"] == 1
      assert row["max_passes"] == Compactor.max_passes()
      assert is_boolean(row["more?"])
      assert row["before_tokens"] > row["after_tokens"]
      assert {row["channel"], row["chat_id"]} == {"telegram", elem(key, 1)}
      refute Map.has_key?(row, "session_id")
      refute Map.has_key?(row, "phase")
    end

    test "masks a history-tainted turn before it rides an ungranted-remote compaction chain" do
      # MILESTONE_32 §13.6: the forced command is the third compaction path
      # (after preflight and post-delivery auto-compaction) and must mask
      # exactly like them — pre-fix it fed the raw snapshot to the provider.
      Req.Test.set_req_test_to_shared()
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:summary_body, body})
        Req.Test.json(conn, summary_response_body("masked-chain summary"))
      end)

      store = :"compact_taint_store_#{System.unique_integer([:positive])}"
      start_supervised!({ConversationStore, name: store, repo: nil})

      key = {"telegram", "chat-1", :root}
      canary = "CH-CANARY-compact-0a1b2c3d4e5f6a7b"

      ConversationStore.add_message(
        key,
        "assistant",
        String.duplicate("You were editing #{canary} in Numbers. ", 25_000),
        server: store,
        metadata: HistoryTaint.metadata()
      )

      ConversationStore.add_message(key, "user", String.duplicate("clean turn ", 25_000),
        server: store
      )

      ConversationStore.add_message(key, "user", "latest question", server: store)

      # No computer_history grants configured, so the openai route is an
      # ungranted remote and the tainted turn must reach it only as the mask.
      assert :ok =
               Compact.execute(message("/compact"), reply_fn(test_pid), %{
                 conversation_key: key,
                 conversation_store: store,
                 route: route(),
                 context_window: 100_000
               })

      assert_receive {:summary_body, body}, 5_000
      # The clean older turn proves compaction really summarized history …
      assert body =~ "clean turn"
      # … and the tainted turn's content reached the provider only as the mask
      # (the small masked placeholder itself may legitimately land in the
      # retained tail rather than the summarized half).
      refute body =~ canary
    end

    test "does not overwrite messages appended while summary is in flight" do
      Req.Test.set_req_test_to_shared()
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:summary_started, self(), body})

        receive do
          :continue_summary -> :ok
        end

        Req.Test.json(conn, summary_response_body("stale summary"))
      end)

      store = :"compact_stale_store_#{System.unique_integer([:positive])}"
      start_supervised!({ConversationStore, name: store, repo: nil})

      key = {"telegram", "chat-1", :root}
      old_content = String.duplicate("old turn ", 25_000)
      concurrent_content = "assistant reply that landed during compaction"

      ConversationStore.add_message(key, "user", old_content, server: store)
      ConversationStore.add_message(key, "assistant", "old assistant", server: store)

      task =
        Task.async(fn ->
          Compact.execute(message("/compact"), reply_fn(test_pid), %{
            conversation_key: key,
            conversation_store: store,
            route: route(),
            context_window: 100_000
          })
        end)

      assert_receive {:summary_started, summary_pid, _body}, 5_000
      ConversationStore.add_message(key, "assistant", concurrent_content, server: store)
      send(summary_pid, :continue_summary)

      assert :ok = Task.await(task, 5_000)

      assert_receive {:compact_reply,
                      "Conversation changed while compacting; run /compact again."}

      history = ConversationStore.get_history(key, server: store)
      assert Enum.any?(history, &(&1.content == concurrent_content))
      refute Enum.any?(history, &(&1.content =~ "stale summary"))
    end

    # The store keeps the checkpoint a committed /compact carried, and the
    # next one's snapshot hands it over: the second summary is asked for on
    # the first, which the history it summarizes no longer holds.
    test "a second /compact summarizes on the first one's summary" do
      Req.Test.set_req_test_to_shared()
      test_pid = self()
      summary = "The owner takes the 07:40 ferry from Port Alder."

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:summary_body, body})
        Req.Test.json(conn, summary_response_body(summary))
      end)

      key = {"telegram", "chat-1", :root}
      store = start_durable_store()

      context = %{
        conversation_key: key,
        conversation_store: store,
        route: route(),
        context_window: 100_000,
        memory_agent_id: "main",
        memory_owner_id: "default"
      }

      older = String.duplicate("older harbour turn ", 25_000)
      :ok = ConversationStore.add_message(key, "user", older, server: store)
      :ok = ConversationStore.add_message(key, "assistant", "first answer", server: store)
      assert :ok = Compact.execute(message("/compact"), reply_fn(test_pid), context)
      assert_received {:summary_body, first}
      assert_received {:compact_reply, "Compacted: " <> _first}

      # A turn one summary call takes, with the answer before it.
      later = String.duplicate("later ferry turn ", 14_000)
      :ok = ConversationStore.add_message(key, "user", later, server: store)
      :ok = ConversationStore.add_message(key, "assistant", "second answer", server: store)
      assert :ok = Compact.execute(message("/compact"), reply_fn(test_pid), context)
      assert_received {:summary_body, second}
      assert_received {:compact_reply, "Compacted: " <> _second}
      ConversationDrain.await(store, key)

      refute Enum.any?(request_texts(first), &String.contains?(&1, "Prior checkpoint summary:"))

      assert Enum.any?(
               request_texts(second),
               &String.contains?(&1, "Prior checkpoint summary:\n" <> summary)
             )
    end
  end

  # A backlog larger than one summary call takes is compacted in passes, each
  # on the summary the one before wrote, and the reply says how many. With a
  # 100,000-token window one call takes four exchanges, eight of the notes
  # below, and a compaction keeps the newest exchange, here the last note.
  describe "a /compact of a backlog larger than one summary call takes" do
    setup do
      Req.Test.set_req_test_to_shared()
      test_pid = self()
      calls = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        :ok = :counters.add(calls, 1, 1)
        n = :counters.get(calls, 1)
        send(test_pid, {:summary_body, n, body})
        Req.Test.json(conn, summary_response_body("Summary #{n}"))
      end)

      handler_id = "test-forced-compaction-passes-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:fermix, :compaction, :forced],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      key = {"telegram", "chat-passes-#{System.unique_integer([:positive])}", :root}
      store = :"compact_passes_store_#{System.unique_integer([:positive])}"
      start_supervised!({ConversationStore, name: store, repo: nil})

      context = %{
        conversation_key: key,
        conversation_store: store,
        route: route(),
        context_window: 100_000
      }

      %{key: key, store: store, context: context}
    end

    test "compacts it in passes, each on the one before, and says how many", ctx do
      add_notes(ctx, 1..33)

      assert :ok = Compact.execute(message("/compact"), reply_fn(self()), ctx.context)

      bodies = for n <- 1..4, do: assert_received({:summary_body, ^n, body}) && body
      refute_received {:summary_body, 5, _body}
      assert Enum.map(bodies, &notes_in/1) == [1..8, 9..16, 17..24, 25..32]

      for {body, n} <- Enum.with_index(tl(bodies), 1) do
        assert Enum.any?(
                 request_texts(body),
                 &(&1 =~ "Prior checkpoint summary:\nSummary #{n}\n")
               )
      end

      assert_received {:compact_reply, reply}
      assert reply =~ ~r/\ACompacted in 4 passes: [\d,]+ -> [\d,]+ tokens\.\z/

      assert forced_passes() == [{1, true}, {2, true}, {3, true}, {4, false}]
    end

    test "stops at its bound, says more remains, and the next /compact continues", ctx do
      add_notes(ctx, 1..41)

      assert :ok = Compact.execute(message("/compact"), reply_fn(self()), ctx.context)

      assert_received {:compact_reply, first}

      assert first =~
               ~r/\ACompacted in 4 passes: [\d,]+ -> [\d,]+ tokens\. More remains; run \/compact again\.\z/

      assert forced_passes() == [{1, true}, {2, true}, {3, true}, {4, true}]

      assert :ok = Compact.execute(message("/compact"), reply_fn(self()), ctx.context)

      assert_received {:summary_body, 5, fifth}
      assert notes_in(fifth) == 33..40
      assert_received {:compact_reply, second}
      assert second =~ ~r/\ACompacted: [\d,]+ -> [\d,]+ tokens\.\z/
      assert forced_passes() == [{1, false}]
    end

    # The fourth pass leaves one older exchange with the newest note, which
    # fit the budget together: another /compact would leave them as they are,
    # so the reply does not send the owner back for one.
    test "at its bound with what is left within the budget, does not say more remains", ctx do
      add_notes(ctx, 1..35)

      assert :ok = Compact.execute(message("/compact"), reply_fn(self()), ctx.context)

      assert_received {:compact_reply, first}
      assert first =~ ~r/\ACompacted in 4 passes: [\d,]+ -> [\d,]+ tokens\.\z/
      assert forced_passes() == [{1, true}, {2, true}, {3, true}, {4, true}]

      assert :ok = Compact.execute(message("/compact"), reply_fn(self()), ctx.context)

      assert_received {:compact_reply, "Nothing to compact (" <> _tokens}
      refute_received {:summary_body, 5, _body}
    end
  end

  defp add_notes(ctx, range) do
    Enum.each(range, fn n ->
      role = if rem(n, 2) == 1, do: "user", else: "assistant"
      note = "Harbour note #{n}: " <> String.duplicate("pier ", 6_000)
      :ok = ConversationStore.add_message(ctx.key, role, note, server: ctx.store)
    end)
  end

  # The notes a summary request holds, as a range of their numbers.
  defp notes_in(body) do
    numbers =
      for text <- request_texts(body),
          [_all, n] <- Regex.scan(~r/Harbour note (\d+):/, text),
          do: String.to_integer(n)

    assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
    hd(numbers)..List.last(numbers)
  end

  # The real trace handler, writing to a trace directory of the test's own.
  defp start_trace do
    dir = SafeRm.make_tmp_dir!("compact_trace")
    server = :"compact_trace_#{System.unique_integer([:positive])}"
    prefix = "compact-trace-#{System.unique_integer([:positive])}"
    start_supervised!({Trace, base_dir: dir, name: server})
    TelemetryHandler.attach(trace_server: server, handler_prefix: prefix)

    on_exit(fn ->
      TelemetryHandler.detach(prefix)
      SafeRm.rm_rf!(dir)
    end)

    {dir, server}
  end

  # The compaction rows of one conversation, in the order they were written.
  defp compaction_rows(dir, key) do
    [dir, "*", "agent_event.jsonl"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.flat_map(&(&1 |> File.read!() |> String.split("\n", trim: true)))
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&(&1["conversation_key"] == inspect(key)))
    |> Enum.filter(&String.starts_with?(&1["event"], "conversation_compaction"))
  end

  defp forced_passes, do: receive_forced_passes([])

  defp receive_forced_passes(passes) do
    receive do
      {:telemetry, [:fermix, :compaction, :forced], metadata} ->
        assert metadata.max_passes == Compactor.max_passes()
        receive_forced_passes([{metadata.pass, metadata.more?} | passes])
    after
      0 -> Enum.reverse(passes)
    end
  end

  # A store over a database of the test's own, its durable writes under a
  # supervisor the test owns.
  defp start_durable_store do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-compact-command-#{unique}.db")
    repo = :"compact_command_repo_#{unique}"
    tasks = :"compact_command_tasks_#{unique}"
    store = :"compact_command_store_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    writer = :"compact_command_writer_#{unique}"
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})

    start_supervised!(
      {ConversationStore,
       name: store,
       max_messages: :infinity,
       repo: repo,
       writer: writer,
       agent_id: "main",
       owner_id: "default"},
      id: store
    )

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    store
  end

  # The text of a summary request as the provider got it.
  defp request_texts(body), do: body |> Jason.decode!() |> texts()

  defp texts(text) when is_binary(text), do: [text]
  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&texts/1)
  defp texts(_other), do: []

  defp message(content, opts \\ []) do
    Message.new!(%{
      id: "msg-1",
      content: content,
      sender: "alice",
      channel: Keyword.get(opts, :channel, "telegram"),
      chat_id: "chat-1",
      reply_target: "chat-1",
      metadata: Keyword.get(opts, :metadata, %{})
    })
  end

  # A `fermix ask` as the daemon bridge hands it over, `caller` read off the peer.
  defp cli_message(content, caller) do
    Message.new!(%{
      id: "msg-1",
      content: content,
      sender: "operator",
      channel: "cli",
      chat_id: "cli",
      reply_target: "cli",
      metadata: %{source: :cli, user_id: "cli", chat_type: "private", caller: caller}
    })
  end

  defp cli_ctx(msg),
    do: context_for(msg, %{conversation_store: self(), conversation_key: {"cli", "cli", :root}})

  defp reply_fn(test_pid) do
    fn
      {:text, text} ->
        send(test_pid, {:compact_reply, text})
        :ok

      # A channel with no one-tap affordance delivers the prompt text (which
      # carries the tap-to-copy `/confirm <token>`), the same degrade `Delivery`
      # applies for a channel without `send_approval/2`.
      {:approval_prompt, %{text: text}} ->
        send(test_pid, {:compact_reply, text})
        :ok

      text ->
        send(test_pid, {:compact_reply, text})
        :ok
    end
  end

  defp sandbox_fixture! do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("channel-sandbox")
    root = Path.join(home, "project")
    File.mkdir_p!(root)
    previous_home = System.get_env("FERMIX_HOME")
    previous_sandbox = Application.get_env(:fermix_core, :sandbox)

    System.put_env("FERMIX_HOME", home)

    Application.put_env(
      :fermix_core,
      :sandbox,
      SandboxConfig.normalize(
        home: home,
        mode: :strict,
        workspace_root: Path.join(home, "workspace")
      )
    )

    on_exit(fn ->
      case previous_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      case previous_sandbox do
        nil -> Application.delete_env(:fermix_core, :sandbox)
        value -> Application.put_env(:fermix_core, :sandbox, value)
      end
    end)

    {home, root}
  end

  defp route do
    route_key = %{
      provider: :openai,
      model: "gpt-5.4-mini",
      auth_mode: :api_key,
      base_url: "https://api.openai.com/v1"
    }

    adapter_opts = [
      api_key: "sk-test",
      model: route_key.model,
      base_url: route_key.base_url,
      req_options: [plug: {Req.Test, __MODULE__}]
    ]

    {route_key, adapter_opts}
  end

  defp summary_response_body(summary) do
    %{
      "model" => "gpt-5.4-mini",
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_summary",
          "content" => [%{"type" => "output_text", "text" => summary}]
        }
      ],
      "usage" => %{"input_tokens" => 9, "output_tokens" => 3}
    }
  end
end
