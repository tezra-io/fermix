defmodule FermixCoding.Acp do
  @moduledoc """
  One connection of a program that speaks the Agent Client Protocol, version 1, over its
  input and its output. It names no harness: a launch says which program runs, how a
  session it has is opened again (`reopen`, `resume` or `load`), which folders the session works
  in beside its own (`extra_folders`, all of them, and nil or empty for none), what a call that
  the owner denies does to its turn (`denied`, `goes_on` or `ends_turn`) and what was chosen for
  the turn (`model`, `effort` and the mode of its `permissions`, each nil for nothing). The driver
  goes by that and by nothing in its place.

  A connection is a turn's or a reader's. A turn's opens one session, runs one message in
  it and is done: a session is opened fresh for each, so what another program wrote in it
  meanwhile is read before the next message. A reader's lists sessions or reads one, and
  prompts nothing (`FermixCoding.Acp.Reads`), in a launch of the mode `account`.

  Nothing here waits. The engine bounds the opening of a turn and its stop, a read has a
  bound of its own, and the program's exit ends any of them (`FermixCoding.Session`). A
  turn has no bound, as no harness's has one.
  """
  @behaviour FermixCoding.Driver
  alias FermixCoding.Acp.Choices
  alias FermixCoding.Acp.Items
  alias FermixCoding.Acp.Reads
  alias FermixCoding.Acp.Records
  alias FermixCoding.Acp.Requests
  alias FermixCoding.Acp.Rpc
  alias FermixCoding.Acp.Shown
  alias FermixCoding.Driver
  alias FermixCoding.Wire

  @version 1
  # Fermix serves no files and no terminal to the program, which has both on its computer.
  @client %{
    "protocolVersion" => @version,
    "clientCapabilities" => %{
      "fs" => %{"readTextFile" => false, "writeTextFile" => false},
      "terminal" => false,
      "elicitation" => %{"form" => %{}}
    },
    "clientInfo" => %{"name" => "fermix", "title" => "Fermix", "version" => "1"}
  }
  @reopens ~w(resume load)
  @denied ~w(goes_on ends_turn)
  # The protocol's word for the folders a session works in beside its own, in what a program says
  # it can do and in each request that opens a session.
  @folders "additionalDirectories"
  @abilities [@folders | ~w(close fork list resume)]
  @reads ~w(list replay)
  @requests Requests.methods()

  # Which commands and skills there are, as the program says it unasked.
  @lists "available_commands_update"
  # What changes nothing an app shows. A session's title comes with the list of sessions, and the
  # commands are a turn's to pass on, not a reader's.
  @passed [@lists | ~w(session_info_update current_mode_update config_option_update)]
  @calls ~w(tool_call tool_call_update)
  # The words it says that nobody here knows are named at the end, the first few of them.
  @unread 8
  @unread_length 64

  @outcomes %{"end_turn" => "completed", "cancelled" => "interrupted"}
  # The turn ended short of its answer, for the reason the program names.
  @short ~w(max_tokens max_turn_requests refusal)

  @impl true
  def new(%{"cwd" => dir} = spec) when is_binary(dir) do
    connection = %{
      stage: :cold,
      reads?: spec["mode"] == "account",
      cwd: dir,
      home: home(spec),
      reopen: spec["reopen"],
      folders: spec["extra_folders"],
      denied: spec["denied"],
      wants: nil,
      next: 1,
      asked: %{},
      can: [],
      session: nil,
      # The files its message names, by each path one of them has. The owner handed them over
      # with it.
      files: [],
      model: nil,
      # What the launch says was chosen, and what the session is told to be bound with once
      # the program has taken it.
      chosen: Choices.chosen(spec),
      bound: nil,
      records: Records.new(),
      # What its context holds by the program's own count, and how that stood as a message of the
      # agent began: the newest, with its place, and the newest that has words, nil with none.
      used: 0,
      message_began: nil,
      words_began: nil,
      # Whether the program was asked to shorten the session, which no other turn is.
      compact: false,
      unread: [],
      pending: %{},
      # Which read of the connection this is, and how many records it has said.
      read: 0,
      count: 0
    }

    Map.merge(connection, Shown.new())
  end

  # The owner's home, from the program's environment, which a card writes as `~`.
  defp home(%{"env" => %{"HOME" => "/" <> _ = home}}), do: home
  defp home(_spec), do: nil

  @impl true
  def reads?, do: true

  # The protocol takes a picture's bytes, and has no word for how many.
  @impl true
  def inline_picture_bytes, do: :infinity

  @impl true
  def items(record, audience, place), do: Items.items(record, audience, place)

  @impl true
  def step(record, dir), do: Items.step(record, dir)

  @impl true
  def exited(s) do
    {s, last} = Shown.settled(s)
    {:ok, s, last}
  end

  # A line too long to read stands for something the turn or the session shows. The answer
  # to a list is one line, which is the list. Before that, nothing that comes is shown, and
  # an answer that was lost so is one that never came.
  @impl true
  def oversized(%{stage: stage} = s) when stage in [:running, :stopping],
    do: {:ok, s, [Driver.gap()]}

  def oversized(%{stage: :reading, wants: {:list, _cursor}} = s),
    do: Rpc.ended(s, :invalid_event, "a list too long to read")

  def oversized(%{stage: :reading} = s), do: noted(s, Records.gap(s.records))
  def oversized(s), do: {:ok, s, []}

  @impl true
  def control(%{reads?: true, stage: stage} = s, %{"type" => type} = control)
      when type in @reads and stage in [:cold, :ready] do
    with {:ok, s, late} <- Reads.begin(s, control) do
      {:ok, s, asked} = if stage == :cold, do: greet(s), else: Reads.ask(s)
      {:ok, s, asked ++ [late]}
    end
  end

  def control(%{reads?: true} = s, %{"type" => "late", "read" => n}), do: Reads.late(s, n)

  def control(%{reads?: false, stage: :cold, denied: denied} = s, %{"type" => "open"} = open)
      when denied in @denied do
    case opening(open["native_id"], open["fork_of"], s.reopen) do
      {:ok, opening} -> greet(%{s | wants: opening})
      :error -> {:error, :invalid_control}
    end
  end

  def control(%{stage: :bound} = s, %{"type" => "send", "text" => text} = message)
      when is_binary(text) do
    with {:ok, pictures} <- each(Map.get(message, "images", []), &picture/1),
         {:ok, files} <- each(Map.get(message, "files", []), &path/1) do
      prompt = [%{"type" => "text", "text" => text} | pictures]
      params = %{"sessionId" => s.session, "prompt" => prompt}
      Rpc.ask(%{s | stage: :running, files: files}, :prompt, "session/prompt", params)
    end
  end

  # The program shortens its session at a command of its own, which is a message that says it
  # alone and takes no words. Whether it did is known as the turn ends (`shortened?/2`).
  def control(%{stage: :bound} = s, %{"type" => "compact"} = asked)
      when not is_map_key(asked, "text") do
    prompt = [%{"type" => "text", "text" => Items.compact()}]
    params = %{"sessionId" => s.session, "prompt" => prompt}
    Rpc.ask(%{s | stage: :running, compact: true}, :prompt, "session/prompt", params)
  end

  # A turn that is asked to stop still ends with its answer, and whoever asked cancels
  # every request it has open, as the protocol has it.
  def control(%{stage: :running} = s, %{"type" => "interrupt"}) do
    {s, cancelled} = Requests.cancel(%{s | stage: :stopping})
    {:ok, s, [Rpc.notify("session/cancel", %{"sessionId" => s.session}) | cancelled]}
  end

  def control(%{stage: :stopping} = s, %{"type" => "interrupt"}), do: {:ok, s, []}
  def control(s, %{"type" => "interrupt"}), do: Driver.rejected(s, "interrupt")

  # The protocol has no message into a turn that runs.
  def control(s, %{"type" => "steer", "ref" => ref}) when is_binary(ref),
    do: Driver.rejected(s, "steer", ref)

  def control(s, %{"type" => "answer"} = answer), do: Requests.answer(s, answer)
  def control(_s, _control), do: {:error, :invalid_control}

  defp each(given, take) when is_list(given) do
    taken = Enum.map(given, take)
    if :error in taken, do: {:error, :invalid_control}, else: {:ok, taken}
  end

  defp each(_given, _take), do: {:error, :invalid_control}

  # Its bytes are read already (`FermixCoding.Stream`).
  defp picture(%{"media_type" => type, "data" => data}) when is_binary(type) and is_binary(data),
    do: %{"type" => "image", "mimeType" => type, "data" => data}

  defp picture(_other), do: :error

  defp path("/" <> _ = path), do: path
  defp path(_other), do: :error

  # How a turn's session is opened: a new one, a copy of one, or one the program has, in
  # the way the launch says.
  defp opening(nil, nil, _reopen), do: {:ok, %{ability: nil, method: "session/new", id: nil}}

  defp opening(nil, source, _reopen) when is_binary(source),
    do: {:ok, %{ability: "fork", method: "session/fork", id: source}}

  defp opening(id, nil, reopen) when is_binary(id) and reopen in @reopens,
    do: {:ok, %{ability: reopen, method: "session/" <> reopen, id: id}}

  defp opening(_id, _source, _reopen), do: :error

  defp greet(s), do: Rpc.ask(%{s | stage: :greeting}, :greeting, "initialize", @client)

  @impl true
  def native(%{stage: :done} = s, _message), do: {:ok, s, []}

  def native(s, %{"id" => id, "method" => method} = request)
      when (is_binary(id) or is_integer(id)) and is_binary(method),
      do: requested(s, id, method, request["params"])

  def native(s, %{"method" => "session/update", "params" => params}), do: told(s, params)

  def native(s, %{"method" => "$/cancel_request", "params" => %{"requestId" => id}}),
    do: Requests.withdrawn(s, id)

  def native(s, %{"method" => method}) when is_binary(method), do: unknown(s, method)

  # An answer that names no request is to one the program could not read.
  def native(s, %{"id" => nil, "error" => error}), do: Rpc.failed(s, error)

  def native(s, %{"id" => id} = answer) do
    case {Rpc.answered(s, id), answer} do
      {{nil, s}, _answer} -> Rpc.ended(s, :invalid_event, "an answer to nothing asked")
      {{{:choice, kind, _left}, s}, %{"error" => e}} -> Rpc.refused(s, Choices.refused(kind), e)
      {{_what, s}, %{"error" => error}} -> Rpc.failed(s, error)
      {{what, s}, %{"result" => %{} = result}} -> answered(s, what, result)
      {{_what, s}, _neither} -> Rpc.ended(s, :invalid_event, "an answer with no result")
    end
  end

  def native(s, _message),
    do: Rpc.ended(s, :invalid_event, "a message in no form of the protocol")

  defp answered(s, :greeting, %{"protocolVersion" => @version} = greeting) do
    case abilities(greeting["agentCapabilities"] || %{}) do
      {:ok, can} -> greeted(%{s | can: can})
      :error -> Rpc.ended(s, :invalid_event, "abilities in no form of the protocol")
    end
  end

  defp answered(s, :greeting, _greeting),
    do: Rpc.ended(s, :invalid_event, "the program speaks another version of the protocol")

  defp answered(s, :opening, result),
    do: opened(s, Rpc.session(result, asked_for(s.wants)), result)

  defp answered(s, {:choice, _kind, left}, %{"configOptions" => options}) when is_list(options),
    do: choose(s, left, options)

  defp answered(s, {:choice, _kind, _left}, _result),
    do: Rpc.ended(s, :invalid_event, "a choice answered with no options")

  defp answered(%{compact: true} = s, :prompt, %{"stopReason" => "end_turn"} = result) do
    if shortened?(s, result),
      do: finished(s, "end_turn"),
      else: Rpc.closed(s, Wire.failure(:not_compacted, Records.words(s.records)))
  end

  defp answered(s, :prompt, %{"stopReason" => reason}) when is_map_key(@outcomes, reason),
    do: finished(s, reason)

  defp answered(s, :prompt, %{"stopReason" => reason}) when reason in @short,
    do: Rpc.closed(s, Wire.failure(:native_error, reason))

  defp answered(s, :prompt, _result),
    do: Rpc.ended(s, :invalid_event, "a turn that ended for no reason of the protocol")

  defp answered(s, read, result), do: Reads.answered(s, read, result)

  defp finished(s, reason) do
    result = %{"type" => "result", "outcome" => @outcomes[reason]}
    result = if unmetered?(s, reason), do: Map.put(result, "unmetered", true), else: result
    Rpc.closed(s, Rpc.put_any(result, "unread", s.unread))
  end

  # Whether a turn that was asked to shorten the session did. The program says nothing of it, but
  # it has a model write the summary, and its answer says what a model wrote in the turn, as the
  # answer of every turn does that one stood behind. Its count of the context tells nothing
  # here: it sends one as it opens a session too, with no model behind it. One that says words or
  # makes a call did something else, such as say that the owner's plan is used up.
  defp shortened?(s, result),
    do: wrote?(result["usage"]) and is_nil(s.words_began) and not Records.called?(s.records)

  defp wrote?(%{"outputTokens" => tokens}), do: is_integer(tokens) and tokens > 0
  defp wrote?(_none), do: false

  # Whether the turn's last words used no model, by the program's own count alone: it counts its
  # context anew after each call of a model, and had none to count after these words. A program
  # that ends a turn so has said something itself, such as that the owner's plan is used up.
  defp unmetered?(s, reason), do: reason == "end_turn" and s.words_began == s.used

  # Loading a session was in the protocol first, and is reported in a place of its own.
  defp abilities(%{} = said) do
    case said["sessionCapabilities"] || %{} do
      %{} = sessions ->
        others = for ability <- @abilities, sessions[ability], do: ability
        {:ok, Enum.sort(if(said["loadSession"] == true, do: ["load" | others], else: others))}

      _other ->
        :error
    end
  end

  defp abilities(_said), do: :error

  defp greeted(%{reads?: true} = s), do: Reads.ask(s)

  # No answer says which folders a session was opened with, so a program that does not say it
  # takes such a list is asked for no session that has one.
  defp greeted(%{folders: folders, wants: %{ability: ability, method: method, id: id}} = s) do
    if folders in [nil, []] or @folders in s.can do
      params = Rpc.put_any(%{"cwd" => s.cwd, "mcpServers" => []}, "sessionId", id)
      params = Rpc.put_any(params, @folders, folders)
      Rpc.ask(%{s | stage: :opening}, :opening, method, params, ability)
    else
      Rpc.ended(s, :folders_unconfirmed, "the program does not report #{@folders}")
    end
  end

  # A copy has an ID of its own, which only the program knows.
  defp asked_for(%{method: "session/fork"}), do: nil
  defp asked_for(%{id: id}), do: id

  defp opened(%{wants: %{method: "session/fork", id: id}} = s, {:ok, id}, _result),
    do: Rpc.ended(s, :binding_mismatch, "a copy with the ID of its original")

  # What it offers is as it stands before anything is set, so that what the owner once chose
  # never reads as what the program runs by itself.
  defp opened(s, {:ok, id}, result) do
    options = result["configOptions"]
    names = Choices.model_names(options)
    bound = %{"type" => "bound", "native_id" => id, "can" => s.can, "model_names" => names}
    bound = Map.put(bound, "offer", Choices.offer(options))
    choose(%{s | session: id, bound: bound}, s.chosen, options)
  end

  defp opened(s, {:other, _id}, _result),
    do: Rpc.ended(s, :binding_mismatch, "opened another session than the one asked for")

  defp opened(s, :error, _result), do: Rpc.ended(s, :invalid_event, "an opening of no session")

  # The program keeps no choice with a session, so each turn sets what was chosen, one thing
  # at a time and each once, before its message goes in. What stands already is not set.
  defp choose(s, [{kind, value} | left], options) do
    case Choices.standing(options, kind) do
      {_id, ^value} ->
        choose(s, left, options)

      {id, _another} when is_binary(id) ->
        params = %{"sessionId" => s.session, "configId" => id, "value" => value}
        Rpc.ask(s, {:choice, kind, left}, "session/set_config_option", params)

      _none ->
        Rpc.ended(s, Choices.refused(kind), "no option of the kind #{kind} to set")
    end
  end

  # No message goes to a session in which something else holds than what was chosen.
  defp choose(s, [], options) do
    case Enum.find(s.chosen, fn {kind, value} -> Choices.value(options, kind) != value end) do
      nil ->
        model = Choices.value(options, "model")
        bound = Map.put(s.bound, "model", model)
        event = Rpc.put_any(bound, "effective", Choices.permissions(options))
        {:ok, %{s | stage: :bound, model: model, bound: nil}, [{:event, event}]}

      {kind, value} ->
        stands = Driver.named(Choices.value(options, kind))
        Rpc.ended(s, :incompatible, "#{kind} #{value} asked, #{stands} reported")
    end
  end

  # The owner is asked only in a turn that runs. What comes before one or after its stop is
  # cancelled at once.
  defp requested(%{stage: :running, session: session} = s, id, method, params)
       when method in @requests do
    case params do
      %{"sessionId" => ^session} -> asks_owner(s, id, method, params)
      _other -> Rpc.ended(s, :invalid_event, "#{method} of another session")
    end
  end

  defp requested(s, id, method, _params) when method in @requests,
    do: {:ok, s, [Requests.cancelled(id, method)]}

  defp requested(s, id, _method, _params),
    do: {:ok, s, [Rpc.refusal(id, :method_not_found, "Method not found")]}

  defp asks_owner(s, id, "elicitation/create", %{"mode" => "form"} = params),
    do: Requests.form(s, id, params)

  defp asks_owner(s, id, "elicitation/create", _params),
    do: {:ok, s, [Rpc.refusal(id, :invalid_params, "Only forms are supported")]}

  # What the request says of its call is the newest that is known of it.
  defp asks_owner(s, id, _permission, %{"toolCall" => %{} = said, "options" => options})
       when is_list(options) do
    with {:ok, records, %{} = call, changes} <- Records.call(s.records, said),
         {:ok, s, shown} = noted(s, {:ok, records, changes}),
         {:ok, s, card} <- Requests.permission(s, id, call, options) do
      {:ok, s, shown ++ card}
    else
      _unreadable -> Rpc.ended(s, :invalid_event, "an approval of no open call")
    end
  end

  defp asks_owner(s, _id, _permission, _params),
    do: Rpc.ended(s, :invalid_event, "an approval in no form of the protocol")

  # It lists them once it answered for the session, which can be before the message goes in. They
  # are of the folder and nothing of the turn, so they are told at any stage of it.
  defp told(
         %{reads?: false, session: session} = s,
         %{"sessionId" => session, "update" => %{"sessionUpdate" => @lists} = update}
       )
       when is_binary(session),
       do: listed(s, update["availableCommands"])

  # What the program says of another session, or as it opens this one, is nothing the turn
  # shows.
  defp told(%{stage: stage, session: session} = s, %{"sessionId" => session, "update" => update})
       when stage in [:running, :stopping, :reading] and is_map(update),
       do: updated(s, update["sessionUpdate"], update)

  defp told(s, %{"sessionId" => session, "update" => %{}}) when is_binary(session),
    do: {:ok, s, []}

  defp told(s, _params), do: Rpc.ended(s, :invalid_event, "an update in no form of the protocol")

  defp listed(s, entries) when is_list(entries),
    do: {:ok, s, [Driver.commands_changed(entries)]}

  defp listed(s, _unreadable), do: noted(s, :error)

  defp updated(s, kind, _update) when kind in @passed, do: {:ok, s, []}
  defp updated(s, "agent_thought_chunk", said), do: noted(s, Records.thought(s.records, said))

  # A number that is none is nothing an app shows, as all of this is.
  defp updated(s, "usage_update", %{"used" => used}) when is_integer(used),
    do: {:ok, %{s | used: used}, []}

  defp updated(s, "usage_update", _update), do: {:ok, s, []}

  defp updated(s, "agent_message_chunk", said) do
    heard = Records.message(s.records, "agent", said)
    noted(spoken(s, heard), heard)
  end

  defp updated(s, "user_message_chunk", said),
    do: noted(s, Records.message(s.records, "user", said))

  defp updated(s, "plan", said), do: noted(s, Records.plan(s.records, said))

  defp updated(s, kind, said) when kind in @calls do
    case Records.call(s.records, said) do
      {:ok, records, _call, changes} -> noted(s, {:ok, records, changes})
      :error -> noted(s, :error)
    end
  end

  defp updated(s, kind, _update) when is_binary(kind), do: unknown(s, kind)
  defp updated(s, _kind, _update), do: Rpc.ended(s, :invalid_event, "an update of no kind")

  # A message begins once: what comes of it later, also after a call, finds the count that stood
  # then. One with no words in it says nothing.
  defp spoken(s, {:ok, %{message: %{"at" => at} = message}, _changes}) do
    s = if match?({^at, _used}, s.message_began), do: s, else: %{s | message_began: {at, s.used}}
    if message["text"] == "", do: s, else: %{s | words_began: elem(s.message_began, 1)}
  end

  defp spoken(s, :error), do: s

  defp noted(s, :error), do: Rpc.ended(s, :invalid_event, "an update in no form of its kind")

  defp noted(%{reads?: true} = s, {:ok, records, changes}),
    do: Reads.heard(%{s | records: records}, changes)

  defp noted(s, {:ok, records, changes}), do: Shown.shown(%{s | records: records}, changes)

  # A program newer than this driver says more than it knows. The turn is none the worse
  # for it, and its end names what was not read, for the engine's log.
  defp unknown(s, name) do
    name = String.slice(name, 0, @unread_length)

    if name in s.unread or length(s.unread) == @unread,
      do: {:ok, s, []},
      else: {:ok, %{s | unread: s.unread ++ [name]}, []}
  end
end
