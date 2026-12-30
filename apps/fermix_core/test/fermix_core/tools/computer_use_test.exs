defmodule FermixCore.Tools.ComputerUseTest do
  use ExUnit.Case, async: false

  alias Compux.Protocol
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerUse.Background
  alias FermixCore.ComputerUse.ComputerDriver
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.HelperActions
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Prompt.RuntimeSections
  alias FermixCore.Realtime.HandedOverCalls
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Tools.ComputerUse
  alias FermixCore.Tools.ToolHelp
  alias FermixTestSupport.ComputerUseObservations
  alias FermixTestSupport.ScreenHelperDouble

  # The image a pointer action names. Addressing is checked before any driver
  # call, so every click in this file carries one.
  @obs ComputerUseObservations.id()

  # The bound on an action the helper double answers once the test lets it.
  @arrival_ms 10_000

  # What the tool advertises with the experimental bound-window flag off, which
  # is how it ships and how every test in this file runs.
  defp offered_actions, do: Enum.reject(Protocol.actions(), &(&1 in Background.actions()))

  # The reading the schema is built from (M86 F1), as a helper that lists every
  # action the library encodes answers it: today's pinned helper does, on every
  # system.
  defp read_helper(actions, input_methods \\ []) do
    start_supervised!({HelperActions, read_at_boot?: false})
    record(actions, input_methods)
  end

  # A later helper's reading, over the one `read_helper/2` started with.
  defp record(actions, input_methods \\ []),
    do: :ok = HelperActions.record(%{actions: actions, input_methods: input_methods})

  @accessibility ~w(elements inspect press set_value)

  # What a Linux helper whose pixel route was refused lists: every pixel verb,
  # `inspect` and the binding left out.
  @controls_only Protocol.actions() --
                   ~w(screenshot left_click right_click double_click mouse_move left_click_drag
                      scroll key wait_for_change paste windows inspect select_target release_target)

  # The pixel verbs, and the words that describe working by them.
  @pixel_words ~w(screenshot screenshots left_click right_click double_click mouse_move
                  left_click_drag scroll key wait_for_change paste windows inspect click clicks
                  clicked clicking drag mouse pixel pixels zoom aim coordinates)

  # The fields that exist only for a pixel verb.
  @pixel_fields ~w(x y modifiers from to direction amount chord timeout_ms poll_ms region
                   confirm_grid marks mark)

  # Every place in the schema a model reads an action's name from.
  defp schemas do
    [
      {"the static schema", ComputerUse.parameters()},
      {"the per-turn schema", ComputerUse.dynamic_parameters(%{})}
    ]
  end

  defp names?(text, action), do: text =~ ~r/\b#{action}\b/

  defp per_turn_enum, do: ComputerUse.dynamic_parameters(%{})["properties"]["action"]["enum"]

  defmodule StubDriver do
    @behaviour Compux.Driver

    @png <<137, 80, 78, 71>>
    def png, do: @png

    @impl true
    def start(opts), do: {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid)}}

    # A real helper's handshake lists what it offers (M86 F1).
    @impl true
    def execute(%{test_pid: pid}, %{"action" => "hello"} = request) do
      send(pid, {:driver_execute, request})
      {:ok, %{"actions" => Protocol.actions(), "capabilities" => %{}}}
    end

    def execute(%{test_pid: pid}, request) do
      send(pid, {:driver_execute, request})

      # A mutating reply carries the wire's `receipt` (M42 slice 2 §3), as a real
      # sidecar's does: the session derives the tool's `outcome` from its dispatch
      # and treats an absent one as a protocol fault rather than inferring it.
      {:ok,
       %{
         "ok" => true,
         "data" => Base.encode64(@png),
         "mime" => "image/png",
         "width" => 800,
         "height" => 600,
         "region" => ComputerUseObservations.resolved_region(request)
       }
       |> ComputerUseObservations.stamp(request)
       |> FermixTestSupport.ComputerUseReceipts.stamp(request)}
    end

    @impl true
    def stop(_state), do: :ok
  end

  # Returns a configurable REFUSAL from every action — exercises the tool's
  # action-failure messaging path. The real driver decodes an `ok: false` response
  # into exactly this shape: the error code, an optional detail, and the receipt
  # that says what became of the input, which is what the outcome is read from.
  defmodule ErrorDriver do
    @behaviour Compux.Driver

    @impl true
    def start(opts) do
      {:ok,
       %{
         error: Keyword.fetch!(opts, :error),
         dispatch: Keyword.get(opts, :dispatch, "not_sent"),
         detail: Keyword.get(opts, :detail)
       }}
    end

    @impl true
    def execute(state, _request), do: {:error, {:action_failed, payload(state)}}

    @impl true
    def stop(_state), do: :ok

    defp payload(state) do
      %{"error" => state.error, "receipt" => %{"dispatch" => state.dispatch}}
      |> then(&if state.detail, do: Map.put(&1, "detail", state.detail), else: &1)
    end
  end

  # Answers the session's one-time input-control probe normally and fails a NAMED
  # driver call: the courtesy probe (`on: :idle`, before any input reaches the
  # screen) or the action itself. One module, because the difference under test is
  # exactly which call failed. `error:` is a TRANSPORT fault term — a helper that
  # stopped answering or died — which is a different thing from a helper that
  # answered "no" (that is `ErrorDriver`, above).
  defmodule FailingActionDriver do
    @behaviour Compux.Driver

    @impl true
    def start(opts),
      do: {:ok, %{error: Keyword.fetch!(opts, :error), on: Keyword.get(opts, :on, :action)}}

    @impl true
    def execute(_state, %{"action" => "probe"}), do: {:ok, %{"input_control" => true}}

    def execute(%{error: error, on: :idle}, %{"action" => "idle_ms"}), do: {:error, error}
    def execute(_state, %{"action" => "idle_ms"}), do: {:ok, %{"ok" => true, "idle_ms" => 10_000}}
    def execute(%{error: error}, _request), do: {:error, error}

    @impl true
    def stop(_state), do: :ok
  end

  # A stand-in Session with a scripted `execute` reply. The two shapes it serves here
  # cannot be produced from a driver: one needs a `/pause` cast to land in the window
  # between classify and execute, the other is the outer 40 s `GenServer.call`
  # deadline. Both are documented `Session.execute/2` returns (the second is what
  # `Timeouts.expired/3` normalizes that call exit into), and it is the TOOL's
  # rendering of them that is under test.
  defmodule ScriptedSession do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :reply),
        name: Keyword.get(opts, :name)
      )
    end

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call({:classify, params}, _from, reply), do: {:reply, {:ok, :auto, params}, reply}
    def handle_call({:execute, _request}, _from, reply), do: {:reply, reply, reply}
  end

  @context %{agent_name: "main", conversation_key: {"cli", "chat-cu", :root}}

  defp action_desc(params), do: params["properties"]["action"]["description"]

  # access is derived from the sandbox mode, so dynamic_parameters tests steer it
  # via [sandbox] mode rather than the computer_use config.
  defp put_access(mode) do
    Application.put_env(:fermix_core, :sandbox, %{SandboxConfig.default() | mode: mode})
  end

  defp strict_session do
    start_supervised!(
      {Session,
       [
         config: %{Config.normalize(enabled: true) | access: :strict},
         driver: {StubDriver, [test_pid: self()]},
         origin: :interactive,
         session_id: "cua_strict_#{System.unique_integer([:positive])}"
       ]}
    )
  end

  defp failing_action_session(opts) do
    start_supervised!(
      {Session,
       [
         config: Config.normalize(enabled: true),
         driver: {FailingActionDriver, opts},
         origin: :interactive,
         session_id: "cua_fail_#{System.unique_integer([:positive])}"
       ]}
    )
  end

  defp scripted_session(opts) do
    start_supervised!(%{
      id: {ScriptedSession, System.unique_integer([:positive])},
      start: {ScriptedSession, :start_link, [opts]}
    })
  end

  defp tool_context(session, config, turn) do
    Map.merge(@context, %{
      computer_use_session: session,
      computer_use_config: config,
      session_id: turn
    })
  end

  # Capture this tool's own exec events, pinned to the correlation id the calling
  # test put on its context: a GLOBAL handler filtered by tool name alone can be
  # satisfied by a neighbouring emitter's event, which is how an assertion passes
  # while the thing under test emitted nothing.
  defp capture_tool_exec(turn) do
    test_pid = self()
    handler = "cu-tool-exec-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:fermix, :tool, :exec],
      fn _event, _measurements, metadata, _config ->
        if metadata[:tool] == "computer_use" and metadata[:session_id] == turn,
          do: send(test_pid, {:tool_exec, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # A unique child id, so one test may hold two sessions at once (which is how the
  # same refusal code is shown meaning two different things).
  defp error_session(error, opts \\ []) do
    tag = System.unique_integer([:positive])

    start_supervised!(
      {Session,
       [
         config: Config.normalize(enabled: true),
         driver: {ErrorDriver, [error: error] ++ opts},
         origin: :interactive,
         session_id: "cua_err_#{tag}"
       ]},
      id: {Session, tag}
    )
  end

  describe "static surface" do
    setup do
      read_helper(Protocol.actions())
    end

    test "name and category" do
      assert ComputerUse.name() == "computer_use"
      assert ComputerUse.category() == :computer
    end

    test "parameters is a discriminated union on action with the full action enum" do
      params = ComputerUse.parameters()
      assert params["type"] == "object"
      assert params["required"] == ["action"]
      # Every action the library offers EXCEPT the two the experimental
      # bound-window flag reveals, which is off here as it is by default. The
      # whole-surface invariant lives in `ComputerUse.BackgroundGateTest`.
      assert params["properties"]["action"]["enum"] == offered_actions()
    end

    test "static guidance treats accessibility metadata as optional pixel targeting help" do
      params = ComputerUse.parameters()
      action = params["properties"]["action"]["description"]
      region = params["properties"]["region"]["description"]
      x = params["properties"]["x"]["description"]

      assert ComputerUse.description() =~ "best-effort accessibility"
      assert ComputerUse.description() =~ "pixel"
      assert action =~ "empty"
      assert action =~ "pixel"
      assert region =~ "full-screen"
      assert region =~ "elements"
      # One rule, and the schema says it on every field that carries a coordinate.
      assert x =~ "in the image named by observation_id"
      assert params["properties"]["y"]["description"] =~ "in the image named by observation_id"
      assert params["properties"]["observation_id"]["type"] == "string"
      assert params["properties"]["observation_id"]["description"] =~ "REQUIRED"
    end

    # A control the model can NAME needs the schema to say so, and to say when
    # naming beats aiming — otherwise the accessibility half ships invisible.
    test "the schema offers a control reference and says when to prefer it" do
      params = ComputerUse.parameters()
      action = params["properties"]["action"]["description"]
      ref = params["properties"]["element_ref"]

      assert "press" in params["properties"]["action"]["enum"]
      assert "set_value" in params["properties"]["action"]["enum"]
      assert ref["type"] == "string"
      assert ref["description"] =~ "REQUIRED by `press`, `set_value`"
      assert ref["description"] =~ "Never send both a reference and coordinates"
      assert params["properties"]["value"]["description"] =~ "set_value"
      assert action =~ "cannot miss"
      assert action =~ "`type` and `paste` remain"
      assert action =~ "never a quiet click"
    end

    test "failure_modes are tagged maps" do
      assert Enum.all?(ComputerUse.failure_modes(), &match?(%{tag: _, description: _}, &1))
    end

    # Every refusal the model can meet needs a failure mode it can read beforehand.
    test "the reference refusals are all declared failure modes" do
      tags = Enum.map(ComputerUse.failure_modes(), & &1.tag)

      for tag <- ~w(addressing_conflict stale_element element_disabled ax_action_unsupported) do
        assert tag in tags, "#{tag} can be returned and is not a declared failure mode"
      end
    end

    test "the Linux refusals are declared failure modes" do
      tags = Enum.map_join(ComputerUse.failure_modes(), " ", & &1.tag)

      for code <- ~w(no_active_window keyboard_not_neutral pixels_unavailable) do
        assert tags =~ code, "#{code} can be returned and is not a declared failure mode"
      end
    end

    # The helper turns at most 50 notches and refuses anything else, as its
    # library does first, so the schema says the same bounds the library holds.
    test "scroll's amount is the notches the helper turns, 1 to 50" do
      amount = ComputerUse.parameters()["properties"]["amount"]

      assert amount["type"] == "integer"
      assert amount["minimum"] == 1
      assert amount["maximum"] == 50
      assert amount["description"] =~ "1 to 50"

      assert {:ok, _request} = Protocol.validate(scroll(amount["maximum"]))
      assert {:error, _reason} = Protocol.validate(scroll(amount["maximum"] + 1))
      assert {:error, _reason} = Protocol.validate(scroll(amount["minimum"] - 1))
    end
  end

  defp scroll(amount) do
    %{
      "action" => "scroll",
      "observation_id" => @obs,
      "x" => 1,
      "y" => 1,
      "direction" => "down",
      "amount" => amount
    }
  end

  describe "dynamic_parameters/1 — live access mode folded into the action schema" do
    setup do
      read_helper(Protocol.actions())
      prev = Application.get_env(:fermix_core, :sandbox)

      on_exit(fn ->
        case prev do
          nil -> Application.delete_env(:fermix_core, :sandbox)
          value -> Application.put_env(:fermix_core, :sandbox, value)
        end
      end)

      :ok
    end

    test "strict access surfaces the look-only guidance" do
      put_access(:strict)
      desc = action_desc(ComputerUse.dynamic_parameters(%{}))
      assert desc =~ "ACCESS=strict"
      assert desc =~ "look only"
    end

    test "standard access surfaces the confirm-irreversible guidance" do
      put_access(:standard)
      desc = action_desc(ComputerUse.dynamic_parameters(%{}))
      assert desc =~ "ACCESS=standard"
      assert desc =~ ~r/(confirm|ask the owner)/i
    end

    test "open access surfaces autonomous + the truly-dangerous higher bar" do
      put_access(:open)
      desc = action_desc(ComputerUse.dynamic_parameters(%{}))
      assert desc =~ "ACCESS=open"
      assert desc =~ ~r/(autonomous|without asking)/i
      assert desc =~ ~r/truly dangerous|catastrophic/i
    end

    test "the dynamic schema differs from the static parameters (mode is injected)" do
      put_access(:strict)

      refute action_desc(ComputerUse.dynamic_parameters(%{})) ==
               action_desc(ComputerUse.parameters())

      # action enum is unchanged either way
      assert ComputerUse.dynamic_parameters(%{})["properties"]["action"]["enum"] ==
               offered_actions()
    end
  end

  describe "the action enum follows the helper's hello (M86 F1)" do
    setup do
      previous = Application.get_env(:fermix_core, :computer_use, [])
      on_exit(fn -> Application.put_env(:fermix_core, :computer_use, previous) end)
      Application.put_env(:fermix_core, :computer_use, enabled: true, background: false)
      :ok
    end

    test "until a helper has answered, only the pixel actions are offered" do
      for {where, schema} <- schemas() do
        assert schema["properties"]["action"]["enum"] == HelperActions.pixel(), where
      end
    end

    test "a hello without the accessibility actions removes them from the enum and the words" do
      read_helper(HelperActions.pixel())

      for {where, schema} <- schemas() do
        assert schema["properties"]["action"]["enum"] == HelperActions.pixel(), where
        refute Map.has_key?(schema["properties"], "element_ref"), "#{where} offers element_ref"
        refute Map.has_key?(schema["properties"], "value"), "#{where} offers value"

        for action <- @accessibility do
          refute names?(Jason.encode!(schema), action), "#{where} names `#{action}`"
        end
      end

      for action <- @accessibility do
        refute names?(ComputerUse.dynamic_description(%{}), action),
               "the per-turn description names `#{action}`"
      end
    end

    test "a hello with them keeps them, with their words and their fields" do
      read_helper(Protocol.actions())

      for {where, schema} <- schemas() do
        assert schema["properties"]["action"]["enum"] == offered_actions(), where
        assert Map.has_key?(schema["properties"], "element_ref"), where
        assert Map.has_key?(schema["properties"], "value"), where

        for action <- @accessibility do
          assert names?(schema["properties"]["action"]["description"], action),
                 "#{where} does not name `#{action}`"
        end
      end

      for action <- @accessibility do
        assert names?(ComputerUse.dynamic_description(%{}), action),
               "the per-turn description does not name `#{action}`"
      end
    end

    # The description rides the provider's cached prompt prefix, so it may change
    # only when what the helper offers changes, never from one turn to the next.
    test "the per-turn description is the same for the same reading" do
      read_helper(Protocol.actions())
      full = ComputerUse.dynamic_description(%{})

      assert ComputerUse.dynamic_description(%{conversation_key: {"cli", "other", :root}}) ==
               full

      record(HelperActions.pixel())
      pixel = ComputerUse.dynamic_description(%{})
      refute pixel == full

      record(Protocol.actions())
      assert ComputerUse.dynamic_description(%{}) == full
    end

    # The registered copy is read once, at boot, before any helper has answered.
    test "the description registered at boot is the pixel wording" do
      for action <- @accessibility do
        refute names?(ComputerUse.description(), action),
               "the registered description names `#{action}`"
      end
    end

    test "an action the library does not encode is never offered" do
      read_helper(~w(screenshot teleport left_click))

      for {where, schema} <- schemas() do
        assert schema["properties"]["action"]["enum"] == ~w(screenshot left_click), where
      end
    end

    test "the bound-window flag still decides whether its actions are offered" do
      read_helper(Protocol.actions())

      refute "select_target" in per_turn_enum()

      Application.put_env(:fermix_core, :computer_use, enabled: true, background: true)
      assert "select_target" in per_turn_enum()
    end

    test "the flag offers nothing the helper did not list" do
      Application.put_env(:fermix_core, :computer_use, enabled: true, background: true)
      read_helper(HelperActions.pixel())

      for action <- Background.actions() do
        refute action in per_turn_enum()
      end
    end

    # The rest of the bound-window surface (the field beside the actions and the
    # words that teach them) follows the same reading: a helper that cannot bind
    # a window is not told how to.
    test "the flag names no bound-window token the helper did not list" do
      Application.put_env(:fermix_core, :computer_use, enabled: true, background: true)
      read_helper(HelperActions.pixel())

      texts =
        [{"the per-turn description", ComputerUse.dynamic_description(%{})}] ++
          for {where, schema} <- schemas(), do: {where, Jason.encode!(schema)}

      for {where, text} <- texts, token <- Background.tokens() do
        refute text =~ token, "#{where} names `#{token}`"
      end
    end

    test "with a helper that lists them, the flag still reveals the bound-window surface" do
      Application.put_env(:fermix_core, :computer_use, enabled: true, background: true)
      read_helper(Protocol.actions())

      assert ComputerUse.dynamic_description(%{}) =~ "select_target"
      assert Map.has_key?(ComputerUse.dynamic_parameters(%{})["properties"], "window_id")
      assert action_desc(ComputerUse.dynamic_parameters(%{})) =~ "release_target"
    end
  end

  # Protocol 12 (M86 P2): the verbs on a control, the listing's arguments and the
  # wait on the tree are offered — in the enum, the fields and the words — only
  # where the helper's reading offers them. Four readings: a helper of the
  # previous surface (every protocol-11 action, no new verb), today's macOS
  # helper, the Linux pixel helper, and the boot reading before any helper has
  # answered.
  describe "the protocol 12 surface follows the helper's reading (M86 P2)" do
    setup do
      previous = Application.get_env(:fermix_core, :computer_use, [])
      on_exit(fn -> Application.put_env(:fermix_core, :computer_use, previous) end)
      Application.put_env(:fermix_core, :computer_use, enabled: true, background: false)
      :ok
    end

    @new_verbs ~w(focus select toggle expand collapse scroll_to wait_for)
    # The words that offer `type` with an `element_ref`, in the schema.
    @type_by_reference ~r/`type` (with an `element_ref`|takes it)/
    @listing_fields ~w(scope query skeleton root)
    @previous_surface ~w(screenshot left_click right_click double_click mouse_move
                         left_click_drag scroll type key wait inspect wait_for_change paste
                         elements windows press set_value select_target release_target)

    # How many calls `holder` received while `fun` ran, read off an Erlang trace of
    # its mailbox; `trace_delivered` makes sure every trace message is in before
    # they are counted.
    defp holder_calls(holder, fun) do
      1 = :erlang.trace(holder, true, [:receive])
      fun.()
      1 = :erlang.trace(holder, false, [:receive])
      ref = :erlang.trace_delivered(holder)
      assert_receive {:trace_delivered, ^holder, ^ref}
      count_calls(holder, 0)
    end

    defp count_calls(holder, count) do
      receive do
        {:trace, ^holder, :receive, {:"$gen_call", _from, _request}} ->
          count_calls(holder, count + 1)

        {:trace, ^holder, :receive, _other} ->
          count_calls(holder, count)
      after
        0 -> count
      end
    end

    defp texts do
      [
        {"the per-turn description", ComputerUse.dynamic_description(%{})},
        {"the runtime steering", steering()}
      ] ++ for({where, schema} <- schemas(), do: {where, Jason.encode!(schema)})
    end

    # The Runtime Contract's computer-use lines: the rest of the prompt is other
    # tools' words ("a press-release ID", the browser's own elements in the
    # catalog), which no reading decides.
    defp steering do
      [_before, contract] =
        String.split(RuntimeSections.build([]), "## Runtime Contract", parts: 2)

      [contract | _rest] = String.split(contract, "\n## ")

      contract
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "computer_use"))
      |> Enum.join("\n")
    end

    defp lacked(offered), do: Enum.reject(Protocol.actions(), &(&1 in offered))

    test "today's macOS helper is offered every verb, its fields and the words for them" do
      read_helper(Protocol.actions(), ~w(foreground_hid ax))

      for {where, schema} <- schemas() do
        enum = schema["properties"]["action"]["enum"]
        for verb <- @new_verbs, do: assert(verb in enum, "#{where} lacks `#{verb}`")

        for field <- ["on", "until" | @listing_fields] do
          assert Map.has_key?(schema["properties"], field), "#{where} lacks `#{field}`"
        end

        assert schema["properties"]["element_ref"]["description"] =~ "`toggle`"
        assert schema["properties"]["element_ref"]["description"] =~ @type_by_reference
        assert schema["properties"]["text"]["description"] =~ @type_by_reference
        assert schema["properties"]["scope"]["description"] =~ "inside `until`"
      end

      description = ComputerUse.dynamic_description(%{})
      assert description =~ "CONTROLS FIRST"
      assert description =~ "canvases, games, remote desktops"
      assert description =~ "`until` on an action"
      assert steering() =~ "work by control"
      # Only a plain listing wakes an app that builds its tree late (PROTOCOL.md §2.2).
      assert steering() =~ "List an app plainly the first time"
      assert description =~ "after a plain first listing"
    end

    test "a helper of the previous surface is offered none of the new verbs or the wait" do
      read_helper(@previous_surface)

      for {where, schema} <- schemas() do
        enum = schema["properties"]["action"]["enum"]
        for verb <- @new_verbs, do: refute(verb in enum, "#{where} offers `#{verb}`")
        refute Map.has_key?(schema["properties"], "on"), "#{where} offers `on`"
        refute Map.has_key?(schema["properties"], "until"), "#{where} offers `until`"
      end

      for {where, text} <- texts(), verb <- lacked(@previous_surface) do
        refute names?(text, verb), "#{where} names `#{verb}`, which this helper lacks"
      end

      # `scope` is offered here, and the words beside it must not name a wait or a
      # bound window the reading and the flag do not offer (the verb check above
      # cannot see either).
      for {where, text} <- texts() do
        refute text =~ "`until`", where
        refute text =~ @type_by_reference, where
      end

      for {where, schema} <- schemas() do
        refute schema["properties"]["scope"]["description"] =~ "bound", where
      end
    end

    # Typing into a control rides the contract's own signal, the helper's
    # `input_methods` (PROTOCOL.md §1): a helper that lists controls but types only
    # at the keyboard is not offered it anywhere.
    test "a helper that types only at the keyboard is not offered typing into a control" do
      read_helper(Protocol.actions(), ~w(foreground_hid))

      for {where, schema} <- schemas() do
        assert Map.has_key?(schema["properties"], "element_ref"), "#{where} lists no controls"
      end

      for {where, text} <- texts() do
        refute text =~ @type_by_reference, "#{where} offers typing into a control"
      end
    end

    # One schema is one reading: the holder is asked once per build, so a helper
    # that answers between two asks cannot leave half of each in the schema.
    test "each schema is built from one read of the holder" do
      read_helper(Protocol.actions(), ~w(foreground_hid ax))
      holder = Process.whereis(HelperActions)

      assert holder_calls(holder, fn -> ComputerUse.parameters() end) == 1
      assert holder_calls(holder, fn -> ComputerUse.dynamic_parameters(%{}) end) == 1
    end

    test "the Linux pixel helper is offered no control, no listing argument and no wait" do
      read_helper(HelperActions.pixel())

      for {where, schema} <- schemas(),
          field <- ["element_ref", "value", "on", "until" | @listing_fields] do
        refute Map.has_key?(schema["properties"], field), "#{where} offers `#{field}`"
      end

      for {where, text} <- texts(), verb <- lacked(HelperActions.pixel()) do
        refute names?(text, verb), "#{where} names `#{verb}`, which this helper lacks"
      end

      for {where, text} <- texts() do
        refute text =~ "CONTROLS FIRST", where
        refute text =~ "`until`", where
        refute text =~ "work by control", where
      end
    end

    test "before any helper has answered, the words are the pixel helper's" do
      for {where, text} <- texts(), verb <- lacked(HelperActions.pixel()) do
        refute names?(text, verb), "#{where} names `#{verb}` before any helper answered"
      end
    end

    # The description and the steering ride the provider's cached prompt prefix:
    # the same reading must give the same bytes, whatever the turn.
    test "the description and the steering are the same for the same reading" do
      read_helper(Protocol.actions())
      description = ComputerUse.dynamic_description(%{})
      full_steering = steering()

      record(HelperActions.pixel())
      refute ComputerUse.dynamic_description(%{}) == description
      refute steering() == full_steering

      record(Protocol.actions())

      assert ComputerUse.dynamic_description(%{conversation_key: {"cli", "other", :root}}) ==
               description

      assert steering() == full_steering
    end

    # `tool_help` documents the reading too, not the pixel copy registered at boot,
    # and never a verb this helper lacks (M86 P2).
    test "tool_help documents the parameters, examples and failure modes of the reading" do
      registry = :"tool_help_cu_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: registry})
      # Registered before any helper answered, as at boot: the pixel copy.
      :ok = CapabilityRegistry.register(registry, Builtin.from_tool_module(ComputerUse))
      read_helper(Protocol.actions())

      assert {:ok, docs} = ToolHelp.render(registry, "computer_use", %{})

      for field <- ~w(until on scope query root skeleton element_ref) do
        assert docs =~ "`#{field}`", "the docs lack `#{field}`"
      end

      assert docs =~ "focus_refused"
      assert docs =~ ~s("toggle")

      record(HelperActions.pixel())
      assert {:ok, pixel} = ToolHelp.render(registry, "computer_use", %{})

      refute pixel =~ "`until`"
      refute pixel =~ "`element_ref`"

      for verb <- lacked(HelperActions.pixel()) do
        refute names?(pixel, verb), "the pixel docs name `#{verb}`"
      end
    end

    # GNOME Wayland's portal serves no `windows`, so nothing the model reads may
    # send it there: the description says to read a window's bounds in a full
    # screenshot instead. Helpers that list it read what they always did.
    test "`windows` is named only where the helper lists it" do
      wayland = Protocol.actions() -- ~w(inspect select_target release_target paste windows)
      read_helper(wayland, ~w(foreground_hid ax))

      for {where, text} <- texts() do
        refute text =~ "`windows`", "#{where} names `windows`"
        refute text =~ "windows (list", "#{where} offers `windows`"
      end

      description = ComputerUse.dynamic_description(%{})
      assert description =~ "`screenshot` and `elements` each return an `observation_id`"
      assert description =~ "Read the window's bounds in a full `screenshot`"

      for actions <- [Protocol.actions(), Protocol.actions() -- ["inspect"]] do
        record(actions, ~w(foreground_hid ax))
        description = ComputerUse.dynamic_description(%{})

        assert description =~ "`screenshot`, `elements` and `windows` each return"
        assert description =~ "Call `windows` to get the exact bounds"
        assert action_desc(ComputerUse.dynamic_parameters(%{})) =~ "windows (list the open"
      end
    end

    # GNOME Wayland's portal has no clipboard to paste through, so its helper does
    # not list `paste`, and nothing the model reads may offer it there. Helpers
    # that list it read what they always did.
    test "`paste` is named only where the helper lists it" do
      wayland = Protocol.actions() -- ~w(inspect select_target release_target paste windows)
      read_helper(wayland, ~w(foreground_hid ax))
      modes = {"the failure modes", Jason.encode!(ComputerUse.failure_modes())}

      for {where, text} <- [modes | texts()] do
        refute names?(text, "paste"), "#{where} names `paste`"
      end

      params = ComputerUse.dynamic_parameters(%{})
      assert action_desc(params) =~ "left_click_drag, scroll, type, key"
      assert action_desc(params) =~ "`type` remains for text that must go through real keystrokes"
      assert params["properties"]["text"]["description"] =~ "Text to type (for action=type)"

      for actions <- [Protocol.actions(), HelperActions.pixel()] do
        record(actions, ~w(foreground_hid ax))
        params = ComputerUse.dynamic_parameters(%{})

        assert action_desc(params) =~ "type, paste (clipboard — prefer for long text), key"
        assert params["properties"]["text"]["description"] =~ "Text to type or paste"
        assert ComputerUse.dynamic_description(%{}) =~ "keystroke or paste returns the VIEW"
        assert Jason.encode!(ComputerUse.failure_modes()) =~ "nothing was sent — use paste"
      end
    end

    # A Linux session whose pixel route was refused lists the controls and nothing
    # else: no capture, no pointer, no keys, input by accessibility alone. Nothing
    # the model reads may describe pixels to it, or a verb it cannot send.
    test "a controls-only reading is never described with pixel verbs" do
      read_helper(@controls_only, ["ax"])

      docs = [
        {"the failure modes", Jason.encode!(ComputerUse.failure_modes())},
        {"the examples", Jason.encode!(ComputerUse.examples())} | texts()
      ]

      for {where, text} <- docs, word <- @pixel_words do
        refute names?(text, word), "#{where} says #{word}"
      end

      # Only a Linux session reads this way, so the macOS hints go with the pixels.
      for {where, text} <- docs, hint <- ["open -a", "osascript", "AppleScript"] do
        refute text =~ hint, "#{where} says #{hint}"
      end

      for {_where, schema} <- schemas(), field <- @pixel_fields do
        refute Map.has_key?(schema["properties"], field), "the schema offers `#{field}`"
      end

      refute Enum.any?(
               ComputerUse.examples(),
               &(&1.args == %{"action" => "type", "text" => "hello"})
             )
    end

    test "the examples and failure modes name only what the reading offers" do
      read_helper(HelperActions.pixel())

      pixel_docs = Jason.encode!(%{e: ComputerUse.examples(), f: ComputerUse.failure_modes()})
      # A mark and coordinates on one action is refused by any helper that mints marks.
      assert Enum.any?(ComputerUse.failure_modes(), &(&1.tag == "addressing_conflict"))

      for verb <- lacked(HelperActions.pixel()) do
        refute names?(pixel_docs, verb), "the pixel docs name `#{verb}`"
      end

      record(Protocol.actions())
      actions = Enum.map(ComputerUse.examples(), & &1.args["action"])
      assert "toggle" in actions
      assert "elements" in actions
      assert Enum.any?(ComputerUse.failure_modes(), &(&1.tag == "focus_refused"))
    end
  end

  describe "execute/2 wiring" do
    setup do
      config = Config.normalize(enabled: true)

      session =
        start_supervised!(
          {Session,
           [
             config: config,
             driver: {StubDriver, [test_pid: self()]},
             origin: :interactive,
             session_id: "cua_tool_test"
           ]}
        )

      %{session: session, config: config}
    end

    test "disabled feature → inert with a clear message (no silent no-op)" do
      context = Map.put(@context, :computer_use_config, Config.normalize([]))

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == false
      assert result.error =~ "not active"
    end

    test "a read-only action auto-runs and returns the screenshot as an image", %{
      session: session,
      config: config
    } do
      context = Map.merge(@context, %{computer_use_session: session, computer_use_config: config})

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == true
      assert [%{type: :image, mime_type: "image/png", data: data}] = result.images
      assert data == StubDriver.png()
    end

    # Addressing (M42 slice 3): coordinates that name no image are refused before
    # any input is dispatched, and the sentence names the one next move.
    test "a click that names no image is refused with the recovery named", %{
      session: session,
      config: config
    } do
      region = %{"x" => 10, "y" => 20, "w" => 300, "h" => 200}
      context = Map.merge(@context, %{computer_use_session: session, computer_use_config: config})

      assert {:ok, screenshot} =
               ComputerUse.execute(%{"action" => "screenshot", "region" => region}, context)

      assert screenshot.success == true

      assert {:ok, result} =
               ComputerUse.execute(%{"action" => "left_click", "x" => 10, "y" => 20}, context)

      assert result.success == false
      assert result.error =~ "it names no `observation_id`"
      assert result.error =~ "send this action again with the `observation_id` that reply names"
      refute_received {:driver_execute, %{"action" => "left_click"}}
    end

    test "standard access: a mutating action auto-runs without confirmation", %{
      session: session,
      config: config
    } do
      context = Map.merge(@context, %{computer_use_session: session, computer_use_config: config})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 10, "y" => 20},
                 context
               )

      assert result.success == true
      assert [%{type: :image}] = result.images
      assert_received {:driver_execute, %{"action" => "left_click"}}
    end

    # The session holds a Stop against the turn that asked (`OperatorStop`), so a
    # request on this machine names its turn as one to a computer does.
    test "a request on this machine names the turn that asked", %{
      session: session,
      config: config
    } do
      context = tool_context(session, config, "turn-asking")

      assert {:ok, %{success: true}} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert_received {:driver_execute, %{"action" => "screenshot"} = request}
      assert %{session_id: "turn-asking"} = request[ComputerDriver.turn_key()]
    end

    test "an invalid action is rejected before any driver call", %{
      session: session,
      config: config
    } do
      context = Map.merge(@context, %{computer_use_session: session, computer_use_config: config})

      assert {:ok, result} = ComputerUse.execute(%{"action" => "teleport"}, context)
      assert result.success == false
      assert result.error =~ "invalid action"
      # The session's one-time input-control probe and handshake reading are
      # setup, not the action.
      assert_received {:driver_execute, %{"action" => "probe"}}
      assert_received {:driver_execute, %{"action" => "hello"}}
      refute_received {:driver_execute, _}
    end
  end

  describe "strict access (look-only floor)" do
    test "a mutating action is refused before any driver call" do
      session = strict_session()
      context = Map.merge(@context, %{computer_use_session: session})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 1},
                 context
               )

      assert result.success == false
      assert result.error =~ "strict"
      # The session's one-time input-control probe and handshake reading are
      # setup, not the action.
      assert_received {:driver_execute, %{"action" => "probe"}}
      assert_received {:driver_execute, %{"action" => "hello"}}
      refute_received {:driver_execute, _}
    end

    test "a read-only action still runs in strict" do
      session = strict_session()
      context = Map.merge(@context, %{computer_use_session: session})

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == true
      assert [%{type: :image}] = result.images
    end
  end

  # No pre-placed `:computer_use_session` — the tool must acquire it itself through
  # SessionManager (keyed by `conversation_key`), which is the read-only `ask` path.
  describe "lazy session acquisition (read-only ask path)" do
    setup do
      start_supervised!(CuSupervisor)
      :ok
    end

    test "acquires the conversation's session and runs a read-only screenshot" do
      key = {"cli", "chat-ensure", :root}
      config = Config.normalize(enabled: true)

      # Pre-register the session under the conversation key; SessionManager.ensure
      # finds it via the registry and the tool drives a screenshot through it.
      start_supervised!(
        {Session,
         [
           name: {:via, Registry, {CuSupervisor.registry(), key}},
           config: config,
           driver: {StubDriver, [test_pid: self()]},
           origin: :interactive,
           session_id: "cua_ensure_test"
         ]}
      )

      # The origin a `fermix ask` turn carries; an unattended one may not use the
      # session either (SessionManagerTest).
      context = %{
        agent_name: "main",
        conversation_key: key,
        computer_use_config: config,
        computer_use_origin: :interactive
      }

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == true
      assert [%{type: :image, mime_type: "image/png", data: data}] = result.images
      assert data == StubDriver.png()
      assert_received {:driver_execute, %{"action" => "screenshot"}}
    end

    test "host mode + unattended origin fails closed with a clear message (no crash)" do
      # Enabled host config, no attended origin on the context → SessionManager refuses
      # to start a host session; the tool relays a clean error rather than raising.
      config = Config.normalize(enabled: true, mode: :host)

      context = %{
        agent_name: "main",
        conversation_key: {"cli", "host-x", :root},
        computer_use_config: config
      }

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == false
      assert result.error =~ "attended session"
    end

    # The whole door, end to end: an attended turn left a session open under this
    # conversation, and a later unattended turn (a coding-run notice re-entering an
    # ACP session that has ended) reaches the tool. It is refused, and the live
    # session never sees the action.
    test "an unattended turn cannot drive a session an attended turn left open" do
      key = {"acp", "acp-session-left-open", :root}
      config = Config.normalize(enabled: true)

      start_supervised!(
        {Session,
         [
           name: {:via, Registry, {CuSupervisor.registry(), key}},
           config: config,
           driver: {StubDriver, [test_pid: self()]},
           origin: :interactive,
           session_id: "cua_left_open_test"
         ]}
      )

      context = %{
        agent_name: "main",
        conversation_key: key,
        computer_use_config: config,
        computer_use_origin: :unattended
      }

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == false
      assert result.error =~ "attended session"
      refute_received {:driver_execute, %{"action" => "screenshot"}}
    end

    # A Buzz channel is one other people can post in, so even the owner's own
    # request there is refused, and the sentence names where to ask instead.
    test "a Buzz-wired turn is refused, naming the Fermix app, own chat and voice" do
      key = {"acp", "acp-buzz-session", :root}
      config = Config.normalize(enabled: true)

      start_supervised!(
        {Session,
         [
           name: {:via, Registry, {CuSupervisor.registry(), key}},
           config: config,
           driver: {StubDriver, [test_pid: self()]},
           origin: :interactive,
           session_id: "cua_buzz_test"
         ]}
      )

      context = %{
        agent_name: "main",
        conversation_key: key,
        computer_use_config: config,
        computer_use_origin: :interactive,
        session_env: %{"BUZZ_RELAY_URL" => "wss://relay.example.test"}
      }

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == false
      assert result.error =~ "Buzz channel"
      assert result.error =~ "Fermix app"
      assert result.error =~ "your own chat"
      assert result.error =~ "voice"
      refute_received {:driver_execute, %{"action" => "screenshot"}}
    end
  end

  # M119 decision 8: a voice task its call handed over as the call ended
  # finishes into the chat without the desktop, and its turn reads why, so its
  # reply can say so. The refusal is the call's one exec event, and nothing
  # reaches the helper.
  describe "a voice task its call handed over" do
    setup do
      start_supervised!(CuSupervisor)
      calls = :"computer_use_handed_over_#{System.unique_integer([:positive])}"
      start_supervised!({HandedOverCalls, name: calls})
      turn = "voice_delegation_#{System.unique_integer([:positive])}"
      capture_tool_exec(turn)

      %{
        turn: turn,
        call: "live_call_#{System.unique_integer([:positive])}",
        calls: calls,
        key: {"companion", "main", :root},
        config: Config.normalize(enabled: true)
      }
    end

    defp voice_context(ctx) do
      %{
        agent_name: "main",
        conversation_key: ctx.key,
        computer_use_config: ctx.config,
        computer_use_origin: :voice,
        session_id: ctx.turn,
        voice_call_id: ctx.call,
        handed_over_calls: ctx.calls
      }
    end

    test "reads why its action was not sent, and nothing reaches the helper", ctx do
      {spec, _knobs} = ScreenHelperDouble.driver(self())
      {:ok, _session} = SessionManager.ensure(ctx.config, voice_context(ctx), driver: spec)
      :ok = HandedOverCalls.hold(ctx.call, ctx.calls)

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, voice_context(ctx))

      assert result.success == false
      assert result.error =~ "was not sent"
      assert result.error =~ "call this task came from has ended"
      assert result.error == FermixCore.Temporal.Access.handed_over_refusal()
      refute_received {:screen_helper, "screenshot", _request}

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
      refute_received {:tool_exec, _another}
    end

    # The hold lands while an action is already through the door: that action
    # runs to its end, and the next is refused before anything is sent.
    test "an action under way when the call hands it over finishes, the next is refused",
         ctx do
      {spec, knobs} = ScreenHelperDouble.driver(self(), hold: true)
      {:ok, _session} = SessionManager.ensure(ctx.config, voice_context(ctx), driver: spec)

      under_way =
        Task.async(fn -> ComputerUse.execute(%{"action" => "screenshot"}, voice_context(ctx)) end)

      assert_receive {:screen_helper, "screenshot", _request}
      :ok = HandedOverCalls.hold(ctx.call, ctx.calls)
      :ok = ScreenHelperDouble.release(knobs)

      assert {:ok, %{success: true}} = Task.await(under_way, @arrival_ms)

      assert {:ok, refused} = ComputerUse.execute(%{"action" => "screenshot"}, voice_context(ctx))
      assert refused.success == false
      assert refused.error =~ "call this task came from has ended"
      refute_received {:screen_helper, "screenshot", _request}
    end
  end

  # M42 slice 1 §3/§4.1: every computer_use exec records what happened to the INPUT
  # (`outcome`, a closed five-value enum) and which lifecycle session it happened in
  # (`cu_session`, an opaque id). Both are safe ungated — nothing read off the screen
  # goes into always-on metadata.
  describe "exec telemetry — outcome and cu_session" do
    setup do
      turn = "turn-cu-#{System.unique_integer([:positive])}"
      capture_tool_exec(turn)
      %{config: Config.normalize(enabled: true), turn: turn}
    end

    test "a read records outcome :read and the session's lifecycle id", %{
      config: config,
      turn: turn
    } do
      start_supervised!(CuSupervisor)
      key = {"cli", "chat-outcome", :root}

      start_supervised!(
        {Session,
         [
           name: {:via, Registry, {CuSupervisor.registry(), key}},
           config: config,
           driver: {StubDriver, [test_pid: self()]},
           origin: :interactive,
           session_id: "cua_outcome_test"
         ]}
      )

      context = %{
        agent_name: "main",
        conversation_key: key,
        computer_use_config: config,
        computer_use_origin: :interactive,
        session_id: turn
      }

      assert {:ok, %{success: true}} = ComputerUse.execute(%{"action" => "screenshot"}, context)

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :read
      assert meta.cu_session == "cua_outcome_test"
      assert meta.action == "screenshot"
    end

    test "a dispatched mutating action records outcome :performed", %{
      config: config,
      turn: turn
    } do
      session =
        start_supervised!(
          {Session,
           [
             config: config,
             driver: {StubDriver, [test_pid: self()]},
             origin: :interactive,
             session_id: "cua_performed_test"
           ]}
        )

      assert {:ok, %{success: true}} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 3, "y" => 4},
                 tool_context(session, config, turn)
               )

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :performed
    end

    test "a refusal before any input records outcome :refused", %{config: config, turn: turn} do
      assert {:ok, %{success: false}} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 1},
                 tool_context(strict_session(), config, turn)
               )

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
    end

    # A `/pause` cast can land between classify and execute, so the refusal arrives
    # from execute rather than classify. It must read as the SAME sentence: the model
    # was told `action failed: {:refused, :paused}` for an action never attempted.
    test "a pause that lands between classify and execute reads as the pause refusal", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:refused, :paused}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "computer use is paused"
      assert result.error =~ "/resume"
      refute result.error =~ "action failed"
      refute result.error =~ "refused"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
      assert meta.courtesy == :paused
    end

    # The OUTER call deadline. An execute makes up to four driver calls inside one
    # 40 s budget, so it can fire with the action already dispatched — and the
    # session is still working, so nothing was reset.
    test "the outer session deadline is unknown dispatch and never claims a reset", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:timeout, :cu_session_call, 40_000}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"
      assert result.error =~ "NOT reset"
      assert result.error =~ "still busy"
      # The session no longer queues a second action behind the first, so telling
      # the model its next call "waits for it" would be a promise the tool breaks.
      assert result.error =~ "refused as busy"
      refute result.error =~ "waits for it"
      refute result.error =~ "cu_session_call"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
    end

    # One action at a time per conversation: the previous one is still inside the
    # helper. Nothing was sent, so the answer is a wait, never a re-send.
    test "a second action while one is running is a refusal that says to wait", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, :busy})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "was not sent"
      assert result.error =~ "still running"
      assert result.error =~ "do not re-send"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
    end

    # There is one cursor on the machine and another conversation has it. Nothing
    # was sent, looking still works, and re-sending would only fight for the seat.
    test "another conversation holding the cursor names the next move", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:refused, :input_busy}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "another conversation"
      assert result.error =~ "was not sent"
      assert result.error =~ "Looking still works: a `screenshot` sends no input"
      refute result.error =~ "action failed"

      # The sentence is read whatever the helper offers, so it names only the look
      # every helper has (M86 P2): a Linux helper has neither of these.
      refute result.error =~ "elements"
      refute result.error =~ "inspect"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
    end

    # Which conversation holds the seat is unknown, which is not the same fact and
    # not the same next move — and the look it offers is one every helper has.
    test "an unknown seat holder names the next move, and only the look every helper has", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:refused, :input_unavailable}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.error =~ "could not be established"
      assert result.error =~ "Looking still works: a `screenshot` sends no input"
      refute result.error =~ "elements"
      refute result.error =~ "inspect"
    end

    # The refusal for want of an image names the look every helper has, and a
    # listing in general, never an action a Linux helper lacks (M86 P2).
    test "a target with no image names the look every helper has", %{config: config, turn: turn} do
      session =
        start_supervised!(
          {Session,
           [
             config: config,
             driver: {StubDriver, [test_pid: self()]},
             origin: :interactive,
             session_id: "cua_unaddressed_#{System.unique_integer([:positive])}"
           ]}
        )

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.error =~ "it names no `observation_id`"
      assert result.error =~ "a `screenshot`, or the listing the target came from"
      refute result.error =~ "`elements`"
      refute result.error =~ "element_ref"
    end

    # A helper that will not say what it did with the input has broken the contract
    # the verdict rests on. That is unknown dispatch, not a failure to retry.
    test "a helper that reports no receipt is unknown, and never a raw term", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:protocol_error, :missing_receipt}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"
      assert result.error =~ "did not report whether it sent this input"
      assert result.error =~ "session was reset"
      refute result.error =~ "protocol_error"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
    end

    test "the process running the actions dying mid-action is unknown dispatch", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:helper_fault, :killed}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"
      assert result.error =~ "stopped during this action"
      refute result.error =~ "helper_fault"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
    end

    # Some of the input was posted and some was not — and the RECEIPT says so,
    # rather than the tool inferring it from the code. Reporting it as a plain
    # failure would buy a second real drag.
    test "a sequence the helper stopped part way through is unknown, not failed", %{
      config: config,
      turn: turn
    } do
      session = error_session("cancelled", dispatch: "partial")

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"
      assert result.error =~ "stopped part way through"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
    end

    # The whole point of the receipt: the SAME refusal code means different things
    # for the input depending on what the helper says it dispatched, and the tool
    # reads that rather than deciding from the code. Before this the code alone
    # decided, which is how a half-sent drag was recorded as a clean refusal.
    test "a refusal's outcome comes from its receipt, not from its code", %{
      config: config,
      turn: turn
    } do
      not_sent = error_session("no_active_display", dispatch: "not_sent")
      partial = error_session("no_active_display", dispatch: "partial")
      click = %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2}

      assert {:ok, _} = ComputerUse.execute(click, tool_context(not_sent, config, turn))
      assert_receive {:tool_exec, %{outcome: :refused}}

      assert {:ok, _} = ComputerUse.execute(click, tool_context(partial, config, turn))
      assert_receive {:tool_exec, %{outcome: :unknown}}
    end

    # The helper's own words about a code that has no sentence here, so an operator
    # is never left with a bare token. A code that HAS a sentence already says more
    # than the detail would, and appending it would make that sentence ramble.
    test "a detail reaches the model only where the code has no sentence of its own", %{
      config: config,
      turn: turn
    } do
      named = error_session("no_active_display", detail: "CGDisplayCreateImage returned null")
      unnamed = error_session("ax_timeout", detail: "the element tree took 1500 ms")
      click = %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2}

      assert {:ok, named_result} = ComputerUse.execute(click, tool_context(named, config, turn))
      assert named_result.error =~ "no capturable display"
      refute named_result.error =~ "CGDisplayCreateImage"

      assert {:ok, other} = ComputerUse.execute(click, tool_context(unnamed, config, turn))
      assert other.error =~ "ax_timeout"
      assert other.error =~ "the element tree took 1500 ms"
    end

    # Every code the helper's gate can answer with has a sentence naming the next
    # move. A bare token — "action failed: stale_mutation" — is a dead end for a
    # model and a mystery for whoever reads the trace.
    test "every gate refusal names its next move rather than echoing a token", %{
      config: config,
      turn: turn
    } do
      click = %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2}

      for {code, expected} <- [
            {"busy", "already running another action"},
            {"stale_generation", "out of step with the session"},
            {"stale_mutation", "out of step with the session"},
            {"unknown_field", "needs reinstalling to match"}
          ] do
        session = error_session(code)
        assert {:ok, result} = ComputerUse.execute(click, tool_context(session, config, turn))

        assert result.error =~ expected, "#{code} rendered as: #{result.error}"
        refute result.error =~ "action failed", "#{code} fell to the catch-all"
        refute result.error =~ code, "#{code} echoed its own token at the model"

        assert_receive {:tool_exec, %{outcome: :refused}}
      end
    end

    # Addressing (M42 slice 3): each of the helper's own refusals gets a sentence
    # naming the next move, and a countable code on the exec row — never the bare
    # token, and never the catch-all's raw term.
    test "the addressing and geometry refusals each get a sentence and a countable code", %{
      config: config,
      turn: turn
    } do
      click = %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2}

      for {code, expected} <- [
            {"unknown_observation", "no longer one the computer-use helper holds"},
            {"expired_observation", "no longer one the computer-use helper holds"},
            {"stale_observation", "no longer one the computer-use helper holds"},
            {"point_outside_observation", "outside the image its `observation_id` names"},
            {"capture_geometry_mismatch", "do not match the picture it captured"}
          ] do
        session = error_session(code)
        assert {:ok, result} = ComputerUse.execute(click, tool_context(session, config, turn))

        assert result.error =~ expected, "#{code} rendered as: #{result.error}"
        refute result.error =~ "action failed", "#{code} fell to the catch-all"
        refute result.error =~ code, "#{code} echoed its own token at the model"

        assert_receive {:tool_exec, %{outcome: :refused, geometry_refusal: ^code}}
      end
    end

    # A geometry mismatch arrives on BOTH sides of dispatch: on the action, where
    # nothing was sent, and on the CHECK that follows a click the helper already
    # dispatched. Neither reading may claim the wrong thing about dispatch — the
    # RECEIPT decides, never the code — so the two are told apart here. Before the
    # action and its check became one frame (M42 slice 6) the check was a separate
    # capture, and a refused one answered exactly as the second half does.
    test "a geometry mismatch before dispatch is an operator fault, told plainly", %{
      config: config,
      turn: turn
    } do
      session = error_session("capture_geometry_mismatch", dispatch: "not_sent")

      assert {:ok, result} =
               ComputerUse.execute(mismatch_click(), tool_context(session, config, turn))

      assert result.error =~ "do not match the picture it captured"
      assert result.error =~ "Do not retry."
      assert result.error =~ "give them both sizes below"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec,
                      %{outcome: :refused, geometry_refusal: "capture_geometry_mismatch"}}
    end

    test "the same code after dispatch is a check that failed, not a click that did", %{
      config: config,
      turn: turn
    } do
      session =
        error_session("capture_geometry_mismatch",
          dispatch: "sent",
          detail: "geometry 1512x982, captured 3024x1964"
        )

      assert {:ok, result} =
               ComputerUse.execute(mismatch_click(), tool_context(session, config, turn))

      assert result.output =~ "action performed, but its check capture failed"
      assert result.output =~ "the action itself was sent"
      # The code's OWN operator sentence follows, with the helper's numbers where
      # that sentence promises them, and the row stays countable by the code: an
      # operator fault must not degrade into "take a fresh screenshot" just
      # because it landed after dispatch rather than before it.
      assert result.output =~ "do not match the picture it captured"
      assert result.output =~ "Do not retry."
      assert result.output =~ "(geometry 1512x982, captured 3024x1964)"
      refute result.output =~ "was not sent"
      refute result.output =~ "action failed"

      assert_receive {:tool_exec,
                      %{
                        outcome: :performed_unverified,
                        geometry_refusal: "capture_geometry_mismatch"
                      }}
    end

    defp mismatch_click,
      do: %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2}

    # `capture_geometry_mismatch` is an operator fault, so the helper's own numbers
    # reach the person who has to act on them rather than being re-derived here.
    test "a geometry mismatch carries the helper's own measurements", %{
      config: config,
      turn: turn
    } do
      session =
        error_session("capture_geometry_mismatch",
          detail: "geometry 1512x982, captured 3024x1964"
        )

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.error =~ "Do not retry."
      assert result.error =~ "(geometry 1512x982, captured 3024x1964)"
    end

    # Fermix stamped the observation when it recorded it, so it knows exactly how
    # stale the image an action aimed at was. A millisecond count and nothing else.
    test "a click's exec row carries how stale the image it aimed at was", %{
      config: config,
      turn: turn
    } do
      session =
        start_supervised!(
          {Session,
           [
             config: config,
             driver: {StubDriver, [test_pid: self()]},
             origin: :interactive,
             session_id: "cua_observation_age"
           ]}
        )

      context = tool_context(session, config, turn)

      assert {:ok, %{success: true}} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert_receive {:tool_exec, %{outcome: :read} = read}
      refute Map.has_key?(read, :observation_age_ms), "a look aims at nothing"

      assert {:ok, %{success: true}} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 context
               )

      assert_receive {:tool_exec, %{outcome: :performed, observation_age_ms: age}}
      assert is_integer(age) and age >= 0
    end

    # This side's own addressing gate: nothing was sent, so nothing reaches the
    # driver, and the row carries the same countable code as the helper's five.
    test "a click that names no image records the refusal without a driver call", %{
      config: config,
      turn: turn
    } do
      session = error_session("paused")

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "it names no `observation_id`"

      assert_receive {:tool_exec, %{outcome: :refused, geometry_refusal: "observation_required"}}
    end

    # The blocker this fix pass exists for, from the tool's side. `Session.execute/2`
    # catches only its OWN deadline, so a session that dies without answering kills
    # the tool process — and `Tools.Telemetry.exec/5` never runs, so the turn that
    # drove the machine leaves no row at all. Exactly one exec, and it says unknown.
    test "a session that dies under an action still records exactly one exec", %{
      config: config,
      turn: turn
    } do
      session = scripted_session(reply: {:error, {:helper_fault, :control_unconfirmed}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"
      refute result.error =~ "control_unconfirmed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
      refute_receive {:tool_exec, _second}, 50
    end

    # One hold, one sentence. The helper's barrier and Fermix's own flag are two
    # halves of the same pause, so which half an action met first must not change
    # what the model is told.
    test "the helper's own pause reads exactly like Fermix's pause refusal", %{
      config: config,
      turn: turn
    } do
      session = error_session("paused")

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.error =~ "computer use is paused"
      assert result.error =~ "/resume"
      refute result.error =~ "action failed"
    end

    # A frame this build cannot read is a broken wire, not a failed action: the
    # frame that would have said what happened to the input is the unreadable one.
    test "a wire fault is unknown dispatch, and never a raw term", %{config: config, turn: turn} do
      session = failing_action_session(error: {:malformed_frame, {:invalid_json, "boom"}})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 2},
                 tool_context(session, config, turn)
               )

      assert result.error =~ "outcome unknown"
      assert result.error =~ "cannot read"
      refute result.error =~ "malformed_frame"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
    end

    # `read` is for a read that RAN. A refusal is a refusal whatever the action, or
    # the same hold traces two different ways depending on where it was caught.
    test "a refused read records :refused, not :read", %{config: config, turn: turn} do
      session = scripted_session(reply: {:error, :action_budget_exhausted})

      assert {:ok, %{success: false}} =
               ComputerUse.execute(
                 %{"action" => "screenshot"},
                 tool_context(session, config, turn)
               )

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
    end

    # A context may carry any `GenServer.server()`. Resolving the lifecycle id must
    # never raise out of the tool — that would lose the exec event for an action
    # that ran, which is the one row a reader has.
    test "a session that is not a pid still records its exec, without an id", %{
      config: config,
      turn: turn
    } do
      scripted_session(reply: {:error, :action_budget_exhausted}, name: :fermix_cu_named_session)

      assert {:ok, %{success: false}} =
               ComputerUse.execute(
                 %{"action" => "screenshot"},
                 tool_context(:fermix_cu_named_session, config, turn)
               )

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
      refute Map.has_key?(meta, :cu_session)
    end

    test "a helper that was not running says nothing was sent", %{config: config, turn: turn} do
      session = failing_action_session(error: :sidecar_unavailable)

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 1},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "was not sent"
      assert result.error =~ "was not running"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
    end

    test "a helper that stops answering ON the action records :unknown and says so", %{
      config: config,
      turn: turn
    } do
      session = failing_action_session(error: {:timeout, :cu_sidecar_action, 30_000})
      context = tool_context(session, config, turn)

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 1},
                 context
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"
      assert result.error =~ "session was reset"
      # The raw term never reaches the model, and nothing claims the click failed.
      refute result.error =~ "cu_sidecar_action"
      refute result.error =~ "action failed"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :unknown
    end

    test "a helper that fails BEFORE any input records :refused and says nothing was sent", %{
      config: config,
      turn: turn
    } do
      session =
        failing_action_session(error: {:timeout, :cu_sidecar_action, 30_000}, on: :idle)

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "left_click", "observation_id" => @obs, "x" => 1, "y" => 1},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "was not sent"
      assert result.error =~ "send the action again"
      refute result.error =~ "cu_sidecar_action"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :refused
    end

    # A read that RAN and failed at the helper is still a read: it dispatches no
    # input, so its dispatch was never in doubt. (A read that was REFUSED is above.)
    test "a read-only action that fails is still a read (it dispatches no input)", %{
      config: config,
      turn: turn
    } do
      session = failing_action_session(error: {:sidecar_exited, 2})

      assert {:ok, result} =
               ComputerUse.execute(
                 %{"action" => "screenshot"},
                 tool_context(session, config, turn)
               )

      assert result.success == false
      assert result.error =~ "outcome unknown"

      assert_receive {:tool_exec, meta}
      assert meta.outcome == :read
    end
  end

  describe "action-failure messaging" do
    test "a no_active_display sidecar error becomes an honest, non-transient diagnosis" do
      session = error_session("no_active_display")

      context =
        Map.merge(@context, %{
          computer_use_session: session,
          computer_use_config: Config.normalize(enabled: true)
        })

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == false
      # Names the real cause (locked / asleep) and that retrying is futile; carries
      # no app-specific example. The raw machine token never leaks to the model.
      assert result.error =~ ~r/lock(ed)?/i
      assert result.error =~ ~r/asleep|awake/i
      refute result.error =~ "no_active_display"
    end

    test "an unrecognized sidecar error still surfaces verbatim (errors are never swallowed)" do
      session = error_session("scale_factor: backend hiccup")

      context =
        Map.merge(@context, %{
          computer_use_session: session,
          computer_use_config: Config.normalize(enabled: true)
        })

      assert {:ok, result} = ComputerUse.execute(%{"action" => "screenshot"}, context)
      assert result.success == false
      assert result.error =~ "action failed:"
      assert result.error =~ "scale_factor: backend hiccup"
    end
  end
end
