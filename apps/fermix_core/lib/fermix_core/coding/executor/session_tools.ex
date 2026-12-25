defmodule FermixCore.Coding.Executor.SessionTools do
  @moduledoc """
  The tools Fermix gives a session's agent, whichever CLI runs it: the sessions
  of this computer it can write to, one message to one of them, and the list of
  what is left to do in its own project (`Executor.Backlog`). Claude Code calls them through its driver and Codex through the engine's own
  listener (`Executor.SessionDoor`); both read the same words here.

  A call answers at once, and one about the list as soon as the home has it. A
  message waits in the store and is delivered by
  itself (`Executor.Delivery`), so an agent never waits or checks for one, and
  waiting costs it nothing. A call belongs to the turn that made it: the store
  takes one only while that turn runs, and keeps the access it ran under with
  each message (`Executor.Grant`).
  """
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Backlog
  alias FermixCore.Coding.Executor.Grant
  alias FermixCore.Coding.Home.Projects
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  @server "fermix_sessions"
  @rows 20
  @most_rows 50
  @query_bytes 500

  @list %{
    name: "list_sessions",
    description:
      "List the person's other coding sessions on this computer that you can send a message to, " <>
        "newest first: Claude Code and Codex sessions, running or not. Each has the `session` ID " <>
        "that message_session takes, its title, agent, project, folder and branch, what it is " <>
        "doing now and when it last worked.",
    input_schema: %{
      "type" => "object",
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" =>
            "Words that must all be in a session's title, project, folder or branch. Leave it out for the newest sessions."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => @most_rows,
          "description" => "How many sessions to list. #{@rows} when left out."
        }
      },
      "additionalProperties" => false
    }
  }
  @message %{
    name: "message_session",
    description:
      "Send a message to another of the person's coding sessions, as you would to a teammate: work " <>
        "that belongs to it, a question, or an answer it needs. That session starts on it by itself " <>
        "with its own model and permissions, or takes it in while it works. It sees your message " <>
        "and which session sent it, and nothing else of this conversation, so say all it needs to " <>
        "know. This returns at once. Send one only when the person's work needs that session.",
    input_schema: %{
      "type" => "object",
      "properties" => %{
        "session" => %{
          "type" => "string",
          "description" =>
            "The session's ID from list_sessions or from a message it sent you, or its exact title when only one session has it."
        },
        "message" => %{"type" => "string", "description" => "What to tell it, at most 32 KB."},
        "reply" => %{
          "type" => "boolean",
          "description" =>
            "true when you need its answer: its final answer comes back by itself as your next message, so never wait or check for it. false when you only tell it something."
        }
      },
      "required" => ["session", "message", "reply"],
      "additionalProperties" => false
    }
  }

  @backlog %{
    name: "project_backlog",
    description:
      "The person's list of what is left to do in this session's project, which their other " <>
        "sessions share. Read it, add one item, or tick one that is done. The person sees which " <>
        "session did it. It takes nothing off the list and changes no item's words. Work that " <>
        "changes something begins with reading it and ends with ticking what is done.",
    input_schema: %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["read", "add", "tick"],
          "description" => "What to do. Read the list first: it numbers each item."
        },
        "text" => %{
          "type" => "string",
          "description" =>
            "For add: the item in one line of at most 280 characters, clear to someone who has not seen this conversation."
        },
        "note" => %{
          "type" => "string",
          "description" => "For add: what one needs to know to do it, at most 1000 characters."
        },
        "number" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" => "For tick: the item's number on the list."
        },
        "state" => %{
          "type" => "string",
          "enum" => ["finished", "work_left"],
          "description" =>
            "For tick: how much of the item is done, not of what you were asked. finished: all " <>
              "of it is there and you saw it work. work_left: some of it is still to come, " <>
              "whoever does that."
        }
      },
      "required" => ["action"],
      "additionalProperties" => false
    }
  }
  @names ["list_sessions", "message_session", "project_backlog"]

  @typedoc """
  Who calls: the scope of the turn's device, the session and the turn, and
  whether the turn is stopping or over.
  """
  @type caller :: %{
          scope: map(),
          task_id: String.t(),
          turn_id: String.t(),
          agent: String.t(),
          over: boolean()
        }

  @doc "The name of the tool server the tools are of."
  @spec server() :: String.t()
  def server, do: @server

  @doc "Each tool's name, description and input schema."
  @spec specs() :: [%{name: String.t(), description: String.t(), input_schema: map()}]
  def specs, do: [@list, @message, @backlog]

  @doc """
  Answer one call as the text its agent reads, and whether it says the call
  failed. A name that is no tool is not one of Fermix's to answer: `:unknown`.
  """
  @spec call(caller(), String.t(), term()) :: {String.t(), boolean()} | :unknown
  def call(%{scope: scope, turn_id: turn, over: over} = caller, name, arguments)
      when is_map(scope) and is_binary(turn) and is_boolean(over) and
             name in @names do
    started = System.monotonic_time(:millisecond)
    result = if over, do: {:error, :turn_over}, else: answer(caller, name, arguments)
    {text, failed?} = worded(name, result)
    context = %{agent_name: "harness:#{caller.agent}", session_id: "harness_code_#{turn}"}
    took = System.monotonic_time(:millisecond) - started
    :ok = ToolTelemetry.exec(name, context, not failed?, took)
    {text, failed?}
  end

  def call(caller, name, _arguments) when is_map(caller) and is_binary(name), do: :unknown

  @doc """
  The projects' names an agent reads, by their IDs. They are the home's: a
  linked computer knows only the IDs, so its sessions go without them.
  """
  @spec labels(map()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def labels(%{repo: _} = scope), do: Projects.labels(scope)
  def labels(scope) when is_map(scope), do: {:ok, %{}}

  @doc "The answer to a call that came to none of its own, for `reason`."
  @spec failed(String.t(), term()) :: {String.t(), true}
  def failed(name, reason) when is_binary(name), do: {refusal(name, reason), true}

  defp answer(caller, "list_sessions", arguments) do
    with {:ok, ask} <- listing(arguments),
         {:ok, labels} <- labels(caller.scope),
         ask = Map.put(ask, :labels, labels),
         {:ok, found} <- store(caller.scope, {:reachable, caller.scope, turn(caller), ask}),
         do: {:ok, {:listed, found, labels}}
  end

  defp answer(caller, "message_session", arguments) do
    with {:ok, ask} <- writing(arguments),
         from = Map.put(turn(caller), :binding, Grant.keep(caller.scope)),
         {:ok, sent} <- store(caller.scope, {:send, caller.scope, from, ask}) do
      Enum.each(sent.points, &Telemetry.message/1)
      :ok = Activity.look(caller.scope.opts)
      # The caller's row now names the session it waits for, or the other's no
      # longer names this one.
      if ask.reply or sent.answered,
        do: :ok = Activity.announce(caller.scope, {:coding_index, caller.scope.executor_id})

      {:ok, {:sent, sent, ask.reply}}
    end
  end

  # An agent that did its part of an item often calls the item done, so a tick
  # says how much of it is, and one with work left asks the home nothing.
  defp answer(_caller, "project_backlog", %{"action" => "tick", "state" => "work_left"}),
    do: {:ok, {:said, {"The item stays open until all of it is done.", false}}}

  # The store names the session's project, never the agent.
  defp answer(caller, "project_backlog", arguments) do
    with {:ok, ask} <- backlog(arguments),
         {:ok, session} <- itself(caller),
         ask = Map.merge(ask, Map.put(session, "id", Protocol.id())),
         {:ok, answer} <- Backlog.ask(caller.scope, ask),
         do: {:ok, {:said, answer}}
  end

  defp itself(%{scope: scope, task_id: id} = caller) do
    names = {:catalog, {:names, scope, [id]}}

    case MachineStore.operation(names, server: scope.store) do
      {:ok, %{^id => %{project_id: project, title: title}}} when is_binary(project) ->
        session = %{
          "task_id" => id,
          "turn_id" => caller.turn_id,
          "title" => title || "",
          "agent" => caller.agent
        }

        {:ok, %{"project_id" => project, "session" => session}}

      {:ok, _in_no_project} ->
        {:error, :no_project}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp turn(caller), do: Map.take(caller, [:task_id, :turn_id])
  defp store(scope, op), do: MachineStore.operation({:message, op}, server: scope.store)

  # --- arguments ------------------------------------------------------------------

  defp listing(%{} = arguments) do
    query = arguments["query"]
    limit = Map.get(arguments, "limit", @rows)

    cond do
      not (is_nil(query) or is_binary(query)) ->
        {:error, {:argument, "`query` is text."}}

      is_binary(query) and byte_size(query) > @query_bytes ->
        {:error, {:argument, "`query` is too long."}}

      limit not in 1..@most_rows ->
        {:error, {:argument, "`limit` is a whole number from 1 to #{@most_rows}."}}

      true ->
        {:ok, %{query: query, limit: limit}}
    end
  end

  defp listing(_other), do: {:error, {:argument, "The arguments are an object."}}

  defp writing(%{"session" => to, "message" => text, "reply" => reply})
       when is_binary(to) and is_binary(text) and is_boolean(reply),
       do: {:ok, %{to: to, text: text, reply: reply}}

  defp writing(_other),
    do:
      {:error,
       {:argument,
        "`session` and `message` are text and `reply` is true or false, all three given."}}

  # What each action needs is the home's to say, in the words of a list.
  defp backlog(%{"action" => action} = arguments) when action in ~w(read add tick) do
    text = arguments["text"]
    note = arguments["note"]
    number = arguments["number"]

    cond do
      not (is_nil(text) or is_binary(text)) or not (is_nil(note) or is_binary(note)) ->
        {:error, {:argument, "`text` and `note` are text."}}

      not (is_nil(number) or is_integer(number)) ->
        {:error, {:argument, "`number` is a whole number."}}

      action == "tick" and arguments["state"] != "finished" ->
        {:error,
         {:argument,
          "`state` says how much of the whole item is done: \"finished\" or \"work_left\"."}}

      true ->
        {:ok, %{"op" => action, "text" => text, "note" => note, "n" => number}}
    end
  end

  defp backlog(_other),
    do: {:error, {:argument, "`action` is \"read\", \"add\" or \"tick\"."}}

  # --- words ----------------------------------------------------------------------

  defp worded(_name, {:ok, {:listed, found, labels}}) do
    rows = Enum.map(found.rows, &listed(&1, labels))
    {Jason.encode!(more(%{sessions: rows}, found.more), pretty: true), false}
  end

  defp worded(_name, {:ok, {:sent, %{answered: true} = sent, _reply}}),
    do: {"Sent to #{whom(sent)} as the answer to #{answered(sent.unanswered)}", false}

  defp worded(_name, {:ok, {:sent, sent, reply}}) do
    waits = if reply, do: " " <> answer_words(), else: ""
    {"Sent to #{whom(sent)}. #{standing(sent.standing)}#{waits}", false}
  end

  defp worded(_name, {:ok, {:said, answer}}), do: answer
  defp worded(name, {:error, reason}), do: {refusal(name, reason), true}

  # A turn can take in several messages of one session, and each waits for an
  # answer of its own.
  defp answered(0), do: "the message it sent you."

  defp answered(1), do: "the first of its messages that waited. 1 more of them waits" <> own()
  defp answered(n), do: "the first of its messages that waited. #{n} more of them wait" <> own()
  defp own, do: " for your answer: send each its own, in the order they came."

  defp whom(%{target: target}), do: "“#{target.title}” (#{target.task_id})"

  defp more(page, 0), do: page

  defp more(page, n),
    do:
      Map.put(
        page,
        :more,
        "#{n} more match. Name words in `query`, or a higher `limit`, to see others."
      )

  defp listed(row, labels) do
    %{
      session: row.task_id,
      title: row.title,
      agent: row.agent,
      project: labels[row.project_id],
      folder: row[:folder_name],
      branch: row.git && row.git.branch,
      state: state(row),
      last_worked: row.updated_at |> DateTime.from_unix!() |> DateTime.to_iso8601()
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp state(%{holder: "external"}), do: "open in another app, so it takes no message"
  defp state(%{activity: "open_elsewhere"}), do: "open in another app, so it takes no message"
  defp state(%{activity: "running"}), do: "working"
  defp state(%{activity: "stopping"}), do: "stopping"
  defp state(%{activity: "needs_answer"}), do: "waiting for the person's answer"
  defp state(%{activity: "idle"}), do: "idle"

  defp standing(:idle), do: "It starts on it now."
  defp standing(:running), do: "It is working and takes it in as it goes on."

  defp standing({:waits, "owner_stop"}),
    do: "The person stopped that session, so it takes the message when they go on there."

  defp standing({:waits, why}), do: "It waits #{until(why)}."

  defp until("needs_input"), do: "until the person answers that session's question"
  defp until("turn_active"), do: "until that session's turn is over"
  defp until("external_writer"), do: "until that session is closed in the other app"

  defp until(folder) when folder in ["workspace_locked", "workspace_busy_elsewhere"],
    do:
      "until that session's folder is free: one agent at a time works in a folder, this session " <>
        "included"

  defp answer_words do
    "Its answer comes by itself as your next message. Do not wait or check for it: if you cannot go " <>
      "on without it, say so and end your turn."
  end

  defp refusal(_name, {:argument, sentence}), do: "Nothing was done. " <> sentence

  defp refusal(_name, {:several, rows}) do
    named =
      Enum.map_join(rows, "\n", fn row ->
        "- #{row.task_id}: #{row.agent}, folder #{row[:folder_name]}, " <>
          "last worked #{row.updated_at |> DateTime.from_unix!() |> DateTime.to_iso8601()}"
      end)

    "Nothing was sent: several sessions have this title. Name one by its ID:\n" <> named
  end

  defp refusal(_name, reason) when reason in [:turn_over, :inactive],
    do: "Nothing was done: this turn has yet to start, or is stopping or over."

  defp refusal(_name, :unknown_session),
    do:
      "Nothing was sent: no session has that ID or exact title. list_sessions shows the ones there are."

  defp refusal(_name, :own_session), do: "Nothing was sent: that is this session itself."

  defp refusal(_name, :folder_not_approved),
    do: "Nothing was sent: the person has not approved that session's folder in Fermix."

  defp refusal(_name, :archived), do: "Nothing was sent: that session is archived."

  defp refusal(_name, :open_elsewhere),
    do: "Nothing was sent: that session is open in another app, such as a terminal."

  defp refusal(_name, :message_too_long),
    do: "Nothing was sent: the message is longer than 32 KB. Shorten it."

  defp refusal(_name, :empty_message), do: "Nothing was sent: the message is empty."

  defp refusal(_name, :too_many_waiting),
    do: "Nothing was sent: 20 messages already wait for that session."

  defp refusal(_name, :too_many_from_turn),
    do: "Nothing was sent: 10 messages of this turn still wait to be read."

  defp refusal(_name, :exchange_limit) do
    "Nothing was sent: your sessions have sent each other 20 messages in a row without a word from " <>
      "the person. Tell the person where this stands and what you would send next, and end your turn."
  end

  defp refusal(_name, reason) when reason in [:cli_unavailable, :agent_not_set_up],
    do: "Nothing was sent: that session's coding agent is not set up on this computer."

  defp refusal(_name, reason) when reason in [:folder_unavailable, :folder_unreadable],
    do: "Nothing was sent: that session's folder is gone or cannot be read."

  defp refusal(_name, :no_project),
    do: "Nothing was done: this session's folder is in no project that Fermix keeps a list for."

  defp refusal(_name, :home_silent),
    do:
      "The person's Fermix did not answer in time, so this may not have been done. Go on with " <>
        "your work, and read the list once more before you end your turn."

  # A send the store did not answer in time can still have been written.
  defp refusal(name, reason) do
    Logger.warning("Coding tool #{name} failed: #{inspect(reason)}")

    if name == "message_session" and Protocol.uncertain?(reason),
      do: "Fermix could not tell whether this was sent. Do not send it again: tell the person.",
      else: "Nothing was done: Fermix could not do this now."
  end
end
