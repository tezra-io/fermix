defmodule FermixCoding.Codex.Approvals do
  @moduledoc "Request-specific decisions. The reply holds the original server request id and native value."
  alias FermixCoding.Codex.Cards
  alias FermixCoding.Driver
  alias FermixCoding.McpRequest

  @command "item/commandExecution/requestApproval"
  @file_request "item/fileChange/requestApproval"
  @permissions "item/permissions/requestApproval"
  @ask "item/tool/requestUserInput"
  @elicitation "mcpServer/elicitation/request"
  # The protocol's other no, `cancel`, does not end Codex's turn either, as a card's does.
  @no_call {"deny", "Deny", %{"action" => "decline"}}
  @command_keys ~w(kind command cwd environmentId reason networkApprovalContext additionalPermissions proposedNetworkPolicyAmendments proposedExecpolicyAmendment availableDecisions)

  @spec receive_request(map(), map()) :: Driver.reply()
  def receive_request(s, %{"id" => id, "method" => method, "params" => params})
      when is_map(params) and
             (is_binary(id) or is_integer(id)) and map_size(s.pending) < 8 do
    with true <- asker?(s, params),
         false <- Enum.any?(s.pending, fn {_, h} -> h.id == id end),
         {:ok, kind, info, fields} <- describe(method, params, s),
         true <- info.choices != [] do
      info = Map.put(info, :item_id, gated(s, params))
      {card, handle} = Driver.question(kind, info, %{id: id}, fields)
      {:ok, put_in(s.pending[handle.ref], handle), [{:event, card}]}
    else
      _ -> {:error, :unsupported_decision}
    end
  end

  def receive_request(_, _), do: {:error, :unsupported_decision}

  # This turn asks on its own thread, and a helper it started on the
  # helper's thread, in a turn of the helper's own.
  defp asker?(s, %{"threadId" => thread, "turnId" => turn}) when is_binary(turn),
    do: (thread == s.thread and turn == s.turn) or is_map_key(s.helpers, thread)

  # Codex cannot always tell in which turn a tool server asks.
  defp asker?(s, %{"threadId" => thread, "turnId" => nil}),
    do: thread == s.thread or is_map_key(s.helpers, thread)

  defp asker?(_s, _params), do: false

  # The step a request gates. On this turn's thread it is the item the
  # request names, which carries Codex's ID for it when one of 1 to 120
  # bytes (`FermixCoding.Codex.Items`). A helper's steps never come on the live
  # view, so a helper's request names the helper's step, the item that
  # started it.
  defp gated(%{thread: thread}, %{"threadId" => thread, "itemId" => id})
       when is_binary(id) and byte_size(id) in 1..120,
       do: id

  defp gated(%{thread: thread}, %{"threadId" => thread}), do: nil
  defp gated(s, %{"threadId" => helper}), do: get_in(s.helpers, [helper, :item_id])

  @doc """
  The card of a request in words: its kind, its title, detail and choices, each choice with
  what Codex is told for it (`encode/2`), and its fields. `s` has the session's folder and
  the owner's home, and `patches`, the changes of each file-change item by its ID. A turn of
  Fermix's has its card from here, and a session in a terminal (`FermixCoding.Codex.Terminal`).
  """
  @spec describe(String.t(), map(), map()) ::
          {:ok, String.t(), map(), [map()]} | {:error, :unsupported_decision}
  def describe(@command, %{"command" => cmd} = p, s)
      when is_binary(cmd) and byte_size(cmd) > 0 do
    raw = Map.take(p, @command_keys)
    info = shown(Cards.command(p, place(s)), "Run command", raw)
    {:ok, "command", Map.put(info, :choices, command_choices(p["availableDecisions"])), []}
  end

  def describe(@file_request, %{"itemId" => id} = p, s) do
    patch = Map.get(s.patches, id)

    list =
      if is_list(patch) and patch != [],
        do: ["accept", "decline", "cancel"],
        else: ["decline", "cancel"]

    values = if p["grantRoot"] && "accept" in list, do: ["acceptForSession" | list], else: list
    raw = %{"changes" => patch, "grantRoot" => p["grantRoot"], "reason" => p["reason"]}
    info = shown(Cards.file_change(p, patch, place(s)), "Change files", raw)
    {:ok, "edit", Map.put(info, :choices, command_choices(values)), []}
  end

  def describe(@permissions, %{"permissions" => profile} = p, s) when is_map(profile) do
    actions = [
      {"allow_once", "Allow for this turn", %{"scope" => "turn", "permissions" => profile}},
      {"allow_session", "Allow for this session",
       %{"scope" => "session", "permissions" => profile}},
      {"deny", "Deny", %{"permissions" => %{}}}
    ]

    raw = Map.take(p, ~w(permissions reason cwd))
    info = shown(Cards.permissions(p, place(s)), "Additional permissions", raw)
    {:ok, "permission", Map.put(info, :choices, actions), []}
  end

  def describe(@ask, %{"questions" => questions}, _)
      when is_list(questions) and length(questions) in 1..12 do
    fields =
      for %{"id" => id, "question" => text} = q <- questions,
          is_binary(id) and is_binary(text),
          q["isSecret"] != true,
          is_list(q["options"] || []),
          do: field(id, text, q)

    info = %{
      title: "Codex has a question",
      detail: "Answer the questions below.",
      choices: [{"submit", "Answer", :answers}]
    }

    if length(fields) == length(questions),
      do: {:ok, "question", info, fields},
      else: {:error, :unsupported_decision}
  end

  # Codex asks for a tool server's call to be approved as that server would ask for
  # input, and says in `_meta` what it asks. It passes on a `_meta` of the server's own
  # too, so a server can write such a request itself: the card names the server, and an
  # answer goes to whoever asked. Codex saves an "always" in the settings that name the
  # server, which can be the project's. No card offers that.
  def describe(@elicitation, %{"_meta" => %{"codex_approval_kind" => kind} = call} = p, _s) do
    raw = Map.take(p, ~w(serverName message mode url _meta requestedSchema))

    case Cards.tool(p) do
      {:ok, title, detail} when kind == "mcp_tool_call" ->
        info = %{title: title, detail: detail, choices: tool_choices(call["persist"])}
        {:ok, "tool", info, []}

      _unreadable ->
        info = shown(:error, "Tool needs approval", raw)
        {:ok, "tool", Map.put(info, :choices, [@no_call]), []}
    end
  end

  def describe(@elicitation, p, _s) do
    {kind, info, fields} = McpRequest.card(p)
    {:ok, kind, info, fields}
  end

  def describe(_, _, _), do: {:error, :unsupported_decision}

  defp tool_choices(persist) do
    session =
      for "session" <- List.wrap(persist) do
        answer = %{"action" => "accept", "_meta" => %{"persist" => "session"}}
        {"allow_session", "Allow this tool for this session", answer}
      end

    [{"allow_once", "Allow once", %{"action" => "accept"}} | session] ++ [@no_call]
  end

  # A card in words (`FermixCoding.Codex.Cards`), or the request's raw
  # form under the given title when its shape has no words.
  defp shown({:ok, title, detail}, _title, _raw), do: %{title: title, detail: detail}
  defp shown(:error, title, raw), do: %{title: title, detail: Jason.encode!(raw, pretty: true)}

  defp place(s), do: Map.take(s, [:cwd, :home])

  defp field(id, text, q) do
    options =
      for %{"label" => label} = choice <- q["options"] || [], is_binary(label) do
        description =
          if is_binary(choice["description"]), do: " – " <> choice["description"], else: ""

        %{"label" => label <> description, "value" => label}
      end

    %{
      "id" => id,
      "label" => text,
      "options" => options,
      "free_text" => is_nil(q["options"]) or q["isOther"] == true
    }
  end

  defp command_choices(nil), do: command_choices(["accept", "decline", "cancel"])

  defp command_choices(list) when is_list(list) and length(list) <= 16 do
    for action <- list, choice = describe_action(action), choice != :unsupported do
      case choice do
        {kind, label} -> {kind, label, %{"decision" => action}}
        {label, details, :persistent} -> {"save_rule", label, %{"decision" => action}, details}
      end
    end
  end

  defp command_choices(_), do: []

  defp describe_action("accept"), do: {"allow_once", "Allow once"}
  defp describe_action("acceptForSession"), do: {"allow_session", "Allow for this session"}
  defp describe_action("decline"), do: {"deny", "Deny"}
  defp describe_action("cancel"), do: {"cancel", "Deny and stop"}

  defp describe_action(
         %{"acceptWithExecpolicyAmendment" => %{"execpolicy_amendment" => prefix} = amend} = value
       )
       when map_size(value) == 1 and map_size(amend) == 1 and is_list(prefix) and
              length(prefix) in 1..32 do
    if Enum.all?(prefix, &(is_binary(&1) and byte_size(&1) in 1..512)) and
         String.trim(hd(prefix)) not in ["", "*"] do
      rule = %{
        "match" => Jason.encode!(prefix),
        "destination" => "Your Codex profile's command rules, for every project",
        "impact" =>
          "Allow this command and future commands with this prefix in the Codex profile.",
        "revoke" =>
          "Remove the matching prefix from the Codex profile's rules and restart the affected sessions."
      }

      {"Allow this, and always allow #{prefix_words(prefix)} in all your projects", rule,
       :persistent}
    else
      :unsupported
    end
  end

  defp describe_action(
         %{
           "applyNetworkPolicyAmendment" =>
             %{"network_policy_amendment" => %{"action" => action, "host" => host} = entry} =
               amend
         } = value
       )
       when map_size(value) == 1 and map_size(amend) == 1 and map_size(entry) == 2 and
              action in ["allow", "deny"] and
              is_binary(host) and byte_size(host) in 1..255 do
    if Regex.match?(~r/\A[a-zA-Z0-9.\-:\[\]]+\z/, host) do
      rule = %{
        "match" => action <> " " <> host,
        "destination" => "Your Codex profile's network rules, for every project",
        "impact" =>
          "Apply this network rule to future requests for this host in the Codex profile.",
        "revoke" =>
          "Remove the matching host rule from Codex network policy and restart the affected sessions."
      }

      {"#{String.capitalize(action)} this, and always #{action} #{host} in all your projects",
       rule, :persistent}
    else
      :unsupported
    end
  end

  defp describe_action(_), do: :unsupported

  defp prefix_words(prefix), do: prefix |> Enum.join(" ") |> Driver.rule_words(" *")

  @doc """
  The owner's answer to a live request. A request Codex resolved or that is
  already answered no longer takes one; an answer the card never offered
  ends the turn.
  """
  @spec answer(map(), map()) :: Driver.reply()
  def answer(s, %{"ref" => ref, "choice" => choice, "answers" => values}) when is_map(values) do
    case s.pending[ref] do
      %{answered: false} = handle -> respond(s, ref, handle, choice, values)
      _resolved -> Driver.rejected(s, "answer")
    end
  end

  def answer(_, _), do: {:error, :invalid_choice}

  defp respond(s, ref, handle, choice, values) do
    with {:ok, action} <- Map.fetch(handle.replies, choice),
         {:ok, result} <- encode(action, values) do
      packet = %{"id" => handle.id, "result" => result}
      {:ok, put_in(s.pending[ref].answered, true), [{:write, packet}]}
    else
      _ -> {:error, :invalid_choice}
    end
  end

  @doc """
  The result Codex takes for a choice, which `value` stands for (`describe/3`), with the
  `answers` to the card's fields.
  """
  @spec encode(term(), map()) :: {:ok, map()} | :invalid | :error
  def encode(:answers, answers) when map_size(answers) > 0 do
    values = Map.new(answers, fn {k, v} -> {k, %{"answers" => [v]}} end)
    {:ok, %{"answers" => values}}
  end

  def encode({:form, _taken} = form, answers), do: McpRequest.answer(form, answers)
  def encode(%{"action" => _} = reply, answers), do: McpRequest.answer(reply, answers)
  def encode(value, answers) when is_map(value) and map_size(answers) == 0, do: {:ok, value}
  def encode(_, _), do: :invalid

  @spec resolve(map(), term()) :: Driver.reply()
  def resolve(s, id) when is_map(s) do
    case Enum.find(s.pending, fn {_, h} -> h.id == id end) do
      {ref, _} ->
        {:ok, %{s | pending: Map.delete(s.pending, ref)},
         [{:event, %{"type" => "resolved", "ref" => ref}}]}

      nil ->
        {:ok, s, []}
    end
  end
end
