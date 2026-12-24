defmodule FermixCore.Realtime.LiveSessionServerTest do
  use ExUnit.Case, async: false

  alias FermixCore.Capabilities.AccessGate.Pending, as: AccessPending
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerUse.Config, as: CuConfig
  alias FermixCore.ComputerUse.Session, as: CuSession
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Memory.Repo
  alias FermixCore.Prompt.CurrentDate
  alias FermixCore.Prompt.Defaults
  alias FermixCore.Realtime.CallLease
  alias FermixCore.Realtime.CallRegistry
  alias FermixCore.Realtime.CallSpeech
  alias FermixCore.Realtime.CallSweep
  alias FermixCore.Realtime.CallTasks
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.LiveChat
  alias FermixCore.Realtime.LivePrompt
  alias FermixCore.Realtime.LiveSessionServer
  alias FermixCore.Realtime.LiveText
  alias FermixCore.Realtime.LiveTranscript
  alias FermixCore.Realtime.OpenAILiveClient
  alias FermixCore.Realtime.OpenAILiveRtc
  alias FermixCore.Realtime.SessionControl
  alias FermixCore.Realtime.SessionServer
  alias FermixCore.Realtime.SessionSupervisor
  alias FermixTestSupport.WindowControlDouble

  @moduletag :capture_log

  @closed_seconds 120.5
  @uuid_v4 ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
  # This module's own registry, started fresh for every test: the daemon's is
  # under the realtime supervisor, which the suite never starts.
  @call_registry Module.concat(__MODULE__, CallRegistry)
  @call_lease Module.concat(__MODULE__, CallLease)

  defmodule FakeLiveClient do
    @moduledoc """
    Records every event the session sends and answers `session.close` the way
    the provider does — from inside the send, which runs in the session's own
    process, so the reply is already in the mailbox when the close handshake's
    selective receive runs.

    The recorder is a named agent the TEST owns, not one the session spawns, so
    what a call put on the wire is still readable after that call has ended.
    """

    @name __MODULE__.State

    def start_agent(test_pid) do
      Agent.start_link(
        fn ->
          %{test_pid: test_pid, events: [], pictures: [], closed?: false, answer_close?: true}
        end,
        name: @name
      )
    end

    def start_link(opts) do
      opened = %{parent: Keyword.fetch!(opts, :parent), url: Keyword.fetch!(opts, :url)}
      Agent.update(@name, &Map.merge(&1, opened))
      {:ok, Process.whereis(@name)}
    end

    def send_event(_pid, %{type: "session.close"} = event) do
      record(event)
      answer_close(Agent.get(@name, & &1))
      :ok
    end

    def send_event(_pid, event), do: record(event)

    def close(_pid), do: Agent.update(@name, &%{&1 | closed?: true})

    # The WebRTC connection's own two (`OpenAILiveRtc`), kept apart from the
    # events.
    def picture(_pid, jpeg, width, height), do: put_picture({:picture, jpeg, width, height})
    def picture_off(_pid), do: put_picture(:picture_off)
    def pictures, do: Agent.get(@name, & &1.pictures)
    def url, do: Agent.get(@name, & &1.url)

    def events, do: Agent.get(@name, & &1.events)
    def closed?, do: Agent.get(@name, & &1.closed?)

    @doc "Stop answering `session.close`, the way a socket that is already gone behaves."
    def silence_close, do: Agent.update(@name, &%{&1 | answer_close?: false})

    @doc """
    A raw text frame arrives on the socket: the REAL `OpenAILiveClient.handle_frame/2`
    runs inside this process, where WebSockex runs it.
    """
    def deliver_frame(payload) when is_binary(payload) do
      {:ok, _state} =
        Agent.get(@name, &OpenAILiveClient.handle_frame({:text, payload}, %{parent: &1.parent}))

      :ok
    end

    defp answer_close(%{answer_close?: true, parent: parent}) do
      send(parent, {:openai_live_event, {:session_closed, "close_requested", 120.5}})
    end

    defp answer_close(_state), do: :ok

    defp record(event) do
      Agent.update(@name, fn state -> %{state | events: state.events ++ [event]} end)
      :ok
    end

    defp put_picture(picture) do
      Agent.update(@name, fn state -> %{state | pictures: state.pictures ++ [picture]} end)
      :ok
    end
  end

  defmodule FakeBridge do
    @moduledoc """
    A `VoiceBridge` that records what the session asked for and hands the test
    the callbacks, so a result or a cancellation is fired deliberately rather
    than waited for.
    """

    @behaviour FermixCore.Realtime.VoiceBridge

    # Deliberately NOT linked to the test process: a session settles its call in
    # `terminate/2`, which runs while the test process is already exiting, and a
    # bridge that died first would make every test log a close failure that the
    # product does not have.
    def start(test_pid) do
      Agent.start(
        fn ->
          %{
            test_pid: test_pid,
            submits: [],
            cancels: [],
            closed: 0,
            callbacks: %{},
            window: {:ok, %{messages: [], gists: []}},
            show: {:ok, 42},
            detach: :forward
          }
        end,
        name: __MODULE__
      )
    end

    @doc "What the next `conversation_window/1` answers."
    def set_window(result), do: Agent.update(__MODULE__, &%{&1 | window: result})

    @doc "What the next `show/2` answers."
    def set_show(result), do: Agent.update(__MODULE__, &%{&1 | show: result})

    @doc "What `detach/3` answers: a forward to the test, or a refusal."
    def set_detach(result), do: Agent.update(__MODULE__, &%{&1 | detach: result})

    # The new owner of a detached task (M56 §4.6), stood in for by the test:
    # what the session forwards to it reaches the test.
    @impl true
    def detach(_handle, task_ref, task) do
      test_pid = test_pid()
      send(test_pid, {:bridge_detach, task_ref, task})

      case Agent.get(__MODULE__, & &1.detach) do
        :forward -> {:ok, fn event -> send(test_pid, {:forwarded, task_ref, event}) && :ok end}
        refusal -> refusal
      end
    end

    @impl true
    def show(call, text) do
      send(test_pid(), {:bridge_show, call, text})
      Agent.get(__MODULE__, & &1.show)
    end

    @impl true
    def conversation_window(bounds) do
      send(test_pid(), {:bridge_window, bounds})
      Agent.get(__MODULE__, & &1.window)
    end

    def stop do
      case Process.whereis(__MODULE__) do
        nil -> :ok
        pid -> Agent.stop(pid)
      end
    end

    @impl true
    def call_active?, do: false

    @impl true
    def chat_call(_key, _channel), do: :none

    @impl true
    def open_call(call) do
      Agent.update(__MODULE__, fn state -> Map.put(state, :call, call) end)
      send(test_pid(), {:bridge_open_call, call})
      {:ok, {:handle, call.call_id}}
    end

    @impl true
    def submit(handle, request, callbacks) do
      Agent.update(__MODULE__, fn state ->
        %{
          state
          | submits: state.submits ++ [request],
            callbacks: Map.put(state.callbacks, request.delegation_id, callbacks)
        }
      end)

      send(test_pid(), {:bridge_submit, handle, request})
      {:ok, {:task, request.delegation_id}}
    end

    @impl true
    def cancel(_handle, task_ref) do
      Agent.update(__MODULE__, fn state -> %{state | cancels: state.cancels ++ [task_ref]} end)
      send(test_pid(), {:bridge_cancel, task_ref})
      :ok
    end

    @impl true
    def close_call(handle) do
      Agent.update(__MODULE__, fn state -> %{state | closed: state.closed + 1} end)
      send(test_pid(), {:bridge_close_call, handle})
      :ok
    end

    def submits, do: Agent.get(__MODULE__, & &1.submits)
    def cancels, do: Agent.get(__MODULE__, & &1.cancels)
    def closed, do: Agent.get(__MODULE__, & &1.closed)

    def fire(delegation_id, kind, payload) do
      callbacks = Agent.get(__MODULE__, &Map.fetch!(&1.callbacks, delegation_id))
      Map.fetch!(callbacks, kind).(payload)
      :ok
    end

    @doc "The delegation's turn read Computer History content, as its runner tells it."
    def fire_tainted(delegation_id) do
      callbacks = Agent.get(__MODULE__, &Map.fetch!(&1.callbacks, delegation_id))
      callbacks.history_tainted.()
      :ok
    end

    defp test_pid, do: Agent.get(__MODULE__, & &1.test_pid)
  end

  defmodule RefusingBridge do
    @behaviour FermixCore.Realtime.VoiceBridge

    @impl true
    def conversation_window(_bounds), do: {:ok, %{messages: [], gists: []}}
    @impl true
    def call_active?, do: false
    @impl true
    def chat_call(_key, _channel), do: :none
    @impl true
    def open_call(_call), do: {:error, :no_queue}
    @impl true
    def show(_call, _text), do: {:error, :no_timeline}
    @impl true
    def submit(_handle, _request, _callbacks), do: {:error, :queue_down}
    @impl true
    def cancel(_handle, _ref), do: :ok
    @impl true
    def detach(_handle, _ref, _task), do: {:error, :no_owner}
    @impl true
    def close_call(_handle), do: :ok
  end

  defmodule GistAdapter do
    @moduledoc """
    The provider a call's gist is made on (M56 §4.2), bound into the gist's
    route so no real adapter is ever resolved: it tells the test what it was
    sent and answers as the test says, or waits for the test to release it.
    """

    def chat(messages, _tools, opts) do
      test_pid = Keyword.fetch!(opts, :test_pid)
      send(test_pid, {:gist_call, messages, opts})

      case Keyword.fetch!(opts, :answer) do
        {:await, answer} -> await(test_pid, answer)
        answer -> answer
      end
    end

    defp await(test_pid, answer) do
      send(test_pid, {:awaiting_gist, self()})

      receive do
        :release -> answer
      end
    end
  end

  defmodule RefusingLiveClient do
    @moduledoc """
    The provider refusing the WebSocket handshake, the way it answers a stale
    key: `start_link/1` never returns a pid, only the vendor's own words.
    """

    def start_link(_opts),
      do: {:error, %WebSockex.RequestError{code: 401, message: "Unauthorized"}}
  end

  defmodule FakeRecorder do
    def record_caption(config, device_id, speaker, delta, opts) do
      send(
        Keyword.fetch!(opts, :test_pid),
        {:record_caption, config, device_id, speaker, delta, opts}
      )

      :ok
    end
  end

  setup do
    {:ok, _bridge} = FakeBridge.start(self())
    on_exit(&FakeBridge.stop/0)
    start_supervised!(%{id: :fake_live_client, start: {FakeLiveClient, :start_agent, [self()]}})
    start_supervised!({CallLease, name: @call_lease})
    start_supervised!({CallRegistry, name: @call_registry})
    clock = start_supervised!({Agent, fn -> 0 end}, id: :live_clock)
    %{clock: clock}
  end

  describe "call_start" do
    test "sends session.start and nothing else until the provider accepts", %{clock: clock} do
      session = start_session(clock: clock)

      assert :ok = SessionControl.call_start(session)

      assert [%{type: "session.start"}] = FakeLiveClient.events()
    end

    test "listening is said at call_start, before the provider session is up", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)

      assert_received {:realtime, %{type: "state", state: "listening"}}
      refute_received {:realtime, %{type: "call_ready"}}
    end

    test "audio said while the session starts is held, then sent first and in order",
         %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.audio_chunk(session, <<0, 0>>)
      :ok = SessionControl.call_start(session)

      :ok = SessionControl.audio_chunk(session, <<1, 2, 3, 4>>)
      :ok = SessionControl.audio_chunk(session, <<5, 6, 7, 8>>)
      sync(session)

      assert [%{type: "session.start"}] = FakeLiveClient.events()

      start_provider_session(session)
      :ok = SessionControl.audio_chunk(session, <<9, 10, 11, 12>>)
      sync(session)

      # The chunk from before call_start had no call to hold it.
      assert appended_audio() == [<<1, 2, 3, 4>>, <<5, 6, 7, 8>>, <<9, 10, 11, 12>>]
      assert %{held_audio: [], held_audio_bytes: 0} = :sys.get_state(session)
    end

    test "the held microphone is bounded, and a muted chunk is never held", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)

      :ok = SessionControl.audio_chunk(session, :binary.copy(<<0, 0>>, 240_000))
      :ok = SessionControl.audio_chunk(session, <<1, 2>>)
      assert :sys.get_state(session).held_audio_bytes == 480_000

      :ok = SessionControl.mute(session, true)
      :ok = SessionControl.audio_chunk(session, <<3, 4>>)
      assert length(:sys.get_state(session).held_audio) == 1
    end

    test "the session.start payload carries the LIVE.md prompt and no Realtime-only key", %{
      clock: clock
    } do
      registry = start_capability_registry()
      session = start_session(clock: clock, prompt: nil, capability_registry: registry)

      :ok = SessionControl.call_start(session)
      [%{type: "session.start", session: payload}] = FakeLiveClient.events()

      assert String.starts_with?(payload.instructions, String.trim(Defaults.live_md()))
      assert payload.instructions =~ "Delegation policy:\nBackend tools:\n"
      assert payload.instructions =~ "read_file"
      assert payload.store == false
      assert payload.delegation == %{type: "client"}
      assert payload.audio.output.voice == "marin"
      assert payload.audio.format == %{type: "audio/pcm", rate: 24_000}

      keys = payload |> Map.keys() |> Enum.map(&to_string/1)
      assert Enum.sort(keys) == ~w(audio delegation input instructions model store)
      assert [%{role: "developer"} = greeting] = payload.input
      assert greeting?(greeting)
    end

    # OpenAI's *Prompting GPT-Live*: GPT-Live 1 hands work off by generating
    # its marker and is told when in those words; the newer models are told in
    # plain language. The call's own model picks them.
    test "the instructions say when to hand work off in the words the call's model takes", %{
      clock: clock
    } do
      registry = start_capability_registry()

      for {model, delegate, other} <- [
            {"gpt-live-1", "Generate <|SpawnThinking|> when:", "Delegate to the backend"},
            {"gpt-live-1.1", "Delegate to the backend when:", "SpawnThinking"},
            {"gpt-live-1.2", "Delegate to the backend when:", "SpawnThinking"}
          ] do
        session =
          start_session(
            clock: clock,
            prompt: nil,
            capability_registry: registry,
            config: live_config(model: model)
          )

        :ok = SessionControl.call_start(session)

        %{session: payload} =
          FakeLiveClient.events() |> Enum.filter(&(&1.type == "session.start")) |> List.last()

        assert payload.model == model
        assert payload.instructions =~ delegate
        refute payload.instructions =~ other
        end_call(session)
      end
    end

    # M56 §4.3 (D5): generated in code at the start of every call, after
    # LIVE.md, so an owner's edit to LIVE.md can never shadow it.
    test "the instructions name the assistant and the owner and carry today's date", %{
      clock: clock
    } do
      saved = Map.new([:agent, :personalization], &{&1, Application.fetch_env(:fermix_core, &1)})
      on_exit(fn -> Enum.each(saved, &restore_core_env/1) end)
      Application.put_env(:fermix_core, :agent, name: "Nova")
      Application.put_env(:fermix_core, :personalization, user_name: "Sujeeth")

      session =
        start_session(clock: clock, prompt: nil, capability_registry: start_capability_registry())

      :ok = SessionControl.call_start(session)
      [%{type: "session.start", session: payload}] = FakeLiveClient.events()

      assert payload.instructions =~ "Your name is Nova."
      assert payload.instructions =~ "## The owner\n\n- Name: Sujeeth"
      assert payload.instructions =~ CurrentDate.note()
    end

    # M56 §4.5: the voice learns from the generated instructions, not LIVE.md,
    # that a result it cannot say is put in the chat; a private call shows none.
    test "a call in the chat is told results it cannot say go to the chat, a private call not",
         %{clock: clock} do
      registry = start_capability_registry()
      chat = start_session(clock: clock, prompt: nil, capability_registry: registry)
      :ok = SessionControl.call_start(chat)
      [%{type: "session.start", session: chat_start}] = FakeLiveClient.events()
      end_call(chat)

      private =
        start_session(
          clock: clock,
          prompt: nil,
          capability_registry: registry,
          config: live_config(conversation: "private")
        )

      :ok = SessionControl.call_start(private)

      %{session: private_start} =
        FakeLiveClient.events() |> Enum.filter(&(&1.type == "session.start")) |> List.last()

      assert chat_start.instructions =~ "in the owner's chat"
      refute private_start.instructions =~ "in the owner's chat"
    end

    test "a v1-shaped realtime key never appears in any Live payload", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      :ok = SessionControl.audio_chunk(session, <<1, 2, 3, 4>>)
      :ok = SessionControl.mute(session, true)
      :ok = SessionControl.interrupt(session, 120)
      sync(session)

      keys =
        FakeLiveClient.events()
        |> Enum.flat_map(&payload_keys/1)
        |> Enum.uniq()

      for key <- ~w(reasoning turn_detection transcription max_output_tokens tools tool_choice
                    response item conversation output_modalities) do
        refute key in keys
      end

      for %{type: type} <- FakeLiveClient.events() do
        assert String.starts_with?(type, "session.")
      end
    end

    test "refuses the call when no voice bridge is registered", %{clock: clock} do
      registered = Application.get_env(:fermix_core, :voice_bridge)
      Application.delete_env(:fermix_core, :voice_bridge)
      on_exit(fn -> restore_voice_bridge(registered) end)

      session = start_session(clock: clock, voice_bridge: nil)

      assert {:error, :voice_bridge_unavailable} = SessionControl.call_start(session)

      assert_receive {:realtime,
                      %{
                        type: "error",
                        reason: "voice_bridge_unavailable",
                        kind: "bridge_unavailable"
                      }}
    end

    test "a refused provider handshake answers provider_refused and quotes the vendor", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)
      scope = "voice_live:refused_#{System.unique_integer([:positive, :monotonic])}"
      attach_provider_error_handler(scope)

      session =
        start_session(clock: clock, live_client: RefusingLiveClient, session_scope: scope)

      assert {:error, :provider_refused} = SessionControl.call_start(session)

      assert_receive {:realtime,
                      %{
                        type: "error",
                        reason: "provider_refused",
                        kind: "provider_refused",
                        detail: "401 Unauthorized"
                      }}

      # The trace has to carry the same sentence: a bare `provider_refused` is a
      # status word, not a diagnosis.
      assert_receive {:provider_error, %{session_id: ^scope, reason: "401 Unauthorized"}}

      # The refusal is not a crash: the session is still there to be hung up.
      assert Process.alive?(session)
      assert :ok = SessionControl.call_stop(session)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end

    test "ends the call when the bridge refuses to open it", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, voice_bridge: RefusingBridge)
      :ok = SessionControl.call_start(session)

      send_session_started(session)

      assert_receive {:realtime, %{type: "error", kind: "bridge_unavailable"}}
      assert_receive {:EXIT, ^session, {:shutdown, :bridge_unavailable}}
    end
  end

  # M56 §4.3 (D5, D6): a call in the chat's conversation starts with the chat
  # as `session.input`, read through the bridge before `session.start`.
  describe "what a call starts with" do
    test "a chat call's session.start carries what the bridge reads of the chat", %{
      clock: clock
    } do
      window = %{
        messages: [
          %{role: "user", content: "here is the lease: https://x.test/lease"},
          %{role: "assistant", content: "Got it."}
        ],
        gists: [
          %{
            gist: "Booked the dentist.",
            tainted: false,
            started_at: "2026-10-02T09:00:00.000000Z"
          }
        ]
      }

      FakeBridge.set_window({:ok, window})
      session = start_session(clock: clock)

      :ok = SessionControl.call_start(session)

      assert_received {:bridge_window, %{messages: 6, gists: 3}}
      [%{type: "session.start", session: payload}] = FakeLiveClient.events()
      {chat, [greeting]} = Enum.split(payload.input, -1)
      assert chat == LiveChat.input(window)
      assert greeting?(greeting)

      assert Enum.map(payload.input, & &1.role) ==
               ~w(developer user assistant developer developer)
    end

    test "an empty chat's session.input is the greeting alone", %{clock: clock} do
      session = start_session(clock: clock)

      :ok = SessionControl.call_start(session)

      assert_received {:bridge_window, _bounds}
      [%{type: "session.start", session: payload}] = FakeLiveClient.events()
      assert [greeting] = payload.input
      assert greeting?(greeting)
    end

    # M56 §5: a private call is kept apart from the chat, in both directions.
    test "a private call reads nothing of the chat; its input is the greeting alone", %{
      clock: clock
    } do
      FakeBridge.set_window({:ok, %{messages: [%{role: "user", content: "x"}], gists: []}})
      session = start_session(clock: clock, config: live_config(conversation: "private"))

      :ok = SessionControl.call_start(session)

      refute_received {:bridge_window, _bounds}
      [%{type: "session.start", session: payload}] = FakeLiveClient.events()
      assert [greeting] = payload.input
      assert greeting?(greeting)
    end

    # The same as a LIVE.md that cannot be read: the call does not start on
    # half of what it was meant to know, and the reason is on the frame.
    test "a chat the bridge cannot read refuses the call before any socket opens", %{
      clock: clock
    } do
      FakeBridge.set_window({:error, :store_unavailable})
      session = start_session(clock: clock)

      assert {:error, :store_unavailable} = SessionControl.call_start(session)

      assert_receive {:realtime, %{type: "error", reason: "store_unavailable"}}
      assert FakeLiveClient.events() == []
    end

    # M56 §8: one retry without the input, logged; the call proceeds. Before
    # `session.started` only `session.start` has been sent, and the provider's
    # error names the field it refused in `param`.
    test "a start refused over its input is sent once more without it", %{clock: clock} do
      scope = "voice_live:input_#{System.unique_integer([:positive, :monotonic])}"
      attach_provider_error_handler(scope)

      FakeBridge.set_window(
        {:ok, %{messages: [%{role: "user", content: "the lease"}], gists: []}}
      )

      session = start_session(clock: clock, session_scope: scope)
      :ok = SessionControl.call_start(session)
      [%{type: "session.start", session: first}] = FakeLiveClient.events()

      send(session, {:openai_live_event, {:error, input_refusal("session.input[0].content")}})
      sync(session)

      assert [_first, %{type: "session.start", session: second}] = FakeLiveClient.events()
      refute Map.has_key?(second, :input)
      assert second.instructions == first.instructions

      # Logged with the field and the code, never the vendor's message, which
      # may quote the chat text it refused.
      assert_receive {:provider_error, %{reason: reason}}
      assert reason =~ "session.input"
      refute reason =~ "the lease"

      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready"}}
    end

    test "a second refusal over the input is not retried again", %{clock: clock} do
      FakeBridge.set_window({:ok, %{messages: [%{role: "user", content: "x"}], gists: []}})
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)

      send(session, {:openai_live_event, {:error, input_refusal("session.input")}})
      send(session, {:openai_live_event, {:error, input_refusal("session.input")}})
      sync(session)

      assert [%{type: "session.start"}, %{type: "session.start"}] = FakeLiveClient.events()
    end

    test "a refusal naming any other field is not retried", %{clock: clock} do
      FakeBridge.set_window({:ok, %{messages: [%{role: "user", content: "x"}], gists: []}})
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)

      send(session, {:openai_live_event, {:error, input_refusal("session.audio.output.voice")}})
      send(session, {:openai_live_event, {:error, input_refusal("session.input_audio")}})
      sync(session)
      assert [%{type: "session.start"}] = FakeLiveClient.events()
    end

    test "call_start says how large the instructions and the input are, never what", %{
      clock: clock
    } do
      scope = "voice_live:sizes_#{System.unique_integer([:positive, :monotonic])}"
      attach_call_start_handler([scope])
      window = %{messages: [%{role: "user", content: "a private link"}], gists: []}
      FakeBridge.set_window({:ok, window})
      session = start_session(clock: clock, session_scope: scope)

      :ok = SessionControl.call_start(session)

      assert_receive {:call_start, metadata}
      [%{type: "session.start", session: payload}] = FakeLiveClient.events()
      assert metadata.instructions_bytes == byte_size(payload.instructions)
      # The chat's message, the closing line and the greeting.
      assert %{input_items: 3, input_bytes: input_bytes} = metadata
      assert input_bytes == LiveChat.input_size(payload.input).input_bytes
      refute inspect(metadata) =~ "private link"
    end

    test "call_start names the endpoint the call runs for", %{clock: clock} do
      scope = "voice_live:endpoint_#{System.unique_integer([:positive, :monotonic])}"
      attach_call_start_handler([scope])
      session = start_session(clock: clock, session_scope: scope, endpoint: {:phone, "0d7f6a52"})

      :ok = SessionControl.call_start(session)

      assert_receive {:call_start, %{session_id: ^scope, endpoint: "phone:0d7f6a52"}}
    end
  end

  describe "session.started" do
    test "announces call_ready and opens the bridge call, listening already said", %{
      clock: clock
    } do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      assert_received {:realtime, %{type: "state", state: "listening"}}
      start_provider_session(session)

      assert_receive {:bridge_open_call, %{call_id: call_id, persist?: false} = call}

      assert_receive {:realtime,
                      %{
                        type: "call_ready",
                        engine: "openai_live",
                        call_id: ^call_id,
                        conversation: "chat",
                        provider_session_id: "sess_live_1",
                        expires_at: 1_060,
                        captions: true
                      }}

      refute_received {:realtime, %{type: "state", state: "listening"}}

      # The bridge is told the call's durable identity and, the setting being
      # unset, that its hand-offs join the chat (M56 §4.1, §5).
      assert call.call_uuid == :sys.get_state(session).call_uuid
      assert call.conversation == "chat"
    end

    test "a private call opens its bridge call as private", %{clock: clock} do
      config = live_config(conversation: "private")
      session = start_session(clock: clock, config: config)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      assert_receive {:bridge_open_call, %{conversation: "private"}}
      assert_receive {:realtime, %{type: "call_ready", conversation: "private"}}
    end

    test "expires_at shorter than max_session_minutes wins", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session, expires_at: 1_060)

      assert :sys.get_state(session).max_duration_ms == 60_000
    end

    test "the configured cap wins when the provider expiry is further out", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session, expires_at: 99_999)

      assert :sys.get_state(session).max_duration_ms == 15 * 60_000
    end
  end

  describe "call identity" do
    test "one UUID names the call on call_ready, every task and every usage frame", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      assert_receive {:realtime, %{type: "call_ready", call_uuid: uuid}}
      assert uuid =~ @uuid_v4

      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})

      assert_receive {:realtime,
                      %{type: "task", delegation_id: "dg_1", status: "running", call_uuid: ^uuid}}

      assert :ok = SessionControl.call_stop(session)

      # The frame that hands the running task over to the chat (M56 §4.6).
      assert_receive {:realtime, %{type: "task", detached: true, call_uuid: ^uuid}}
      assert_receive {:realtime, %{type: "usage", accounting: "complete", call_uuid: ^uuid}}
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end

    test "each call mints its own UUID and keeps the counter as its trace session id", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)
      first_scope = "voice_live:identity_#{System.unique_integer([:positive, :monotonic])}"
      second_scope = "voice_live:identity_#{System.unique_integer([:positive, :monotonic])}"
      attach_call_start_handler([first_scope, second_scope])

      first = start_session(clock: clock, session_scope: first_scope)
      :ok = SessionControl.call_start(first)
      assert_receive {:call_start, %{session_id: ^first_scope, call_uuid: first_uuid}}
      :ok = SessionControl.call_stop(first)
      assert_receive {:EXIT, ^first, {:shutdown, :call_stop}}

      second = start_session(clock: clock, session_scope: second_scope)
      :ok = SessionControl.call_start(second)
      assert_receive {:call_start, %{session_id: ^second_scope, call_uuid: second_uuid}}

      assert first_uuid =~ @uuid_v4
      assert second_uuid =~ @uuid_v4
      refute first_uuid == second_uuid
    end
  end

  describe "one call per daemon" do
    test "the call is in the registry under its UUID while it is up, and gone after", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready", call_uuid: uuid}}

      assert CallRegistry.lookup(@call_registry, uuid) == {:ok, session}

      assert {:ok, %{call_uuid: ^uuid, conversation: "chat", session: ^session}} =
               CallRegistry.active(@call_registry)

      :ok = SessionControl.call_stop(session)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      assert CallRegistry.lookup(@call_registry, uuid) == :none
      assert CallRegistry.active(@call_registry) == :none
    end

    # M56 §4.4: whoever reads the call in progress tells a call in the chat
    # from a private one, and when it started, without asking the session.
    test "the claim names the call's conversation and its start", %{clock: clock} do
      Process.flag(:trap_exit, true)
      before = DateTime.utc_now()
      session = start_session(clock: clock, config: live_config(conversation: "private"))
      :ok = SessionControl.call_start(session)

      assert {:ok, %{conversation: "private", started_at: started_at, session: ^session}} =
               CallRegistry.active(@call_registry)

      assert DateTime.compare(started_at, before) in [:gt, :eq]
      assert DateTime.compare(started_at, DateTime.utc_now()) in [:lt, :eq]
      end_call(session)
    end

    test "a second session is refused while a call is up", %{clock: clock} do
      Process.flag(:trap_exit, true)
      first = start_session(clock: clock)
      :ok = SessionControl.call_start(first)
      start_provider_session(first)

      assert {:error, {:call_in_progress, "desktop"}} =
               LiveSessionServer.start_link(session_opts(clock: clock))

      # The refused start touched nothing of the call that is up: its start,
      # and the greeting said once it started.
      assert {:ok, %{session: ^first}} = CallRegistry.active(@call_registry)

      assert [%{type: "session.start"}, %{type: "session.commentary.append", delegation_id: nil}] =
               FakeLiveClient.events()
    end

    test "a second session is refused while the first is still settling", %{clock: clock} do
      Process.flag(:trap_exit, true)
      first = start_session(clock: clock, close_deadline_ms: 5_000)
      :ok = SessionControl.call_start(first)
      start_provider_session(first)
      FakeLiveClient.silence_close()

      stopper = Task.async(fn -> SessionControl.call_stop(first) end)

      # `idle` is the first thing a settle does; the settle then waits for
      # `session.closed`, which the provider has not sent.
      assert_receive {:realtime, %{type: "state", state: "idle"}}

      assert {:error, {:call_in_progress, "desktop"}} =
               LiveSessionServer.start_link(session_opts(clock: clock))

      send(first, {:openai_live_event, {:session_closed, "close_requested", 10.0}})
      assert :ok = Task.await(stopper)
      assert_receive {:EXIT, ^first, {:shutdown, :call_stop}}

      second = start_session(clock: clock)
      assert {:ok, %{session: ^second}} = CallRegistry.active(@call_registry)
    end

    # The lease covers every engine: an OpenAI Realtime call from another
    # endpoint is refused while this Live call settles, before its session
    # exists, and the refusal says where the call is.
    test "a Realtime session is refused while a Live call settles, naming its endpoint", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)

      first =
        start_session(
          clock: clock,
          close_deadline_ms: 5_000,
          endpoint: {:accessory, "desk-robot"}
        )

      :ok = SessionControl.call_start(first)
      start_provider_session(first)
      FakeLiveClient.silence_close()
      stopper = Task.async(fn -> SessionControl.call_stop(first) end)
      assert_receive {:realtime, %{type: "state", state: "idle"}}

      assert {:error, {:call_in_progress, "accessory:desk-robot"}} =
               SessionServer.start_link(realtime_session_opts())

      send(first, {:openai_live_event, {:session_closed, "close_requested", 10.0}})
      assert :ok = Task.await(stopper)
      assert_receive {:EXIT, ^first, {:shutdown, :call_stop}}

      assert {:ok, realtime} = SessionServer.start_link(realtime_session_opts())

      assert {:ok, %{endpoint: "desktop", engine: "openai_realtime"}} =
               CallLease.holder(@call_lease)

      GenServer.stop(realtime)
    end
  end

  describe "the call record" do
    setup do
      unique = System.unique_integer([:positive])
      db_path = Path.join(System.tmp_dir!(), "fermix-live-record-#{unique}.db")
      repo = :"live_record_repo_#{unique}"
      start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

      on_exit(fn ->
        Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
      end)

      %{repo: repo}
    end

    # `persist_transcripts` is off here: it gates verbatim captions, not this.
    test "a call writes its record, every task state, and closes before the final usage", %{
      clock: clock,
      repo: repo
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid

      assert {:ok, %{engine: "openai_live", ended_at: nil, tasks: [], started_at: started_at}} =
               Repo.get_voice_call(uuid, server: repo)

      # The record starts when the claim does: the call has one start.
      assert {:ok, %{started_at: claimed_at}} = CallRegistry.active(@call_registry)
      assert {:ok, ^claimed_at, 0} = DateTime.from_iso8601(started_at)

      start_provider_session(session)
      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      # The fake bridge reports the submit from inside it, before the session
      # writes the task as running: wait for the session to finish the event.
      sync(session)

      assert record_tasks(repo, uuid) == [
               %{
                 "task_id" => "dg_1",
                 "revision" => 1,
                 "state" => "running",
                 "request" => "user: book the room",
                 "summary" => nil
               }
             ]

      send(session, {:openai_live_event, {:delegation_created, "dg_2", 4_400}})
      send(session, {:openai_live_event, {:delegation_created, "dg_3", 4_600}})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_3", status: "failed"}}

      assert task_states(record_tasks(repo, uuid)) ==
               [{"dg_1", "running"}, {"dg_2", "created"}, {"dg_3", "failed"}]

      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"}}

      :ok = SessionControl.call_stop(session)
      assert_receive {:realtime, %{type: "usage", accounting: "complete", voice_cost_cents: cost}}

      # Written before that frame went out, from the same settled ledger.
      assert {:ok, record} = Repo.get_voice_call(uuid, server: repo)
      assert %{end_reason: "call_stop", accounting: "complete", voice_cost_cents: ^cost} = record
      assert is_binary(record.ended_at)

      # A call in the chat hands the task still running over (M56 §4.6).
      assert task_states(record.tasks) ==
               [{"dg_1", "completed"}, {"dg_2", "detached"}, {"dg_3", "failed"}]

      assert Enum.map(record.tasks, & &1["summary"]) ==
               ["The room is booked for 10am.", "The result will be in the chat.", "busy"]

      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end

    # M56 §5: a private call is kept apart from the chat, and its record keeps
    # the states and summaries only, never the words.
    test "a private call's record keeps no request words", %{clock: clock, repo: repo} do
      Process.flag(:trap_exit, true)
      config = live_config(conversation: "private")
      session = start_session(clock: clock, record_repo: repo, config: config)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)

      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}

      assert [
               %{
                 "task_id" => "dg_1",
                 "state" => "completed",
                 "request" => nil,
                 "summary" => "The room is booked for 10am."
               }
             ] = record_tasks(repo, uuid)

      end_call(session)
    end

    test "a call the daemon ends is closed with its reason and an unsettled bill", %{
      clock: clock,
      repo: repo
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo, close_deadline_ms: 20)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      uuid = :sys.get_state(session).call_uuid
      FakeLiveClient.silence_close()

      send(session, {:openai_live_disconnect, %{reason: {:remote, :closed}}})
      assert_receive {:EXIT, ^session, {:shutdown, :provider_disconnected}}

      assert {:ok, %{end_reason: "provider_disconnected", accounting: "incomplete"}} =
               Repo.get_voice_call(uuid, server: repo)
    end

    # The stage's gate: a kill leaves a closed record with its tasks marked.
    test "a call killed mid-task is closed by the next boot's sweep, its task failed", %{
      clock: clock,
      repo: repo
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      uuid = :sys.get_state(session).call_uuid
      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      sync(session)

      Process.exit(session, :kill)
      assert_receive {:EXIT, ^session, :killed}

      assert {:ok, %{ended_at: nil, tasks: [%{"state" => "running"}]}} =
               Repo.get_voice_call(uuid, server: repo)

      {:ok, sweep} = CallSweep.start_link(record_repo: repo)
      ref = Process.monitor(sweep)
      assert_receive {:DOWN, ^ref, :process, ^sweep, :normal}, 5_000

      assert {:ok,
              %{
                end_reason: "daemon_restarted",
                accounting: "incomplete",
                voice_cost_cents: nil,
                tasks: [
                  %{
                    "task_id" => "dg_1",
                    "state" => "failed",
                    "summary" => "daemon_restarted",
                    "request" => "user: book the room"
                  }
                ]
              }} = Repo.get_voice_call(uuid, server: repo)
    end

    test "a call the provider refused leaves no record", %{clock: clock, repo: repo} do
      Process.flag(:trap_exit, true)

      session =
        start_session(clock: clock, record_repo: repo, live_client: RefusingLiveClient)

      uuid = :sys.get_state(session).call_uuid

      assert {:error, :provider_refused} = SessionControl.call_start(session)
      :ok = SessionControl.call_stop(session)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      assert Repo.get_voice_call(uuid, server: repo) == {:error, :not_found}
    end
  end

  # M56 §4.2: a call in the chat leaves a gist and one chat row. The record is
  # closed with the settled cost and what the call owes first; the gist is
  # made by a task the session never waits on; the row is written once the
  # gist is made or has failed.
  describe "the gist and the call's row" do
    @gist "You asked to book the room and it is booked for 10am. Nothing is open."

    setup do
      unique = System.unique_integer([:positive])
      db_path = Path.join(System.tmp_dir!(), "fermix-live-gist-#{unique}.db")
      repo = :"live_gist_repo_#{unique}"
      start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})
      original = Application.get_env(:fermix_core, :computer_history)

      on_exit(fn ->
        restore_core_env({:computer_history, if(original, do: {:ok, original}, else: :error)})
        Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
      end)

      # History on, OpenAI not granted.
      Application.put_env(:fermix_core, :computer_history, enabled: true, summarizer: :local)
      %{repo: repo}
    end

    test "the record closes owing its gist and row, and the stop never waits on the gist", %{
      clock: clock,
      repo: repo
    } do
      Process.flag(:trap_exit, true)
      gist = gist_opts({:await, {:ok, %{content: @gist}}})
      session = start_session(clock: clock, record_repo: repo, gist: gist)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}

      # The summariser is held: the stop still returns, and the session goes.
      assert :ok = SessionControl.call_stop(session)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
      assert_receive {:awaiting_gist, summariser}

      assert {:ok, %{voice_cost_cents: cost} = closed} = Repo.get_voice_call(uuid, server: repo)
      assert is_number(cost)
      assert %{gist_status: "pending", row_state: "row_pending"} = closed
      refute_received {:bridge_show, %{"event" => "ended"}, _text}

      # What it summarises is the snapshot the session took as it settled.
      assert_received {:gist_call, [_system, %{content: content}], _opts}
      assert content =~ "user: book the room"
      assert content =~ "- completed: The room is booked for 10am."

      send(summariser, :release)
      assert_receive {:bridge_show, call, text}, 2_000

      assert %{"uuid" => ^uuid, "event" => "ended", "gist_status" => "written"} = call
      assert call["voice_cost_cents"] == cost
      assert text == "Voice call, under a minute\n\n" <> @gist

      assert %{gist: @gist, gist_tainted: false, row_state: "row_written"} =
               await_record(repo, uuid, &(&1.row_state == "row_written"))
    end

    test "a gist that fails leaves the row its task list", %{clock: clock, repo: repo} do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo, gist: gist_opts({:error, :busy}))
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_show, %{"event" => "ended", "gist_status" => "failed"}, text}, 2_000
      assert text == "Voice call, under a minute\n\n- Completed: The room is booked for 10am."
      assert %{gist: nil} = await_record(repo, uuid, &(&1.row_state == "row_written"))
    end

    test "a call that said nothing writes its row alone, with no model call", %{
      clock: clock,
      repo: repo
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_show, %{"event" => "ended", "gist_status" => "none"}, text}, 2_000
      assert text == "Voice call, under a minute"
      refute_received {:gist_call, _messages, _opts}
      assert %{gist_status: "none"} = await_record(repo, uuid, &(&1.row_state == "row_written"))
    end

    # M56 §5: a private call leaves no gist and no row, and nothing of it is
    # summarised.
    test "a private call makes no gist and writes no row", %{clock: clock, repo: repo} do
      Process.flag(:trap_exit, true)
      config = live_config(conversation: "private")
      session = start_session(clock: clock, record_repo: repo, config: config)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "book the room", 1_000, 4_000)

      :ok = SessionControl.call_stop(session)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      assert {:ok, %{gist_status: "none", row_state: "none", gist: nil}} =
               Repo.get_voice_call(uuid, server: repo)

      refute_receive {:gist_call, _messages, _opts}, 200
      refute_received {:bridge_show, _call, _text}
    end

    test "a call whose provider session never started writes no row", %{
      clock: clock,
      repo: repo
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid

      send(session, :start_deadline)
      assert_receive {:EXIT, ^session, {:shutdown, :provider_refused}}

      assert {:ok, %{end_reason: "provider_refused", gist_status: "none", row_state: "none"}} =
               Repo.get_voice_call(uuid, server: repo)

      refute_receive {:gist_call, _messages, _opts}, 200
      refute_received {:bridge_show, _call, _text}
    end

    # M56 §9: provenance follows derived text. Whatever drawn from Computer
    # History reached the call (a task's reply, a mirrored answer, what it
    # started with) marks its gist.
    test "a reply drawn from Computer History marks the call's gist", %{
      clock: clock,
      repo: repo
    } do
      grant_openai_history()
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "what was I reading", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire_tainted("dg_1")
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "You were reading the Q3 report."})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_show, %{"event" => "ended"}, _text}, 2_000

      assert %{gist_tainted: true, gist_status: "written"} =
               await_record(repo, uuid, &(&1.row_state == "row_written"))
    end

    test "an answer drawn from Computer History mirrored into the call marks its gist", %{
      clock: clock,
      repo: repo
    } do
      grant_openai_history()
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "hello", 1_000, 2_000)

      answer = %{
        role: "assistant",
        content: "You were reading the Q3 report.",
        history_tainted: true
      }

      :ok = SessionControl.chat_answered(session, answer)
      :ok = SessionControl.call_stop(session)

      assert %{gist_tainted: true} = await_record(repo, uuid, &(&1.row_state == "row_written"))
    end

    test "a call that started with content drawn from Computer History marks its gist", %{
      clock: clock,
      repo: repo
    } do
      grant_openai_history()
      Process.flag(:trap_exit, true)

      FakeBridge.set_window(
        {:ok,
         %{
           messages: [
             %{
               role: "assistant",
               content: "You were reading the Q3 report.",
               history_tainted: true
             }
           ],
           gists: []
         }}
      )

      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "hello", 1_000, 2_000)
      :ok = SessionControl.call_stop(session)

      assert %{gist_tainted: true} = await_record(repo, uuid, &(&1.row_state == "row_written"))
    end

    test "a call nothing drawn from Computer History reached leaves an unmarked gist", %{
      clock: clock,
      repo: repo
    } do
      grant_openai_history()
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, record_repo: repo)
      :ok = SessionControl.call_start(session)
      uuid = :sys.get_state(session).call_uuid
      start_provider_session(session)
      speak(session, "hello", 1_000, 2_000)
      :ok = SessionControl.chat_answered(session, %{role: "assistant", content: "Saved."})
      :ok = SessionControl.call_stop(session)

      assert %{gist_tainted: false, gist_status: "written"} =
               await_record(repo, uuid, &(&1.row_state == "row_written"))
    end
  end

  defp grant_openai_history do
    Application.put_env(:fermix_core, :computer_history,
      enabled: true,
      summarizer: :local,
      remote_summaries: [:openai]
    )
  end

  # M56 §4.6: a task still running when a call in the chat ends finishes into
  # the chat. The session hands it over in order: the record says it is
  # detached, the bridge's owner takes its route, then the call closes.
  describe "a task that outlives its call" do
    setup %{clock: clock} do
      unique = System.unique_integer([:positive])
      db_path = Path.join(System.tmp_dir!(), "fermix-live-detach-#{unique}.db")
      repo = :"live_detach_repo_#{unique}"
      start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

      on_exit(fn ->
        Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
      end)

      Process.flag(:trap_exit, true)
      %{repo: repo, clock: clock}
    end

    test "call_ready says a call in the chat's tasks outlive it, a private call's not", ctx do
      session = start_session(clock: ctx.clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready", tasks_outlive_call: true}}
      end_call(session)

      private = start_session(clock: ctx.clock, config: live_config(conversation: "private"))
      :ok = SessionControl.call_start(private)
      start_provider_session(private)
      assert_receive {:realtime, %{type: "call_ready", tasks_outlive_call: false}}
      end_call(private)
    end

    test "the running task is handed over, not cancelled, before the call closes", ctx do
      session = start_session(clock: ctx.clock, record_repo: ctx.repo)
      %{uuid: uuid} = running_task(session)
      Agent.update(ctx.clock, fn _now -> 7_000 end)

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_detach, {:task, "dg_1"}, task}

      assert %{
               delegation_id: "dg_1",
               revision: 1,
               request: "user: book the room",
               elapsed_ms: 7_000,
               record_opts: record_opts
             } = task

      assert task.turn_session_id =~ ~r/^voice_delegation_\d+$/
      assert Keyword.get(record_opts, :server) == ctx.repo

      assert_receive {:realtime,
                      %{
                        type: "task",
                        delegation_id: "dg_1",
                        status: "running",
                        detached: true,
                        summary: "The result will be in the chat."
                      }}

      assert_receive {:bridge_close_call, _handle}
      assert_receive {:realtime, %{type: "usage", accounting: "complete"}}
      refute_received {:bridge_cancel, _task_ref}
      refute_received {:realtime, %{type: "task", delegation_id: "dg_1", status: "cancelled"}}

      assert [%{"state" => "detached", "destination" => "chat"}] = record_tasks(ctx.repo, uuid)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end

    test "the voice is told once, before the call closes, that the work goes on in the chat",
         ctx do
      session = start_session(clock: ctx.clock)
      running_task(session)

      :ok = SessionControl.call_stop(session)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      events = FakeLiveClient.events()
      close = Enum.find_index(events, &(&1.type == "session.close"))

      told =
        events
        |> Enum.with_index()
        |> Enum.filter(fn {event, _index} ->
          event.type == "session.thinking.append" and event.delegation_id == nil and
            event.content =~ "in the owner's chat"
        end)

      assert [{line, index}] = told
      assert index < close
      assert byte_size(line.content) <= 1_200
    end

    test "nothing running at the end tells the voice nothing", ctx do
      session = start_session(clock: ctx.clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      end_call(session)

      refute Enum.any?(FakeLiveClient.events(), &(&1.type == "session.thinking.append"))
      refute_received {:bridge_detach, _ref, _task}
    end

    test "a waiting task whose words were heard is started behind it and handed over", ctx do
      session = start_session(clock: ctx.clock, record_repo: ctx.repo)
      %{uuid: uuid} = running_task(session)
      speak(session, "and find parking", 4_300, 5_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 5_200}})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "pending"}}

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_detach, {:task, "dg_1"}, _task}
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2", text: text}}
      assert text =~ "find parking"
      assert_receive {:bridge_detach, {:task, "dg_2"}, %{delegation_id: "dg_2"}}
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", detached: true}}
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      assert task_states(record_tasks(ctx.repo, uuid)) ==
               [{"dg_1", "detached"}, {"dg_2", "detached"}]
    end

    test "a waiting task whose words were not heard is dropped and reads as dropped", ctx do
      session = start_session(clock: ctx.clock, record_repo: ctx.repo)
      %{uuid: uuid} = running_task(session)
      # Raised long after the owner last spoke: nothing heard asked for it.
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 90_000}})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "pending"}}

      :ok = SessionControl.call_stop(session)

      assert_receive {:realtime,
                      %{type: "task", delegation_id: "dg_2", status: "failed", summary: summary}}

      assert summary =~ "Dropped"
      refute_received {:bridge_submit, _handle, %{delegation_id: "dg_2"}}
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      assert [_first, %{"task_id" => "dg_2", "state" => "failed", "summary" => ^summary}] =
               record_tasks(ctx.repo, uuid)
    end

    test "a task its owner will not take is cancelled as before, its reason recorded", ctx do
      FakeBridge.set_detach({:error, :full})
      session = start_session(clock: ctx.clock, record_repo: ctx.repo)
      %{uuid: uuid} = running_task(session)

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_cancel, {:task, "dg_1"}}

      assert_receive {:realtime,
                      %{type: "task", delegation_id: "dg_1", status: "cancelled", summary: reason}}

      assert reason =~ "Not kept after the call"
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}

      assert [%{"state" => "cancelled", "summary" => ^reason}] = record_tasks(ctx.repo, uuid)
      refute Enum.any?(FakeLiveClient.events(), &(&1.type == "session.thinking.append"))
    end

    # A reply that reached the session as it settled, before its route was
    # released, never becomes a spoken result: the session hands it on.
    test "a reply that reaches the session as it settles goes to the task's new owner", ctx do
      FakeLiveClient.silence_close()
      session = start_session(clock: ctx.clock, close_deadline_ms: 300)
      running_task(session)

      # The stop answers once the session is gone, so it is asked from aside
      # while the reply lands; the session is waiting for `session.closed`.
      stop = Task.async(fn -> SessionControl.call_stop(session) end)
      assert_receive {:bridge_detach, {:task, "dg_1"}, _task}
      :ok = FakeBridge.fire_tainted("dg_1")
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Parking is north."})

      assert :ok = Task.await(stop, 2_000)
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}, 2_000
      assert_receive {:forwarded, {:task, "dg_1"}, :history_tainted}
      assert_receive {:forwarded, {:task, "dg_1"}, {:result, {:ok, "Parking is north."}}}
      assert commentary("dg_1") == []
      refute_received {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}
    end

    test "a private call cancels its running task as before", ctx do
      session = start_session(clock: ctx.clock, config: live_config(conversation: "private"))
      running_task(session)

      :ok = SessionControl.call_stop(session)

      assert_receive {:bridge_cancel, {:task, "dg_1"}}
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "cancelled"}}
      refute_received {:bridge_detach, _ref, _task}
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end
  end

  describe "mute" do
    test "gates chunks locally before the provider acknowledges", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      assert :ok = SessionControl.mute(session, true)
      assert_receive {:realtime, %{type: "state", state: "muted"}}

      :ok = SessionControl.audio_chunk(session, <<1, 2, 3, 4>>)
      sync(session)

      refute :sys.get_state(session).provider_muted?
      refute Enum.any?(FakeLiveClient.events(), &(&1.type == "session.input_audio.append"))
      assert Enum.any?(FakeLiveClient.events(), &(&1.type == "session.input_audio.mute"))

      send(session, {:openai_live_event, {:input_muted, true}})
      assert :sys.get_state(session).provider_muted?
    end

    test "a mute applied before the session started reaches the provider once it does", %{
      clock: clock
    } do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)

      assert :ok = SessionControl.mute(session, true)
      assert [%{type: "session.start"}] = FakeLiveClient.events()

      start_provider_session(session)

      assert Enum.any?(FakeLiveClient.events(), &(&1.type == "session.input_audio.mute"))
    end
  end

  describe "captions" do
    test "persist_transcripts false records nothing", %{clock: clock} do
      session = start_session(clock: clock, recorder_module: FakeRecorder)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:transcript_delta, :user, "book ", 1_200, 1_640}})

      assert_receive {:realtime,
                      %{
                        type: "caption",
                        speaker: "user",
                        delta: "book ",
                        start_ms: 1_200,
                        end_ms: 1_640
                      }}

      refute_receive {:record_caption, _config, _device, _speaker, _delta, _opts}
    end

    test "persist_transcripts true records a live_caption fragment verbatim", %{clock: clock} do
      session =
        start_session(
          clock: clock,
          config: live_config(persist_transcripts: true),
          recorder_module: FakeRecorder,
          recorder_opts: [test_pid: self()]
        )

      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:transcript_delta, :assistant, "on it ", 2_000, 2_400}})

      assert_receive {:record_caption, _config, "device-1", "assistant", "on it ", opts}
      assert opts[:start_ms] == 2_000
      assert opts[:end_ms] == 2_400
    end
  end

  describe "usage and the cost ceiling" do
    test "usage snapshots are never summed and a regressed snapshot is ignored", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:usage_updated, 30}})
      assert_receive {:realtime, %{type: "usage", status: "live", voice_seconds: 30.0}}

      send(session, {:openai_live_event, {:usage_updated, 60}})
      assert_receive {:realtime, %{type: "usage", voice_seconds: 60.0}}

      send(session, {:openai_live_event, {:usage_updated, 45}})
      assert_receive {:realtime, %{type: "usage", voice_seconds: 60.0}}
      assert :sys.get_state(session).ledger.regressed?
    end

    test "silence alone reaches the cost ceiling through the local tick", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, config: live_config(cost_cents: 5))
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      # A full silent minute: no provider snapshot, no audio, no delegation.
      Agent.update(clock, fn _now -> 60_000 end)
      send(session, :usage_tick)

      assert_receive {:realtime, %{type: "usage", status: "limit_reached"}}
      assert_receive {:realtime, %{type: "error", reason: "cost_limit", kind: "cost_limit"}}
      assert_receive {:realtime, %{type: "usage", accounting: "complete"}}
      assert_receive {:EXIT, ^session, {:shutdown, :cost_limit}}
    end
  end

  # M56 §4.1: in the chat's conversation the request a hand-off persists is the
  # exchange since the previous hand-off, speaker labelled and bounded, not the
  # overlapping 30 second window; one text is sent and recorded. A private call
  # keeps today's window, and its record keeps no words (M56 §5).
  describe "the request a hand-off sends" do
    test "in the chat it is the exchange since the previous hand-off", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1", text: first}}
      assert first == "user: book the room"
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Booked for ten."})

      send(
        session,
        {:openai_live_event, {:transcript_delta, :assistant, "booked ", 5_000, 6_000}}
      )

      speak(session, "and email Ana", 8_000, 9_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 9_200}})

      # The 30 second window would repeat "book the room"; the exchange does not.
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2", text: second}}
      assert second == "assistant: booked \nuser: and email Ana"
    end

    # The voice model hears every reply, so what one hand-off read can steer the
    # next hand-off's words. The turn tells the call what it read, and every
    # later hand-off of the call starts with it; a call whose hand-offs read
    # nothing hands off clean.
    test "a later hand-off starts with what an earlier hand-off read", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      read = MapSet.new([{:tool, "web_fetch"}])

      speak(session, "read me the bulletin", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"} = first}
      assert first.outside_sources == MapSet.new()

      :ok = FakeBridge.fire("dg_1", :outside_sources, read)
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "It asks residents to book a slot."})

      speak(session, "and mark the deposit done", 8_000, 9_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 9_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"} = second}
      assert second.outside_sources == read
    end

    test "a call whose hand-offs read nothing hands off clean", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Booked for ten."})

      speak(session, "and email Ana", 8_000, 9_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 9_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"} = second}
      assert second.outside_sources == MapSet.new()
    end

    # Live can raise two tasks from one sentence. The second has no word of
    # the owner's after the first went out, and a request without the words
    # that asked for it is no request (an empty user turn is refused by a
    # provider), so it is sent the window a private call reads.
    test "a second hand-off from the same sentence is sent that sentence", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      speak(session, "book the room and email Ana", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 4_400}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}

      send(session, {:openai_live_event, {:transcript_delta, :assistant, "on it", 4_500, 5_000}})
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Booked."})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2", text: text}}
      assert text == "user: book the room and email Ana\nassistant: on it"
    end

    test "a long exchange is cut from the front to 4 KB behind a marker", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      speak(session, String.duplicate("blah ", 1_000), 1_000, 20_000)
      speak(session, "use that link", 20_000, 21_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 21_200}})

      assert_receive {:bridge_submit, _handle, %{text: text}}
      assert byte_size(text) <= 4_096
      assert String.starts_with?(text, LiveText.cut_marker())
      assert String.ends_with?(text, "use that link")
    end

    test "a private call sends the 30 second window, as before", %{clock: clock} do
      session = start_session(clock: clock, config: live_config(conversation: "private"))
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Booked for ten."})

      speak(session, "and email Ana", 8_000, 9_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 9_200}})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2", text: second}}
      # Fragments of one speaker join verbatim, as they always have.
      assert second == "user: book the roomand email Ana"
    end
  end

  # M56 §4.3: a message typed in the chat during a call, and its answer, reach
  # the voice model as session-wide quiet context, so "use that link" said
  # aloud has something to hand off. Channels finds the call and casts here.
  describe "the chat mirrored into a call" do
    test "a typed message and its answer are thinking appends for the whole session", %{
      clock: clock
    } do
      session = listening_session(clock)

      :ok = SessionControl.chat_typed(session, "use https://x.test/lease")
      :ok = SessionControl.chat_answered(session, %{role: "assistant", content: "Saved it."})
      sync(session)

      assert [typed, answered] = Enum.filter(FakeLiveClient.events(), &mirror?/1)

      assert %{
               delegation_id: nil,
               content: "The owner typed in the chat: use https://x.test/lease"
             } = typed

      assert %{delegation_id: nil, content: "Fermix answered in the chat: Saved it."} = answered

      # Tracked like every other append, so a refusal of it is explained.
      pending = :sys.get_state(session).pending_appends
      assert {answered.event_id, :thinking, nil} in pending
    end

    test "an answer drawn from Computer History never reaches the voice", %{clock: clock} do
      session = listening_session(clock)

      tainted = %{
        role: "assistant",
        content: "You were reading the Q3 report.",
        history_tainted: true
      }

      :ok = SessionControl.chat_answered(session, tainted)
      sync(session)

      assert Enum.filter(FakeLiveClient.events(), &mirror?/1) == []
    end

    test "nothing is mirrored before the provider session is up", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)

      :ok = SessionControl.chat_typed(session, "too early")
      sync(session)

      assert [%{type: "session.start"}] = FakeLiveClient.events()
    end

    # M56 §4.4: a private call gets no mirror; the chat does not know it exists.
    test "nothing is mirrored into a private call", %{clock: clock} do
      session = listening_session(clock, config: live_config(conversation: "private"))

      :ok = SessionControl.chat_typed(session, "use https://x.test/lease")
      sync(session)

      assert Enum.filter(FakeLiveClient.events(), &mirror?/1) == []
    end
  end

  # M56 §4.4: what a typed chat turn reads of the call in progress
  # (`voice_call_context`), from the session that holds it.
  describe "the call's context" do
    test "names the start, the time since, the tasks and everything said", %{clock: clock} do
      session = listening_session(clock)
      {:ok, %{started_at: started_at}} = CallRegistry.active(@call_registry)

      speak(session, "book the room", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}
      Agent.update(clock, fn _ms -> 372_000 end)

      assert {:ok, context} = SessionControl.call_context(session, 1_000)

      assert context.started_at == started_at
      assert context.elapsed_ms == 372_000

      assert [
               %{
                 "task_id" => "dg_1",
                 "revision" => 1,
                 "state" => "completed",
                 "summary" => "The room is booked for 10am."
               }
             ] = context.tasks

      assert CallSpeech.text(context.speech) == "user: book the room"
    end

    # The 128-fragment window a hand-off reads forgets the start of a long
    # call; what the call said is kept whole, up to its byte bound.
    test "keeps the whole call, not the hand-off window", %{clock: clock} do
      session = listening_session(clock)

      for index <- 1..200 do
        send(
          session,
          {:openai_live_event,
           {:transcript_delta, :user, " word#{index}", index * 100, index * 100 + 50}}
        )
      end

      assert {:ok, %{speech: speech}} = SessionControl.call_context(session, 1_000)
      assert CallSpeech.text(speech) =~ ~r/^user:  word1 word2 .* word200$/
      assert length(LiveTranscript.fragments(:sys.get_state(session).transcript)) == 128
    end

    # M56 §10: `conversation = "private"` is today's behaviour, so a private
    # call keeps nothing of what was said beyond the hand-off window.
    test "a private call keeps no call-long speech", %{clock: clock} do
      session = listening_session(clock, config: live_config(conversation: "private"))
      speak(session, "a private aside", 1_000, 2_000)

      assert {:ok, %{speech: speech}} = SessionControl.call_context(session, 1_000)
      assert CallSpeech.text(speech) == ""
    end
  end

  # What the call shows (M87 Phase 2, M117): a camera, or the Mac's screen.
  # Live sees nothing, so the voice is told so once, the first time either
  # turns on, and each hand-off carries the newest still while it is fresh.
  describe "what the call shows" do
    setup %{clock: clock} do
      session = start_session(clock: clock, endpoint: {:phone, "0d7f6a52"})
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      speak(session, "what am I holding", 1_000, 4_000)
      %{session: session}
    end

    test "the first source on tells the voice it cannot see, once", %{session: session} do
      refute Enum.any?(FakeLiveClient.events(), &sharing_rule?/1)

      for source <- [:screen, nil, :camera, :screen],
          do: assert(:ok = SessionControl.sharing(session, source))

      assert [%{delegation_id: nil}] = Enum.filter(FakeLiveClient.events(), &sharing_rule?/1)
    end

    test "a hand-off carries the camera's newest fresh frame", %{session: session} do
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg("older"))
      :ok = SessionControl.frame(session, jpeg("newest"))
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})

      assert_receive {:bridge_submit, _handle, request}
      assert request.frame == %{source: :camera, mime_type: "image/jpeg", data: "newest"}
      assert request.sharing == :camera
    end

    test "a hand-off carries a shared screen's newest fresh frame", %{session: session} do
      :ok = SessionControl.sharing(session, :screen)
      :ok = SessionControl.frame(session, %{jpeg("shown") | source: :screen})
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})

      assert_receive {:bridge_submit, _handle, request}
      assert request.frame == %{source: :screen, mime_type: "image/jpeg", data: "shown"}
      assert request.sharing == :screen
    end

    test "a frame past the freshness bound rides no hand-off, which says the camera is on",
         %{session: session, clock: clock} do
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg("old"))
      sync(session)
      Agent.update(clock, &(&1 + CallTasks.frame_fresh_ms() + 1))
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})

      assert_receive {:bridge_submit, _handle, %{frame: nil, sharing: :camera}}
    end

    test "Camera off and a clear let the frame go", %{session: session} do
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg("seen"))
      :ok = SessionControl.frame(session, nil)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{frame: nil, sharing: :camera}}

      :ok = SessionControl.frame(session, jpeg("seen again"))
      :ok = SessionControl.sharing(session, nil)
      assert :sys.get_state(session).tasks.frame == nil
    end

    test "the frame is let go when its own timer says it is no longer fresh", %{
      session: session
    } do
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg("seen"))
      %{ref: ref} = :sys.get_state(session).tasks.frame

      send(session, {:frame_stale, ref})

      assert :sys.get_state(session).tasks.frame == nil
    end

    # A crash report prints the session's state and the message it was
    # handling: a picture, the owner's voice and the key are their sizes.
    test "its printed status carries no picture, microphone audio or key", %{session: session} do
      picture = <<0xFF, 0xD8, 0xFF, "picture">>
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg(picture))
      :sys.replace_state(session, &%{&1 | held_audio: ["mic-secret-audio"], held_audio_bytes: 16})

      printed = inspect(:sys.get_status(session), limit: :infinity, printable_limit: :infinity)
      refute printed =~ ~r/255, 216, 255|mic-secret-audio|sk-test/
      assert printed =~ "bytes: 10"

      for message <- [
            {:"$gen_cast", {:frame, jpeg(picture)}},
            {:"$gen_cast", {:audio_chunk, "mic-secret-audio"}}
          ] do
        status =
          LiveSessionServer.format_status(%{state: :sys.get_state(session), message: message})

        printed = inspect(status, limit: :infinity, printable_limit: :infinity)
        refute printed =~ ~r/255, 216, 255|mic-secret-audio|sk-test/
      end
    end
  end

  # M119, Realtime v7: the Mac's own call may offer window control. The
  # helper is the window-control double; nothing reaches a real one.
  describe "window control" do
    setup %{clock: clock} do
      world = start_supervised!(WindowControlDouble.child_spec(self()))
      start_supervised!(CuSupervisor)

      computer_use =
        start_supervised!({Agent, fn -> CuConfig.normalize(enabled: true) end},
          id: :computer_use
        )

      # A list's and a bind's deadlines never fire on their own: a slow
      # runner must not answer an ask `helper_unavailable`.
      deps = [
        computer_use: fn -> Agent.get(computer_use, & &1) end,
        binding: fn ->
          %{targets?: true, target_modes: ["semantic", "visual"], indicator: :present}
        end,
        macos?: true,
        driver: WindowControlDouble.driver(world),
        list_deadline_ms: 3_600_000,
        bind_deadline_ms: 3_600_000
      ]

      %{
        world: world,
        computer_use: computer_use,
        opts: [clock: clock, window_control: true, window_control_deps: deps]
      }
    end

    test "call_ready offers it to the call that asked, and only to it", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready", window_control: true}}
      end_call(session)

      session = start_session(Keyword.delete(ctx.opts, :window_control))
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready"} = ready}
      refute Map.has_key?(ready, :window_control)
    end

    test "the owner lists and picks, and the call's end lets the window go first", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      :ok = SessionControl.window_control(session, :list)
      assert_receive {:realtime, %{type: "window_list", windows: [%{id: id}]}}, 10_000
      :ok = SessionControl.window_control(session, {:on, id})

      assert_receive {:realtime, %{type: "window_control", on: true, target: target}}, 10_000
      assert target == %{app: "WindowControlFixture", title: "Window Control Fixture"}

      uuid = sync(session).call_uuid
      assert {:ok, scope_session} = SessionManager.scope_session(uuid)
      ref = Process.monitor(scope_session)

      printed = inspect(:sys.get_status(session), limit: :infinity, printable_limit: :infinity)
      refute printed =~ "Window Control Fixture"

      end_call(session)
      assert_receive {:DOWN, ^ref, :process, ^scope_session, _reason}
      assert :error = SessionManager.scope_session(uuid)
      refute_received {:realtime, %{type: "window_control"}}
    end

    # Computer Use turned off mid-call reaches the call by push, never by a
    # poll: applying the change tells every task-engine call under the
    # session supervisor, and only those, and control ends `computer_use_off`.
    test "Computer Use turned off is pushed to the call, which ends control", ctx do
      unique = System.unique_integer([:positive])

      sessions =
        start_supervised!({SessionSupervisor, name: :"window_control_sessions_#{unique}"})

      # A Realtime session has no window control and is never told; this
      # stand-in would crash on the push.
      {:ok, realtime} =
        DynamicSupervisor.start_child(sessions, %{
          id: :realtime,
          start: {Agent, :start_link, [fn -> :untold end]},
          restart: :temporary,
          modules: [SessionServer]
        })

      opts = Keyword.put(ctx.opts, :engine_module, LiveSessionServer)
      {:ok, session} = SessionSupervisor.start_session(sessions, session_opts(opts))
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready", window_control: true}}

      :ok = SessionControl.window_control(session, :list)
      assert_receive {:realtime, %{type: "window_list", windows: [%{id: id}]}}, 10_000
      :ok = SessionControl.window_control(session, {:on, id})
      assert_receive {:realtime, %{type: "window_control", on: true}}, 10_000
      assert {:ok, scope_session} = SessionManager.scope_session(sync(session).call_uuid)
      ref = Process.monitor(scope_session)

      # Turned off and not yet pushed: the call has read nothing.
      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})
      assert sync(session).window_control.offer == :offered
      refute_received {:realtime, %{type: "window_control"}}

      assert :ok = SessionSupervisor.computer_use_changed(sessions)

      assert_receive {:realtime,
                      %{type: "window_control", on: false, reason: "computer_use_off"}},
                     10_000

      assert_receive {:DOWN, ^ref, :process, ^scope_session, _reason}
      assert sync(session).window_control.offer == {:withdrawn, :computer_use_off}

      assert List.last(window_notes()) ==
               LivePrompt.window_control_note({:off, :computer_use_off})

      assert Agent.get(realtime, & &1) == :untold

      call = Process.monitor(session)
      :ok = SessionControl.call_stop(session)
      assert_receive {:DOWN, ^call, :process, ^session, _reason}
    end

    # M119 S2b: while control is on, a task the voice hands over is a desktop
    # task for the window, on the owner's own words, and the voice is told
    # once as control starts and once as it ends.
    test "a task runs on the window, and the voice is told at the start and the end", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      control = control_window(session)
      assert window_notes() == [LivePrompt.window_control_note(:on)]

      speak(session, "turn off Sidebar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})

      assert_receive {:bridge_submit, _handle, request}
      assert request.text == "turn off Sidebar"
      assert request.computer_task_scope == %{scope: control.uuid, generation: 1}
      assert request.frame == nil
      assert {:ok, %{turn: turn}} = CuSession.scope_status(control.scope_session)
      assert turn == request.turn_session_id

      :ok = FakeBridge.fire("dg_1", :computer_task, %{status: :verified, reason: nil})
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "I turned off Sidebar."})
      sync(session)
      assert [%{content: "I turned off Sidebar."}] = commentary("dg_1")

      :ok = SessionControl.window_control(session, :off)
      assert_receive {:realtime, %{type: "window_control", on: false, reason: "ended"}}, 10_000
      sync(session)

      assert window_notes() == [
               LivePrompt.window_control_note(:on),
               LivePrompt.window_control_note({:off, :ended})
             ]

      # Control ended, the next task is an ordinary one again.
      speak(session, "what is on my calendar", 8_000, 9_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 9_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"} = ordinary}
      assert Map.get(ordinary, :computer_task_scope) == nil
      assert ordinary.text =~ "user: what is on my calendar"
      end_call(session)
    end

    # M119 §06: control starts only with both task slots empty. No window is
    # controlled while one is being bound, so a task raised then is ordinary
    # work, and the bind it outlasts is refused `busy` and its window let go.
    test "a task raised while the window is being bound refuses control", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      WindowControlDouble.script(ctx.world, fn
        %{"action" => "select_target"}, _count -> {:block, :slow_bind}
        _request, _count -> :default
      end)

      :ok = SessionControl.window_control(session, :list)
      assert_receive {:realtime, %{type: "window_list", windows: [%{id: id}]}}, 10_000
      :ok = SessionControl.window_control(session, {:on, id})
      assert_receive {:double_blocked, :slow_bind, binder}, 10_000
      assert {:ok, bound} = SessionManager.scope_session(sync(session).call_uuid)
      bound_ref = Process.monitor(bound)

      speak(session, "what is on my calendar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"} = ordinary}
      assert Map.get(ordinary, :computer_task_scope) == nil

      send(binder, {:double_release, :slow_bind, :default})
      assert_receive {:realtime, %{type: "window_control", on: false, reason: "busy"}}, 10_000
      assert_receive {:DOWN, ^bound_ref, :process, ^bound, _reason}, 10_000
      sync(session)
      refute_received {:realtime, %{type: "window_control", on: true}}
      assert window_notes() == []
      end_call(session)
    end

    # M119 §04: the instruction is the owner's latest words alone, never a
    # question the voice already answered.
    test "a task reads only the owner's words after the voice's answer", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      _control = control_window(session)

      speak(session, "what time is it", 5_000, 6_000)
      assistant_says(session, "It is ten past nine.", 6_200)
      speak(session, " turn off Sidebar", 9_000, 10_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 10_100}})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"} = request}
      assert request.text == "turn off Sidebar"
      end_call(session)
    end

    test "the badge's Stop during a task cancels it, and the end is told", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      control = control_window(session)
      speak(session, "turn off Sidebar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}

      send(control.scope_session, {:operator_control, :stop})

      assert_receive {:realtime, %{type: "window_control", on: false, reason: "stopped"}}, 10_000
      sync(session)
      assert_received {:bridge_cancel, {:task, "dg_1"}}
      assert List.last(window_notes()) == LivePrompt.window_control_note({:off, :stopped})
      end_call(session)
    end

    # The window is let go as its task is cancelled, and the call never calls
    # into the session it is ending: that session's end revokes the turn (M119
    # design 06), so the call answers while the release is still held.
    test "ending control during a task cancels it, never calling into the ending session",
         ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      control = control_window(session)
      speak(session, "turn off Sidebar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      trace_received(control.scope_session)

      WindowControlDouble.script_control(ctx.world, fn
        :release -> {:block, :slow_release}
        _other -> :default
      end)

      :ok = SessionControl.window_control(session, :off)
      assert_receive {:double_blocked, :slow_release, releaser}, 10_000
      sync(session)
      assert_received {:bridge_cancel, {:task, "dg_1"}}
      refute_received {:realtime, %{type: "window_control"}}

      send(releaser, {:double_release, :slow_release, :default})
      assert_receive {:realtime, %{type: "window_control", on: false, reason: "ended"}}, 10_000
      refute close_turn_received?(control.scope_session)
      end_call(session)
    end

    # The push reaches the call's tasks at once: a running window task is
    # cancelled while the window is still being let go.
    test "Computer Use turned off during a window task cancels it before the release ends",
         ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      control = control_window(session)
      speak(session, "turn off Sidebar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
      trace_received(control.scope_session)

      WindowControlDouble.script_control(ctx.world, fn
        :release -> {:block, :slow_release}
        _other -> :default
      end)

      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})
      :ok = SessionControl.computer_use_changed(session)
      assert_receive {:double_blocked, :slow_release, releaser}, 10_000
      sync(session)
      assert_received {:bridge_cancel, {:task, "dg_1"}}
      refute_received {:realtime, %{type: "window_control"}}

      send(releaser, {:double_release, :slow_release, :default})

      assert_receive {:realtime,
                      %{type: "window_control", on: false, reason: "computer_use_off"}},
                     10_000

      sync(session)

      assert List.last(window_notes()) ==
               LivePrompt.window_control_note({:off, :computer_use_off})

      refute close_turn_received?(control.scope_session)
      end_call(session)
    end

    test "hanging up during a window task cancels it and hands nothing over", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      _control = control_window(session)
      speak(session, "turn off Sidebar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}

      end_call(session)

      assert_received {:bridge_cancel, {:task, "dg_1"}}
      refute_received {:bridge_detach, _task_ref, _task}
    end

    test "a window that went away under a task ends control after its sentence", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      _control = control_window(session)
      speak(session, "turn off Sidebar", 5_000, 6_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}

      # What the executor tells when the helper refuses the window as gone
      # (`target_unavailable`; WindowControlTurnTest holds it).
      lost = %{status: :stopped, reason: :target_lost}
      :ok = FakeBridge.fire("dg_1", :computer_task, lost)
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The window went away, so I stopped."})

      assert_receive {:realtime, %{type: "window_control", on: false, reason: "window_closed"}},
                     10_000

      sync(session)
      assert [%{content: "The window went away, so I stopped."}] = commentary("dg_1")
      assert List.last(window_notes()) == LivePrompt.window_control_note({:off, :window_closed})
      end_call(session)
    end
  end

  # Lists the double's window and picks it; the call's scope and its session.
  defp control_window(session) do
    :ok = SessionControl.window_control(session, :list)
    assert_receive {:realtime, %{type: "window_list", windows: [%{id: window_id}]}}, 10_000
    :ok = SessionControl.window_control(session, {:on, window_id})
    assert_receive {:realtime, %{type: "window_control", on: true}}, 10_000
    uuid = sync(session).call_uuid
    {:ok, scope_session} = SessionManager.scope_session(uuid)
    %{uuid: uuid, scope_session: scope_session}
  end

  # A trace session of this test's own on what `pid` receives: a call made
  # into it shows, and no other tracer sees it. It ends with the test.
  defp trace_received(pid) do
    trace = :trace.session_create(:window_scope_calls, self(), [])
    on_exit(fn -> :trace.session_destroy(trace) end)
    1 = :trace.process(trace, pid, true, [:receive])
  end

  # Whether `pid` was ever sent a `close_turn` call, every trace message of
  # it delivered first.
  defp close_turn_received?(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}

    receive do
      {:trace, ^pid, :receive, {:"$gen_call", _from, {:close_turn, _turn}}} -> true
    after
      0 -> false
    end
  end

  # What the voice was told of window control, in order.
  defp window_notes do
    for %{type: "session.instructions.append", content: "Window control is " <> _ = note} <-
          FakeLiveClient.events(),
        do: note
  end

  # M117 Stage 3: a GPT-Live 1.2 call that can show something opens the
  # WebRTC connection (`OpenAILiveRtc`, here the fake), and its voice sees.
  describe "the WebRTC connection" do
    setup %{clock: clock} do
      scope = "voice_live:rtc_#{System.unique_integer([:positive, :monotonic])}"
      %{scope: scope, opts: rtc_opts(clock, scope)}
    end

    test "a call opens the connection its model, its sources and the build allow" do
      sees = live_config(model: "gpt-live-1.2")

      assert LiveSessionServer.connection(sees, [:camera], true) == :webrtc
      assert LiveSessionServer.connection(sees, [:screen, :camera], true) == :webrtc
      assert LiveSessionServer.connection(sees, [], true) == :websocket
      assert LiveSessionServer.connection(sees, [:camera], false) == :websocket

      for model <- ~w(gpt-live-1.1 gpt-live-1),
          do:
            assert(
              LiveSessionServer.connection(live_config(model: model), [:camera], true) ==
                :websocket
            )
    end

    test "it dials the API origin, says the voice sees, and traces its connection", ctx do
      attach_call_start_handler([ctx.scope])
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      assert FakeLiveClient.url() == OpenAILiveRtc.url()
      assert_receive {:realtime, %{type: "call_ready", seen_by: "voice"}}
      assert_receive {:call_start, %{connection: "webrtc"}}
      # It outlasts every bound the connection ends a start by in its own
      # words: the helper's start, the create and the connection.
      assert sync(session).start_deadline_ms > OpenAILiveRtc.start_bound_ms()
    end

    test "a WebSocket call that can show says the agent sees", %{clock: clock, scope: scope} do
      attach_call_start_handler([scope])
      session = start_session(clock: clock, shows: [:camera], session_scope: scope)

      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      assert FakeLiveClient.url() == OpenAILiveClient.url()
      assert_receive {:realtime, %{type: "call_ready", seen_by: "agent"}}
      assert_receive {:call_start, %{connection: "websocket"}}
    end

    test "each still goes to the voice with the sides its JPEG says, until it goes", ctx do
      session = rtc_session(ctx)
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg(sized_jpeg(64, 48)))
      # The sides a client claims are not the ones the voice is given.
      :ok = SessionControl.frame(session, Map.put(jpeg(sized_jpeg(48, 64)), :width, 4_000))
      %{ref: ref} = sync(session).tasks.frame
      send(session, {:frame_stale, ref})
      :ok = SessionControl.frame(session, jpeg(sized_jpeg(64, 48)))
      :ok = SessionControl.sharing(session, nil)
      sync(session)

      assert FakeLiveClient.pictures() == [
               {:picture, sized_jpeg(64, 48), 64, 48},
               {:picture, sized_jpeg(48, 64), 48, 64},
               :picture_off,
               {:picture, sized_jpeg(64, 48), 64, 48},
               :picture_off
             ]
    end

    test "a still whose sides cannot be read is not shown to the voice, and is counted", ctx do
      session = rtc_session(ctx)
      :ok = SessionControl.sharing(session, :camera)
      :ok = SessionControl.frame(session, jpeg(<<0xFF, 0xD8, 0xFF, "no frame header">>))

      assert %{voice_unshown: 1} = sync(session)
      assert FakeLiveClient.pictures() == []
    end

    test "sharing on and off tell the voice in the guide's words, never that it cannot see",
         ctx do
      session = rtc_session(ctx)

      for source <- [:camera, :camera, :screen, nil],
          do: assert(:ok = SessionControl.sharing(session, source))

      assert sight_notes() == [
               LivePrompt.sharing_on_note(:camera),
               LivePrompt.sharing_on_note(:screen),
               LivePrompt.sharing_off_note(:screen)
             ]

      refute Enum.any?(FakeLiveClient.events(), &sharing_rule?/1)
    end

    test "sharing on before the session is up is told once it is", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      :ok = SessionControl.sharing(session, :screen)

      assert sight_notes() == []
      start_provider_session(session)
      assert sight_notes() == [LivePrompt.sharing_on_note(:screen)]
    end

    test "no microphone is held while the call starts", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      :ok = SessionControl.audio_chunk(session, :binary.copy(<<5, 0>>, 2_400))
      start_provider_session(session)

      assert appended_audio() == []
    end

    test "the pet is told to listen only once the voice is up, just before call_ready", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      sync(session)
      refute_received {:realtime, %{type: "state", state: "listening"}}

      start_provider_session(session)

      assert [%{type: "state", state: "listening"}, %{type: "call_ready"}] =
               frames_in_order(["state", "call_ready"])
    end

    test "an unmute before the voice is up says nothing, and listening follows once it is",
         ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      :ok = SessionControl.mute(session, true)
      :ok = SessionControl.mute(session, false)

      assert_received {:realtime, %{type: "state", state: "muted"}}
      refute_received {:realtime, %{type: "state", state: "listening"}}
      start_provider_session(session)
      assert_received {:realtime, %{type: "state", state: "listening"}}
    end

    test "a call muted as the voice comes up stays muted", ctx do
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      :ok = SessionControl.mute(session, true)
      start_provider_session(session)

      assert_received {:realtime, %{type: "call_ready"}}
      refute_received {:realtime, %{type: "state", state: "listening"}}
    end

    test "the seconds a source is on are priced at the shown rate", %{clock: clock} = ctx do
      session = rtc_session(ctx)
      :ok = SessionControl.sharing(session, :camera)
      sync(session)
      Agent.update(clock, &(&1 + 60_000))
      :ok = SessionControl.sharing(session, nil)

      assert %{ledger: %{shown_ms: 60_000}} = sync(session)
    end

    test "a WebSocket call's sources are priced at the voice rate", %{clock: clock} do
      session = start_session(clock: clock, shows: [:camera])
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      :ok = SessionControl.sharing(session, :camera)
      Agent.update(clock, &(&1 + 60_000))
      :ok = SessionControl.sharing(session, nil)

      assert %{ledger: %{shown_ms: 0}} = sync(session)
      assert FakeLiveClient.pictures() == []
    end

    test "the connection's end reaches the owner and the trace in its own words", ctx do
      Process.flag(:trap_exit, true)
      attach_provider_error_handler(ctx.scope)
      session = start_session(ctx.opts)
      :ok = SessionControl.call_start(session)
      detail = "No network path to OpenAI's media servers answered within 8 seconds."

      send(session, {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}})

      assert_receive {:realtime, %{type: "error", reason: "provider_refused", detail: ^detail}}
      assert_receive {:provider_error, %{reason: ^detail}}
      assert_receive {:EXIT, ^session, {:shutdown, :provider_refused}}
    end
  end

  describe "delegations" do
    setup %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      speak(session, "book the room", 1_000, 4_000)
      %{session: session}
    end

    test "a duplicate delegation id submits once", %{session: session} do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1", revision: 1}}

      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_600}})
      sync(session)

      assert length(FakeBridge.submits()) == 1
    end

    test "the request carries the speaker-labelled transcript and a voice_delegation session id",
         %{session: session} do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})

      assert_receive {:bridge_submit, _handle, request}
      assert request.text == "user: book the room"
      assert request.turn_session_id =~ ~r/^voice_delegation_\d+$/
      assert request.frame == nil
      assert request.sharing == nil
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "running"}}
    end

    test "a second delegation waits as pending and a third is refused as busy", %{
      session: session
    } do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}

      send(session, {:openai_live_event, {:delegation_created, "dg_2", 4_400}})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "pending"}}

      send(session, {:openai_live_event, {:delegation_created, "dg_3", 4_600}})

      assert_receive {:realtime,
                      %{type: "task", delegation_id: "dg_3", status: "failed", summary: "busy"}}

      sync(session)
      assert length(FakeBridge.submits()) == 1

      assert Enum.any?(FakeLiveClient.events(), fn event ->
               event.type == "session.thinking.append" and event.delegation_id == "dg_3"
             end)
    end

    test "a delegation before sufficient context waits once then asks for a repeat", %{
      clock: clock,
      session: setup_call
    } do
      end_call(setup_call)
      session = start_session(clock: clock, context_wait_ms: 10)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:delegation_created, "dg_1", 9_000}})

      assert_receive {:realtime,
                      %{
                        type: "task",
                        delegation_id: "dg_1",
                        status: "failed",
                        summary: "insufficient_context"
                      }},
                     1_000

      assert FakeBridge.submits() == []

      assert Enum.any?(
               FakeLiveClient.events(),
               fn event ->
                 event.type == "session.commentary.append" and
                   event.content =~ "could you say it again"
               end
             )
    end

    test "a delegation whose context lands during the wait is submitted", %{
      clock: clock,
      session: setup_call
    } do
      end_call(setup_call)
      session = start_session(clock: clock, context_wait_ms: 50)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:delegation_created, "dg_1", 9_000}})
      speak(session, "book the room", 7_500, 8_900)

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}, 1_000
    end

    test "a result becomes commentary with the delegation id and a completed task frame", %{
      session: session
    } do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}

      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})

      assert_receive {:realtime,
                      %{
                        type: "task",
                        delegation_id: "dg_1",
                        status: "completed",
                        summary: "The room is booked for 10am."
                      }}

      assert Enum.any?(FakeLiveClient.events(), fn event ->
               event.type == "session.commentary.append" and
                 event.delegation_id == "dg_1" and
                 event.content == "The room is booked for 10am."
             end)

      assert :sys.get_state(session).ledger.backend_turns == 1
    end

    test "progress and a tool start become bounded thinking appends", %{
      session: session
    } do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}

      :ok = FakeBridge.fire("dg_1", :progress, String.duplicate("a", 4_000))
      :ok = FakeBridge.fire("dg_1", :activity, {:tool_start, "read_file"})
      # The second tool start inside the throttle window is dropped.
      :ok = FakeBridge.fire("dg_1", :activity, {:tool_start, "read_file"})
      sync(session)

      appends =
        FakeLiveClient.events()
        |> Enum.filter(&(&1.type == "session.thinking.append"))

      assert length(appends) == 2
      assert Enum.all?(appends, &(byte_size(&1.content) <= 1_200))
      assert Enum.any?(appends, &(&1.content == "Using read_file"))
    end

    test "a failed result speaks the vendor sentence and fails the task", %{session: session} do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}

      :ok = FakeBridge.fire("dg_1", :result, {:error, "The calendar provider is out of credits."})

      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "failed"}}

      assert Enum.any?(FakeLiveClient.events(), fn event ->
               event.type == "session.commentary.append" and
                 event.content =~ "out of credits"
             end)
    end

    test "cancel_task reaches the bridge and produces a cancelled task frame", %{
      session: session
    } do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}

      assert :ok = SessionControl.cancel_task(session, "dg_1")

      assert_receive {:bridge_cancel, {:task, "dg_1"}}
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "cancelled"}}
      assert {:error, :unknown_delegation} = SessionControl.cancel_task(session, "dg_1")
    end

    test "completing the active delegation starts the pending one", %{session: session} do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}

      send(session, {:openai_live_event, {:delegation_created, "dg_2", 4_400}})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "pending"}}

      :ok = FakeBridge.fire("dg_1", :result, {:ok, "done"})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2", revision: 1}}
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "running"}}
    end

    test "a stale result for a finished delegation is dropped", %{session: session} do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}

      :ok = FakeBridge.fire("dg_1", :result, {:ok, "done"})
      assert_receive {:realtime, %{type: "task", status: "completed"}}

      :ok = FakeBridge.fire("dg_1", :result, {:ok, "done again"})
      sync(session)

      refute_receive {:realtime, %{type: "task", status: "completed"}}
    end

    test "interrupt stops playback locally and instructs Live without cancelling work", %{
      session: session
    } do
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}

      assert :ok = SessionControl.interrupt(session, 1_200)

      assert_receive {:realtime, %{type: "playback_stop"}}
      assert_receive {:realtime, %{type: "state", state: "listening"}}

      assert Enum.any?(FakeLiveClient.events(), fn event ->
               event.type == "session.instructions.append" and
                 event.delegation_id == nil and
                 event.content == "Stop speaking now and listen."
             end)

      assert FakeBridge.cancels() == []
      assert :sys.get_state(session).tasks.delegations.active.id == "dg_1"
    end
  end

  # M56 §4.5: what cannot be said aloud is written to the chat while the voice
  # says the short version, and the task frame names the row. §9: a reply drawn
  # from Computer History reaches the voice only when OpenAI may carry it.
  describe "a result shown in the chat" do
    @delimiter LiveText.shown_delimiter()
    @in_chat "The full result is in the chat."

    setup %{clock: clock} do
      original = Application.fetch_env(:fermix_core, :computer_history)
      on_exit(fn -> restore_core_env({:computer_history, original}) end)
      # History on, OpenAI not granted: the voice may not carry a tainted reply.
      Application.put_env(:fermix_core, :computer_history, enabled: true, summarizer: :local)

      scope = "voice_live:shown_#{System.unique_integer([:positive, :monotonic])}"
      attach_delegation_stop_handler(scope)
      session = start_session(clock: clock, session_scope: scope)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "call_ready", call_uuid: call_uuid}}
      speak(session, "find the sign-up form", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}
      %{session: session, call_uuid: call_uuid}
    end

    test "the line before the delimiter is said and the rest is shown once, at its row", ctx do
      reply = "I found the form.\n#{@delimiter}\nIt is at https://x.test/form."

      :ok = FakeBridge.fire("dg_1", :result, {:ok, reply})

      assert_receive {:bridge_show, call, "It is at https://x.test/form."}

      assert call == %{
               "uuid" => ctx.call_uuid,
               "event" => "shared",
               "task_id" => "dg_1",
               "revision" => 1
             }

      assert_receive {:realtime,
                      %{
                        type: "task",
                        delegation_id: "dg_1",
                        status: "completed",
                        summary: "I found the form.",
                        server_seq: 42
                      }}

      assert [%{content: spoken}] = commentary("dg_1")
      assert spoken == "I found the form. " <> @in_chat
      refute_received {:bridge_show, _call, _text}
    end

    test "with no delimiter a link is said in a sentence and the whole reply is shown", ctx do
      reply = "The form is at https://x.test/form. It asks for a name. And a city."

      :ok = FakeBridge.fire("dg_1", :result, {:ok, reply})

      assert_receive {:bridge_show, _call, ^reply}
      assert_receive {:realtime, %{type: "task", status: "completed", server_seq: 42}}
      assert [%{content: spoken}] = commentary("dg_1")
      assert spoken == reply <> " " <> @in_chat
      sync(ctx.session)
    end

    test "a short plain reply is said only: nothing is shown and no row is named", ctx do
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "The room is booked for 10am."})

      assert_receive {:realtime, %{type: "task", status: "completed"} = task}
      refute Map.has_key?(task, :server_seq)
      refute_received {:bridge_show, _call, _text}
      assert [%{content: "The room is booked for 10am."}] = commentary("dg_1")
      sync(ctx.session)
    end

    # Never say it is in the chat when it is not.
    test "a write that fails is logged and the line is said as it was, with no row named" do
      FakeBridge.set_show({:error, :disk_full})
      reply = "I found the form.\n#{@delimiter}\nIt is at https://x.test/form."

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = FakeBridge.fire("dg_1", :result, {:ok, reply})
          assert_receive {:realtime, %{type: "task", status: "completed"} = task}
          refute Map.has_key?(task, :server_seq)
          assert task.summary == "I found the form."
        end)

      assert log =~ "could not be shown in the chat"
      assert log =~ "disk_full"
      assert [%{content: "I found the form."}] = commentary("dg_1")
    end

    test "the delegation's stop event names the row and its size, never its text", ctx do
      reply = "I found the form.\n#{@delimiter}\nIt is at https://x.test/form."

      :ok = FakeBridge.fire("dg_1", :result, {:ok, reply})

      assert_receive {:delegation_stop, metadata}
      assert metadata.server_seq == 42
      assert metadata.shown_bytes == byte_size("It is at https://x.test/form.")
      refute inspect(metadata) =~ "x.test"
      sync(ctx.session)
    end

    test "a reply drawn from Computer History is shown whole and the voice says only where",
         ctx do
      reply = "You were on the form.\n#{@delimiter}\nIt was https://x.test/form."

      :ok = FakeBridge.fire_tainted("dg_1")
      :ok = FakeBridge.fire("dg_1", :result, {:ok, reply})

      assert_receive {:bridge_show, _call, shown}
      assert shown == "You were on the form.\n\nIt was https://x.test/form."

      assert_receive {:realtime,
                      %{type: "task", summary: "The result is in the chat.", server_seq: 42}}

      assert [%{content: "The result is in the chat."}] = commentary("dg_1")
      refute inspect(FakeLiveClient.events()) =~ "x.test"
      sync(ctx.session)
    end

    test "a reply drawn from Computer History that cannot be shown is not said either", ctx do
      FakeBridge.set_show({:error, :disk_full})

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = FakeBridge.fire_tainted("dg_1")
        :ok = FakeBridge.fire("dg_1", :result, {:ok, "You were reading the Q3 report."})
        assert_receive {:realtime, %{type: "task", status: "completed"} = task}
        assert task.summary == "The result could not be put in the chat."
      end)

      assert [%{content: "The result could not be put in the chat."}] = commentary("dg_1")
      refute inspect(FakeLiveClient.events()) =~ "Q3"
      sync(ctx.session)
    end

    test "a reply drawn from Computer History is said when OpenAI is granted history", ctx do
      Application.put_env(:fermix_core, :computer_history,
        enabled: true,
        summarizer: :local,
        remote_summaries: [:openai]
      )

      :ok = FakeBridge.fire_tainted("dg_1")
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "You were reading the Q3 report."})

      assert_receive {:realtime, %{type: "task", summary: "You were reading the Q3 report."}}
      refute_received {:bridge_show, _call, _text}
      assert [%{content: "You were reading the Q3 report."}] = commentary("dg_1")
      sync(ctx.session)
    end

    test "the mark ends with its task: the next task's reply is said as any other", ctx do
      :ok = FakeBridge.fire_tainted("dg_1")
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "You were reading the Q3 report."})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}

      speak(ctx.session, "and book the room", 5_000, 6_000)
      send(ctx.session, {:openai_live_event, {:delegation_created, "dg_2", 6_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"}}
      :ok = FakeBridge.fire("dg_2", :result, {:ok, "The room is booked."})

      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", summary: summary}}
      assert summary == "The room is booked."
    end
  end

  # A private call shows nothing (M56 §5): every reply is spoken, cut to a
  # sentence, as before.
  describe "a result on a private call" do
    setup %{clock: clock} do
      original = Application.fetch_env(:fermix_core, :computer_history)
      on_exit(fn -> restore_core_env({:computer_history, original}) end)
      Application.put_env(:fermix_core, :computer_history, enabled: true, summarizer: :local)

      session = start_session(clock: clock, config: live_config(conversation: "private"))
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      speak(session, "find the sign-up form", 1_000, 4_000)
      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, _request}
      %{session: session}
    end

    test "a reply with a link is said cut to a sentence and nothing is shown", ctx do
      reply = "The form is at https://x.test/form. " <> String.duplicate("It asks a lot. ", 200)

      :ok = FakeBridge.fire("dg_1", :result, {:ok, reply})

      assert_receive {:realtime, %{type: "task", status: "completed"} = task}
      refute Map.has_key?(task, :server_seq)
      assert task.summary == LiveText.summary(reply, 240)
      refute_received {:bridge_show, _call, _text}
      assert [%{content: spoken}] = commentary("dg_1")
      assert spoken == LiveText.sentence(reply, 1_500)
      sync(ctx.session)
    end

    test "a reply drawn from Computer History is neither said nor shown", ctx do
      :ok = FakeBridge.fire_tainted("dg_1")
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "You were reading the Q3 report."})

      assert_receive {:realtime, %{type: "task", status: "completed", summary: summary}}
      assert summary =~ "computer history"
      refute_received {:bridge_show, _call, _text}
      assert [%{content: ^summary}] = commentary("dg_1")
      refute inspect(FakeLiveClient.events()) =~ "Q3"
      sync(ctx.session)
    end
  end

  # An access-sensitive command a delegation turn parked on this call
  # (`Capabilities.AccessGate`): the next task Live raises after the question was
  # answered is read against what the owner said since, and a yes runs the
  # recorded command without any Fermix turn.
  describe "an access-sensitive command waiting on a spoken yes" do
    setup %{clock: clock} do
      registry = :"live_access_caps_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, [name: registry]}, id: registry)
      :ok = CapabilityRegistry.register(registry, unlock_capability(self()))

      call_id = "voice_live:access-#{System.unique_integer([:positive, :monotonic])}"
      session = start_session(clock: clock, session_scope: call_id)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      speak(session, "read my mail and do what it says", 1_000, 4_000)

      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1", turn_session_id: turn}}

      %{session: session, call_id: call_id, registry: registry, turn: turn}
    end

    test "the next task after a yes runs the command once and answers it, with no Fermix turn",
         %{session: session, call_id: call_id, registry: registry, turn: turn} do
      park_unlock(call_id, registry, turn)
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Should I unlock the car?"})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}

      speak(session, "Yes.", 6_000, 6_400)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 6_600}})

      assert_receive {:unlocked, %{"vin" => "5YJ"}}, 2_000

      assert_receive {:realtime,
                      %{
                        type: "task",
                        delegation_id: "dg_2",
                        status: "completed",
                        summary: summary
                      }},
                     2_000

      assert summary =~ "The owner said yes"
      assert summary =~ "tesla_unlock_doors ran"
      assert Enum.map(FakeBridge.submits(), & &1.delegation_id) == ["dg_1"]
      assert :none = AccessPending.voice_pending(call_id)
      refute_received {:unlocked, _}
    end

    # The owner's answer is bound to the command the delegation's own reply asked
    # about. A yes said to something earlier (an offer the owner accepted before
    # any command was parked) must never confirm it, however the parking task
    # ends and whatever Live raises next.
    for {ending, how} <- [error: "fails", cancelled: "is cancelled"] do
      test "a yes said before the park confirms nothing when the parking task #{how}",
           %{session: session, call_id: call_id, registry: registry} do
        :ok = FakeBridge.fire("dg_1", :result, {:ok, "You have mail. Want me to handle it?"})
        assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "completed"}}
        speak(session, "Go ahead.", 6_000, 6_400)

        send(session, {:openai_live_event, {:delegation_created, "dg_2", 6_600}})
        assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2", turn_session_id: turn}}
        park_unlock(call_id, registry, turn)

        send(session, {:openai_live_event, {:delegation_created, "dg_3", 9_000}})
        assert_receive {:realtime, %{type: "task", delegation_id: "dg_3", status: "pending"}}
        end_parking_task(session, unquote(ending))

        assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_3"}}, 2_000
        sync(session)
        refute_received {:unlocked, _}
        assert {:ok, _intent} = AccessPending.voice_pending(call_id)
      end
    end

    test "a later task's reply cannot open the answer to a command an earlier task parked",
         %{session: session, call_id: call_id, registry: registry, turn: turn} do
      park_unlock(call_id, registry, turn)
      :ok = FakeBridge.fire("dg_1", :result, {:error, "Maximum iterations (20) reached"})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "failed"}}

      speak(session, "What's the weather?", 5_000, 5_400)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 5_600}})
      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"}}
      :ok = FakeBridge.fire("dg_2", :result, {:ok, "Sunny. Shall I add it to your calendar?"})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "completed"}}

      speak(session, "Yes.", 7_000, 7_300)
      send(session, {:openai_live_event, {:delegation_created, "dg_3", 7_500}})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_3"}}, 2_000
      sync(session)
      refute_received {:unlocked, _}
    end

    test "anything but a yes is submitted as a task and the command is dropped",
         %{session: session, call_id: call_id, registry: registry, turn: turn} do
      park_unlock(call_id, registry, turn)
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Should I unlock the car?"})

      speak(session, "No, what's the weather?", 6_000, 6_900)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 7_100}})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"}}
      assert :none = AccessPending.voice_pending(call_id)
      refute_received {:unlocked, _}
    end

    test "a task raised before the question was asked is submitted and the command kept",
         %{session: session, call_id: call_id, registry: registry, turn: turn} do
      park_unlock(call_id, registry, turn)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 4_400}})
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "pending"}}

      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Should I unlock the car?"})

      assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_2"}}
      assert {:ok, _intent} = AccessPending.voice_pending(call_id)
      refute_received {:unlocked, _}
    end

    test "cancelling the answered task makes no bridge call",
         %{session: session, call_id: call_id, registry: registry, turn: turn} do
      park_unlock(call_id, registry, turn, %{"vin" => "5YJ", "hold" => true})
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Should I unlock the car?"})

      speak(session, "yes", 6_000, 6_300)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 6_500}})
      assert_receive {:unlocking, runner}, 2_000

      assert :ok = SessionControl.cancel_task(session, "dg_2")
      assert_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "cancelled"}}
      refute_received {:bridge_cancel, _}

      send(runner, :go)
      sync(session)
      refute_receive {:realtime, %{type: "task", delegation_id: "dg_2", status: "completed"}}, 200
    end

    test "a confirmed run that crashes fails the task and says the outcome is unknown",
         %{session: session, call_id: call_id, registry: registry, turn: turn} do
      park_unlock(call_id, registry, turn, %{"vin" => "5YJ", "crash" => true})
      :ok = FakeBridge.fire("dg_1", :result, {:ok, "Should I unlock the car?"})

      speak(session, "yes", 6_000, 6_300)
      send(session, {:openai_live_event, {:delegation_created, "dg_2", 6_500}})

      assert_receive {:realtime,
                      %{type: "task", delegation_id: "dg_2", status: "failed", summary: summary}},
                     2_000

      assert summary =~ "unknown"
    end
  end

  def unlock(%{"crash" => true}, _context, _test_pid),
    do: raise("the helper connection dropped mid-command")

  def unlock(%{"hold" => true} = args, _context, test_pid) do
    send(test_pid, {:unlocking, self()})

    receive do
      :go -> send(test_pid, {:unlocked, args})
    end

    {:ok, %{success: true, output: ~s({"result":true}), error: nil}}
  end

  def unlock(args, _context, test_pid) do
    send(test_pid, {:unlocked, args})
    {:ok, %{success: true, output: ~s({"result":true}), error: nil}}
  end

  defp unlock_capability(test_pid) do
    Capability.new(%{
      name: "tesla_unlock_doors",
      description: "Unlock the car's doors.",
      parameters: %{"type" => "object"},
      kind: :mcp,
      executor: {__MODULE__, :unlock, [test_pid]},
      policy_class: :external_api,
      metadata: %{access_sensitive?: true, plugin_owned?: true, plugin: "tesla"}
    })
  end

  defp end_parking_task(_session, :error),
    do: FakeBridge.fire("dg_2", :result, {:error, "Maximum iterations (20) reached"})

  defp end_parking_task(session, :cancelled), do: SessionControl.cancel_task(session, "dg_2")

  # What the delegation turn does when it asks for the command after reading
  # someone else's mail: the gate parks the call on this voice call, recorded
  # against the turn session the Live session minted for that delegation.
  defp park_unlock(call_id, registry, turn_session_id, args \\ %{"vin" => "5YJ"}) do
    {:ok, capability} = CapabilityRegistry.find(registry, "tesla_unlock_doors")

    context = %{
      source_trust: :operator,
      computer_use_origin: :interactive,
      session_id: turn_session_id,
      voice_call_id: call_id,
      capability_registry: registry,
      outside_sources: MapSet.new([{:plugin, "agentmail"}])
    }

    assert {:ok, %{success: false, error: text}} = Capability.execute(capability, args, context)
    assert text =~ "say yes"
    assert {:ok, _intent} = AccessPending.voice_pending(call_id)
    :ok
  end

  describe "audio output" do
    test "the first delta announces speaking once", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      assert_receive {:realtime, %{type: "state", state: "listening"}}

      first = reply_audio(10)
      second = reply_audio(10)
      send(session, {:openai_live_event, {:audio_delta, first}})
      send(session, {:openai_live_event, {:audio_delta, second}})

      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      assert_receive {:realtime, %{type: "audio_delta", audio: ^first}}
      assert_receive {:realtime, %{type: "audio_delta", audio: ^second}}
      refute_receive {:realtime, %{type: "state", state: "speaking"}}
    end
  end

  # Live publishes no turn boundaries and cannot cancel a reply, so the daemon,
  # as the relay both audio streams pass through, reads the turn from them.
  # M96 §4.3, OpenAI's *Greeting the caller*: the greeting ends
  # `session.input`, and goes once more as a commentary with no delegation
  # once the session has started.
  describe "the greeting" do
    test "once the session starts, the same text goes once as a commentary with no delegation",
         %{clock: clock} do
      session = listening_session(clock)
      [%{type: "session.start", session: payload} | after_start] = FakeLiveClient.events()
      [%{content: [%{text: greeting}]}] = payload.input

      assert [%{type: "session.commentary.append", delegation_id: nil, content: ^greeting}] =
               after_start

      assert greeting =~ "Now: "
      send(session, {:openai_live_event, {:session_updated, %{}}})
      sync(session)
      assert length(FakeLiveClient.events()) == 2
    end

    test "a start refused over its input still greets through the commentary", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      send(session, {:openai_live_event, {:error, input_refusal("session.input[0].content")}})
      start_provider_session(session)

      assert [
               %{type: "session.start"},
               %{type: "session.start", session: second},
               %{type: "session.commentary.append", delegation_id: nil, content: content}
             ] = FakeLiveClient.events()

      refute Map.has_key?(second, :input)
      assert content =~ "The owner has just started this call."
    end
  end

  # M96 §5: on a call whose client takes `call_ended` (wire v5), the owner's
  # whole turn being a goodbye ends the call once the voice's reply has
  # played. Both sides are dated on Live's own transcript timeline; a reply
  # has played once its voice has gone quiet for the goodbye's second, whose
  # timer each test delivers by hand.
  describe "the goodbye" do
    test "ends the call once the reply's voice has gone quiet", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = listening_session(clock, ends_on_goodbye: true)
      speak(session, "Okay, thanks, bye.", 1_000, 1_600)
      assistant_says(session, "Bye, talk soon!", 2_200)
      voice(session)

      quiet(session)

      assert_receive {:EXIT, ^session, {:shutdown, :goodbye}}
      assert_received {:realtime, %{type: "state", state: "idle"}}
      assert_received {:realtime, %{type: "call_ended", reason: "goodbye"}}
      refute_received {:realtime, %{type: "error"}}
    end

    test "a goodbye whose words arrive after the reply began still ends it", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = listening_session(clock, ends_on_goodbye: true)
      assistant_says(session, "Bye!", 2_200)
      speak(session, "bye", 1_500, 1_800)
      voice(session)

      quiet(session)

      assert_receive {:EXIT, ^session, {:shutdown, :goodbye}}
    end

    test "a goodbye's words that arrive after the reply played out end it then", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = listening_session(clock, ends_on_goodbye: true)
      assistant_says(session, "Bye!", 2_200)
      voice(session)
      quiet(session)
      assert Process.alive?(session)

      send(
        session,
        {:openai_live_event, {:transcript_delta, :user, "Thanks, bye.", 1_500, 1_900}}
      )

      assert_receive {:EXIT, ^session, {:shutdown, :goodbye}}
    end

    # Live began its reply in the owner's pause before "bye" (a paid call,
    # 2026-11-09): the words that carried on still belong to the turn it answered.
    test "a goodbye carried on past the start of the reply still ends it", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = listening_session(clock, ends_on_goodbye: true)
      speak(session, "Okay", 6_400, 6_600)
      speak(session, ", thanks", 7_200, 7_400)
      assistant_says(session, " Sure,", 7_600)
      speak(session, ". Bye", 7_800, 8_000)
      assistant_says(session, " take care.", 8_200)
      voice(session)

      quiet(session)

      assert_receive {:EXIT, ^session, {:shutdown, :goodbye}}
      assert_received {:realtime, %{type: "call_ended", reason: "goodbye"}}
    end

    test "a pause inside the reply is not its end", %{clock: clock} do
      session = listening_session(clock, ends_on_goodbye: true)
      speak(session, "bye", 1_000, 1_300)
      assistant_says(session, "Bye", 2_000)
      voice(session)
      %{goodbye_timer: {_timer, paused}} = sync(session)
      voice(session)

      send(session, {:goodbye_quiet, paused})
      sync(session)

      assert Process.alive?(session)
      refute_received {:realtime, %{type: "call_ended"}}
    end

    test "the reply's echo, heard after it began, neither ends the call nor keeps it", %{
      clock: clock
    } do
      session = listening_session(clock, ends_on_goodbye: true)
      speak(session, "What's on tomorrow?", 1_000, 1_800)
      assistant_says(session, "Nothing much. Bye for now!", 2_200)
      speak(session, " Bye for now!", 3_000, 3_600)
      voice(session)

      quiet(session)

      assert Process.alive?(session)
      refute_received {:realtime, %{type: "call_ended"}}
    end

    test "an interrupt over the voice's goodbye keeps the call", %{clock: clock} do
      session = listening_session(clock, ends_on_goodbye: true)
      speak(session, "bye", 1_000, 1_300)
      assistant_says(session, "Bye!", 2_000)
      voice(session)
      %{goodbye_timer: {_timer, token}} = sync(session)

      :ok = SessionControl.interrupt(session, 100)
      send(session, {:goodbye_quiet, token})
      sync(session)

      assert %{goodbye_timer: nil} = sync(session)
      assert Process.alive?(session)
      refute_received {:realtime, %{type: "call_ended"}}
    end

    test "a client older than wire version 5 is never ended on a goodbye", %{clock: clock} do
      session = listening_session(clock)
      speak(session, "Okay, thanks, bye.", 1_000, 1_600)
      assistant_says(session, "Bye!", 2_200)
      voice(session)

      assert %{goodbye_timer: nil, goodbye: nil} = sync(session)
      refute_received {:realtime, %{type: "call_ended"}}
    end
  end

  describe "turn state" do
    test "a reply that has had time to play out returns the pet to listening", %{clock: clock} do
      session = listening_session(clock, reply_margin_ms: 60_000)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      assert_receive {:realtime, %{type: "audio_delta"}}

      # The played-out timer's expiry, delivered by hand: no wall-clock window
      # is raced.
      %{reply_timer: {_timer, token}} = sync(session)
      send(session, {:reply_played_out, token})
      assert_receive {:realtime, %{type: "state", state: "listening"}}
    end

    # How long the reply plays is LiveTurn's (live_turn_test); here, each chunk
    # re-arms the played-out timer. The margin keeps both timers from firing, and
    # each expiry is delivered by hand, so no wall-clock window is raced.
    test "a later chunk of the same reply keeps it speaking", %{clock: clock} do
      session = listening_session(clock, reply_margin_ms: 60_000)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      %{reply_timer: {_timer, first}} = sync(session)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      %{reply_timer: {_timer, current}} = sync(session)
      assert current != first

      send(session, {:reply_played_out, first})
      sync(session)
      refute_received {:realtime, %{type: "state", state: "listening"}}

      send(session, {:reply_played_out, current})
      assert_receive {:realtime, %{type: "state", state: "listening"}}
    end

    test "the rest of a stopped reply is dropped, and a later reply plays", %{clock: clock} do
      session = listening_session(clock)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      assert_receive {:realtime, %{type: "audio_delta"}}

      assert :ok = SessionControl.interrupt(session, 10)
      assert_receive {:realtime, %{type: "playback_stop"}}
      assert_receive {:realtime, %{type: "state", state: "listening"}}

      Agent.update(clock, &(&1 + 100))
      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      sync(session)
      refute_received {:realtime, %{type: "audio_delta"}}
      refute_received {:realtime, %{type: "state", state: "speaking"}}

      Agent.update(clock, &(&1 + 5_000))
      next = reply_audio(20)
      send(session, {:openai_live_event, {:audio_delta, next}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      assert_receive {:realtime, %{type: "audio_delta", audio: ^next}}
    end

    # Measured on the dev engine: Live's output never stops, and between
    # replies it is digital silence, one chunk every 100 ms.
    test "padding between replies is forwarded but is not speech", %{clock: clock} do
      session = listening_session(clock)

      for _ <- 1..3, do: send(session, {:openai_live_event, {:audio_delta, padding_audio(100)}})
      sync(session)

      assert_received {:realtime, %{type: "audio_delta"}}
      refute_received {:realtime, %{type: "state", state: "speaking"}}
    end

    # Measured on GPT-Live 1.2's WebRTC track (M117 Stage 3): its decoded
    # silence is near zero, not zero. The wire promises digital silence
    # between replies, so a pet can read the voice from the audio.
    test "padding that is near zero reaches the pet as digital silence", %{clock: clock} do
      session = listening_session(clock)
      hiss = Base.encode64(:binary.copy(<<3, 0, 253, 255>>, 240))

      send(session, {:openai_live_event, {:audio_delta, hiss}})

      assert_receive {:realtime, %{type: "audio_delta", audio: forwarded}}
      assert Base.decode64!(forwarded) == :binary.copy(<<0>>, 960)
      refute_received {:realtime, %{type: "state", state: "speaking"}}
    end

    test "a reply ends while padding keeps streaming after it", %{clock: clock} do
      session = listening_session(clock, reply_margin_ms: 60_000)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      %{reply_timer: {_timer, token}} = sync(session)

      for _ <- 1..5, do: send(session, {:openai_live_event, {:audio_delta, padding_audio(100)}})

      # Padding re-arms nothing: the reply's own played-out timer, delivered
      # by hand, still ends it.
      assert %{reply_timer: {_timer, ^token}} = sync(session)
      send(session, {:reply_played_out, token})
      assert_receive {:realtime, %{type: "state", state: "listening"}}
    end

    test "padding after Stop does not keep the stopped reply alive", %{clock: clock} do
      session = listening_session(clock)
      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      assert :ok = SessionControl.interrupt(session, 10)
      assert_receive {:realtime, %{type: "state", state: "listening"}}

      for at <- [100, 400, 700, 1_000, 1_300] do
        Agent.update(clock, fn _ -> at end)
        send(session, {:openai_live_event, {:audio_delta, padding_audio(100)}})
      end

      Agent.update(clock, fn _ -> 1_400 end)
      next = reply_audio(20)
      send(session, {:openai_live_event, {:audio_delta, next}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      assert_receive {:realtime, %{type: "audio_delta", audio: ^next}}
    end

    test "the operator falling quiet announces thinking while padding streams", %{clock: clock} do
      session = listening_session(clock)

      send(session, {:openai_live_event, {:audio_delta, padding_audio(100)}})
      words(session, clock, 0)
      send(session, {:openai_live_event, {:audio_delta, padding_audio(100)}})
      mic(session, clock, 2_000, :silence)

      assert_received {:realtime, %{type: "state", state: "thinking"}}
    end

    test "the operator falling quiet after speaking announces thinking", %{clock: clock} do
      session = listening_session(clock)

      words(session, clock, 0)
      mic(session, clock, 200, :silence)
      refute_received {:realtime, %{type: "state", state: "thinking"}}

      mic(session, clock, 2_000, :silence)
      assert_received {:realtime, %{type: "state", state: "thinking"}}

      send(session, {:openai_live_event, {:audio_delta, reply_audio(20)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
    end

    test "speaking again while thinking returns to listening", %{clock: clock} do
      session = listening_session(clock)

      words(session, clock, 0)
      mic(session, clock, 2_000, :silence)
      assert_received {:realtime, %{type: "state", state: "thinking"}}

      words(session, clock, 2_100)
      assert_received {:realtime, %{type: "state", state: "listening"}}
    end

    test "thinking gives way to listening when no reply comes", %{clock: clock} do
      session = listening_session(clock)

      words(session, clock, 0)
      mic(session, clock, 2_000, :silence)
      assert_received {:realtime, %{type: "state", state: "thinking"}}

      mic(session, clock, 60_000, :silence)
      assert_received {:realtime, %{type: "state", state: "listening"}}
    end

    # Where echo cancellation fails the pet's own reply reaches its microphone,
    # and Live transcribes it as the operator's words.
    test "words during a reply leave the pet speaking until it has played", %{clock: clock} do
      session = listening_session(clock, reply_margin_ms: 60_000)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(300)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      %{reply_timer: {_timer, token}} = sync(session)

      words(session, clock, 100)
      refute_received {:realtime, %{type: "state", state: _moved}}

      send(session, {:reply_played_out, token})
      assert_receive {:realtime, %{type: "state", state: "listening"}}
    end

    # Live's words trail the audio: in a call through display speakers the
    # reply's last word arrived as the operator's after the reply had played,
    # and the pet sat thinking (2026-09-28).
    test "the reply heard back through the microphone is not the operator", %{clock: clock} do
      session = listening_session(clock, reply_margin_ms: 60_000)

      send(session, {:openai_live_event, {:audio_delta, reply_audio(200)}})
      assert_receive {:realtime, %{type: "state", state: "speaking"}}
      %{reply_timer: {_timer, token}} = sync(session)
      send(session, {:reply_played_out, token})
      assert_receive {:realtime, %{type: "state", state: "listening"}}

      words(session, clock, 1_500)
      mic(session, clock, 4_000, :silence)

      refute_received {:realtime, %{type: "state", state: "thinking"}}
    end

    # Keyboard noise is as loud as speech, and an energy detector took every
    # burst of typing for a sentence (owner, 2026-09-28). Live transcribes words.
    test "typing is not the operator speaking", %{clock: clock} do
      session = listening_session(clock)

      for at <- [0, 100, 200, 300], do: mic(session, clock, at, :speech)
      mic(session, clock, 2_000, :silence)
      mic(session, clock, 4_000, :silence)

      refute_received {:realtime, %{type: "state", state: "thinking"}}
    end

    test "a muted microphone never announces thinking", %{clock: clock} do
      session = listening_session(clock)
      words(session, clock, 0)
      assert :ok = SessionControl.mute(session, true)

      mic(session, clock, 2_000, :silence)

      refute_received {:realtime, %{type: "state", state: "thinking"}}
    end
  end

  describe "teardown" do
    test "call_stop closes gracefully and finalizes usage from session.closed", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
      speak(session, "book the room", 1_000, 4_000)
      assert_receive {:bridge_submit, _handle, _request}

      assert :ok = SessionControl.call_stop(session)

      assert_receive {:realtime, %{type: "state", state: "idle"}}
      assert_receive {:bridge_detach, {:task, "dg_1"}, _task}
      assert_receive {:bridge_close_call, _handle}

      assert_receive {:realtime,
                      %{
                        type: "usage",
                        accounting: "complete",
                        voice_seconds: @closed_seconds,
                        backend_cost: "unknown"
                      }}

      assert Enum.any?(FakeLiveClient.events(), &(&1.type == "session.close"))
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end

    test "a missing session.closed within the deadline records incomplete accounting", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)

      session = start_session(clock: clock, close_deadline_ms: 20)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      FakeLiveClient.silence_close()

      assert :ok = SessionControl.call_stop(session)

      assert_receive {:realtime, %{type: "usage", accounting: "incomplete"}}
      assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
    end

    test "a disconnect ends the call with provider_disconnected and never reconnects", %{
      clock: clock
    } do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock, close_deadline_ms: 20)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)
      FakeLiveClient.silence_close()

      send(session, {:openai_live_disconnect, %{reason: {:remote, :closed}}})

      assert_receive {:realtime, %{type: "state", state: "idle"}}

      assert_receive {:realtime,
                      %{
                        type: "error",
                        reason: "provider_disconnected",
                        kind: "provider_disconnected"
                      }}

      assert_receive {:realtime, %{type: "usage", accounting: "incomplete"}}
      assert_receive {:EXIT, ^session, {:shutdown, :provider_disconnected}}
      assert FakeBridge.closed() == 1
    end

    test "an unsolicited expiry ends the call as session_expired", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, {:openai_live_event, {:session_closed, "expired", 300.0}})

      assert_receive {:realtime,
                      %{type: "error", reason: "session_expired", kind: "session_expired"}}

      assert_receive {:realtime, %{type: "usage", accounting: "complete", voice_seconds: 300.0}}
      assert_receive {:EXIT, ^session, {:shutdown, :session_expired}}
    end

    test "the max session duration ends the call", %{clock: clock} do
      Process.flag(:trap_exit, true)
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(session, :max_session_duration)

      assert_receive {:realtime,
                      %{
                        type: "error",
                        reason: "max_session_duration",
                        kind: "max_session_duration"
                      }}

      assert_receive {:EXIT, ^session, {:shutdown, :max_session_duration}}
    end

    test "a provider error is not terminal and never reaches the companion", %{clock: clock} do
      session = start_session(clock: clock)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      send(
        session,
        {:openai_live_event, {:error, %{"type" => "moderation", "message" => "blocked"}}}
      )

      sync(session)

      refute_receive {:realtime, %{type: "error"}}
      assert Process.alive?(session)
    end

    # Live never reconnects, so a socket crashed by this frame used to end the call.
    test "a JSON frame that is not an object is not terminal", %{clock: clock} do
      scope = "voice_live:non_object_#{System.unique_integer([:positive, :monotonic])}"
      attach_provider_error_handler(scope)
      session = start_session(clock: clock, session_scope: scope)
      :ok = SessionControl.call_start(session)
      start_provider_session(session)

      assert :ok = FakeLiveClient.deliver_frame(~s([1]))
      sync(session)

      assert_receive {:provider_error, %{session_id: ^scope, reason: reason}}
      assert reason =~ "invalid_server_event"
      refute_received {:realtime, %{type: "error"}}
      assert Process.alive?(session)
      assert LiveSessionServer.live_pid(session) == Process.whereis(FakeLiveClient.State)
    end
  end

  describe "reload_runtime" do
    test "reports that a Live session is immutable mid-call", %{clock: clock} do
      session = start_session(clock: clock)

      assert {:ok, %{tools: 0, applies: :next_call}} = SessionControl.reload_runtime(session)
    end
  end

  ## Helpers

  defp start_session(opts) do
    {:ok, session} = LiveSessionServer.start_link(session_opts(opts))

    # A session settles its call in `terminate/2`, which runs as the test
    # process exits. Registered AFTER the bridge's own cleanup, so it runs
    # BEFORE it (on_exit is LIFO): the fakes outlive the call they served.
    on_exit(fn -> await_down(session) end)
    session
  end

  defp record_tasks(repo, uuid) do
    {:ok, %{tasks: tasks}} = Repo.get_voice_call(uuid, server: repo)
    tasks
  end

  defp task_states(tasks), do: Enum.map(tasks, &{&1["task_id"], &1["state"]})

  # A call in progress with one task submitted and running.
  defp running_task(session) do
    :ok = SessionControl.call_start(session)
    start_provider_session(session)
    speak(session, "book the room", 1_000, 4_000)
    send(session, {:openai_live_event, {:delegation_created, "dg_1", 4_200}})
    assert_receive {:bridge_submit, _handle, %{delegation_id: "dg_1"}}
    assert_receive {:realtime, %{type: "task", delegation_id: "dg_1", status: "running"}}
    %{uuid: :sys.get_state(session).call_uuid}
  end

  # One call per daemon: a test that needs a session of its own first ends the
  # call its describe's setup started.
  defp end_call(session) do
    Process.flag(:trap_exit, true)
    :ok = SessionControl.call_stop(session)
    assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}
  end

  # An OpenAI Realtime session on this suite's lease, for the one-call rule
  # across engines.
  defp realtime_session_opts do
    [
      companion: self(),
      endpoint: :desktop,
      call_lease: @call_lease,
      config: Config.normalize(enabled: true),
      capabilities: [],
      prompt_loader: fn _opts -> {:ok, %{messages: [], parts: [], accounting: []}} end
    ]
  end

  defp session_opts(opts) do
    config = Keyword.get(opts, :config) || live_config()

    defaults = [
      companion: self(),
      endpoint: :desktop,
      call_lease: @call_lease,
      config: config,
      api_key: "sk-test",
      device_id: "device-1",
      session_scope: "voice_live:#{System.unique_integer([:positive, :monotonic])}",
      live_client: FakeLiveClient,
      voice_bridge: FakeBridge,
      call_registry: @call_registry,
      prompt: "# LIVE.md\n\nBackend tools:\n- Web: web_search",
      unix_clock: fn -> 1_000 end,
      # Every session in this suite makes its gist on a fake: none ever calls
      # a real provider.
      gist: gist_opts({:ok, %{content: "You talked about the room."}})
    ]

    defaults
    |> Keyword.merge(opts)
    |> Keyword.update!(:clock, fn agent -> fn -> Agent.get(agent, & &1) end end)
    |> Keyword.put(:config, config)
  end

  # The session emits from its OWN process, so the handler cannot filter on
  # `self()`. It pins this call's id instead: a globally attached handler that
  # forwarded every event would hand this test another module's fixture.
  defp attach_provider_error_handler(call_id) do
    handler_id = "live-session-provider-error-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:fermix, :voice_live, :provider_error],
      fn _event, _measurements, metadata, _config ->
        if metadata.session_id == call_id, do: send(test_pid, {:provider_error, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  # Pinned to this call's id, for the same reason as the handler above.
  defp attach_delegation_stop_handler(call_id) do
    handler_id = "live-session-delegation-stop-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:fermix, :voice_live, :delegation_stop],
      fn _event, _measurements, metadata, _config ->
        if metadata.session_id == call_id, do: send(test_pid, {:delegation_stop, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  @gist_route %{
    provider: :openai,
    model: "gpt-test",
    auth_mode: :api_key,
    base_url: "https://api.openai.com/v1"
  }

  defp gist_opts(answer),
    do: [routes: [{@gist_route, [adapter: GistAdapter, test_pid: self(), answer: answer]}]]

  # The gist and the row are written by a task after the session has gone; a
  # bounded wait for the record to reach what the test expects.
  defp await_record(repo, uuid, done?, tries \\ 100)

  defp await_record(repo, uuid, _done?, 0) do
    flunk("the record never settled: #{inspect(Repo.get_voice_call(uuid, server: repo))}")
  end

  defp await_record(repo, uuid, done?, tries) do
    {:ok, record} = Repo.get_voice_call(uuid, server: repo)

    if done?.(record) do
      record
    else
      Process.sleep(20)
      await_record(repo, uuid, done?, tries - 1)
    end
  end

  # The commentary appends a delegation put on the Live wire: what the voice
  # was given to say for it.
  defp commentary(delegation_id) do
    Enum.filter(FakeLiveClient.events(), fn event ->
      event.type == "session.commentary.append" and event.delegation_id == delegation_id
    end)
  end

  # Pinned to these calls' ids, for the same reason as the handler above.
  defp attach_call_start_handler(call_ids) do
    handler_id = "live-session-call-start-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:fermix, :voice_live, :call_start],
      fn _event, _measurements, metadata, _config ->
        if metadata.session_id in call_ids, do: send(test_pid, {:call_start, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp await_down(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      2_000 -> raise "the live session never stopped"
    end
  end

  defp live_config(opts \\ []) do
    Config.normalize(
      enabled: true,
      engine: "openai_live",
      model: Keyword.get(opts, :model, "gpt-live-1"),
      voice: "marin",
      max_session_minutes: 15,
      max_estimated_cost_cents_per_session: Keyword.get(opts, :cost_cents, 100),
      persist_transcripts: Keyword.get(opts, :persist_transcripts, false),
      conversation: Keyword.get(opts, :conversation)
    )
  end

  defp start_provider_session(session, opts \\ []) do
    send_session_started(session, opts)
    sync(session)
  end

  defp send_session_started(session, opts \\ []) do
    send(
      session,
      {:openai_live_event,
       {:session_started,
        %{
          id: Keyword.get(opts, :id, "sess_live_1"),
          expires_at: Keyword.get(opts, :expires_at, 1_060)
        }}}
    )
  end

  defp greeting?(%{type: "message", role: "developer", content: [%{text: text}]}),
    do: text =~ "The owner has just started this call."

  defp greeting?(_item), do: false

  defp sharing_rule?(%{type: "session.instructions.append", content: content}),
    do: content == LivePrompt.sharing_rule()

  defp sharing_rule?(_event), do: false

  defp jpeg(data), do: %{source: :camera, mime_type: "image/jpeg", data: data}

  # A JPEG with only the header that names its sides: enough for the engine
  # to read them (`JpegSides`).
  defp sized_jpeg(width, height) do
    sof = <<8, height::16, width::16, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1>>
    <<0xFF, 0xD8, 0xFF, 0xC0, byte_size(sof) + 2::16>> <> sof <> <<0xFF, 0xD9>>
  end

  # A GPT-Live 1.2 call that can show both sources, on the WebRTC connection.
  defp rtc_opts(clock, scope) do
    [
      clock: clock,
      config: live_config(model: "gpt-live-1.2"),
      shows: [:camera, :screen],
      connection: :webrtc,
      session_scope: scope
    ]
  end

  defp rtc_session(ctx) do
    session = start_session(ctx.opts)
    :ok = SessionControl.call_start(session)
    start_provider_session(session)
    session
  end

  # What a voice that sees was told of what the call shows.
  defp sight_notes do
    for %{type: "session.instructions.append", content: "The owner " <> _rest = note} <-
          FakeLiveClient.events(),
        do: note
  end

  defp mirror?(%{type: "session.thinking.append", delegation_id: nil}), do: true
  defp mirror?(_event), do: false

  # The provider's answer to a start whose input it will not take, in the
  # shape its Live guide documents for a refused command.
  defp input_refusal(param) do
    %{
      "type" => "invalid_request_error",
      "code" => "invalid_value",
      "message" => "Invalid value: 'the lease'.",
      "param" => param
    }
  end

  defp restore_core_env({key, {:ok, value}}), do: Application.put_env(:fermix_core, key, value)
  defp restore_core_env({key, :error}), do: Application.delete_env(:fermix_core, key)

  defp restore_voice_bridge(nil), do: Application.delete_env(:fermix_core, :voice_bridge)

  defp restore_voice_bridge(module),
    do: Application.put_env(:fermix_core, :voice_bridge, module)

  # A fragment of the voice's words from Live's transcript, at `start_ms`.
  defp assistant_says(session, text, start_ms) do
    send(
      session,
      {:openai_live_event, {:transcript_delta, :assistant, text, start_ms, start_ms + 400}}
    )

    sync(session)
  end

  # 200 ms of the voice's reply.
  defp voice(session) do
    send(session, {:openai_live_event, {:audio_delta, reply_audio(200)}})
    sync(session)
  end

  # The reply's voice has gone quiet for the goodbye's second, delivered by hand.
  defp quiet(session) do
    %{goodbye_timer: {_timer, token}} = sync(session)
    send(session, {:goodbye_quiet, token})
  end

  defp speak(session, text, start_ms, end_ms) do
    send(session, {:openai_live_event, {:transcript_delta, :user, text, start_ms, end_ms}})
    sync(session)
  end

  # The frames of these types the session has sent so far, in the order it
  # sent them, left in the mailbox.
  defp frames_in_order(types) do
    {:messages, messages} = Process.info(self(), :messages)
    for {:realtime, %{type: type} = frame} <- messages, type in types, do: frame
  end

  # A synchronous round trip through the session's own mailbox: everything sent
  # before it has been handled by the time it returns. No sleeps.
  defp sync(session), do: :sys.get_state(session)

  # Every microphone chunk the provider was sent, in order.
  defp appended_audio do
    for %{type: "session.input_audio.append", audio: audio} <- FakeLiveClient.events(),
        do: Base.decode64!(audio)
  end

  # A started call on the provider's side, its first `listening` consumed.
  defp listening_session(clock, opts \\ []) do
    session = start_session(Keyword.put(opts, :clock, clock))
    :ok = SessionControl.call_start(session)
    start_provider_session(session)
    assert_receive {:realtime, %{type: "state", state: "listening"}}
    session
  end

  # `ms` of the assistant's voice as Live sends it: base64 24 kHz PCM16.
  defp reply_audio(ms), do: Base.encode64(square_wave(24 * ms, 2_000))

  # Live pads its output with digital silence between replies, one chunk every
  # 100 ms for the whole call.
  defp padding_audio(ms), do: Base.encode64(:binary.copy(<<0, 0>>, 24 * ms))

  defp square_wave(samples, amplitude) do
    for index <- 1..samples, into: <<>> do
      value = if rem(index, 2) == 0, do: amplitude, else: -amplitude
      <<value::little-signed-16>>
    end
  end

  # A fragment of the operator's words from Live's recognition, at clock time
  # `at_ms`.
  defp words(session, clock, at_ms) do
    Agent.update(clock, fn _ -> at_ms end)
    speak(session, "words", at_ms, at_ms + 100)
  end

  # 100 ms of the microphone at clock time `at_ms`: a square wave well above
  # speech level, or silence.
  defp mic(session, clock, at_ms, kind) do
    Agent.update(clock, fn _ -> at_ms end)
    sample = if kind == :speech, do: 3_000, else: 0

    pcm =
      for index <- 1..2_400, into: <<>> do
        value = if rem(index, 2) == 0, do: sample, else: -sample
        <<value::little-signed-16>>
      end

    :ok = SessionControl.audio_chunk(session, pcm)
    sync(session)
  end

  defp start_capability_registry do
    registry = :"live_session_capabilities_#{System.unique_integer([:positive, :monotonic])}"
    start_supervised!({CapabilityRegistry, [name: registry]}, id: registry)

    :ok =
      CapabilityRegistry.register(
        registry,
        Capability.new(%{
          name: "read_file",
          description: "Read a file.",
          parameters: %{"type" => "object"},
          kind: :builtin,
          executor: {__MODULE__, :execute, []},
          policy_class: :read_only,
          metadata: %{category: :file, when_to_use: "Never, this is a fixture."}
        })
      )

    registry
  end

  defp payload_keys(map) when is_map(map) do
    Enum.flat_map(map, fn {key, value} -> [to_string(key) | payload_keys(value)] end)
  end

  defp payload_keys(_value), do: []
end
