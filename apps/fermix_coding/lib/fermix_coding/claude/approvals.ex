defmodule FermixCoding.Claude.Approvals do
  @moduledoc "Claude Code permission requests and questions on the installed CLI's live control channel."
  alias FermixCoding.Driver

  @deny [{"deny", "Deny", :deny}, {"cancel", "Deny and stop", :stop}]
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
         {:ok, kind, info, fields} <- describe(tool, input, call) do
      handle = %{id: id, use_id: use_id, input: input}
      {card, pending} = Driver.question(kind, info, handle, fields)
      {:ok, put_in(s.pending[pending.ref], pending), [{:event, card}]}
    else
      _ -> {:error, :unsupported_decision}
    end
  end

  def receive_request(_, _), do: {:error, :unsupported_decision}

  defp describe("AskUserQuestion", %{"questions" => questions}, _)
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

  defp describe("AskUserQuestion", _, _), do: {:error, :invalid_question}

  defp describe(tool, input, call) do
    updates = rules(tool, call["permission_suggestions"])
    options = [{"allow_once", "Allow once", :allow}] ++ updates ++ @deny

    permitted =
      if call["requires_user_interaction"] == true and tool != "ExitPlanMode",
        do: @deny,
        else: options

    detail = %{
      "tool" => tool,
      "input" => input,
      "reason" => call["decision_reason"],
      "rules" => Enum.map(updates, &elem(&1, 2))
    }

    {:ok, kind(tool),
     %{title: tool, detail: Jason.encode!(detail, pretty: true), choices: permitted}, []}
  end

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

  defp suggestion(_, rule, "session", update),
    do: {"allow_session", "Allow #{rule} for this session", update}

  defp suggestion(tool, rule, dst, update) do
    impact =
      case dst do
        "localSettings" ->
          "Allow matching calls for you in future sessions in this project."

        "projectSettings" ->
          "Allow matching calls in this project. Shared project settings can affect other contributors."

        "userSettings" ->
          "Allow matching calls in future sessions across this user's projects."
      end

    details = %{
      "match" => "#{tool}(#{rule})",
      "destination" => dst,
      "impact" => impact,
      "revoke" => "Remove the matching rule in Claude Code permissions at the same scope."
    }

    {"save_rule", "Save #{rule} in #{dst}", update, details}
  end

  @spec answer(map(), map()) :: Driver.reply()
  def answer(s, %{"ref" => ref, "choice" => choice, "answers" => answers}) when is_map(answers) do
    with %{answered: false} = h <- s.pending[ref],
         {:ok, value} <- Map.fetch(h.replies, choice),
         {:ok, fields} <- reply(h.input, value, answers) do
      result = Map.put(fields, "toolUseID", h.use_id)

      packet = %{
        "type" => "control_response",
        "response" => %{"subtype" => "success", "request_id" => h.id, "response" => result}
      }

      {:ok, put_in(s.pending[ref].answered, true), [{:write, packet}]}
    else
      _ -> {:error, :invalid_choice}
    end
  end

  def answer(_, _), do: {:error, :invalid_choice}

  defp reply(input, :submit, answers) when map_size(answers) > 0,
    do: {:ok, allow(Map.put(input, "answers", answers))}

  defp reply(input, :allow, answers) when map_size(answers) == 0, do: {:ok, allow(input)}

  defp reply(input, rule, answers) when is_map(rule) and map_size(answers) == 0,
    do: {:ok, Map.put(allow(input), "updatedPermissions", [rule])}

  defp reply(_, kind, _) when kind in [:deny, :stop],
    do:
      {:ok,
       %{"behavior" => "deny", "message" => "The owner declined.", "interrupt" => kind == :stop}}

  defp reply(_, _, _), do: :invalid

  defp allow(input), do: %{"behavior" => "allow", "updatedInput" => input}

  @spec resolve(map(), atom(), term()) :: Driver.reply()
  def resolve(s, key, id) when is_map(s) and key in [:id, :use_id] do
    case Enum.find(s.pending, fn {_, h} -> h[key] == id end) do
      {ref, _} ->
        {:ok, %{s | pending: Map.delete(s.pending, ref)},
         [{:event, %{"type" => "resolved", "ref" => ref}}]}

      nil ->
        {:ok, s, []}
    end
  end
end
