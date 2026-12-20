defmodule FermixTestSupport.WindowControlDouble do
  @moduledoc """
  The compux helper as a double holding the M119 window-control fixture's
  window (`benchmark/fixtures/window_control/`), for the window-control
  executor and the scope's own session: a `Compux.Driver` that answers
  `hello`, `probe`, `idle_ms`, `windows`, `select_target`, `elements` (a whole
  window, or a `query`), `toggle`, `expand` and `collapse` in protocol 12's
  shapes, and keeps the controls' states itself, so a test reads what a
  request changed without any real input ever being sent.

  The world is an Agent the test starts (`world/1`) and passes to the driver
  (`driver/2`). Its `windows` listing shows the fixture's window first, under
  the helper's own key (`id`), then the world's `:windows` rows as given, and
  its `probe` says Screen Recording is granted while the world's
  `:screen_capture` is true. Its controls start as the fixture's do: Layout closed (its
  three checkboxes absent from the tree until it opens), Grid on, Guides and
  Rulers off, Sidebar on, Snapping off and disabled, both Previews off, a
  secure Passcode field and a Publish button.

  A test changes the world with `update/2` and scripts one request with
  `script/2`: a function of the request and how many of that action came
  before it in this world, answering `:default`, `{:reply, result}` (returned
  as is), or `{:block, tag}`, which tells the test
  `{:double_blocked, tag, driver_pid}` and waits for
  `send(driver_pid, {:double_release, tag, :default | {:reply, result}})`.

  Every request is told to the test as `{:double_request, action, request}`
  and every control as `{:double_control, action}`. A `pause` control is the
  helper's barrier: every verb after it is refused `paused`, nothing sent.
  `script_control/2` holds a control's acknowledgement the same way: a
  function of the control answering `:default`, `{:reply, result}` (returned
  as is, the barrier not installed) or `{:block, tag}`, and the barrier is
  installed only once the test releases it.
  """

  @behaviour Compux.Driver

  @window_id 4242
  @title "Window Control Fixture"
  @app "WindowControlFixture"
  @release_wait_ms 10_000

  @doc "The window id the fixture's window is listed under."
  @spec window_id() :: pos_integer()
  def window_id, do: @window_id

  @doc "A fresh world for `test`, as an `Agent` the test owns (start it under `start_supervised!`)."
  @spec child_spec(pid()) :: Supervisor.child_spec()
  def child_spec(test) when is_pid(test) do
    %{id: __MODULE__, start: {Agent, :start_link, [fn -> initial(test) end]}}
  end

  @doc "The driver spec for a session over `world`."
  @spec driver(pid()) :: {module(), keyword()}
  def driver(world) when is_pid(world), do: {__MODULE__, [world: world]}

  @doc "Change the world, e.g. a control's state or the app the window reports."
  @spec update(pid(), (map() -> map())) :: :ok
  def update(world, fun) when is_function(fun, 1), do: Agent.update(world, fun)

  @doc "Script the requests of `world` (the moduledoc)."
  @spec script(pid(), (map(), pos_integer() -> term())) :: :ok
  def script(world, fun) when is_function(fun, 2),
    do: Agent.update(world, &Map.put(&1, :script, fun))

  @doc "Script the controls of `world` (the moduledoc)."
  @spec script_control(pid(), (atom() -> term())) :: :ok
  def script_control(world, fun) when is_function(fun, 1),
    do: Agent.update(world, &Map.put(&1, :control_script, fun))

  @doc "Set one control's field (`:state`, `:enabled`, …) by its key."
  @spec set(pid(), atom(), atom(), term()) :: :ok
  def set(world, key, field, value),
    do: update(world, &put_in(&1, [:controls, key, field], value))

  @doc "A control's current state (`true` on or open)."
  @spec state(pid(), atom()) :: boolean()
  def state(world, key), do: Agent.get(world, &get_in(&1, [:controls, key, :state]))

  @doc "The actions of every request sent so far, in order."
  @spec actions(pid()) :: [String.t()]
  def actions(world), do: Agent.get(world, &Enum.reverse(&1.log))

  @doc "The whole-window listing the world shows now, as the helper would send it."
  @spec listing(pid()) :: map()
  def listing(world), do: Agent.get_and_update(world, &whole_window/1)

  @impl true
  def start(opts), do: {:ok, %{world: Keyword.fetch!(opts, :world)}}

  @impl true
  def execute(%{world: world}, request) do
    {test, scripted, count} = Agent.get_and_update(world, &logged(&1, request))
    send(test, {:double_request, request["action"], request})
    answer(world, request, scripted && scripted.(request, count))
  end

  @impl true
  def control(%{world: world}, action) do
    {test, scripted} = Agent.get(world, &{&1.test, &1.control_script})
    send(test, {:double_control, action})
    acknowledge(world, action, scripted && scripted.(action))
  end

  defp acknowledge(world, action, {:block, tag}) do
    test = Agent.get(world, & &1.test)
    send(test, {:double_blocked, tag, self()})

    receive do
      {:double_release, ^tag, how} -> acknowledge(world, action, how)
    after
      @release_wait_ms -> {:error, :double_never_released}
    end
  end

  defp acknowledge(_world, _action, {:reply, result}), do: result

  defp acknowledge(world, action, _default) do
    Agent.update(world, &controlled(&1, action))
    {:ok, %{action: action, ok: true, authorization_generation: 2, in_flight_request_id: nil}}
  end

  # The helper's barrier: a pause refuses every later verb, as its gate does.
  defp controlled(world, :pause), do: %{world | paused: true}
  defp controlled(world, :resume), do: %{world | paused: false}
  defp controlled(world, _release), do: world

  @impl true
  def stop(_state), do: :ok

  defp logged(world, %{"action" => action}) do
    count = Map.get(world.counts, action, 0) + 1
    world = %{world | counts: Map.put(world.counts, action, count), log: [action | world.log]}
    {{world.test, world.script, count}, world}
  end

  defp answer(world, request, {:block, tag}) do
    test = Agent.get(world, & &1.test)
    send(test, {:double_blocked, tag, self()})

    receive do
      {:double_release, ^tag, how} -> answer(world, request, how)
    after
      @release_wait_ms -> {:error, :double_never_released}
    end
  end

  defp answer(_world, _request, {:reply, result}), do: result
  defp answer(world, request, _default), do: respond(world, request)

  defp respond(_world, %{"action" => "hello"}) do
    {:ok,
     %{
       "actions" => Compux.Protocol.actions(),
       "input_methods" => ["ax", "foreground_hid"],
       "capabilities" => %{"targets" => true, "indicator" => "present"}
     }}
  end

  defp respond(world, %{"action" => "probe"}) do
    screen_capture = Agent.get(world, & &1.screen_capture)
    {:ok, %{"input_control" => true, "screen_capture" => screen_capture}}
  end

  defp respond(_world, %{"action" => "idle_ms"}),
    do: {:ok, %{"idle_ms" => 600_000, "front_is_target" => false}}

  defp respond(world, %{"action" => "windows"}) do
    {app, others} = Agent.get(world, &{&1.app, &1.windows})

    fixture = %{
      "id" => @window_id,
      "app" => app,
      "title" => @title,
      "focused" => true,
      "region" => %{"x" => 200, "y" => 120, "w" => 420, "h" => 520}
    }

    {:ok,
     %{
       "observation_id" => "w-1",
       "observation_kind" => "semantic",
       "windows" => [fixture | others]
     }}
  end

  defp respond(world, %{"action" => "select_target", "window_id" => @window_id}) do
    app = Agent.get(world, & &1.app)

    {:ok,
     %{
       "target_id" => "t-1",
       "window_id" => @window_id,
       "app" => app,
       "title" => @title,
       "methods" => ["ax"],
       "ax_binding" => "bound"
     }}
  end

  defp respond(_world, %{"action" => "select_target"}),
    do: {:error, {:action_failed, %{"ok" => false, "error" => "target_unavailable"}}}

  defp respond(world, %{"action" => "elements", "query" => query}),
    do: {:ok, Agent.get_and_update(world, &found(&1, query))}

  defp respond(world, %{"action" => "elements"}), do: {:ok, listing(world)}

  defp respond(world, %{"action" => verb} = request) when verb in ~w(toggle expand collapse),
    do: Agent.get_and_update(world, &act(&1, request))

  defp respond(_world, %{"action" => action}),
    do: {:error, {:action_failed, %{"ok" => false, "error" => "unknown_action:" <> action}}}

  # --- the window -----------------------------------------------------------------

  defp initial(test) do
    view = [@title, "View"]
    layout = view ++ ["Layout"]
    export = [@title, "Export"]

    controls = %{
      layout: control("disclosure", "AXDisclosureTriangle", "Layout", view, false, :always),
      layout_text: %{control("text", "AXStaticText", "Layout", view, nil, :always) | verbs: []},
      grid: control("checkbox", "AXCheckBox", "Grid", layout, true, :layout_open),
      guides: control("checkbox", "AXCheckBox", "Guides", layout, false, :layout_open),
      rulers: control("checkbox", "AXCheckBox", "Rulers", layout, false, :layout_open),
      sidebar: control("checkbox", "AXCheckBox", "Sidebar", view, true, :always),
      snapping: %{
        control("checkbox", "AXCheckBox", "Snapping", view, false, :always)
        | enabled: false
      },
      personal:
        control("checkbox", "AXCheckBox", "Previews", [@title, "Personal"], false, :always),
      shared: control("checkbox", "AXCheckBox", "Previews", [@title, "Shared"], false, :always),
      passcode: %{
        control("textfield", "AXTextField", "Passcode", export, nil, :always)
        | secure: true,
          verbs: ["set_value", "type", "focus"]
      },
      publish: %{
        control("button", "AXButton", "Publish", export, nil, :always)
        | verbs: ["press", "focus"]
      }
    }

    %{
      test: test,
      app: @app,
      controls: controls,
      order:
        [:layout, :layout_text, :grid, :guides, :rulers, :sidebar, :snapping] ++
          [:personal, :shared, :passcode, :publish],
      observations: 0,
      refs: %{},
      counts: %{},
      log: [],
      script: nil,
      control_script: nil,
      windows: [],
      screen_capture: true,
      paused: false,
      truncated: nil,
      surfaces: []
    }
  end

  defp control(role, native, label, path, state, shown) do
    %{
      role: role,
      native_role: native,
      label: label,
      path: path,
      state: state,
      enabled: true,
      secure: false,
      shown: shown,
      verbs: verbs(role)
    }
  end

  defp verbs("checkbox"), do: ["press", "toggle", "focus"]
  defp verbs("disclosure"), do: ["press", "expand", "collapse", "focus"]
  defp verbs(_role), do: []

  defp whole_window(world), do: listed(world, Enum.filter(world.order, &shown?(world, &1)))

  defp found(world, query) do
    keys =
      Enum.filter(world.order, fn key ->
        shown?(world, key) and matches?(world.controls[key], query)
      end)

    listed(world, keys)
  end

  defp matches?(control, query) do
    role_ok = query["role"] in [nil, control.role]
    name = query["name"]

    name_ok =
      name == nil or String.contains?(String.downcase(control.label), String.downcase(name))

    role_ok and name_ok
  end

  defp shown?(world, key) do
    case world.controls[key].shown do
      :always -> true
      :layout_open -> world.controls.layout.state == true
      :never -> false
    end
  end

  defp listed(world, keys) do
    observation = "o-#{world.observations + 1}"
    numbered = Enum.with_index(keys, 1)
    elements = Enum.map(numbered, fn {key, n} -> element(world.controls[key], "e#{n}") end)
    refs = Map.new(numbered, fn {key, n} -> {"e#{n}", key} end)

    reply =
      %{
        "observation_id" => observation,
        "observation_kind" => "semantic",
        "scope" => "window",
        "elements" => elements
      }
      |> put_present("truncated", world.truncated)

    world = %{
      world
      | observations: world.observations + 1,
        refs: Map.put(world.refs, observation, refs)
    }

    {reply, world}
  end

  defp element(control, ref) do
    %{
      "element_ref" => ref,
      "role" => control.role,
      "native_role" => control.native_role,
      "label" => control.label,
      "path" => control.path,
      "enabled" => control.enabled,
      "verbs" => control.verbs,
      "bounds" => %{"x" => 230, "y" => 180, "w" => 90, "h" => 18},
      "x" => 275,
      "y" => 189
    }
    |> put_state(control)
    |> put_present("secure", control.secure || nil)
  end

  defp put_state(element, %{role: "checkbox", state: state}),
    do: put_present(element, "checked", state)

  defp put_state(element, %{role: "disclosure", state: state}),
    do: put_present(element, "expanded", state)

  defp put_state(element, _control), do: element

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # --- the verbs ------------------------------------------------------------------

  defp act(%{paused: true} = world, _request), do: {refused("paused"), world}

  defp act(world, %{"observation_id" => observation, "element_ref" => ref} = request) do
    case get_in(world, [:refs, observation, ref]) do
      nil -> {refused("stale_element"), world}
      key -> act_on(world, key, request)
    end
  end

  defp act(world, _request), do: {refused("invalid_argument"), world}

  defp act_on(world, key, %{"action" => verb} = request) do
    control = world.controls[key]
    wanted = wanted(verb, request)

    cond do
      not control.enabled -> {refused("element_disabled"), world}
      verb not in control.verbs -> {refused("ax_action_unsupported"), world}
      control.state == wanted -> {{:ok, receipt(control, control, true, world)}, world}
      true -> changed(world, key, control, wanted)
    end
  end

  defp changed(world, key, control, wanted) do
    after_control = %{control | state: wanted}
    world = put_in(world, [:controls, key], after_control)
    {{:ok, receipt(control, after_control, false, world)}, world}
  end

  defp wanted("toggle", %{"on" => on}), do: on
  defp wanted("expand", _request), do: true
  defp wanted("collapse", _request), do: false

  defp receipt(before, after_control, already?, world) do
    receipt =
      %{
        "dispatch" => if(already?, do: "not_sent", else: "sent"),
        "effect" => if(already?, do: "not_observed", else: "changed"),
        "input_method" => "ax",
        "foreground_changed" => false,
        "already" => already?,
        "state_before" => word(before),
        "state_after" => word(after_control),
        "check" => %{"kind" => "semantic"},
        "timings_ms" => %{"input" => 3, "settle" => 0, "capture" => 0, "encode" => 0}
      }
      |> put_surfaces(already?, world.surfaces)

    %{
      "ok" => true,
      "receipt" => receipt,
      "element_after" =>
        %{
          "present" => true,
          "role" => after_control.role,
          "label" => after_control.label,
          "enabled" => after_control.enabled
        }
        |> put_state(after_control)
        |> Map.new(fn {key, value} -> {to_string(key), value} end)
    }
  end

  defp put_surfaces(receipt, true, _surfaces), do: receipt
  defp put_surfaces(receipt, false, surfaces), do: Map.put(receipt, "surfaces", surfaces)

  defp word(%{role: "checkbox", state: true}), do: "on"
  defp word(%{role: "checkbox", state: false}), do: "off"
  defp word(%{role: "disclosure", state: true}), do: "expanded"
  defp word(%{role: "disclosure", state: false}), do: "collapsed"

  defp refused(code) do
    receipt = %{"dispatch" => "not_sent", "input_method" => "ax"}
    {:error, {:action_failed, %{"ok" => false, "error" => code, "receipt" => receipt}}}
  end
end
