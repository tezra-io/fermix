defmodule FermixCoding.Claude.Approvals do
  @moduledoc "Claude Code permission requests and questions on the installed CLI's live control channel."
  alias FermixCoding.Claude.Items
  alias FermixCoding.Driver
  alias FermixCoding.McpRequest

  @stop {"cancel", "Deny and stop", :stop}
  @deny [{"deny", "Deny", :deny}, @stop]
  # What the agent is told of a no, by who said it: the owner, or the engine as nobody is there
  # to ask, which says so beside its answer (`by`).
  @declined "The owner declined."
  @nobody "Nobody is there to answer, so this was not allowed."
  @approve {"allow_once", "Approve plan", :allow}
  # The modes that a yes to a plan can go on in, beside the one Claude Code goes back to.
  @go_on [{"acceptEdits", "Approve, and accept edits"}, {"auto", "Approve, in auto mode"}]
  @command_keys ~w(command description run_in_background timeout dangerouslyDisableSandbox)
  @spec receive_request(map(), map()) :: Driver.reply()
  def receive_request(s, %{
        "request_id" => id,
        "request" =>
          %{
            "subtype" => "can_use_tool",
            "tool_name" => tool,
            "tool_use_id" => use_id,
            "input" => input
          } = call
      })
      when is_binary(id) and is_binary(tool) and
             is_binary(use_id) and is_map(input) and map_size(s.pending) < 8 do
    with false <- Enum.any?(s.pending, fn {_, h} -> h.id == id or h.use_id == use_id end),
         place = %{dir: s.dir, home: s.home, after_plan: s.after_plan},
         {:ok, kind, info, fields} <- describe(tool, input, call, place) do
      handle = %{id: id, use_id: use_id, input: input, tool: tool}
      info = Map.put(info, :item_id, gated(s, use_id))
      {card, pending} = Driver.question(kind, info, handle, fields)
      {:ok, put_in(s.pending[pending.ref], pending), [{:event, card}]}
    else
      _ -> {:error, :unsupported_decision}
    end
  end

  # What an MCP server asks while its tool runs. It names no call, and its answer is the
  # protocol's own.
  def receive_request(s, %{
        "request_id" => id,
        "request" => %{"subtype" => "elicitation"} = asked
      })
      when is_binary(id) and map_size(s.pending) < 8 do
    if Enum.any?(s.pending, fn {_, h} -> h.id == id end) do
      {:error, :unsupported_decision}
    else
      {kind, info, fields} = asked |> mcp_request() |> McpRequest.card()
      handle = %{id: id, use_id: nil, input: nil, tool: nil}
      {card, pending} = Driver.question(kind, Map.put(info, :item_id, nil), handle, fields)
      {:ok, put_in(s.pending[pending.ref], pending), [{:event, card}]}
    end
  end

  def receive_request(_, _), do: {:error, :unsupported_decision}

  # Claude Code's words for the request, as `FermixCoding.McpRequest` reads them.
  defp mcp_request(asked) do
    names = %{
      "mcp_server_name" => "serverName",
      "requested_schema" => "requestedSchema",
      "property_order" => "propertyOrder"
    }

    Map.new(asked, fn {key, value} -> {Map.get(names, key, key), value} end)
  end

  @doc """
  The card of what a session that Fermix does not run asks in the owner's own
  terminal: a turn's own card for the same request, but for the choice that stops the
  turn, since there is none of Fermix's, and that a plan has only a yes and a no.
  `suggested` is the request's `permission_suggestions`, whatever it has there. One
  that could not be shown whole has no card. `item_id` is nil, since the request
  names no call.

  With the card comes what each of its choices stands for, by the choice's ID, for
  `terminal_decision/4`.
  """
  @spec terminal_card(String.t(), map(), term(), %{dir: String.t(), home: String.t() | nil}) ::
          {:ok, map(), %{String.t() => :allow | :submit | :deny | map()}}
          | {:error, :too_long_to_show | :nothing_to_show | :invalid_question}
  def terminal_card(tool, input, suggested, %{dir: _, home: _} = place)
      when is_binary(tool) and is_map(input) do
    call = %{"permission_suggestions" => suggested}

    with {:ok, kind, info, fields} <- describe(tool, input, call, place) do
      choices = Enum.reject(info.choices, &(elem(&1, 2) == :stop))
      info = Map.merge(info, %{choices: choices, item_id: nil})
      {card, %{replies: replies}} = Driver.question(kind, info, %{}, fields)

      cond do
        card["blocked_reason"] -> {:error, :too_long_to_show}
        String.trim(info.detail) == "" -> {:error, :nothing_to_show}
        true -> {:ok, card, replies}
      end
    end
  end

  @doc """
  The hook's `decision` for the choice of a terminal's card that stands for `value`
  (`terminal_card/4`), with the `answers` to its fields. Claude Code takes an allow of
  a question and of a plan only with their input, and of any other call without it.
  `:invalid` for what no choice of such a card gives.
  """
  @spec terminal_decision(String.t(), map(), term(), map()) :: {:ok, map()} | :invalid
  def terminal_decision(tool, input, value, answers)
      when is_binary(tool) and is_map(input) and is_map(answers),
      do: hooked(tool, input, value, answers)

  defp hooked(_tool, _input, :deny, _answers),
    do: {:ok, %{"behavior" => "deny", "message" => @declined}}

  defp hooked("AskUserQuestion", input, :submit, answers) when map_size(answers) > 0,
    do: {:ok, allow(Map.put(input, "answers", answers))}

  defp hooked("AskUserQuestion", _input, _value, _answers), do: :invalid
  defp hooked(_tool, _input, _value, answers) when map_size(answers) > 0, do: :invalid
  defp hooked(tool, input, :allow, _none), do: {:ok, allowed(tool, input)}

  defp hooked(tool, input, rule, _none) when is_map(rule),
    do: {:ok, Map.put(allowed(tool, input), "updatedPermissions", [rule])}

  defp hooked(_tool, _input, _value, _none), do: :invalid

  defp allowed("ExitPlanMode", input), do: allow(input)
  defp allowed(_tool, _input), do: %{"behavior" => "allow"}

  # The step a request gates. The main agent's call is its own step, whose
  # item carries the call's ID when one of 1 to 128 bytes
  # (`FermixCoding.Claude.Items`). A helper's steps never come on the live view, so
  # a call a helper made names the helper's step: the main agent's call
  # that started it, traced up through the helpers it started in turn, at
  # most eight. A helper the live view does not follow names none.
  defp gated(s, use_id), do: traced(s, use_id, 0)

  defp traced(s, id, depth) when is_map_key(s.helper_calls, id) and depth < 8,
    do: traced(s, s.helper_calls[id], depth + 1)

  defp traced(_s, id, 0) when byte_size(id) in 1..128, do: id
  defp traced(s, id, depth) when depth > 0 and is_map_key(s.agents, id), do: id
  defp traced(_s, _id, _depth), do: nil

  defp describe("AskUserQuestion", %{"questions" => questions}, _, _)
       when is_list(questions) and length(questions) in 1..12 do
    fields =
      for %{"question" => q, "options" => options} = raw <- questions,
          is_binary(q) and is_list(options) do
        %{
          "id" => q,
          "label" => q,
          "options" => options(options),
          "free_text" => true,
          "multiple" => raw["multiSelect"] == true
        }
      end

    info = %{
      title: "Claude has a question",
      detail: "Choose an answer or type a reply.",
      choices: [{"submit", "Answer", :submit} | @deny]
    }

    if length(fields) == length(questions),
      do: {:ok, "question", info, fields},
      else: {:error, :invalid_question}
  end

  defp describe("AskUserQuestion", _, _, _), do: {:error, :invalid_question}

  # Approving a plan only lets Claude leave plan mode: a card of its own
  # kind, whose detail is the plan's markdown. An input with any other key,
  # such as prompts it asks to be allowed, keeps the raw form.
  defp describe("ExitPlanMode", %{"plan" => plan} = input, call, place)
       when is_binary(plan) do
    if only?(input, ~w(plan planFilePath)) and String.trim(plan) != "" do
      choices = plan_choices(place)
      {:ok, "plan", %{title: "Review the plan", detail: plan, choices: choices}, []}
    else
      permission("ExitPlanMode", input, call, place)
    end
  end

  defp describe(tool, input, call, place), do: permission(tool, input, call, place)

  # A turn of Fermix's can go on in another mode than Claude Code's default one, of those
  # its launch names (`after_plan`), and a no can say why.
  defp plan_choices(%{after_plan: modes}) do
    others = for {mode, label} <- @go_on, mode in modes, do: {"allow_session", label, set(mode)}
    [@approve | others] ++ [{"deny", "Keep planning", :deny, :reason}, @stop]
  end

  defp plan_choices(_terminal), do: [@approve | @deny]

  defp set(mode), do: %{"type" => "setMode", "mode" => mode, "destination" => "session"}

  defp permission(tool, input, call, place) do
    updates = rules(tool, call["permission_suggestions"])
    options = [{"allow_once", "Allow once", :allow}] ++ updates ++ @deny

    permitted =
      if call["requires_user_interaction"] == true and tool != "ExitPlanMode",
        do: @deny,
        else: options

    {title, detail} = words(tool, input, call, updates, place)
    {:ok, kind(tool), %{title: title, detail: detail, choices: permitted}, []}
  end

  defp words(tool, input, call, updates, place) do
    case readable(tool, input, place) do
      {:ok, title, detail} -> {title, detail}
      :error -> {tool, raw(tool, input, call, updates)}
    end
  end

  defp raw(tool, input, call, updates) do
    detail = %{
      "tool" => tool,
      "input" => input,
      "reason" => call["decision_reason"],
      "rules" => Enum.map(updates, &elem(&1, 2))
    }

    Jason.encode!(detail, pretty: true)
  end

  # A readable card shows the whole action. A plain field its form has no
  # words for is a line of its own (`rest/2`), and an input of another shape
  # keeps the raw form instead. A command asking to run outside the sandbox
  # says so first, so the owner cannot miss it.
  defp readable("Bash", %{"command" => command} = input, _place) when is_binary(command) do
    with {:ok, rest} <- rest(input, @command_keys),
         {:ok, outside} <-
           flag(input["dangerouslyDisableSandbox"], "Asks to run outside the sandbox."),
         {:ok, background} <- flag(input["run_in_background"], "Runs in the background."),
         {:ok, limit} <- time_limit(input["timeout"]) do
      parts = outside ++ [command | noted(background ++ limit ++ rest)]
      {:ok, command_title(input["description"]), Enum.join(parts, "\n\n")}
    end
  end

  defp readable("Write", %{"file_path" => path, "content" => text} = input, place)
       when is_binary(path) and is_binary(text) and map_size(input) == 2,
       do: {:ok, "Write " <> Path.basename(path), shown(path, place) <> "\n\n" <> text}

  defp readable("Edit", %{"file_path" => path} = input, place) when is_binary(path) do
    case change(Map.delete(input, "file_path")) do
      {:ok, lines} -> {:ok, "Edit " <> Path.basename(path), shown(path, place) <> "\n" <> lines}
      :error -> :error
    end
  end

  defp readable("MultiEdit", %{"file_path" => path, "edits" => edits} = input, place)
       when is_binary(path) and is_list(edits) and length(edits) in 1..64 and
              map_size(input) == 2 do
    changes = Enum.map(edits, &change/1)

    if Enum.all?(changes, &match?({:ok, _}, &1)),
      do:
        {:ok, "Edit " <> Path.basename(path),
         shown(path, place) <> "\n" <> Enum.map_join(changes, "\n\n", &elem(&1, 1))},
      else: :error
  end

  defp readable("NotebookEdit", %{"notebook_path" => path, "new_source" => text} = input, place)
       when is_binary(path) and is_binary(text) and map_size(input) == 2,
       do:
         {:ok, "Edit " <> Path.basename(path), shown(path, place) <> "\n" <> prefixed("+ ", text)}

  defp readable("Skill", %{"skill" => name} = input, _place)
       when is_binary(name) and byte_size(name) in 1..120 do
    args = Map.get(input, "args", "")

    with true <- is_binary(args),
         {:ok, rest} <- rest(input, ~w(skill args)) do
      said = if args == "", do: "No arguments.", else: args
      {:ok, "Use the #{name} skill", Enum.join([said | rest], "\n")}
    else
      _ -> :error
    end
  end

  defp readable("WebFetch", %{"url" => url, "prompt" => prompt} = input, _place)
       when is_binary(url) and is_binary(prompt) do
    with %URI{host: host} when is_binary(host) and host != "" <- URI.parse(url),
         {:ok, rest} <- rest(input, ~w(url prompt)) do
      {:ok, "Fetch " <> host, Enum.join([url, prompt | noted(rest)], "\n\n")}
    else
      _ -> :error
    end
  end

  defp readable("WebSearch", %{"query" => query} = input, _place) when is_binary(query) do
    with {:ok, rest} <- rest(input, ~w(query allowed_domains blocked_domains)),
         {:ok, only} <- domains(input["allowed_domains"], "Only from: "),
         {:ok, never} <- domains(input["blocked_domains"], "Never from: ") do
      {:ok, "Search the web", Enum.join([query | only ++ never ++ rest], "\n")}
    end
  end

  defp readable("Read", %{"file_path" => path} = input, place) when is_binary(path) do
    with {:ok, rest} <- rest(input, ~w(file_path offset limit pages)),
         {:ok, part} <- part(input["offset"], input["limit"], input["pages"]) do
      {:ok, "Read " <> Path.basename(path), Enum.join([shown(path, place) | part ++ rest], "\n")}
    end
  end

  defp readable("Glob", %{"pattern" => pattern} = input, place) do
    with true <- subject?(pattern),
         {:ok, rest} <- rest(input, ~w(pattern path)),
         {:ok, folder} <- folder(input["path"], place) do
      {:ok, "Find files matching " <> pattern, Enum.join([folder | rest], "\n")}
    else
      _ -> :error
    end
  end

  defp readable("Grep", %{"pattern" => pattern} = input, place) do
    with true <- subject?(pattern),
         {:ok, rest} <- rest(input, ~w(pattern path glob)),
         {:ok, folder} <- folder(input["path"], place),
         {:ok, files} <- files(input["glob"]) do
      {:ok, "Search for " <> pattern, Enum.join([folder | files ++ rest], "\n")}
    else
      _ -> :error
    end
  end

  defp readable(_, _, _), do: :error

  # The fields of an input its form has no words for, each a line under its
  # own name: Claude Code adds some to its tools between releases. One that
  # is not a short plain value leaves the whole input raw.
  defp rest(input, known) do
    fields = input |> Map.drop(known) |> Enum.sort()

    if length(fields) <= 16 and Enum.all?(fields, &plain?/1),
      do: {:ok, Enum.map(fields, fn {name, value} -> "#{name}: #{worded(value)}" end)},
      else: :error
  end

  defp plain?({name, value}), do: line?(name, 64) and plain_value?(value)

  defp plain_value?(value) when is_binary(value), do: line?(value, 200)
  defp plain_value?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp line?(text, max), do: byte_size(text) <= max and not String.match?(text, ~r/[[:cntrl:]]/)

  defp worded(value) when is_binary(value), do: value
  defp worded(value), do: Jason.encode!(value)

  # The lines said under a command or a prompt, as one paragraph.
  defp noted([]), do: []
  defp noted(lines), do: [Enum.join(lines, "\n")]

  # A pattern a title names whole, on one line.
  defp subject?(text),
    do: is_binary(text) and byte_size(text) in 1..120 and not String.contains?(text, "\n")

  defp folder(nil, _place), do: {:ok, "In the current folder"}

  defp folder(path, place) when is_binary(path) and path != "",
    do: {:ok, "In " <> shown(path, place)}

  defp folder(_, _), do: :error

  defp files(nil), do: {:ok, []}
  defp files(glob) when is_binary(glob) and glob != "", do: {:ok, ["Files matching " <> glob]}
  defp files(_), do: :error

  # Claude Code reads from line `offset`, `limit` lines at most, or the
  # pages of a PDF.
  defp part(nil, nil, nil), do: {:ok, []}
  defp part(from, nil, nil) when is_integer(from) and from > 0, do: {:ok, ["From line #{from}"]}
  defp part(nil, count, nil) when is_integer(count) and count > 0, do: {:ok, ["Lines 1–#{count}"]}

  defp part(from, count, nil)
       when is_integer(from) and from > 0 and is_integer(count) and count > 0,
       do: {:ok, ["Lines #{from}–#{from + count - 1}"]}

  defp part(nil, nil, pages) when is_binary(pages) and pages != "", do: {:ok, ["Pages " <> pages]}
  defp part(_, _, _), do: :error

  defp domains(nil, _label), do: {:ok, []}
  defp domains([], _label), do: {:ok, []}

  defp domains(list, label) when is_list(list) and length(list) <= 64 do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: {:ok, [label <> Enum.join(list, ", ")]},
      else: :error
  end

  defp domains(_, _), do: :error

  # A card names a path from the session's folder, or in full outside it
  # (`Driver.shown_path/3`); what goes back to Claude keeps the path it gave.
  defp shown(path, %{dir: dir, home: home}), do: Driver.shown_path(path, dir, home)

  defp command_title(text) when is_binary(text) and byte_size(text) in 1..120, do: text
  defp command_title(_), do: "Run a command"

  defp flag(nil, _line), do: {:ok, []}
  defp flag(false, _line), do: {:ok, []}
  defp flag(true, line), do: {:ok, [line]}
  defp flag(_value, _line), do: :error

  # Claude Code's time limit is in milliseconds, said in the largest unit
  # that holds it whole.
  defp time_limit(nil), do: {:ok, []}
  defp time_limit(ms) when is_integer(ms) and ms > 0, do: {:ok, ["Time limit: " <> duration(ms)]}
  defp time_limit(_), do: :error

  defp duration(ms) when rem(ms, 60_000) == 0, do: counted(div(ms, 60_000), "minute")
  defp duration(ms) when rem(ms, 1_000) == 0, do: counted(div(ms, 1_000), "second")
  defp duration(ms), do: counted(ms, "millisecond")

  defp counted(1, unit), do: "1 " <> unit
  defp counted(n, unit), do: "#{n} #{unit}s"

  defp change(%{"old_string" => old, "new_string" => new} = edit)
       when is_binary(old) and is_binary(new) do
    every = Map.get(edit, "replace_all", false)

    if only?(edit, ~w(old_string new_string replace_all)) and is_boolean(every) do
      note = if every, do: ["Replace every match"], else: []
      {:ok, Enum.join([prefixed("- ", old), prefixed("+ ", new) | note], "\n")}
    else
      :error
    end
  end

  defp change(_), do: :error

  defp prefixed(mark, text), do: text |> String.split("\n") |> Enum.map_join("\n", &(mark <> &1))
  defp only?(input, keys), do: Enum.all?(Map.keys(input), &(&1 in keys))

  defp kind("Bash"), do: "command"
  defp kind(tool) when tool in ~w(Write Edit MultiEdit NotebookEdit), do: "edit"
  defp kind(_), do: "tool"

  defp options(list) do
    for %{"label" => label} = item <- list, is_binary(label) do
      suffix = if is_binary(item["description"]), do: " – " <> item["description"], else: ""
      %{"value" => label, "label" => label <> suffix}
    end
  end

  # Preserve the exact offered rule. Permission mode switches, arbitrary
  # directories and suggestions for another tool are never forwarded.
  defp rules(tool, updates) when is_list(updates) and length(updates) <= 8 do
    for %{
          "type" => "addRules",
          "behavior" => "allow",
          "destination" => dst,
          "rules" => [%{"toolName" => ^tool, "ruleContent" => rule} = match]
        } = update <- updates,
        dst in ["session", "localSettings", "userSettings", "projectSettings"],
        map_size(update) == 4 and map_size(match) == 2,
        is_binary(rule) and byte_size(rule) in 1..512 and String.trim(rule) not in ["", "*", "**"] do
      suggestion(tool, rule, dst, update)
    end
  end

  defp rules(_, _), do: []

  # Taking a rule also allows this whole call, which can hold more than the
  # rule names, such as other commands chained to it: the label says both.
  defp suggestion(_, rule, "session", update),
    do: {"allow_session", "Allow this, and allow #{rule} for this session", update}

  # Where a rule is saved is said in plain words, as its impact is: an app
  # shows them as given and names the computer itself.
  defp suggestion(tool, rule, dst, update) do
    {where, saved_in, impact} =
      case dst do
        "localSettings" ->
          {"in this project",
           "This project's local settings, for you only and not shared through git",
           "Allow matching calls for you in future sessions in this project."}

        "projectSettings" ->
          {"in this project for everyone",
           "This project's shared settings, which reach everyone who works in it",
           "Allow matching calls in this project. Shared project settings can affect other contributors."}

        "userSettings" ->
          {"in all your projects", "Your Claude Code settings, for every project",
           "Allow matching calls in future sessions across this user's projects."}
      end

    details = %{
      "match" => "#{tool}(#{rule})",
      "destination" => saved_in,
      "impact" => impact,
      "revoke" => "Remove the matching rule in Claude Code permissions at the same scope."
    }

    label = "Allow this, and always allow #{Driver.rule_words(rule, "")} #{where}"
    {"save_rule", label, update, details}
  end

  @doc """
  The owner's answer to a live request, which settles it as it goes: Claude
  Code confirms no answer, and the step one allows can run for long. A
  request Claude withdrew or that is already answered no longer takes one;
  an answer the card never offered ends the turn. A `reason` comes only with
  a choice that takes one.
  """
  @spec answer(map(), map()) :: Driver.reply()
  def answer(s, %{"ref" => ref, "choice" => choice, "answers" => answers} = msg)
      when is_map(answers) do
    case s.pending[ref] do
      nil -> Driver.rejected(s, "answer")
      h -> respond(s, ref, h, Map.fetch(h.replies, choice), msg)
    end
  end

  def answer(_, _), do: {:error, :invalid_choice}

  defp respond(s, ref, %{tool: nil} = h, {:ok, value}, msg) do
    case McpRequest.answer(value, msg["answers"]) do
      {:ok, result} -> answered(s, ref, h, result)
      :error -> {:error, :invalid_choice}
    end
  end

  defp respond(s, ref, h, {:ok, value}, msg) do
    case reply(h.input, value, msg["answers"]) do
      {:ok, fields} ->
        {next, told} = in_mode(s, mode_after(s.mode, h.tool, value))
        next = %{next | stopped: s.stopped or value == :stop}
        fields = fields |> worded(msg) |> Map.put("toolUseID", h.use_id)
        answered(next, ref, h, fields, told, said(msg["reason"]))

      :invalid ->
        {:error, :invalid_choice}
    end
  end

  defp respond(_s, _ref, _h, :error, _msg), do: {:error, :invalid_choice}

  defp answered(s, ref, h, result, told \\ [], said \\ []) do
    packet = %{
      "type" => "control_response",
      "response" => %{"subtype" => "success", "request_id" => h.id, "response" => result}
    }

    {settled, resolved} = settle(s, ref)
    {:ok, settled, [{:write, packet} | told ++ resolved ++ said]}
  end

  # Claude Code leaves plan mode for its default once its plan is allowed,
  # or for the mode it is told with that, and its next turn in this one
  # reports that mode.
  defp mode_after(_mode, "ExitPlanMode", %{"type" => "setMode", "mode" => mode}), do: mode
  defp mode_after("plan", "ExitPlanMode", :allow), do: "manual"
  defp mode_after(mode, _tool, _value), do: mode

  defp in_mode(%{mode: mode} = s, mode), do: {s, []}

  defp in_mode(s, mode) do
    effective = Map.put(s.effective, "mode", mode)
    {%{s | mode: mode, effective: effective}, [Driver.permitted(effective)]}
  end

  defp worded(%{"behavior" => "deny"} = fields, %{"by" => "nobody"}),
    do: %{fields | "message" => @nobody}

  # Why the owner says no is what Claude Code tells the agent of it, in the words that its own
  # screen tells it with.
  defp worded(%{"behavior" => "deny"} = fields, %{"reason" => reason}) when is_binary(reason),
    do: %{fields | "message" => Items.refused(reason)}

  defp worded(fields, _msg), do: fields

  defp said(nil), do: []
  defp said(reason), do: [Driver.said(reason)]

  defp reply(input, :submit, answers) when map_size(answers) > 0,
    do: {:ok, allow(Map.put(input, "answers", answers))}

  defp reply(input, :allow, answers) when map_size(answers) == 0, do: {:ok, allow(input)}

  defp reply(input, rule, answers) when is_map(rule) and map_size(answers) == 0,
    do: {:ok, Map.put(allow(input), "updatedPermissions", [rule])}

  # Said to be a person's own, so Claude Code records the step as refused by
  # one and not by a rule or a stop (`FermixCoding.Claude.Items`). It has no
  # word for a no that nobody gave.
  defp reply(_, kind, _) when kind in [:deny, :stop] do
    {:ok,
     %{
       "behavior" => "deny",
       "message" => @declined,
       "interrupt" => kind == :stop,
       "decisionClassification" => "user_reject"
     }}
  end

  defp reply(_, _, _), do: :invalid

  defp allow(input), do: %{"behavior" => "allow", "updatedInput" => input}

  @doc """
  Settles the request `id` names, if nobody answered it here: Claude
  withdrew it, or the step it gates went ahead without it.
  """
  @spec resolve(map(), atom(), term()) :: Driver.reply()
  def resolve(s, key, id) when is_map(s) and key in [:id, :use_id] do
    case Enum.find(s.pending, fn {_, h} -> h[key] == id end) do
      {ref, _} ->
        {settled, resolved} = settle(s, ref)
        {:ok, settled, resolved}

      nil ->
        {:ok, s, []}
    end
  end

  defp settle(s, ref),
    do:
      {%{s | pending: Map.delete(s.pending, ref)},
       [{:event, %{"type" => "resolved", "ref" => ref}}]}
end
