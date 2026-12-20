defmodule FermixCore.Browser do
  @moduledoc false

  alias FermixCore.Acp.Identity
  alias FermixCore.Browser.Backend
  alias FermixCore.Browser.ChromeLauncher
  alias FermixCore.Browser.ComputerRoute
  alias FermixCore.Browser.Config
  alias FermixCore.Browser.Error
  alias FermixCore.Browser.ProfileManager
  alias FermixCore.Browser.Routing
  alias FermixCore.Browser.Scope
  alias FermixCore.Browser.SignIn
  alias FermixCore.Browser.TurnMarker
  alias FermixCore.Computers.Computer
  alias FermixCore.Temporal.Access

  @actions ~w(doctor status start stop open navigate snapshot tabs focus close screenshot act pdf
              console dialog cookies storage upload download webmcp handover)
  @profile_actions @actions -- ["doctor", "status"]
  # The `act` kinds — page interactions, reachable only as `act`'s `kind`. Listed
  # here so an unknown action that IS one can say so (see `action/1`); the kinds
  # themselves are validated in `validate_act_args/2`.
  @act_kinds ~w(click fill type submit press hover get wait click_coords fill_form sign_in)
  # Requests that CHANGE something — the page, the browser, or a server on the
  # far side of it. `ProfileManager` re-sends a request whose server died, which
  # for these is a second click, a second upload, a second tool call; the list
  # lives here, beside `@actions`, because this is where the action vocabulary
  # is. `cookies`, `storage` and `webmcp` each read by default and write in one
  # form, so they are decided from their arguments in `mutating?/2`.
  @mutating_actions ~w(open navigate act close upload download dialog focus handover)
  @mutating_act_kinds @act_kinds -- ["get", "wait"]
  # What a profile answers: the tool's profile actions and a sign-in's two
  # halves (`SignIn`), the requests `serve/6` takes for a server's turn.
  @served_actions @profile_actions ++ ~w(login_for sign_in)
  # The `act` kinds that fill a form and can send it in the same call
  # (`submit: true`, composed in `run/5`).
  @submitting_kinds ~w(fill_form sign_in)

  @spec actions() :: [String.t()]
  def actions, do: @actions

  @doc """
  Whether running `action` with `args` changes something a re-send would repeat.

  Stamped onto every dispatched request so `ProfileManager` can tell a retry it
  may take (the profile was reaped before the request was delivered) from one it
  may not (the server died with a mutation in flight). A page's own annotations
  never reach this decision — the page is the untrusted party.
  """
  @spec mutating?(String.t(), map()) :: boolean()
  def mutating?(action, args) when is_binary(action) and is_map(args) do
    case action do
      "act" -> Map.get(args, "kind") in @mutating_act_kinds
      "cookies" -> Map.get(args, "kind") == "clear"
      "storage" -> not is_nil(Map.get(args, "value"))
      "webmcp" -> Map.get(args, "op") == "call"
      _other -> action in @mutating_actions
    end
  end

  @doc """
  Tear down the browser a finished conversation kept for itself, so a one-shot
  turn does not leave a Chrome window alive until the idle TTL.

  A conversation keeps a browser of its own only for its guest-trust calls
  (`Scope.guest_key/1`). The owner's profile is one per device, in use by every
  owner conversation and scheduled job at once, so no conversation's end stops
  it; the idle sweep does. The gateway calls this at turn end for one-shot
  (loopback) channels; remote interactive channels keep their browser warm for
  the next message. A no-op when the conversation never started a browser.
  """
  @spec reap_conversation(FermixCore.Agents.ConversationKey.t(), keyword()) :: :ok
  def reap_conversation(conversation_key, opts \\ []) when is_list(opts) do
    conversation_key
    |> Scope.guest_key()
    |> ProfileManager.stop_owner(opts)
  end

  @doc """
  Run one `browser` tool call, and say which backend served it: the one the
  profile was started on, the pane for a call its turn's lost pane refuses, or
  `nil` when the call never reached a profile (a refusal before dispatch,
  `doctor`, `status`).

  A call `Computers.Choice` sent to one of the home's computers (`:computer`
  in the context, M97 §6.4) keeps this module's own half here (its
  arguments, a granted tab and a hand-over only on the owner's attended turn,
  the owner's approval of a sign-in in the chat, a fill that then submits)
  and sends each request a profile would answer to that computer
  (`ComputerRoute`), whose browser serves it (`serve/6` there). It says what
  served it as `{:computer, backend, metadata}`: that computer's browser and
  what its one exec event carries of the computer (`ComputerRoute.served/2`).
  """
  @spec execute(map(), map()) ::
          {{:ok, String.t()} | {:error, Error.t()},
           Backend.label() | {:computer, String.t() | nil, map()} | nil}
  def execute(args, %{computer: %Computer{} = computer} = context) when is_map(args) do
    with {:ok, action} <- action(args),
         {:ok, owner_key} <- Scope.owner_key(context),
         {:ok, affinity} <- Scope.tab_affinity(context),
         :ok <- allowed_turn(named_mode(Map.get(args, "profile")), context),
         :ok <- allowed_handover(action, context),
         :ok <- validate_args(action, args) do
      context = Map.put(context, :tab_affinity, affinity)
      keys = %{owner: owner_key, pane: Scope.pane_key(owner_key, affinity)}
      call = make_ref()
      route = ComputerRoute.route(computer, Map.get(args, "profile"), keys, context, call)
      outcome = run(action, args, context, :computer, route)
      {encoded(outcome), ComputerRoute.served(computer, call)}
    else
      {:error, %Error{} = error} ->
        {{:error, error}, {:computer, nil, %{computer: computer.device_id}}}
    end
  end

  def execute(args, context) when is_map(args) and is_map(context) do
    with {:ok, action} <- action(args),
         {:ok, config} <- Config.current(),
         {:ok, owner_key} <- Scope.owner_key(context),
         {:ok, affinity} <- Scope.tab_affinity(context),
         {:ok, profile, profile_name} <- Config.profile(config, Map.get(args, "profile")),
         :ok <- allowed_turn(profile, context),
         :ok <- allowed_handover(action, context),
         :ok <- validate_args(action, args) do
      # The profile is shared; the tab a call without `target` acts on is its
      # conversation's own (`Scope.tab_affinity/1`, read by the backend), and
      # so is its pane profile (`Scope.pane_key/2`, read by `Routing`).
      context = Map.put(context, :tab_affinity, affinity)
      keys = %{owner: owner_key, pane: Scope.pane_key(owner_key, affinity)}
      dispatch(action, args, context, keys, profile_name, profile, config)
    else
      {:error, %Error{} = error} -> {{:error, error}, nil}
    end
  end

  # A granted tab is the person's own browser, signed in as them, so it is used
  # only on a turn they are present for. `Temporal.Access` already answers
  # "attended, top-level, the owner's" for every other surface with that rule;
  # the sentence is this feature's because the next move is. The tab is their
  # screen too, so it asks the screen's one test next (`owner_at_screen/1`,
  # which computer use asks). Its surface is an attended one by then, so a turn
  # that fails it is a voice task whose call ended and handed it over to the
  # chat, with nobody at the screen (M119 decision 8), and it gets the screen's
  # own sentence. A turn from a shared Buzz channel is attended by every other
  # measure, but other people can post there, so it is not proof the owner is
  # present (owner decision, MOB-1): the same tests in the same order as
  # `ComputerUse.SessionManager`'s precheck.
  defp allowed_turn(%{mode: :attached_tab}, context) do
    cond do
      not Access.attended_operator_turn?(context) ->
        {:error,
         Error.new(
           "attached_tab_not_allowed",
           "Your own browser tab is used only on a turn you are present for. Guest, " <>
             "scheduled, background, delegated and coding-continuation runs use the managed " <>
             "browser profile instead."
         )}

      match?({:error, :handed_over}, Access.owner_at_screen(context)) ->
        {:error, Error.new("attached_tab_not_allowed", Access.handed_over_refusal())}

      Identity.multi_principal?(Map.get(context, :session_env)) ->
        {:error,
         Error.new(
           "attached_tab_not_allowed",
           "Your own browser tab isn't available from a Buzz channel, where other people " <>
             "can send messages. Ask from the Fermix app, your own chat, or by voice; the " <>
             "managed browser profile works here."
         )}

      true ->
        :ok
    end
  end

  defp allowed_turn(_profile, _context), do: :ok

  # A computer's profiles are that computer's, so here the granted tab is
  # known by its built-in name; the computer checks its own profile's mode
  # too (`Computers.Capabilities.Browser`).
  defp named_mode("selected_tab"), do: %{mode: :attached_tab}
  defp named_mode(_name), do: %{mode: :computer}

  # A tab is kept open for the person only when they are there to finish in it:
  # on any other turn nobody would, and the tab would wait out the profile's
  # idle period for nothing.
  defp allowed_handover("handover", context) do
    if Access.attended_operator_turn?(context),
      do: :ok,
      else:
        {:error,
         Error.new(
           "handover_not_allowed",
           "A tab is handed to the person only on a turn they are present for. Guest, " <>
             "scheduled, background, delegated and coding-continuation runs end their tabs " <>
             "with the turn: say in your reply what the person needs to do."
         )}
  end

  defp allowed_handover(_action, _context), do: :ok

  defp dispatch("doctor", _args, _context, _keys, _profile_name, _profile, config) do
    {{:ok, encode(doctor(config))}, nil}
  end

  defp dispatch("status", _args, _context, keys, profile_name, _profile, _config) do
    {{:ok, encode(status(keys, profile_name, %{}))}, nil}
  end

  # A turn whose pane task lost the Fermix app's browser answers every later
  # browser call with that same sentence (`TurnMarker`), before anything is
  # routed: the task is never redone in Chrome, and the next turn decides fresh.
  # Only a pane task marks, and a pane task runs under its conversation's own
  # pane key.
  defp dispatch(action, args, context, keys, profile_name, profile, config)
       when action in @profile_actions do
    case TurnMarker.lookup(keys.pane, self()) do
      %Error{} = lost -> {{:error, lost}, :fermix_app}
      nil -> dispatch_profile(action, args, context, keys, profile_name, profile, config)
    end
  end

  defp dispatch_profile(action, args, context, keys, profile_name, profile, config) do
    {profile, backend, key} = Routing.for_request(keys, profile_name, profile, config, context)
    route = &routed(keys.pane, key, profile_name, profile, config, &1)
    {encoded(run(action, args, context, profile.mode, route)), backend}
  end

  # A fill that submits is the fill and then `act kind=submit` on a ref of the
  # same form, on the tab the fill reports, over the same route as any other
  # request: every backend already answers both. A fill that fails submits
  # nothing.
  defp run("act", %{"submit" => true} = args, context, mode, route) do
    with {:ok, receipt} <- fill(Map.delete(args, "submit"), context, mode, route) do
      submit = request("act", submit_args(args, receipt), context)
      submitted(route.(submit), receipt)
    end
  end

  # A sign-in is two requests with the owner's answer between them
  # (`SignIn`); every other call is one request.
  defp run("act", %{"kind" => "sign_in"} = args, context, mode, route),
    do: SignIn.run(args, context, mode, route)

  defp run(action, args, context, _mode, route), do: route.(request(action, args, context))

  defp request(action, args, context),
    do: %{action: action, args: args, context: context, mutating: mutating?(action, args)}

  # The fill a submit follows is not looked at: the submit's look is the one the
  # model reads, and a look between them would replace the refs the submit is
  # sent with. `fill_form` never looks; the pane's sign-in is told not to.
  defp fill(%{"kind" => "sign_in"} = args, context, mode, route),
    do: SignIn.run(args, context, mode, route, false)

  defp fill(args, context, _mode, route), do: route.(request("act", args, context))

  # The submit goes to the tab the fill reports, with a ref of the form it
  # filled.
  defp submit_args(args, receipt) do
    %{
      "action" => "act",
      "kind" => "submit",
      "ref" => form_ref(args),
      "target" => receipt["target"]
    }
  end

  # `fill_form`'s first field, a sign-in's password field, else its username
  # field.
  defp form_ref(%{"kind" => "fill_form", "fields" => [%{"ref" => ref} | _rest]}), do: ref
  defp form_ref(%{"kind" => "sign_in"} = args), do: args["password_ref"] || args["username_ref"]

  # The call answers in the vocabulary every act answers in, the submit's
  # result at the top (`page`, `snapshot`, `url`, `ready_state`), and the
  # fill's receipt beside it as `fill`. The receipt's tab list is left out: the
  # submit's, taken after both, is the one that is current.
  defp submitted({:ok, result}, receipt), do: {:ok, Map.put(result, "fill", filled(receipt))}

  # The fields hold what was typed, so the failure keeps the submit's own code
  # and recovery and says so, with the fill's receipt, rather than leaving the
  # model to fill the form again blindly. A field in no form sent nothing and
  # left the page as the fill did, so its sentence is the whole way on: no
  # snapshot first.
  defp submitted({:error, %Error{code: "no_form"} = error}, receipt) do
    filled_error(error, "The form was filled (`fill` below is the fill's receipt), but ", receipt)
  end

  defp submitted({:error, %Error{} = error}, receipt) do
    lead =
      "The form was filled (`fill` below is the fill's receipt), and then submitting it failed. " <>
        "Take a snapshot to see the form as it stands before acting on it again. The " <>
        "submit's error: "

    filled_error(error, lead, receipt)
  end

  defp filled_error(error, lead, receipt) do
    {:error,
     %{
       error
       | message: lead <> error.message,
         details: Map.put(error.details, "fill", filled(receipt))
     }}
  end

  defp filled(receipt), do: Map.delete(receipt, "tabs")

  # The turn's lost pane answers here too, since a sign-in's second request
  # comes after the owner's answer, and the pane may have gone meanwhile. A
  # pane task marks under its conversation's pane key; the request goes to the
  # profile `Routing` pinned it to.
  defp routed(pane, key, profile_name, profile, config, request) do
    case TurnMarker.lookup(pane, self()) do
      %Error{} = lost -> {:error, lost}
      nil -> ProfileManager.dispatch(key, profile_name, profile, config, request)
    end
  end

  @doc """
  Serve one request of a server's turn on this engine's own browser (M97
  §6.4): the request a profile answers (`:action`, `:args`, `:context`,
  `:mutating`), as the server's `ComputerRoute` sent it, for the
  conversation whose keys are `keys` and the profile `profile_name` of this
  engine's configuration. The same steps a call here takes once it is
  checked: a turn whose pane was lost answers that loss, `Routing` pins the
  conversation's live profile or decides afresh, and `ProfileManager` runs it
  on that profile's backend. `doctor` and `status` read as they do here.

  It runs in the process that stands for the server's turn
  (`Browser.HeldTurn`), which a pane task binds to and a lost pane marks.
  `seams` may carry `:routing` (`Routing.for_request/6`'s options),
  `:manager` (`ProfileManager.dispatch/6`'s) and `:turn_marker`.
  """
  @spec serve(map(), Routing.keys(), String.t(), Config.profile(), Config.t(), map()) ::
          {{:ok, map()} | {:error, Error.t()}, Backend.label() | nil}
  def serve(request, keys, profile_name, profile, config, seams \\ %{})

  def serve(%{action: "doctor"}, _keys, _profile_name, _profile, %Config{} = config, seams)
      when is_map(seams),
      do: {{:ok, doctor(config)}, nil}

  def serve(%{action: "status"}, keys, profile_name, _profile, %Config{}, seams)
      when is_map(seams),
      do: {{:ok, status(keys, profile_name, seams)}, nil}

  def serve(%{action: action} = request, keys, profile_name, profile, %Config{} = config, seams)
      when action in @served_actions and is_map_key(request, :mutating) and is_map(seams) do
    marker = Map.get(seams, :turn_marker, TurnMarker)

    case TurnMarker.lookup(marker, keys.pane, self()) do
      %Error{} = lost ->
        {{:error, lost}, :fermix_app}

      nil ->
        routing = Map.get(seams, :routing, [])
        context = request.context

        {profile, backend, key} =
          Routing.for_request(keys, profile_name, profile, config, context, routing)

        manager = Map.get(seams, :manager, [])
        {ProfileManager.dispatch(key, profile_name, profile, config, request, manager), backend}
    end
  end

  # The profile this conversation is pinned to (its own pane, else the scope's
  # shared one), read without deciding anything.
  defp status(keys, profile_name, seams) do
    key =
      case Routing.live(keys, profile_name, Map.get(seams, :routing, [])) do
        {live_key, _backend} -> live_key
        nil -> keys.owner
      end

    ProfileManager.status(key, profile_name, Map.get(seams, :manager, []))
  end

  defp doctor(config), do: %{"ok" => true, "chrome" => chrome_diagnostics(config)}

  defp encoded({:ok, result}), do: {:ok, encode(result)}
  defp encoded({:error, %Error{}} = failed), do: failed

  defp action(%{"action" => action}) when action in @actions, do: {:ok, action}

  # Name the call that works, not just the mistake. `wait`/`click`/`fill` are `act`
  # KINDS, and reaching for one as an action is the single most common miss
  # (observed live three times: `action: "wait"` after a click, each time a dead
  # end because the error stopped at "invalid"). Same family as dialog_blocked /
  # stale_ref / no_rendered_box.
  defp action(%{"action" => action}) when action in @act_kinds do
    {:error,
     Error.new(
       "invalid_action",
       "`#{action}` is an `act` kind, not an action. Call it as " <>
         ~s(`"action": "act", "kind": "#{action}"`) <>
         " with that kind's arguments."
     )}
  end

  defp action(%{"action" => action}) when is_binary(action) do
    {:error,
     Error.new(
       "invalid_action",
       "Invalid action: #{action}. Valid actions: #{Enum.join(@actions, ", ")}. " <>
         "Page interactions (click, fill, fill_form, type, submit, press, hover, wait, get, " <>
         "click_coords, sign_in) go through `act` as its `kind`."
     )}
  end

  defp action(_args),
    do: {:error, Error.new("missing_action", "Missing required parameter: action")}

  defp validate_args(action, args) when action in ["open", "navigate"] do
    with :ok <- require_string(args, "url", action) do
      require_boolean(args, "observe", action)
    end
  end

  defp validate_args("act", %{"kind" => kind} = args) when is_binary(kind) do
    with :ok <- validate_act_args(kind, args) do
      validate_submit(kind, Map.get(args, "submit"))
    end
  end

  defp validate_args("act", _args), do: {:error, Error.new("missing_arg", "act requires kind")}

  defp validate_args("upload", args) do
    with :ok <- require_string(args, "ref", "upload") do
      require_string(args, "path", "upload")
    end
  end

  defp validate_args("webmcp", args), do: validate_webmcp_args(args)

  defp validate_args("download", args), do: validate_download_args(args)

  defp validate_args(_action, _args), do: :ok

  # `download` collects a file something else started; it reads `timeout_ms`
  # and nothing else. These three read as "click this", "fetch this" and "save
  # it here", and a call carrying one would wait out its whole budget for a
  # download nobody began, so it is refused here with the move that starts one.
  @download_starters ~w(ref url path)

  defp validate_download_args(args) do
    case Enum.filter(@download_starters, &(not is_nil(Map.get(args, &1)))) do
      [] -> :ok
      given -> {:error, Error.new("invalid_arg", download_shape(given))}
    end
  end

  defp download_shape(given) do
    names = Enum.map_join(given, ", ", &"`#{&1}`")

    "download takes no #{names}: it clicks nothing, fetches nothing and names no file. " <>
      "Start the download with an `act` click on its link or button (or a `navigate` to " <>
      "the file), then call `download` to collect it; the result's `path` is where it " <>
      "was saved."
  end

  # The two ops and what each one reads, in the shape `@wait_modes` uses below:
  # an argument-starved call is told which op it meant and what that op needs,
  # rather than stopping at "invalid".
  @webmcp_ops %{
    "list" => "no extra argument",
    "call" => "`name` (the tool to run) and optionally `input` (a JSON object of its arguments)"
  }

  defp validate_webmcp_args(%{"op" => "list"}), do: :ok

  defp validate_webmcp_args(%{"op" => "call"} = args) do
    with :ok <- require_string(args, "name", "webmcp op=call"),
         :ok <- validate_webmcp_name(Map.fetch!(args, "name")) do
      validate_webmcp_input(Map.get(args, "input"))
    end
  end

  defp validate_webmcp_args(_args) do
    {:error,
     Error.new(
       "missing_arg",
       "webmcp requires `op` — one of " <>
         Enum.map_join(@webmcp_ops, "; ", fn {op, arg} -> "#{op} with #{arg}" end) <> "."
     )}
  end

  defp validate_webmcp_name(name) do
    max = Config.webmcp_limits().name_chars

    if String.length(name) <= max,
      do: :ok,
      else: {:error, Error.new("invalid_arg", "webmcp `name` is at most #{max} characters")}
  end

  # `input` is the one model-supplied value that reaches the page. It is bounded
  # here, before any browser work, so an oversize argument costs nothing.
  defp validate_webmcp_input(nil), do: :ok

  defp validate_webmcp_input(input) when is_map(input) do
    max = Config.webmcp_limits().input_bytes

    if byte_size(Jason.encode!(input)) <= max do
      :ok
    else
      {:error,
       Error.new(
         "invalid_arg",
         "webmcp `input` must encode to at most #{max} bytes; send the tool a smaller argument"
       )}
    end
  end

  defp validate_webmcp_input(_input) do
    {:error,
     Error.new("invalid_arg", "webmcp `input` must be an object of the tool's named arguments")}
  end

  # Wait modes and the argument each one reads. There is deliberately NO
  # plain-pause mode: "load" matches instantly on an already-complete page, so
  # offering it as a pause would teach a no-op.
  @wait_modes %{
    "text" => "`text` (the substring to wait for in the page text)",
    "url" => "`text` (the substring to wait for in the url)",
    "element" => "`ref` or `selector` (the element to wait for)",
    "load" => "no extra argument"
  }

  defp validate_act_args(kind, args) when kind in ["click", "hover", "submit"] do
    require_string(args, "ref", kind)
  end

  defp validate_act_args(kind, args) when kind in ["fill", "type"] do
    with :ok <- require_string(args, "ref", kind) do
      require_string(args, "text", kind)
    end
  end

  # One snapshot, several fields, one call. The shape is checked here so a
  # malformed list costs nothing; the refs themselves are checked against the
  # tab's live ref map in the server, before the first keystroke.
  defp validate_act_args("fill_form", %{"fields" => fields}) when is_list(fields) do
    validate_form_fields(fields)
  end

  defp validate_act_args("fill_form", _args),
    do: {:error, Error.new("missing_arg", fill_form_shape())}

  defp validate_act_args("click_coords", args) do
    if is_number(args["x"]) and is_number(args["y"]),
      do: :ok,
      else: {:error, Error.new("missing_arg", "click_coords requires x and y")}
  end

  defp validate_act_args("press", args), do: require_string(args, "key", "press")

  # Validated HERE so a starved wait gets a teaching error instead of dying deep
  # in the runtime as the misleading "Unsupported wait_until value" (the exact
  # path three live sessions hit right after being funneled to `act wait`).
  defp validate_act_args("wait", %{"wait_until" => mode} = args)
       when is_map_key(@wait_modes, mode) do
    case mode do
      "text" -> require_string(args, "text", "wait_until=text")
      "url" -> require_string(args, "text", "wait_until=url")
      "element" -> require_element_target(args)
      "load" -> :ok
    end
  end

  defp validate_act_args("wait", _args) do
    {:error,
     Error.new(
       "missing_arg",
       "wait requires `wait_until` — one of " <>
         Enum.map_join(@wait_modes, "; ", fn {mode, arg} -> "#{mode} with #{arg}" end) <>
         ". There is no plain-pause mode: to pause, wait FOR the thing you expect to change."
     )}
  end

  # `rect` reads the geometry of a selector match; without the selector there is
  # nothing to measure.
  defp validate_act_args("get", %{"field" => "rect"} = args),
    do: require_string(args, "selector", "get field=rect")

  defp validate_act_args("get", _args), do: :ok

  # The site and the refs are checked here, before anything is asked of a
  # browser or the owner (`SignIn.validate/1`).
  defp validate_act_args("sign_in", args), do: SignIn.validate(args)

  defp validate_act_args(kind, _args),
    do: {:error, Error.new("invalid_action", "Invalid act kind: #{kind}")}

  # `submit` sends the form a fill has just filled, so only the two kinds that
  # fill a form take it, and only as a boolean: anything else is refused here,
  # before anything is typed, with the call that does what it was reaching for.
  defp validate_submit(_kind, nil), do: :ok

  defp validate_submit(kind, submit) when kind in @submitting_kinds and is_boolean(submit),
    do: :ok

  defp validate_submit(kind, _submit) when kind in @submitting_kinds do
    {:error,
     Error.new(
       "invalid_arg",
       "#{kind} `submit` must be true or false. Pass true to send the form once it is " <>
         "filled, in the same call; leave it out to fill only."
     )}
  end

  defp validate_submit(kind, _submit) do
    {:error,
     Error.new(
       "invalid_arg",
       "#{kind} takes no `submit`: only `fill_form` and `sign_in` fill a form and can send " <>
         "it in the same call. To send a form, call `act` `kind=submit` with a ref from it."
     )}
  end

  defp validate_form_fields([]), do: {:error, Error.new("missing_arg", fill_form_shape())}

  defp validate_form_fields(fields) do
    max = Config.act_limits().form_fields

    if length(fields) > max do
      {:error,
       Error.new(
         "invalid_arg",
         "fill_form takes at most #{max} fields, and this call sent #{length(fields)}. " <>
           "Fill the rest in a second call."
       )}
    else
      fields |> Enum.with_index(1) |> Enum.reduce_while(:ok, &validate_form_field/2)
    end
  end

  defp validate_form_field({%{"ref" => ref, "text" => text}, _position}, :ok)
       when is_binary(ref) and ref != "" and is_binary(text),
       do: {:cont, :ok}

  defp validate_form_field({_field, position}, :ok) do
    {:halt,
     {:error,
      Error.new(
        "invalid_arg",
        "fill_form field #{position} must be an object with `ref` (an element ref from the " <>
          "latest snapshot) and `text` (the string to put in it, possibly empty)."
      )}}
  end

  defp fill_form_shape do
    "fill_form requires `fields`: a non-empty list of objects with `ref` and `text`, at most " <>
      "#{Config.act_limits().form_fields} of them. They are the fields of ONE form, taken from " <>
      "ONE snapshot, filled in order."
  end

  defp require_element_target(args) do
    if is_binary(args["ref"]) or is_binary(args["selector"]),
      do: :ok,
      else: {:error, Error.new("missing_arg", "wait_until=element requires `ref` or `selector`")}
  end

  # `observe` is the one per-call opt-out, and it is read by `open` and
  # `navigate` alone. Refused HERE, before anything is dispatched, so a value
  # that is not a boolean never turns into a navigation whose page is silently
  # handed back after all.
  defp require_boolean(args, key, action) do
    case Map.get(args, key, true) do
      value when is_boolean(value) ->
        :ok

      _other ->
        {:error,
         Error.new(
           "invalid_arg",
           "#{action} `#{key}` must be true or false. Leave it out to get the page back with " <>
             "the tab; pass false for a page you are only going to screenshot, print or drive " <>
             "through its own webmcp tools."
         )}
    end
  end

  defp require_string(args, key, action) do
    case Map.get(args, key) do
      value when is_binary(value) and value != "" -> :ok
      _other -> {:error, Error.new("missing_arg", "#{action} requires #{key}")}
    end
  end

  defp chrome_diagnostics(config) do
    case ChromeLauncher.resolve(config, nil) do
      {:ok, %{path: path}} -> %{"ok" => true, "path" => path}
      {:error, %Error{} = error} -> %{"ok" => false, "error" => Error.to_map(error)}
    end
  end

  defp encode(result), do: Jason.encode!(result)
end
