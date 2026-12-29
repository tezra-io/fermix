defmodule FermixTestSupport.WindowControlDouble do
  @moduledoc """
  The compux helper as a double holding the M119 window-control fixture's
  window (`benchmark/fixtures/window_control/`), for the window-control
  executor and the scope's own session: a `Compux.Driver` that answers
  `hello`, `probe`, `idle_ms`, `windows`, `select_target`, `elements` (a whole
  window, or a `query`), `toggle`, `expand` and `collapse` in protocol 13's
  shapes (compux PROTOCOL.md §10.2 and its own `test/support/fake_sidecar.pl`),
  and keeps the controls' states itself, so a test reads what a request
  changed without any real input ever being sent.

  The world is an Agent the test starts (`world/1`) and passes to the driver
  (`driver/2`). Its `hello` lists the world's `:target_modes` (both, as a
  macOS helper's). Its `windows` listing shows the fixture's window first,
  under the helper's own key (`id`), its owner the world's `:app` and the
  identity its process proved the world's `:identity` (`nil`, as an ad hoc
  build's, unless a test says otherwise), then the world's `:windows` rows as
  given: a semantic listing (`"mode": "semantic"`) places and observes
  nothing, and any other is the visual listing, which reads a display. Its
  `select_target` binds in the `mode` it names, and refuses one with none,
  one this world's `:target_modes` lacks, and a semantic one naming a
  `display`. A request naming the bound window carries `target_mode` back, a
  semantic binding refuses what needs a picture `visual_binding_required`
  (`type` by reference with an image check included), and a reference listed
  under it serves only a request naming its `target_id`. A refusal carries a
  receipt only for an action that is not read-only, as the helper's do. Every
  capture the helper would make (a visual listing or binding, a screenshot,
  an image check) is counted (`captures/1`). Its `probe` says Screen
  Recording is granted while the world's `:screen_capture` is true, and
  Accessibility while its `:input_control` is. Its controls start as the
  fixture's do: Layout closed (its
  three checkboxes absent from the tree until it opens), Grid on, Guides and
  Rulers off, Sidebar on, Snapping off and disabled, both Previews off, a
  secure Passcode field and a Publish button.

  A test changes the world with `update/2` and scripts one request with
  `script/2`: a function of the request and how many of that action came
  before it in this world, answering `:default`, `{:reply, result}` (returned
  as is), or `{:block, tag}`, which tells the test
  `{:double_blocked, tag, driver_pid}` and waits for
  `send(driver_pid, {:double_release, tag, :default | {:reply, result}})`.
  `refusal/3` is a refusal as the helper sends it, for a script to answer
  with, e.g. `ax_binding_unavailable` at a semantic `select_target` or on a
  request naming the binding, its detail naming the window as compux's does.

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
  @target_id "t-1"
  @title "Window Control Fixture"
  @app "WindowControlFixture"
  @release_wait_ms 10_000
  # The actions that take `mode` (PROTOCOL.md §10.2); on any other it is
  # `unknown_field`.
  @mode_actions ["select_target", "windows"]
  # What a semantic binding serves without a picture: everything else that
  # names it is `visual_binding_required` (PROTOCOL.md §10.2's table).
  @semantic_serves ~w(elements wait_for toggle expand collapse press set_value focus select scroll_to)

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
  def actions(world), do: world |> requests() |> Enum.map(& &1["action"])

  @doc "Every request sent so far, in order, as the driver received it."
  @spec requests(pid()) :: [map()]
  def requests(world), do: Agent.get(world, &Enum.reverse(&1.log))

  @doc "How many captures the helper would have made so far (the moduledoc)."
  @spec captures(pid()) :: non_neg_integer()
  def captures(world), do: Agent.get(world, & &1.captures)

  @doc """
  The refusal the helper answers `request` with under `code`, as it sends one:
  its detail in the helper's words where the helper's names the window, and a
  receipt, with the mode of the binding the request names, only for an action
  that is not read-only. For a test's `script/2`.
  """
  @spec refusal(pid(), String.t(), map()) :: {:error, {:action_failed, map()}}
  def refusal(world, code, request) when is_binary(code) and is_map(request) do
    target_mode = Agent.get(world, &mode(binding(&1, request)))
    refused(code, request, target_mode)
  end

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

  defp logged(world, %{"action" => action} = request) do
    count = Map.get(world.counts, action, 0) + 1
    world = %{world | counts: Map.put(world.counts, action, count), log: [request | world.log]}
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

  # `mode` names how a window is bound or listed, and nothing else takes it.
  defp respond(_world, %{"action" => action, "mode" => _mode} = request)
       when action not in @mode_actions,
       do: refused("unknown_field", request)

  defp respond(world, %{"action" => "hello"}) do
    target_modes = Agent.get(world, & &1.target_modes)

    {:ok,
     %{
       "actions" => Compux.Protocol.actions(),
       "input_methods" => ["ax", "foreground_hid"],
       "capabilities" => %{
         "targets" => true,
         "target_modes" => target_modes,
         "indicator" => "present"
       }
     }}
  end

  defp respond(world, %{"action" => "probe"}) do
    {input_control, screen_capture} = Agent.get(world, &{&1.input_control, &1.screen_capture})
    {:ok, %{"input_control" => input_control, "screen_capture" => screen_capture}}
  end

  defp respond(_world, %{"action" => "idle_ms"}),
    do: {:ok, %{"idle_ms" => 600_000, "front_is_target" => false}}

  defp respond(world, %{"action" => "windows"} = request),
    do: Agent.get_and_update(world, &listed_windows(&1, request))

  defp respond(world, %{"action" => "select_target"} = request),
    do: Agent.get_and_update(world, &selected(&1, request))

  defp respond(world, request), do: Agent.get_and_update(world, &on_binding(&1, request))

  # --- listing and binding windows (PROTOCOL.md §10.2) ------------------------------

  defp listed_windows(world, %{"mode" => "semantic", "display" => display} = request)
       when not is_nil(display),
       do: {refused("invalid_argument", request), world}

  # The semantic listing reads the window server alone: no row is placed, no
  # observation minted, nothing captured.
  defp listed_windows(world, %{"mode" => "semantic"} = request) do
    case mode_refusal(world, request) do
      nil -> {{:ok, %{"windows" => [fixture_row(world) | world.windows]}}, world}
      refusal -> {refusal, world}
    end
  end

  # The visual listing reads a display: each row placed, an observation minted.
  defp listed_windows(world, _request) do
    fixture =
      Map.put(fixture_row(world), "region", %{"x" => 200, "y" => 120, "w" => 420, "h" => 520})

    reply = %{
      "observation_id" => "w-1",
      "observation_kind" => "semantic",
      "windows" => [fixture | world.windows]
    }

    {{:ok, reply}, captured(world)}
  end

  # The fixture is built and signed locally, ad hoc, so its process proves no
  # identity unless a test says otherwise (the world's `:identity`).
  defp fixture_row(world),
    do: %{
      "id" => @window_id,
      "app" => world.app,
      "title" => @title,
      "focused" => true,
      "identity" => world.identity
    }

  defp selected(world, %{"mode" => mode} = request) when mode in ["semantic", "visual"] do
    cond do
      mode == "semantic" and request["display"] != nil ->
        {refused("invalid_argument", request), world}

      refusal = mode_refusal(world, request) ->
        {refusal, world}

      request["window_id"] != @window_id ->
        {refused("target_unavailable", request), world}

      true ->
        bound(world, mode)
    end
  end

  defp selected(world, request), do: {refused("invalid_argument", request), world}

  # A mode this session does not bind in: semantic on a session that binds
  # visual only is refused by name; any mode on one that binds no window is
  # refused as every selection there always was.
  defp mode_refusal(%{target_modes: modes}, %{"mode" => mode} = request) do
    cond do
      mode in modes -> nil
      mode == "semantic" and modes != [] -> refused("semantic_binding_unavailable", request)
      true -> refused("target_binding_unavailable", request)
    end
  end

  defp bound(world, "semantic"),
    do: {{:ok, binding_reply(world, "semantic", ["ax"])}, %{world | target: "semantic"}}

  # A visual binding starts the window's stream and answers its first frame.
  defp bound(world, "visual") do
    frame = %{"observation_id" => "v-1", "observation_kind" => "image", "data" => "AAA"}
    reply = Map.merge(binding_reply(world, "visual", ["foreground_hid", "ax"]), frame)
    {{:ok, reply}, captured(%{world | target: "visual"})}
  end

  defp binding_reply(world, mode, methods),
    do: %{
      "target_id" => @target_id,
      "target_generation" => 1,
      "window_id" => @window_id,
      "app" => world.app,
      "title" => @title,
      "identity" => world.identity,
      "target_mode" => mode,
      "methods" => methods,
      "ax_binding" => "bound",
      "children" => []
    }

  defp captured(world), do: %{world | captures: world.captures + 1}

  # --- requests on the bound window, or at the display -------------------------------

  defp on_binding(world, request) do
    case binding(world, request) do
      :not_bound -> {refused("target_unavailable", request), world}
      "semantic" -> on_semantic(world, request)
      binding -> served(world, request, binding)
    end
  end

  # A request names the bound window by its `target_id`; one that names none is
  # the display-level path, whatever is bound.
  defp binding(world, %{"target_id" => @target_id}), do: world.target || :not_bound
  defp binding(_world, %{"target_id" => _other}), do: :not_bound
  defp binding(_world, _request), do: :display

  defp on_semantic(world, request) do
    if needs_picture?(request),
      do: {refused("visual_binding_required", request, "semantic"), world},
      else: served(world, request, "semantic")
  end

  # An action a semantic binding does not serve, or one it serves asking for an
  # image check or a region: `type` is served only by reference, and then the
  # same check and region rules hold (compux `picture_need`).
  defp needs_picture?(request),
    do: not semantic_served?(request) or request["region"] != nil or image_check?(request)

  defp semantic_served?(%{"action" => "type"} = request), do: is_binary(request["element_ref"])
  defp semantic_served?(%{"action" => action}), do: action in @semantic_serves

  defp image_check?(%{"check" => "image"}), do: true
  defp image_check?(%{"check" => %{"kind" => "image"}}), do: true
  defp image_check?(_request), do: false

  defp served(world, %{"action" => "elements", "query" => query}, binding) do
    {reply, world} = found(world, query, binding)
    {{:ok, reply}, world}
  end

  defp served(world, %{"action" => "elements"}, binding) do
    {reply, world} = listed(world, shown_keys(world), binding)
    {{:ok, reply}, world}
  end

  defp served(world, %{"action" => verb} = request, binding)
       when verb in ~w(toggle expand collapse),
       do: act(world, request, binding)

  defp served(world, %{"action" => action}, _binding),
    do:
      {{:error, {:action_failed, %{"ok" => false, "error" => "unknown_action:" <> action}}},
       world}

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
      identity: nil,
      controls: controls,
      order:
        [:layout, :layout_text, :grid, :guides, :rulers, :sidebar, :snapping] ++
          [:personal, :shared, :passcode, :publish],
      observations: 0,
      refs: %{},
      semantic_listings: MapSet.new(),
      target_modes: ["semantic", "visual"],
      target: nil,
      captures: 0,
      counts: %{},
      log: [],
      script: nil,
      control_script: nil,
      windows: [],
      screen_capture: true,
      input_control: true,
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

  defp whole_window(world), do: listed(world, shown_keys(world), :display)

  defp shown_keys(world), do: Enum.filter(world.order, &shown?(world, &1))

  defp found(world, query, binding) do
    keys = Enum.filter(shown_keys(world), &matches?(world.controls[&1], query))
    listed(world, keys, binding)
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

  # A listing names the bound window it was read under (its `target_id`, the
  # mode it was bound in, the windows of its own that appeared since: none
  # here), and one read under a semantic binding places no row and is that
  # binding's alone.
  defp listed(world, keys, binding) do
    observation = "o-#{world.observations + 1}"
    numbered = Enum.with_index(keys, 1)

    elements =
      Enum.map(numbered, fn {key, n} -> element(world.controls[key], "e#{n}", binding) end)

    refs = Map.new(numbered, fn {key, n} -> {"e#{n}", key} end)

    reply =
      %{
        "observation_id" => observation,
        "observation_kind" => "semantic",
        "scope" => "window",
        "elements" => elements
      }
      |> put_present("truncated", world.truncated)
      |> noted(binding)

    world = %{
      world
      | observations: world.observations + 1,
        refs: Map.put(world.refs, observation, refs),
        semantic_listings: semantic_listing(world.semantic_listings, observation, binding)
    }

    {reply, world}
  end

  defp noted(reply, :display), do: reply

  defp noted(reply, mode),
    do: Map.merge(reply, %{"target_id" => @target_id, "target_mode" => mode, "children" => []})

  defp semantic_listing(listings, observation, "semantic"), do: MapSet.put(listings, observation)
  defp semantic_listing(listings, _observation, _binding), do: listings

  defp element(control, ref, binding) do
    %{
      "element_ref" => ref,
      "role" => control.role,
      "native_role" => control.native_role,
      "label" => control.label,
      "path" => control.path,
      "enabled" => control.enabled,
      "verbs" => control.verbs
    }
    |> placed(binding)
    |> put_state(control)
    |> put_present("secure", control.secure || nil)
  end

  defp placed(element, "semantic"), do: element

  defp placed(element, _binding),
    do:
      Map.merge(element, %{
        "bounds" => %{"x" => 230, "y" => 180, "w" => 90, "h" => 18},
        "x" => 275,
        "y" => 189
      })

  defp put_state(element, %{role: "checkbox", state: state}),
    do: put_present(element, "checked", state)

  defp put_state(element, %{role: "disclosure", state: state}),
    do: put_present(element, "expanded", state)

  defp put_state(element, _control), do: element

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # --- the verbs ------------------------------------------------------------------

  defp act(%{paused: true} = world, request, binding),
    do: {refused("paused", request, mode(binding)), world}

  defp act(world, %{"observation_id" => observation, "element_ref" => ref} = request, binding) do
    case get_in(world, [:refs, observation, ref]) do
      nil -> {refused("stale_element", request, mode(binding)), world}
      key -> act_listed(world, key, request, binding)
    end
  end

  defp act(world, request, binding),
    do: {refused("invalid_argument", request, mode(binding)), world}

  # What a semantic binding listed serves only a request naming that binding.
  defp act_listed(world, key, %{"observation_id" => observation} = request, binding) do
    if MapSet.member?(world.semantic_listings, observation) and binding != "semantic",
      do: {refused("stale_element", request, mode(binding)), world},
      else: act_on(world, key, request, binding)
  end

  defp act_on(world, key, %{"action" => verb} = request, binding) do
    control = world.controls[key]
    wanted = wanted(verb, request)
    refused = &refused(&1, request, mode(binding))

    cond do
      not control.enabled -> {refused.("element_disabled"), world}
      verb not in control.verbs -> {refused.("ax_action_unsupported"), world}
      control.state == wanted -> {{:ok, receipt(control, control, true, world, binding)}, world}
      true -> changed(world, key, control, {wanted, image_check?(request)}, binding)
    end
  end

  # An image check is a capture of what the input did.
  defp changed(world, key, control, {wanted, image?}, binding) do
    after_control = %{control | state: wanted}
    world = put_in(world, [:controls, key], after_control)
    world = if image?, do: captured(world), else: world
    {{:ok, receipt(control, after_control, false, world, binding)}, world}
  end

  defp wanted("toggle", %{"on" => on}), do: on
  defp wanted("expand", _request), do: true
  defp wanted("collapse", _request), do: false

  defp receipt(before, after_control, already?, world, binding) do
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
      |> put_present("target_mode", mode(binding))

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

  # The mode a receipt names: the binding's, where the request named it.
  defp mode(binding) when binding in [:display, :not_bound], do: nil
  defp mode(binding), do: binding

  # A receipt rides every action that is not read-only, refusals included, and
  # no read-only one (compux `main.rs` `receipt/4`).
  defp refused(code, request, target_mode \\ nil) do
    failure =
      %{"ok" => false, "error" => code}
      |> put_present("detail", detail(code, request))
      |> put_receipt(request["action"], target_mode)

    {:error, {:action_failed, failure}}
  end

  defp put_receipt(failure, action, target_mode) do
    if is_binary(action) and Compux.Protocol.read_only?(action) do
      failure
    else
      receipt =
        put_present(
          %{"dispatch" => "not_sent", "input_method" => "ax"},
          "target_mode",
          target_mode
        )

      Map.put(failure, "receipt", receipt)
    end
  end

  # The helper's own words for the refusals whose detail names their cause
  # (compux `native/compux/src/target.rs`, `main.rs`): most name the window.
  defp detail("visual_binding_required", %{"action" => action}),
    do:
      "#{action} needs a picture of the window or the person's pointer and keys, and " <>
        "#{@app} — #{@title} is bound semantic: work by control (`elements` and the verbs " <>
        "on a reference), or select it again with mode visual"

  defp detail("semantic_binding_unavailable", _request),
    do:
      "no window is bound semantic on this macOS: it no longer has the private function " <>
        "(_AXUIElementGetWindow) that names which window an accessibility window is, and a " <>
        "semantic binding is made through that alone; select it with mode visual, or work by " <>
        "control at the application in front"

  defp detail("ax_binding_unavailable", %{"action" => "select_target"}),
    do:
      "#{@app} — #{@title}: the application listed no accessibility windows (unavailable): " <>
        "the Accessibility grant may be missing, or the application is still starting or not " <>
        "answering; select it again once it answers"

  defp detail("ax_binding_unavailable", _request),
    do:
      "the accessibility window that #{@app} — #{@title} was bound through refused to " <>
        "answer, so its controls cannot be reached: the Accessibility grant may have been " <>
        "withdrawn, or the application is not responding"

  defp detail("control_surface_unavailable", _request),
    do:
      "the indicator that shows the user their window is being worked in is not up, so " <>
        "nothing may be done inside #{@app} — #{@title}. Tell the user computer use needs " <>
        "restarting, or work at the display level instead"

  defp detail(_code, _request), do: nil
end
