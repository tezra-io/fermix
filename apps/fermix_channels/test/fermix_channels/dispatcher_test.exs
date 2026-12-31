defmodule FermixChannels.DispatcherTest do
  # async: false — this module writes the global `:fermix_channels, :telegram`
  # and `:whatsapp` app env throughout, which the Authorizer reads live.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Dispatcher
  alias FermixChannels.Gateway.ChannelRegistry
  alias FermixChannels.Gateway.Commands.Sandbox.Confirmations
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.OwnerInboxApproval
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Scope
  alias FermixCore.Resource.Registry
  alias FermixTestSupport.ConversationDrain

  defmodule CapturingAgent do
    def handle_message(message, test_pid) do
      send(test_pid, {:agent_message, message})
      :ok
    end
  end

  defmodule ReplyChannel do
    def build_text_reply(%Message{reply_target: reply_target, thread_ts: thread_ts}) do
      send_opts = if thread_ts, do: [message_thread_id: thread_ts], else: []

      fn text -> send_message(reply_target, text, send_opts) end
    end

    def build_media_reply(%Message{reply_target: reply_target, thread_ts: thread_ts}) do
      send_opts = if thread_ts, do: [message_thread_id: thread_ts], else: []

      fn media_part ->
        send(self(), {:media_sent, reply_target, media_part, send_opts})
        :ok
      end
    end

    def send_message(reply_target, text, opts) do
      send(self(), {:reply_sent, reply_target, text, opts})

      case text do
        "fail" -> {:error, :telegram_down}
        _text -> :ok
      end
    end
  end

  defmodule BuildReplyChannel do
    def build_text_reply(%Message{id: id, reply_target: reply_target}) do
      test_pid = self()

      fn text ->
        send(test_pid, {:reply_built_and_sent, id, reply_target, text})
        :ok
      end
    end

    def build_media_reply(%Message{}) do
      fn _media_part -> {:error, :media_unsupported} end
    end
  end

  defmodule TypingChannel do
    def build_text_reply(%Message{reply_target: reply_target}) do
      fn text ->
        send(self(), {:reply_sent, reply_target, text, []})
        :ok
      end
    end

    def build_media_reply(%Message{}) do
      fn _media_part -> {:error, :media_unsupported} end
    end

    def start_typing(reply_target) do
      send(self(), {:typing_started, reply_target})
      :ok
    end
  end

  defmodule AudioChannel do
    def build_text_reply(%Message{reply_target: reply_target}) do
      fn text -> send_message(reply_target, text, []) end
    end

    def build_media_reply(%Message{}) do
      fn _media_part -> {:error, :media_unsupported} end
    end

    def send_message(reply_target, text, opts) do
      send(self(), {:reply_sent, reply_target, text, opts})
      :ok
    end

    def download_attachment(_message, attachment) do
      path =
        Path.join(
          System.tmp_dir!(),
          "fermix-dispatcher-audio-#{attachment.file_id}-#{System.unique_integer([:positive])}.ogg"
        )

      File.write!(path, "audio-bytes:#{attachment.file_id}")
      {:ok, path}
    end
  end

  defmodule FakeTranscriptionBackend do
    def name, do: :fake_transcription

    def transcribe(path, opts) do
      send(
        Keyword.fetch!(opts, :test_pid),
        {:dispatcher_transcription, path, File.read!(path), Keyword.fetch!(opts, :metadata)}
      )

      {:ok, "voice note text"}
    end
  end

  defmodule NotConfiguredBackend do
    def name, do: :not_configured_stub
    def transcribe(_path, _opts), do: {:error, :not_configured}
  end

  defmodule ProviderErrorBackend do
    def name, do: :provider_error_stub
    def transcribe(_path, _opts), do: {:error, "OpenAI transcription error: 500"}
  end

  # A recording the provider heard no speech in (a muted microphone).
  defmodule SilentBackend do
    def name, do: :silent_stub
    def transcribe(_path, _opts), do: {:ok, "  "}
  end

  # The on-device backend selected but never installed — an install state, not a
  # transient failure (`FermixCore.Transcription.Local`).
  defmodule SidecarNotInstalledBackend do
    def name, do: :local
    def transcribe(_path, _opts), do: {:error, :sidecar_not_installed}
  end

  defmodule PackNotInstalledBackend do
    def name, do: :local
    def transcribe(_path, _opts), do: {:error, :pack_not_installed}
  end

  # The on-device backend selected on a machine this build has no sidecar for.
  defmodule NoBuildBackend do
    def name, do: :local
    def transcribe(_path, _opts), do: {:error, :no_release_pinned}
  end

  # Fails the download with the channel byte-cap tuple (as Telegram's getFile
  # preflight would for an over-20-MB file).
  defmodule CapExceededChannel do
    def download_attachment(_message, _attachment) do
      {:error, {:byte_cap_exceeded, 21 * 1_024 * 1_024, 20 * 1_024 * 1_024}}
    end
  end

  # Fails an image download. Exposes build_text_reply so the reply that names the
  # unreadable attachment is observable (M67 D4).
  defmodule ImageDownloadFailChannel do
    def build_text_reply(%Message{reply_target: reply_target}) do
      fn text ->
        send(self(), {:reply_sent, reply_target, text, []})
        :ok
      end
    end

    def build_media_reply(%Message{}) do
      fn _media_part -> {:error, :media_unsupported} end
    end

    def download_attachment(_message, _attachment), do: {:error, :boom}
  end

  # The dispatcher now resolves source trust through
  # `FermixChannels.Gateway.Authorizer` before delivering to the agent, so
  # tests that exercise the agent-delivery path need a configured owner for
  # whichever remote channel they pretend to come from. The CLI channel
  # path stays auto-authorized as `:local`.
  setup do
    # Snapshot without a default and restore exactly: defaulting to [] turns an
    # absent key into a configured-empty one for every later module in the VM.
    previous_telegram = Application.get_env(:fermix_channels, :telegram)
    previous_whatsapp = Application.get_env(:fermix_channels, :whatsapp)
    Application.put_env(:fermix_channels, :telegram, owner_user_id: "test-sender")
    Application.put_env(:fermix_channels, :whatsapp, owner_user_id: "test-sender")

    on_exit(fn ->
      restore_channel(:telegram, previous_telegram)
      restore_channel(:whatsapp, previous_whatsapp)
    end)

    :ok
  end

  defp restore_channel(key, nil), do: Application.delete_env(:fermix_channels, key)
  defp restore_channel(key, value), do: Application.put_env(:fermix_channels, key, value)

  test "injects an approval_fn on an operator agent message, bound to the message origin" do
    message = %Message{
      id: "ga-1",
      content: "please read /Users/me/repos/acme/README",
      sender: "alice",
      channel: "telegram",
      chat_id: "123",
      reply_target: "123",
      thread_ts: 77,
      metadata: %{user_id: "test-sender"}
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert is_function(agent_message.approval_fn, 1)

    provenance = %{outside_sources: MapSet.new([{:tool, "web_fetch"}])}

    assert {:ok, token, :new} =
             agent_message.approval_fn.(%{
               path: "/Users/me/repos/acme",
               reason: "the task needs it",
               diff: "allowed_roots + /Users/me/repos/acme",
               provenance: provenance
             })

    assert {:ok, record} = Confirmations.take(token)
    assert record.channel == "telegram"
    assert record.chat_id == "123"
    assert record.thread_ts == 77
    assert record.user_id == "test-sender"
    assert record.mutation == {:add_allowed_root, "/Users/me/repos/acme"}
    # A remote chat origin captures the verbatim request for auto-resume, with
    # what the parked turn had read, so the re-run is the same request.
    assert record.resume == %{
             content: "please read /Users/me/repos/acme/README",
             reply_target: "123",
             sender: "alice",
             provenance: provenance
           }

    # A request that hands no provenance is never resumed as clean.
    assert {:ok, other, :new} =
             agent_message.approval_fn.(%{
               path: "/Users/me/repos/other",
               reason: "the task needs it",
               diff: "allowed_roots + /Users/me/repos/other"
             })

    assert {:ok, %{resume: %{provenance: %{outside_sources: unrecorded}}}} =
             Confirmations.take(other)

    assert MapSet.size(unrecorded) == 1
  end

  test "attaches no approval_fn on a guest agent message" do
    previous = Application.get_env(:fermix_channels, :telegram, [])

    Application.put_env(:fermix_channels, :telegram,
      owner_user_id: "test-sender",
      allowed_user_ids: ["test-sender", "guest-9"]
    )

    on_exit(fn -> Application.put_env(:fermix_channels, :telegram, previous) end)

    message = %Message{
      id: "ga-2",
      content: "hi",
      sender: "bob",
      channel: "telegram",
      chat_id: "123",
      reply_target: "123",
      metadata: %{user_id: "guest-9"}
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert agent_message.source_trust == :guest
    refute Map.has_key?(agent_message, :approval_fn)
    refute Map.has_key?(agent_message, :owner_inbox_approval_fn)
  end

  # A channel the registry marks `commands?: false` has no `/confirm` path, so a
  # grant it could mint could never be answered (M29 §11). Operator trust alone
  # is not enough — the approval seam requires the command pipeline too.
  test "attaches no approval_fn on an operator turn from a command-less channel" do
    message = %Message{
      id: "ga-3",
      content: "please read /Users/me/repos/acme/README",
      sender: "acp-client",
      channel: "acp",
      chat_id: "acp-session-1",
      reply_target: "acp-session-1",
      metadata: %{source: :acp, user_id: "acp", chat_type: "private"}
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert agent_message.source_trust == :operator
    refute ChannelRegistry.commands?("acp")
    refute Map.has_key?(agent_message, :approval_fn)
  end

  # The exact complement of `approval_fn`: an operator turn on a channel without
  # slash commands gets the owner-inbox seam, so an access-sensitive command can
  # ask the owner in their own chat (Capabilities.AccessGate). The in-chat
  # approval flow stays absent there (M29 §11).
  test "an operator turn from a command-less channel carries the owner-inbox seam only" do
    message = %Message{
      id: "ga-4",
      content: "unlock the car",
      sender: "acp-client",
      channel: "acp",
      chat_id: "acp-session-2",
      reply_target: "acp-session-2",
      metadata: %{source: :acp, user_id: "acp", chat_type: "private"}
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert agent_message.owner_inbox_approval_fn == (&OwnerInboxApproval.request/1)
    refute Map.has_key?(agent_message, :approval_fn)
  end

  test "a chat operator turn carries approval_fn and no owner-inbox seam" do
    message = %Message{
      id: "ga-5",
      content: "unlock the car",
      sender: "alice",
      channel: "telegram",
      chat_id: "123",
      reply_target: "123",
      metadata: %{user_id: "test-sender"}
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert is_function(agent_message.approval_fn, 1)
    refute Map.has_key?(agent_message, :owner_inbox_approval_fn)
  end

  test "routes normalized inbound messages into the configured agent with reply runtime" do
    test_pid = self()
    handler_id = "test-dispatcher-stage-#{System.unique_integer()}"

    :telemetry.attach_many(
      handler_id,
      [
        [:fermix, :dispatcher, :normalize],
        [:fermix, :ingress, :authorize],
        [:fermix, :dispatcher, :agent_delivery],
        [:fermix, :channel, :reply]
      ],
      # A telemetry handler is process-global and runs IN the emitting process,
      # so without this guard every concurrently-running async module's events
      # land in this mailbox too — `CliTest` ingests `channel: "cli"` messages
      # through the same `Gateway` emitter, and `assert_receive` below matches
      # any `:normalize` event, so its event satisfied the assertion and failed
      # it with "cli". Forward only what this test itself emitted.
      fn event, measurements, metadata, _config ->
        if self() == test_pid do
          send(test_pid, {:telemetry, event, measurements, metadata})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    message = %Message{
      id: "42",
      content: "hello",
      sender: "alice",
      channel: "telegram",
      chat_id: "123",
      reply_target: "123",
      thread_ts: 77,
      metadata: %{update_id: 100, user_id: "test-sender"},
      attachments: [%{type: :photo, id: "file-1"}]
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    refute Map.has_key?(agent_message, :__struct__)
    assert agent_message.content == "hello"
    assert agent_message.sender == "alice"
    assert agent_message.channel == "telegram"
    assert agent_message.chat_id == "123"
    assert agent_message.thread_ts == 77
    assert agent_message.metadata == %{update_id: 100, user_id: "test-sender"}
    assert agent_message.attachments == [%{type: :photo, id: "file-1"}]

    assert :ok = agent_message.reply_fn.({:text, "reply"})
    assert_received {:reply_sent, "123", "reply", reply_opts}
    assert reply_opts[:message_thread_id] == 77

    assert_receive {:telemetry, [:fermix, :dispatcher, :normalize], normalize_measurements,
                    normalize_metadata}

    assert normalize_measurements.duration_us >= 0
    assert normalize_metadata.channel == "telegram"
    assert normalize_metadata.status == :ok

    assert_receive {:telemetry, [:fermix, :ingress, :authorize], authorize_measurements,
                    authorize_metadata}

    assert authorize_measurements.duration_us >= 0
    assert authorize_metadata.channel == "telegram"
    assert authorize_metadata.status == :ok
    assert authorize_metadata.trust == :operator

    assert_receive {:telemetry, [:fermix, :dispatcher, :agent_delivery], delivery_measurements,
                    delivery_metadata}

    assert delivery_measurements.duration_us >= 0
    assert delivery_metadata.channel == "telegram"
    assert delivery_metadata.status == :ok

    assert_receive {:telemetry, [:fermix, :channel, :reply], reply_measurements, reply_metadata}
    assert reply_measurements.duration_us >= 0
    assert reply_metadata.channel == "telegram"
    assert reply_metadata.reply_type == :text
    assert reply_metadata.status == :ok

    media_part = %{kind: :document, path: "/tmp/report.txt", filename: "report.txt"}
    assert :ok = agent_message.reply_fn.({:media, media_part})
    assert_received {:media_sent, "123", ^media_part, media_opts}
    assert media_opts[:message_thread_id] == 77

    log =
      capture_log(fn ->
        assert {:error, :telegram_down} = agent_message.reply_fn.({:text, "fail"})
      end)

    assert log =~ "Channel reply delivery failed"
  end

  test "uses the channel-owned reply builder for outbound replies" do
    message =
      Message.new!(%{
        id: "message-1",
        content: "hello",
        sender: "alice",
        channel: "telegram",
        chat_id: "chat-1",
        reply_target: "chat-1",
        metadata: %{user_id: "test-sender"}
      })

    assert :ok =
             Dispatcher.dispatch([message],
               channel: BuildReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert :ok = agent_message.reply_fn.({:text, "reply"})
    assert_received {:reply_built_and_sent, "message-1", "chat-1", "reply"}
  end

  test "rejects invalid reply tuples before channel delivery" do
    message =
      Message.new!(%{
        id: "message-invalid-reply",
        content: "hello",
        sender: "alice",
        channel: "telegram",
        chat_id: "chat-1",
        reply_target: "chat-1",
        metadata: %{user_id: "test-sender"}
      })

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}

    assert {:error, {:invalid_reply_part, {:invalid, "tuple"}}} =
             agent_message.reply_fn.({:invalid, "tuple"})

    refute_received {:reply_sent, _, _, _}
    refute_received {:media_sent, _, _, _}
  end

  test "uses explicit reply_fn override when provided" do
    message =
      Message.new!(%{
        id: "message-override",
        content: "hello",
        sender: "operator",
        channel: "cli",
        chat_id: "cli",
        reply_target: "cli"
      })

    test_pid = self()

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: test_pid,
               reply_fn: fn part ->
                 send(test_pid, {:captured_reply, part})
                 :ok
               end
             )

    assert_receive {:agent_message, agent_message}
    assert agent_message.content == "hello"
    assert is_function(agent_message.reply_fn, 1)

    assert :ok = agent_message.reply_fn.({:text, "reply"})
    assert_receive {:captured_reply, {:text, "reply"}}
  end

  test "intercepts built-in commands before agent delivery" do
    previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
    Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")

    on_exit(fn ->
      Application.put_env(:fermix_channels, :telegram, previous_telegram)
    end)

    store = :"dispatcher_command_store_#{System.unique_integer([:positive])}"
    start_supervised!({ConversationStore, name: store, repo: nil})
    key = {"telegram", "chat-1", :root}
    ConversationStore.add_message(key, "user", "old message", server: store)

    message =
      Message.new!(%{
        id: "message-command",
        content: "/new",
        sender: "alice",
        channel: "telegram",
        chat_id: "chat-1",
        reply_target: "chat-1",
        metadata: %{user_id: "owner-1"}
      })

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self(),
               conversation_store: store
             )

    assert_receive {:reply_sent, "chat-1",
                    "Started a fresh session. Long-term memory is preserved.", []}

    refute_receive {:agent_message, _message}, 100
    assert ConversationStore.get_history(key, server: store) == []
  end

  test "threads memory context into manual compact commands" do
    previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
    Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")

    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-dispatcher-compact-#{unique}.db")
    repo = :"dispatcher_compact_repo_#{unique}"
    store = :"dispatcher_compact_store_#{unique}"
    tasks = :"dispatcher_compact_tasks_#{unique}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})
    writer = :"dispatcher_compact_writer_#{unique}"
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})

    # The checkpoint commits with the store's durable replace, so the store
    # writes to the repo the command's memory context names.
    start_supervised!({ConversationStore, name: store, repo: repo, writer: writer})

    on_exit(fn ->
      Application.put_env(:fermix_channels, :telegram, previous_telegram)
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, summary_response_body("manual dispatcher summary"))
    end)

    chat_id = "compact-chat-#{unique}"
    key = {"telegram", chat_id, :root}

    ConversationStore.add_message(key, "user", String.duplicate("old user ", 25_000),
      server: store
    )

    ConversationStore.add_message(key, "assistant", "old assistant", server: store)

    message =
      Message.new!(%{
        id: "message-compact",
        content: "/compact",
        sender: "alice",
        channel: "telegram",
        chat_id: chat_id,
        reply_target: chat_id,
        metadata: %{user_id: "owner-1"}
      })

    assert :ok =
             Dispatcher.dispatch([message],
               channel: ReplyChannel,
               agent: CapturingAgent,
               agent_server: self(),
               conversation_store: store,
               route: route(),
               context_window: 100_000,
               memory_repo: repo,
               memory_agent_id: "main",
               memory_owner_id: "default"
             )

    assert_receive {:reply_sent, ^chat_id, "Compacted: " <> _rest, []}
    ConversationDrain.await(store, key)

    # The command's checkpoint commits with its replace: the row and its
    # revision, under the memory context's agent and owner.
    checkpoints = %{
      agent_id: "main",
      channel: "telegram",
      chat_id: chat_id,
      thread_scope: :root,
      kind: "checkpoint_summary"
    }

    assert {:ok, [checkpoint]} = Repo.get_messages(checkpoints, server: repo, limit: 10)
    assert checkpoint.content == "manual dispatcher summary"
    assert checkpoint.owner_id == "default"

    scope_id = Scope.conversation_scope_id("telegram", chat_id, :root)
    assert {:ok, [revision]} = Registry.list_revisions("main", "checkpoint", scope_id, repo: repo)
    assert revision.content == "manual dispatcher summary"
    assert revision.mutation_source == "compaction"
  end

  test "adds channel typing runtime when the channel supports typing indicators" do
    message =
      Message.new!(%{
        id: "message-1",
        content: "hello",
        sender: "alice",
        channel: "telegram",
        chat_id: "chat-1",
        reply_target: "chat-1",
        metadata: %{user_id: "test-sender"}
      })

    assert :ok =
             Dispatcher.dispatch([message],
               channel: TypingChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert is_function(agent_message.typing_fn, 0)
    assert :ok = agent_message.typing_fn.()
    assert_received {:typing_started, "chat-1"}
  end

  test "transcribes audio attachments before delivering them to the agent" do
    message = %Message{
      id: "voice-1",
      content: "",
      sender: "alice",
      channel: "whatsapp",
      chat_id: "123",
      reply_target: "123",
      metadata: %{message_type: "audio", user_id: "test-sender"},
      attachments: [%{hint: :voice, file_id: "audio-1", mime_type: "audio/ogg"}]
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: AudioChannel,
               agent: CapturingAgent,
               agent_server: self(),
               transcription: [backend: FakeTranscriptionBackend, test_pid: self()]
             )

    assert_receive {:dispatcher_transcription, path, "audio-bytes:audio-1", metadata}
    assert metadata[:attachment][:file_id] == "audio-1"
    refute File.exists?(path)

    assert_receive {:agent_message, agent_message}
    assert agent_message.content == "voice note text"
    assert agent_message.metadata.transcription.backend == :fake_transcription
  end

  defp audio_message(overrides \\ %{}) do
    Map.merge(
      %Message{
        id: "voice-fail-#{System.unique_integer([:positive])}",
        content: "",
        sender: "alice",
        channel: "whatsapp",
        chat_id: "123",
        reply_target: "123",
        metadata: %{message_type: "audio", user_id: "test-sender"},
        attachments: [%{hint: :voice, file_id: "audio-x", mime_type: "audio/ogg"}]
      },
      overrides
    )
  end

  defp capture_reply(test_pid) do
    fn
      {:text, text} ->
        send(test_pid, {:ingress_reply, text})
        :ok

      _other ->
        :ok
    end
  end

  describe "fail-loud ingress replies (M21 §5.2/D14)" do
    test "a not-configured transcription failure replies to the sender through the channel and schedules no turn" do
      test_pid = self()
      handler_id = "ingress-failed-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:fermix, :dispatcher, :ingress_failed],
        fn event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # No reply_fn override — the reply must route end-to-end through the
      # channel's build_text_reply to the sender's reply_target ("123").
      log =
        capture_log(fn ->
          assert :ok =
                   Dispatcher.dispatch([audio_message()],
                     channel: AudioChannel,
                     agent: CapturingAgent,
                     agent_server: test_pid,
                     transcription: [backend: NotConfiguredBackend]
                   )
        end)

      assert_receive {:reply_sent, "123", reply, []}
      assert reply =~ "no transcription backend is configured"
      assert reply =~ "Choose one in Fermix's Voice notes settings."
      refute_received {:agent_message, _agent_message}
      assert log =~ "Dispatcher ingress failed"

      assert_receive {:telemetry, [:fermix, :dispatcher, :ingress_failed], %{count: 1},
                      %{channel: "whatsapp", reason: :transcription_failed}}
    end

    # M67 D4: an attachment nobody can read is named, never dropped. With no
    # text and nothing usable the gateway answers, through the channel, and no
    # turn runs; it never calls a message with a file in it empty.
    test "an image whose download failed is named in the reply, with no turn and no transcription wording" do
      test_pid = self()
      handler_id = "ingress-unusable-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:fermix, :dispatcher, :ingress_failed],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {:ingress_failed, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      message = %Message{
        id: "img-fail-#{System.unique_integer([:positive])}",
        content: "",
        sender: "alice",
        channel: "whatsapp",
        chat_id: "123",
        reply_target: "123",
        metadata: %{user_id: "test-sender"},
        attachments: [%{hint: :photo, file_id: "img-1", mime_type: "image/jpeg"}]
      }

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([message],
                   channel: ImageDownloadFailChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid
                 )
      end)

      assert_receive {:reply_sent, "123", reply, []}
      assert reply =~ "I couldn't read the image you sent"
      assert reply =~ "the download from the channel failed"
      refute reply =~ "empty"
      refute reply =~ "transcribe"
      refute_received {:agent_message, _agent_message}
      assert_received {:ingress_failed, %{channel: "whatsapp", reason: :attachments_unusable}}
    end

    test "with a caption, an unreadable attachment does not stop the turn: the manifest names it" do
      test_pid = self()

      message = %Message{
        id: "img-caption-#{System.unique_integer([:positive])}",
        content: "what is this?",
        sender: "alice",
        channel: "whatsapp",
        chat_id: "123",
        reply_target: "123",
        metadata: %{user_id: "test-sender"},
        attachments: [%{hint: :photo, file_id: "img-1", mime_type: "image/jpeg"}]
      }

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([message],
                   channel: ImageDownloadFailChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid
                 )
      end)

      assert_receive {:agent_message, agent_message}
      assert agent_message.content == "what is this?"

      assert [%FermixCore.Attachments{status: {:unusable, {:download_failed, :boom}}}] =
               agent_message.inbound_attachments

      refute_received {:reply_sent, _target, _text, _opts}
    end

    test "a provider transcription failure replies with a try-again message" do
      test_pid = self()

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([audio_message()],
                   channel: AudioChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: ProviderErrorBackend],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "transcription failed"
      assert reply =~ "try again"
      refute_received {:agent_message, _agent_message}
    end

    test "a voice note with no speech in it says so instead of reporting a failed transcription" do
      test_pid = self()

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([audio_message()],
                   channel: AudioChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: SilentBackend],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "couldn't hear any speech"
      refute reply =~ "transcription failed"
      refute_received {:agent_message, _agent_message}
    end

    test "an uninstalled local sidecar names the install instead of \"try again\"" do
      test_pid = self()

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([audio_message()],
                   channel: AudioChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: SidecarNotInstalledBackend],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "speech on your computer is selected but not installed yet"
      assert reply =~ "Install it in Fermix's Voice settings."
      # A retry can never install anything — the generic remedy must not appear.
      refute reply =~ "try again"
      refute_received {:agent_message, _agent_message}
    end

    test "an uninstalled language pack names the install instead of \"try again\"" do
      test_pid = self()

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([audio_message()],
                   channel: AudioChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: PackNotInstalledBackend],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "the Speech language's pack is not installed yet"
      assert reply =~ "Install it in Fermix's Voice settings."
      refute reply =~ "try again"
      refute_received {:agent_message, _agent_message}
    end

    # Neither a retry nor an install fixes a machine with no build; the only
    # remedy is choosing another backend.
    test "on-device speech on a machine with no build names another backend, not an install" do
      test_pid = self()

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([audio_message()],
                   channel: AudioChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: NoBuildBackend],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "isn't available on this machine"
      assert reply =~ "another transcription backend"
      refute reply =~ "try again"
      refute reply =~ "Install"
      refute_received {:agent_message, _agent_message}
    end

    test "an oversize declared audio attachment replies with the size cap and never downloads" do
      test_pid = self()

      message =
        audio_message(%{
          attachments: [%{hint: :voice, file_id: "big", size_bytes: 25 * 1_024 * 1_024}]
        })

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([message],
                   channel: AudioChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: ProviderErrorBackend],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "MB limit"
      refute_received {:agent_message, _agent_message}
    end

    test "a byte-cap download failure replies with the size cap" do
      test_pid = self()

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([audio_message()],
                   channel: CapExceededChannel,
                   agent: CapturingAgent,
                   agent_server: test_pid,
                   transcription: [backend: FakeTranscriptionBackend, test_pid: test_pid],
                   reply_fn: capture_reply(test_pid)
                 )
      end)

      assert_receive {:ingress_reply, reply}
      assert reply =~ "MB limit"
      refute_received {:agent_message, _agent_message}
      refute_received {:dispatcher_transcription, _path, _bytes, _metadata}
    end
  end

  describe "ingress trust resolution" do
    test "owner remote message gets :source_trust :operator on the agent message" do
      previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      on_exit(fn -> Application.put_env(:fermix_channels, :telegram, previous_telegram) end)

      message =
        Message.new!(%{
          id: "trust-owner",
          content: "hello",
          sender: "alice",
          channel: "telegram",
          chat_id: "chat-1",
          reply_target: "chat-1",
          metadata: %{user_id: "owner-1"}
        })

      assert :ok =
               Dispatcher.dispatch([message],
                 channel: ReplyChannel,
                 agent: CapturingAgent,
                 agent_server: self()
               )

      assert_receive {:agent_message, agent_message}
      assert agent_message.source_trust == :operator
    end

    test "allowed non-owner gets :source_trust :guest (read-only)" do
      previous_telegram = Application.get_env(:fermix_channels, :telegram, [])

      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "owner-1",
        allowed_user_ids: ["owner-1", "helper-1"]
      )

      on_exit(fn -> Application.put_env(:fermix_channels, :telegram, previous_telegram) end)

      message =
        Message.new!(%{
          id: "trust-helper",
          content: "hello",
          sender: "helper",
          channel: "telegram",
          chat_id: "chat-1",
          reply_target: "chat-1",
          metadata: %{user_id: "helper-1"}
        })

      assert :ok =
               Dispatcher.dispatch([message],
                 channel: ReplyChannel,
                 agent: CapturingAgent,
                 agent_server: self()
               )

      assert_receive {:agent_message, agent_message}
      assert agent_message.source_trust == :guest
    end

    test "unauthorized sender is dropped without reaching the agent" do
      previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      on_exit(fn -> Application.put_env(:fermix_channels, :telegram, previous_telegram) end)

      message =
        Message.new!(%{
          id: "trust-stranger",
          content: "hello",
          sender: "stranger",
          channel: "telegram",
          chat_id: "chat-1",
          reply_target: "chat-1",
          metadata: %{user_id: "stranger"}
        })

      log =
        capture_log(fn ->
          assert :ok =
                   Dispatcher.dispatch([message],
                     channel: ReplyChannel,
                     agent: CapturingAgent,
                     agent_server: self()
                   )
        end)

      refute_receive {:agent_message, _agent_message}, 100
      assert log =~ "Dispatcher ingress denied"
      assert log =~ ~s(sender_id="stranger" sender="stranger" chat_id="chat-1")
    end

    test "a denied sender's free-text name cannot forge a log line" do
      previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      on_exit(fn -> Application.put_env(:fermix_channels, :telegram, previous_telegram) end)

      message =
        Message.new!(%{
          id: "trust-forger",
          content: "hello",
          sender: "eve\n00:00:00.000 [warning] forged",
          channel: "telegram",
          chat_id: "chat-1",
          reply_target: "chat-1",
          metadata: %{user_id: "stranger"}
        })

      log =
        capture_log(fn ->
          assert :ok =
                   Dispatcher.dispatch([message],
                     channel: ReplyChannel,
                     agent: CapturingAgent,
                     agent_server: self()
                   )
        end)

      assert log =~ ~S(sender="eve\n00:00:00.000 [warning] forged")
      refute log =~ "eve\n"
    end

    test "a denied message with no sender id says so" do
      previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-1")
      on_exit(fn -> Application.put_env(:fermix_channels, :telegram, previous_telegram) end)

      message =
        Message.new!(%{
          id: "trust-anonymous",
          content: "hello",
          sender: "unknown",
          channel: "telegram",
          chat_id: "chat-1",
          reply_target: "chat-1",
          metadata: %{user_id: ""}
        })

      log =
        capture_log(fn ->
          assert :ok =
                   Dispatcher.dispatch([message],
                     channel: ReplyChannel,
                     agent: CapturingAgent,
                     agent_server: self()
                   )
        end)

      assert log =~ "Dispatcher ingress denied"
      assert log =~ "sender_id=nil"
    end

    test "transcription is skipped when the sender is denied" do
      previous_whatsapp = Application.get_env(:fermix_channels, :whatsapp, [])
      Application.put_env(:fermix_channels, :whatsapp, owner_user_id: "owner-1")
      on_exit(fn -> Application.put_env(:fermix_channels, :whatsapp, previous_whatsapp) end)

      message = %Message{
        id: "deny-audio",
        content: "",
        sender: "stranger",
        channel: "whatsapp",
        chat_id: "123",
        reply_target: "123",
        metadata: %{message_type: "audio", user_id: "stranger"},
        attachments: [%{hint: :voice, file_id: "audio-deny", mime_type: "audio/ogg"}]
      }

      log =
        capture_log(fn ->
          assert :ok =
                   Dispatcher.dispatch([message],
                     channel: AudioChannel,
                     agent: CapturingAgent,
                     agent_server: self(),
                     transcription: [backend: FakeTranscriptionBackend, test_pid: self()]
                   )
        end)

      refute_received {:dispatcher_transcription, _path, _content, _metadata}
      refute_receive {:agent_message, _agent_message}, 100
      assert log =~ "Dispatcher ingress denied"
    end

    test "surfaces a restart reply when the agent server name is not registered" do
      message =
        Message.new!(%{
          id: "restart-1",
          content: "hello",
          sender: "operator",
          channel: "cli",
          chat_id: "cli",
          reply_target: "cli"
        })

      test_pid = self()

      reply_fn = fn
        {:text, text} ->
          send(test_pid, {:restart_reply, text})
          :ok

        _other ->
          :ok
      end

      log =
        capture_log(fn ->
          assert :ok =
                   Dispatcher.dispatch([message],
                     channel: ReplyChannel,
                     agent: CapturingAgent,
                     agent_server: :nonexistent_agent_server_no_pid,
                     reply_fn: reply_fn
                   )
        end)

      assert_receive {:restart_reply, "I'm restarting" <> _rest}
      refute_received {:agent_message, _agent_message}
      assert log =~ "agent server"
      assert log =~ "unavailable"
    end

    test "surfaces a restart reply when the agent server pid is dead" do
      message =
        Message.new!(%{
          id: "restart-2",
          content: "hello",
          sender: "operator",
          channel: "cli",
          chat_id: "cli",
          reply_target: "cli"
        })

      dead_pid =
        spawn(fn -> :ok end)

      ref = Process.monitor(dead_pid)
      assert_receive {:DOWN, ^ref, :process, ^dead_pid, _reason}
      refute Process.alive?(dead_pid)

      test_pid = self()

      reply_fn = fn
        {:text, text} ->
          send(test_pid, {:restart_reply, text})
          :ok

        _other ->
          :ok
      end

      capture_log(fn ->
        assert :ok =
                 Dispatcher.dispatch([message],
                   channel: ReplyChannel,
                   agent: CapturingAgent,
                   agent_server: dead_pid,
                   reply_fn: reply_fn
                 )
      end)

      assert_receive {:restart_reply, "I'm restarting" <> _rest}
    end

    test "cli channel auto-authorizes as :operator" do
      message =
        Message.new!(%{
          id: "trust-cli",
          content: "hello",
          sender: "operator",
          channel: "cli",
          chat_id: "cli",
          reply_target: "cli"
        })

      assert :ok =
               Dispatcher.dispatch([message],
                 channel: ReplyChannel,
                 agent: CapturingAgent,
                 agent_server: self()
               )

      assert_receive {:agent_message, agent_message}
      assert agent_message.source_trust == :operator
    end
  end

  test "accepts normalized plain maps without crashing the agent delivery path" do
    message = %{
      "id" => "message-1",
      "content" => "hello from map",
      "sender" => "alice",
      "channel" => "cli",
      "chat_id" => "chat-1",
      "reply_target" => "chat-1",
      "metadata" => %{"source" => "map"},
      "attachments" => []
    }

    assert :ok =
             Dispatcher.dispatch([message],
               channel: AudioChannel,
               agent: CapturingAgent,
               agent_server: self()
             )

    assert_receive {:agent_message, agent_message}
    assert agent_message.content == "hello from map"
    assert agent_message.metadata == %{"source" => "map"}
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

  # -- Draft-stream eligibility (docs/design/CHANNEL_STREAMING.md §5.6) --

  defmodule StreamingChannel do
    def build_text_reply(%Message{reply_target: reply_target}) do
      fn text ->
        send(self(), {:reply_sent, reply_target, text, []})
        :ok
      end
    end

    def build_media_reply(%Message{}) do
      fn _media_part -> {:error, :media_unsupported} end
    end

    def stream_capability, do: :draft_edit

    def rotation_spec, do: %{measure: &String.length/1, rotate_at: 1_400}

    def open_draft(%Message{}, _text), do: {:ok, 1}
    def edit_draft(%Message{}, _handle, _text), do: :ok
    def seal_draft(%Message{}, _handle, _text), do: {:ok, nil}
    def discard_draft(%Message{}, _handle), do: :ok
  end

  # Draft-capable with its own pacing: the gateway hands it to the engine.
  defmodule PacedDraftChannel do
    def build_text_reply(%Message{}), do: fn _text -> :ok end
    def build_media_reply(%Message{}), do: fn _media_part -> {:error, :media_unsupported} end

    def stream_capability, do: :draft_edit
    def draft_pacing, do: %{edit_interval_ms: 100, min_draft_chars: 1, max_edits: :infinity}

    def open_draft(%Message{}, _text), do: {:ok, 1}
    def edit_draft(%Message{}, _handle, _text), do: :ok
    def seal_draft(%Message{}, _handle, _text), do: {:ok, nil}
    def discard_draft(%Message{}, _handle), do: :ok
  end

  # Draft-capable but with no rotation callback: proves the gateway wires
  # rotation only when the channel exports it.
  defmodule PlainDraftChannel do
    def build_text_reply(%Message{}), do: fn _text -> :ok end
    def build_media_reply(%Message{}), do: fn _media_part -> {:error, :media_unsupported} end

    def stream_capability, do: :draft_edit

    def open_draft(%Message{}, _text), do: {:ok, 1}
    def edit_draft(%Message{}, _handle, _text), do: :ok
    def seal_draft(%Message{}, _handle, _text), do: {:ok, nil}
    def discard_draft(%Message{}, _handle), do: :ok
  end

  describe "draft-stream eligibility" do
    defp stream_message do
      %Message{
        id: "s1",
        content: "stream please",
        sender: "alice",
        channel: "telegram",
        chat_id: "123",
        reply_target: "123",
        metadata: %{user_id: "test-sender"}
      }
    end

    defp dispatch_for_streaming(channel) do
      Dispatcher.dispatch([stream_message()],
        channel: channel,
        agent: CapturingAgent,
        agent_server: self()
      )
    end

    test "attaches a stream_spec when the channel is draft-capable and config opts in" do
      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "test-sender",
        streaming: "draft"
      )

      assert :ok = dispatch_for_streaming(StreamingChannel)

      assert_receive {:agent_message, agent_message}

      assert %FermixChannels.Gateway.DraftStream.Spec{channel: "telegram"} =
               agent_message.stream_spec
    end

    test "a draft-capable channel defaults to draft mode with rotation wired" do
      # The baseline telegram config (setup/0) sets no `streaming` key; the
      # default is capability-derived, so a draft-capable channel rotates
      # without opting in (CHANNEL_LONGFORM_PRESENTATION §6, decision §9.5).
      assert :ok = dispatch_for_streaming(StreamingChannel)

      assert_receive {:agent_message, agent_message}

      assert %FermixChannels.Gateway.DraftStream.Spec{mode: :draft, channel: "telegram"} =
               agent_message.stream_spec

      assert agent_message.stream_spec.rotate_at == 1_400
      assert is_function(agent_message.stream_spec.measure, 1)
    end

    test "an edit-less channel defaults to block mode" do
      assert :ok = dispatch_for_streaming(ReplyChannel)

      assert_receive {:agent_message, agent_message}

      assert %FermixChannels.Gateway.DraftStream.Spec{mode: :block, channel: "telegram"} =
               agent_message.stream_spec
    end

    test "a draft-capable channel without rotation_spec/0 never rotates" do
      assert :ok = dispatch_for_streaming(PlainDraftChannel)

      assert_receive {:agent_message, agent_message}

      assert %FermixChannels.Gateway.DraftStream.Spec{mode: :draft} = agent_message.stream_spec
      assert agent_message.stream_spec.rotate_at == nil
      assert agent_message.stream_spec.measure == nil
      # D8: and it keeps the engine's own pacing, byte for byte.
      assert agent_message.stream_spec.pacing == nil
      # Without seal_persists?/0 its seal is an edit, skipped when the last
      # edit already wrote it (design §5.7).
      assert agent_message.stream_spec.seal_persists? == false
    end

    test "a channel that declares its draft pacing hands it to the engine" do
      assert :ok = dispatch_for_streaming(PacedDraftChannel)

      assert_receive {:agent_message, agent_message}

      assert agent_message.stream_spec.pacing ==
               %{edit_interval_ms: 100, min_draft_chars: 1, max_edits: :infinity}
    end

    test "no stream_spec when streaming is explicitly off" do
      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "test-sender",
        streaming: "off"
      )

      assert :ok = dispatch_for_streaming(StreamingChannel)

      assert_receive {:agent_message, agent_message}
      refute Map.has_key?(agent_message, :stream_spec)
    end

    test "no stream_spec when the channel lacks the draft capability" do
      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "test-sender",
        streaming: "draft"
      )

      assert :ok = dispatch_for_streaming(ReplyChannel)

      assert_receive {:agent_message, agent_message}
      refute Map.has_key?(agent_message, :stream_spec)
    end

    test "block mode attaches a send-based spec on any channel (no capability needed)" do
      Application.put_env(:fermix_channels, :telegram,
        owner_user_id: "test-sender",
        streaming: "block"
      )

      assert :ok = dispatch_for_streaming(ReplyChannel)

      assert_receive {:agent_message, agent_message}

      assert %FermixChannels.Gateway.DraftStream.Spec{mode: :block, channel: "telegram"} =
               agent_message.stream_spec

      # The send closure routes through the gateway reply path.
      assert :ok = agent_message.stream_spec.send.("block text")
      assert_received {:reply_sent, "123", "block text", []}
    end
  end
end
