defmodule FermixCoding.Codex.Approvals do
  @moduledoc "Request-specific decisions. The reply holds the original server request id and native value."
  alias FermixCoding.Driver

  @command "item/commandExecution/requestApproval"
  @file_request "item/fileChange/requestApproval"
  @permissions "item/permissions/requestApproval"
  @ask "item/tool/requestUserInput"
  @elicitation "mcpServer/elicitation/request"
  @command_keys ~w(command cwd reason networkApprovalContext additionalPermissions proposedNetworkPolicyAmendments proposedExecpolicyAmendment availableDecisions)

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

  defp asker?(_s, _params), do: false

  # The step a request gates. On this turn's thread it is the item the
  # request names, which carries Codex's ID for it when one of 1 to 120
  # bytes (`FermixCoding.Items`). A helper's steps never come on the live
  # view, so a helper's request names the helper's step, the item that
  # started it.
  defp gated(%{thread: thread}, %{"threadId" => thread, "itemId" => id})
       when is_binary(id) and byte_size(id) in 1..120,
       do: id

  defp gated(%{thread: thread}, %{"threadId" => thread}), do: nil
  defp gated(s, %{"threadId" => helper}), do: get_in(s.helpers, [helper, :item_id])

  defp describe(@command, %{"command" => cmd} = p, s)
       when is_binary(cmd) and byte_size(cmd) > 0 do
    raw = Map.take(p, @command_keys)
    info = shown(readable(@command, p, s), "Run command", raw)
    {:ok, "command", Map.put(info, :choices, command_choices(p["availableDecisions"])), []}
  end

  defp describe(@file_request, %{"itemId" => id} = p, s) do
    patch = Map.get(s.patches, id)

    list =
      if is_list(patch) and patch != [],
        do: ["accept", "decline", "cancel"],
        else: ["decline", "cancel"]

    values = if p["grantRoot"] && "accept" in list, do: ["acceptForSession" | list], else: list
    raw = %{"changes" => patch, "grantRoot" => p["grantRoot"], "reason" => p["reason"]}
    info = shown(readable(@file_request, p, s), "Change files", raw)
    {:ok, "edit", Map.put(info, :choices, command_choices(values)), []}
  end

  defp describe(@permissions, %{"permissions" => profile} = p, s) when is_map(profile) do
    actions = [
      {"allow_once", "Allow for this turn", %{"scope" => "turn", "permissions" => profile}},
      {"allow_session", "Allow for this session",
       %{"scope" => "session", "permissions" => profile}},
      {"deny", "Deny", %{"permissions" => %{}}}
    ]

    raw = Map.take(p, ~w(permissions reason cwd))
    info = shown(readable(@permissions, p, s), "Additional permissions", raw)
    {:ok, "permission", Map.put(info, :choices, actions), []}
  end

  defp describe(@ask, %{"questions" => questions}, _)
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

  defp describe(@elicitation, %{"message" => msg} = p, s) when is_binary(msg) do
    options = [
      {"deny", "Decline", %{"action" => "decline"}},
      {"cancel", "Cancel", %{"action" => "cancel"}}
    ]

    raw = Map.take(p, ~w(serverName message mode requestedSchema url))
    info = shown(readable(@elicitation, p, s), "Tool needs input", raw)
    {:ok, "elicitation", Map.put(info, :choices, options), []}
  end

  defp describe(_, _, _), do: {:error, :unsupported_decision}

  defp shown({:ok, title, detail}, _title, _raw), do: %{title: title, detail: detail}
  defp shown(:error, title, raw), do: %{title: title, detail: Jason.encode!(raw, pretty: true)}

  # A readable card shows the whole request in words. A request with a part
  # its form does not show keeps the raw form instead. Paths are written as
  # `Driver.shown_path/3` writes them; what goes back to Codex is unchanged.
  defp readable(@command, %{"command" => cmd} = p, s) do
    with nil <- p["networkApprovalContext"],
         nil <- p["additionalPermissions"],
         {:ok, place} <- place(p["cwd"], s),
         {:ok, why} <- reason(p["reason"]) do
      {:ok, "Run a command", detail([cmd], place ++ why)}
    else
      _ -> :error
    end
  end

  defp readable(@file_request, %{"itemId" => id} = p, s) do
    with [_ | _] = changes <- Map.get(s.patches, id),
         {:ok, blocks} <- changes(changes, s),
         {:ok, root} <- root(p["grantRoot"], s),
         {:ok, why} <- reason(p["reason"]) do
      title =
        if length(blocks) == 1, do: elem(hd(blocks), 0), else: "Change #{length(blocks)} files"

      {:ok, title, detail(root ++ Enum.map(blocks, &elem(&1, 1)), why)}
    else
      _ -> :error
    end
  end

  defp readable(@permissions, %{"permissions" => profile} = p, s) do
    with true <- only?(profile, ~w(network fileSystem)),
         {:ok, network} <- network(profile["network"]),
         {:ok, files} <- file_system(profile["fileSystem"], s),
         [_ | _] = asks <- network ++ files,
         {:ok, place} <- place(p["cwd"], s),
         {:ok, why} <- reason(p["reason"]) do
      {:ok, "Allow more access", detail([Enum.join(asks, "\n")], place ++ why)}
    else
      _ -> :error
    end
  end

  defp readable(@elicitation, %{"serverName" => server, "message" => msg} = p, _s)
       when is_binary(server) and byte_size(server) in 1..120 do
    with false <- String.contains?(server, "\n"),
         {:ok, asked} <- asked(p["mode"], p) do
      {:ok, server <> " needs input", detail([msg | asked], [])}
    else
      _ -> :error
    end
  end

  defp readable(_method, _params, _s), do: :error

  defp detail(parts, []), do: Enum.join(parts, "\n\n")
  defp detail(parts, notes), do: Enum.join(parts ++ [Enum.join(notes, "\n")], "\n\n")

  defp path(path, s), do: Driver.shown_path(path, s.cwd, s.home)

  defp place(nil, _s), do: {:ok, []}
  defp place(cwd, s) when is_binary(cwd) and cwd != "", do: {:ok, ["In " <> path(cwd, s)]}
  defp place(_cwd, _s), do: :error

  defp reason(nil), do: {:ok, []}
  defp reason(""), do: {:ok, []}
  defp reason(text) when is_binary(text), do: {:ok, ["Reason: " <> text]}
  defp reason(_text), do: :error

  defp root(nil, _s), do: {:ok, []}

  defp root(dir, s) when is_binary(dir) and dir != "",
    do: {:ok, ["Asks to allow writes under #{path(dir, s)} for the rest of the session."]}

  defp root(_dir, _s), do: :error

  # Each change as its verb and path over its diff, with the title it
  # gives a card that holds it alone. A move has no words yet.
  defp changes(changes, s) do
    blocks = Enum.map(changes, &change(&1, s))
    if Enum.all?(blocks, &is_tuple/1), do: {:ok, blocks}, else: :error
  end

  defp change(%{"path" => path, "kind" => kind, "diff" => diff} = change, s)
       when map_size(change) == 3 and is_binary(path) and path != "" and is_binary(diff) do
    case verb(kind) do
      {:ok, verb} ->
        lines =
          Enum.reject([verb <> " " <> path(path, s), String.trim_trailing(diff)], &(&1 == ""))

        {verb <> " " <> Path.basename(path), Enum.join(lines, "\n")}

      :error ->
        :error
    end
  end

  defp change(_change, _s), do: :error

  defp verb(%{"type" => "add"} = kind) when map_size(kind) == 1, do: {:ok, "Create"}
  defp verb(%{"type" => "delete"} = kind) when map_size(kind) == 1, do: {:ok, "Delete"}

  defp verb(%{"type" => "update"} = kind) do
    if only?(kind, ~w(type move_path movePath)) and is_nil(kind["move_path"] || kind["movePath"]),
      do: {:ok, "Edit"},
      else: :error
  end

  defp verb(_kind), do: :error

  defp network(nil), do: {:ok, []}
  defp network(%{"enabled" => true} = net) when map_size(net) == 1, do: {:ok, ["Use the network"]}
  defp network(_net), do: :error

  defp file_system(nil, _s), do: {:ok, []}

  defp file_system(files, s) when is_map(files) do
    with true <- only?(files, ~w(read write)),
         {:ok, read} <- paths(files["read"], "Read ", s),
         {:ok, write} <- paths(files["write"], "Write ", s) do
      {:ok, read ++ write}
    else
      _ -> :error
    end
  end

  defp file_system(_files, _s), do: :error

  defp paths(nil, _label, _s), do: {:ok, []}

  defp paths(list, label, s) when is_list(list) and length(list) <= 32 do
    if Enum.all?(list, &match?("/" <> _, &1)),
      do: {:ok, Enum.map(list, &(label <> path(&1, s)))},
      else: :error
  end

  defp paths(_list, _label, _s), do: :error

  # What a tool's request asks for: a link to open, or a form's fields.
  defp asked("url", %{"url" => url} = p) when is_binary(url) and url != "" do
    if is_nil(p["requestedSchema"]), do: {:ok, ["Link: " <> url]}, else: :error
  end

  defp asked(mode, %{"requestedSchema" => schema} = p) when mode in [nil, "form"] do
    if is_nil(p["url"]), do: form(schema), else: :error
  end

  defp asked(_mode, _p), do: :error

  defp form(%{"type" => "object", "properties" => props} = schema)
       when is_map(props) and map_size(props) <= 32 do
    required = Map.get(schema, "required", [])
    lines = Enum.map(props, fn {name, prop} -> form_field(name, prop, required) end)

    cond do
      not only?(schema, ~w(type properties required)) or not is_list(required) -> :error
      not Enum.all?(lines, &is_binary/1) -> :error
      lines == [] -> {:ok, []}
      true -> {:ok, [Enum.join(["Asks for:" | lines], "\n")]}
    end
  end

  defp form(_schema), do: :error

  defp form_field(name, %{"type" => type} = prop, required) when is_binary(type) do
    title = Map.get(prop, "title", name)
    about = prop["description"]

    with true <- only?(prop, ~w(type title description enum)),
         true <- is_binary(title) and (is_nil(about) or is_binary(about)),
         {:ok, kind} <- field_kind(type, prop["enum"]) do
      tags = Enum.join([kind | if(name in required, do: ["required"], else: [])], ", ")
      "#{title} (#{tags})" <> if(about, do: ": " <> about, else: "")
    else
      _ -> :error
    end
  end

  defp form_field(_name, _prop, _required), do: :error

  defp field_kind(type, nil), do: {:ok, type}

  defp field_kind("string", [_ | _] = values) do
    if Enum.all?(values, &is_binary/1),
      do: {:ok, "one of " <> Enum.join(values, ", ")},
      else: :error
  end

  defp field_kind(_type, _values), do: :error

  defp only?(map, keys), do: Enum.all?(Map.keys(map), &(&1 in keys))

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
  defp describe_action("decline"), do: {"deny", "Decline"}
  defp describe_action("cancel"), do: {"cancel", "Cancel turn"}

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

      {"Save command rule", rule, :persistent}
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

      {"Save network rule (#{action})", rule, :persistent}
    else
      :unsupported
    end
  end

  defp describe_action(_), do: :unsupported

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

  defp encode(:answers, answers) when map_size(answers) > 0 do
    values = Map.new(answers, fn {k, v} -> {k, %{"answers" => [v]}} end)
    {:ok, %{"answers" => values}}
  end

  defp encode(value, answers) when is_map(value) and map_size(answers) == 0, do: {:ok, value}
  defp encode(_, _), do: :invalid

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
