defmodule FermixTestSupport.FakeAgy do
  @moduledoc """
  A stand-in for Antigravity's program, which speaks ACP. One script (`fake_agy.sh`) plays
  what a test wrote for it, and what a test writes is made of the parts here.

  The greeting, the opening, the replies, a command and its approval, a stop, a session
  read back and the list have the shapes and the order the real program had, version 1.6.4,
  recorded on 30 December 2026. So have its thoughts, its questions as a form, a file it
  writes and both of those read back, version 1.6.7, recorded a day later. What it lets its
  client choose, what it says as a choice is set or refused, and when it lists its commands, are
  of 1 January 2027, the same version. Every value in them is invented. The recordings of 31
  December also have a command that ended well and an edit of a file there was, as the tests have
  them. A file it reads, and its asking for that where the file is in no folder of the session,
  are of 1 January too. Read back that day, it said the words of a message again and no picture
  of it. What it counts of its context after each call of a model, and how it ends a turn that
  the owner's plan stopped (`refuses/2`), are of both days. What a test calls built from the
  protocol was in no recording: a form of any other fields, a plan and a picture read back. They
  prove nothing of the real program.

  How it is told of the folders that a session works in beside its own (`folders/1`) was seen on
  1 January too. Its answer says nothing of them.
  """

  @script Path.join(__DIR__, "fake_agy.sh")
  @modes [
    {"default", "Default"},
    {"accept-edits", "Accept edits"},
    {"auto", "Auto"},
    {"plan", "Plan"}
  ]

  @type step ::
          {:hear, String.t()}
          | {:say, map()}
          | {:line, String.t()}
          | {:exit, non_neg_integer()}
          | {:all, [step()]}

  @doc "A launch of the fake that plays `steps`, as a turn of a driver reads one."
  @spec launch(String.t(), [step()], map()) :: map()
  def launch(dir, steps, more \\ %{}) when is_binary(dir) and is_list(steps) and is_map(more) do
    part = Path.join(dir, "part-#{System.unique_integer([:positive])}")
    File.write!(part, Enum.map(steps, &written/1))

    Map.merge(
      %{
        "program" => "/bin/sh",
        "argv" => [@script, part, part <> ".heard"],
        "cwd" => dir,
        "env" => %{"PATH" => "/usr/bin:/bin", "HOME" => "/Users/someone"},
        "mode" => "interactive",
        "driver" => "Elixir.FermixCoding.Acp",
        "reopen" => "resume",
        "denied" => "goes_on"
      },
      more
    )
  end

  @doc "The whole program (`agy.sh`), for whoever starts it as a computer has it."
  @spec program() :: Path.t()
  def program, do: Path.join(__DIR__, "agy.sh")

  defp written({:hear, text}), do: ["hear\t", text, "\n"]
  defp written({:say, message}), do: ["say\t", Jason.encode!(message), "\n"]
  defp written({:line, line}), do: ["say\t", line, "\n"]
  defp written({:exit, status}), do: ["exit\t", Integer.to_string(status), "\n"]
  defp written({:all, steps}), do: Enum.map(steps, &written/1)

  @doc """
  The shell script of a program that greets and, once it was asked for `session` and `then`
  ran, says 17 MB of it. A shell copies that at once and says no line of it by itself.
  """
  @spec flood(Path.t(), String.t(), String.t()) :: String.t()
  def flood(dir, session, then \\ ":")
      when is_binary(dir) and is_binary(session) and is_binary(then) do
    words = String.duplicate("a row of beans ", 4_000)

    said =
      for n <- 1..290 do
        {:say, message} = reply(session, "said-#{n}", words)
        Jason.encode!(message) <> "\n"
      end

    greeting = %{"jsonrpc" => "2.0", "id" => 1, "result" => greeting()}
    File.write!(Path.join(dir, "greeting"), Jason.encode!(greeting) <> "\n")
    File.write!(Path.join(dir, "said"), said)
    "read -r _; cat '#{dir}/greeting'; read -r _; #{then}; cat '#{dir}/said'; read -r _\n"
  end

  @doc "Every line a launch of the fake has heard."
  @spec heard(map()) :: [map()]
  def heard(%{"argv" => [_script, _part, heard]}) do
    if File.exists?(heard),
      do: heard |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1),
      else: []
  end

  @doc """
  The folders that a launch of the fake was told its session works in beside its own, in the
  request that opens it. Nil where no request named a list.
  """
  @spec folders(map()) :: [String.t()] | nil
  def folders(launch) when is_map(launch),
    do: launch |> heard() |> Enum.find_value(& &1["params"]["additionalDirectories"])

  @doc "It hears `method` and answers it."
  @spec answers(String.t(), map()) :: [step()]
  def answers(method, result), do: [hears(method), answer(result)]

  @doc "It hears `method`."
  @spec hears(String.t()) :: step()
  def hears(method), do: {:hear, ~s("method":"#{method}")}

  @doc "It answers the request it heard last."
  @spec answer(map()) :: step()
  def answer(result), do: line_with_id(%{"jsonrpc" => "2.0", "result" => result})

  @doc "It answers the request it heard last with an error."
  @spec fails(integer(), String.t()) :: step()
  def fails(code, words),
    do: line_with_id(%{"jsonrpc" => "2.0", "error" => %{"code" => code, "message" => words}})

  # The ID is one of the program's client, a number, so its place has no quotes.
  defp line_with_id(message) do
    line = message |> Map.put("id", "@ID@") |> Jason.encode!()
    {:line, String.replace(line, ~s("@ID@"), "@ID@")}
  end

  @doc "It greets, with everything the real one reports."
  @spec greets() :: [step()]
  def greets, do: answers("initialize", greeting())

  @doc "What the program answers a greeting, without the capabilities named."
  @spec greeting([String.t()]) :: map()
  def greeting(without \\ []) do
    ways =
      Map.new(~w(resume close load list additionalDirectories fork) -- without, &{&1, %{}})

    %{
      "protocolVersion" => 1,
      "agentCapabilities" => %{
        "loadSession" => "load" not in without,
        "load_session" => "load" not in without,
        "promptCapabilities" => %{"image" => true, "audio" => true, "embeddedContext" => true},
        "sessionCapabilities" => ways,
        "session_capabilities" => ways,
        "mcpCapabilities" => %{"http" => true},
        "auth" => %{"logout" => %{}},
        "_meta" => %{"antigravity" => %{"tier" => true, "turnUsage" => true}}
      },
      "agentInfo" => %{"name" => "Antigravity ACP Server", "version" => "9.9.9"},
      "authMethods" => [
        %{"id" => "oauth-personal", "name" => "Continue", "description" => "Invented"},
        %{"id" => "gemini-api-key", "name" => "A key", "description" => "Invented"}
      ]
    }
  end

  @doc """
  What it answers when it made, opened or copied a session. `now` says which of its options
  stand otherwise than they start (`options/1`).
  """
  @spec opened(String.t(), map()) :: map()
  def opened(session, now \\ %{}) do
    %{
      "sessionId" => session,
      "models" => %{
        "availableModels" => [
          %{"modelId" => "marble-2-high", "name" => "Marble 2 (High)"},
          %{"modelId" => "slate-4-high", "name" => "Slate 4 (High)"}
        ],
        "currentModelId" => "marble-2-high"
      },
      "modes" => %{
        "currentModeId" => now["mode"] || "default",
        "availableModes" =>
          for(
            {id, name} <- @modes,
            do: %{"id" => id, "name" => name, "description" => "Invented"}
          )
      },
      "configOptions" => options(now),
      "_meta" => %{"antigravity" => %{"tier" => %{"name" => "Invented", "id" => "none"}}}
    }
  end

  @doc """
  What it lets its client choose, as it says it with each opening and again after each choice.
  `now` has the value of each option, by its ID, that stands otherwise than it starts.
  """
  @spec options(map()) :: [map()]
  def options(now \\ %{}) when is_map(now) do
    models = [{"marble-2", "Marble 2"}, {"slate-4", "Slate 4"}]
    levels = [{"low", "Low"}, {"medium", "Medium"}, {"high", "High"}, {"xhigh", "Extra"}]

    [
      option("model", "Model", now["model"] || "marble-2", models),
      option("thought_level", "Thinking Level", now["thought_level"] || "high", levels),
      option("mode", "Mode", now["mode"] || "default", @modes)
    ]
  end

  defp option(id, name, value, choices) do
    %{
      "id" => id,
      "name" => name,
      "category" => id,
      "type" => "select",
      "currentValue" => value,
      "options" => for({value, name} <- choices, do: %{"value" => value, "name" => name})
    }
  end

  @doc """
  It hears that its option `id` is to be `value`, and says how every option then stands (`now`),
  as its answer and again unasked. A mode it says in one more way, and the commands it lists
  again, though they are as they were.
  """
  @spec sets(String.t(), String.t(), String.t(), map()) :: [step()]
  def sets(session, id, value, now \\ %{}) do
    options = %{"configOptions" => options(Map.put(now, id, value))}
    moded = if id == "mode", do: [moded(session, value)], else: []

    [hears_choice(session, id, value), answer(options)] ++
      moded ++
      [
        update(session, "config_option_update", options),
        commands(session)
      ]
  end

  defp moded(session, mode),
    do: update(session, "current_mode_update", %{"currentModeId" => mode})

  @doc "It hears that its option `id` is to be `value`."
  @spec hears_choice(String.t(), String.t(), String.t()) :: step()
  def hears_choice(session, id, value) do
    params = Jason.encode!(%{"configId" => id, "sessionId" => session, "value" => value})
    {:hear, ~s("method":"session/set_config_option","params":#{params})}
  end

  @doc "One `session/update` of `session`."
  @spec update(String.t() | nil, String.t(), map()) :: step()
  def update(session, kind, fields) do
    params = %{"sessionId" => session, "update" => Map.put(fields, "sessionUpdate", kind)}
    {:say, %{"jsonrpc" => "2.0", "method" => "session/update", "params" => params}}
  end

  @doc """
  The commands and skills it lists in the session's folder, each by its name and what it is for.
  It says them unasked: once it answered for a session it opened, and again after each choice.
  """
  @spec commands(String.t() | nil, [map()]) :: step()
  def commands(session, listed \\ [%{"name" => "tidy", "description" => "Invented"}]),
    do: update(session, "available_commands_update", %{"availableCommands" => listed})

  @doc "What it says of itself around a turn, of which a turn shows nothing."
  @spec asides(String.t()) :: [step()]
  def asides(session) do
    [
      commands(session),
      used(session, 1200),
      update(session, "session_info_update", %{"title" => "Plan the herb bed"})
    ]
  end

  @doc "What its context holds by its own count, which it says after each call of a model."
  @spec used(String.t(), integer()) :: step()
  def used(session, tokens),
    do: update(session, "usage_update", %{"used" => tokens, "size" => 9000})

  @doc "One piece of its reply, under the ID it gives a message live and read back."
  @spec reply(String.t(), String.t(), String.t()) :: step()
  def reply(session, id, text),
    do: update(session, "agent_message_chunk", %{"content" => words(text), "messageId" => id})

  @doc "The owner's message, which only a session read back has, and with no ID."
  @spec asked(String.t(), String.t()) :: step()
  def asked(session, text), do: update(session, "user_message_chunk", %{"content" => words(text)})

  @doc "One piece of what it thinks. A session read back has all of one ID in one piece."
  @spec thought(String.t(), String.t(), String.t()) :: step()
  def thought(session, id, text),
    do: update(session, "agent_thought_chunk", %{"content" => words(text), "messageId" => id})

  defp words(text), do: %{"type" => "text", "text" => text}

  @doc """
  It ends the turn. Where a model said the last of it, what its context holds is counted anew
  just before, of the session it was asked for last.
  """
  @spec ends(String.t()) :: step()
  def ends("end_turn"), do: {:all, [used("@SESSION@", 1300), ended("end_turn")]}
  def ends(reason), do: ended(reason)

  defp ended(reason) do
    counts = %{"inputTokens" => 1100, "outputTokens" => 100, "totalTokens" => 1200}
    answer(%{"stopReason" => reason, "usage" => counts})
  end

  @doc """
  It ends a turn that the owner's plan stopped: in words of its own, of which it counts
  nothing, and as it ends one that went well.
  """
  @spec refuses(String.t(), String.t()) :: [step()]
  def refuses(session, id) do
    [
      reply(session, id, "The garden is closed for today. It opens in the morning."),
      answer(%{"stopReason" => "end_turn"})
    ]
  end

  @doc "All it says of a command, as each of its updates says it again."
  @spec command(String.t(), String.t(), map()) :: map()
  def command(id, line, more \\ %{}) do
    input = %{"CommandLine" => line, "WaitMsBeforeAsync" => 4000, "toolSummary" => "Water"}

    Map.merge(
      %{
        "toolCallId" => id,
        "name" => "run_command",
        "args" => input,
        "kind" => "execute",
        "status" => "in_progress",
        "title" => line,
        "rawInput" => input
      },
      more
    )
  end

  @doc "How a command ended: its status and what it printed."
  @spec printed(String.t(), String.t()) :: map()
  def printed(status, text) do
    %{
      "status" => status,
      "rawOutput" => %{"output" => text, "exit_code" => if(status == "failed", do: -1, else: 0)},
      "content" => [%{"type" => "content", "content" => words(text)}]
    }
  end

  @doc "All it says of a file it reads, as each of its updates says it again."
  @spec reads(String.t(), String.t(), map()) :: map()
  def reads(id, path, more \\ %{}) do
    input = %{"Path" => path}

    Map.merge(
      %{
        "toolCallId" => id,
        "name" => "read_file",
        "args" => input,
        "kind" => "read",
        "status" => "in_progress",
        "title" => "File #{Path.basename(path)}",
        "locations" => [%{"path" => path}],
        "rawInput" => input
      },
      more
    )
  end

  @doc """
  The path of the first file that the message names after its words, for a part that is written
  before there is one: as the message names it, or (`:real`) with every link on the way to the
  file followed. The program of 1 January names a file the second way where it asks to read it
  and in what it says of the call just before, and the first way in all else it says of it.
  """
  @spec attached(:named | :real) :: String.t()
  def attached(how \\ :named)
  def attached(:named), do: "@FILE@"
  def attached(:real), do: "@REAL@"

  @doc "All it says of a file it writes, as each of its updates says it again."
  @spec writes(String.t(), String.t(), String.t(), map()) :: map()
  def writes(id, path, text, more \\ %{}) do
    input = %{"Content" => text, "Overwrite" => true, "Path" => path}

    Map.merge(
      %{
        "toolCallId" => id,
        "name" => "write_file",
        "args" => input,
        "kind" => "edit",
        "status" => "in_progress",
        "title" => "File #{Path.basename(path)}",
        "locations" => [%{"path" => path}],
        "rawInput" => input
      },
      more
    )
  end

  @doc """
  All it says of a file that it writes for the owner to read, in a folder of its own: as
  `writes/4`, with a note that says whether it asks for the owner's word, as its plan does.
  """
  @spec notes(String.t(), String.t(), String.t(), boolean(), map()) :: map()
  def notes(id, path, text, asks?, more \\ %{}) do
    about = %{"RequestFeedback" => asks?, "Summary" => "For the owner", "UserFacing" => true}
    call = writes(id, path, text, more)

    call
    |> put_in(["args", "ArtifactMetadata"], about)
    |> put_in(["rawInput", "ArtifactMetadata"], about)
  end

  @doc "What it adds to that as it asks for the write, and once the file is there."
  @spec wrote(String.t(), String.t()) :: map()
  def wrote(path, text),
    do: %{"content" => [%{"type" => "diff", "path" => path, "newText" => text}]}

  @doc "All it says of the call by which it asks the owner `questions`, each with its answers."
  @spec questions(String.t(), [{String.t(), [String.t()]}], map()) :: map()
  def questions(id, questions, more \\ %{}) do
    asked =
      for {text, options} <- questions,
          do: %{"question" => text, "options" => options, "is_multi_select" => false}

    Map.merge(
      %{
        "toolCallId" => id,
        "name" => "ask_question",
        "args" => %{"questions" => asked},
        "kind" => "other",
        "status" => "pending",
        "title" => "Run ask_question",
        "rawInput" => %{"questions" => asked}
      },
      more
    )
  end

  @doc """
  The form of those questions, right after that call: two fields for each, its answers and
  room for another, and none of them named as required.
  """
  @spec questionnaire(String.t(), String.t(), String.t(), [{String.t(), [String.t()]}]) :: step()
  def questionnaire(session, id, call, questions) do
    fields =
      for {{text, options}, n} <- Enum.with_index(questions, 1),
          field <- [
            {"q#{n}", %{"type" => "string", "title" => text, "oneOf" => numbered(options)}},
            {"q#{n}_other",
             %{
               "type" => "string",
               "title" => "Other",
               "description" => "Optional free-form answer to: #{text}"
             }}
          ],
          do: field

    request(id, "elicitation/create", %{
      "sessionId" => session,
      "toolCallId" => call,
      "mode" => "form",
      "message" => "The agent has #{length(questions)} questions.",
      "requestedSchema" => %{"type" => "object", "properties" => Map.new(fields)}
    })
  end

  defp numbered(options) do
    for {option, n} <- Enum.with_index(options, 1),
        do: %{"const" => Integer.to_string(n), "title" => option}
  end

  @doc "It asks for the owner's approval of a call. Its request's ID is a text."
  @spec asks(String.t(), String.t(), map(), [map()] | nil) :: step()
  def asks(session, id, call, options \\ nil) do
    options =
      options ||
        [
          %{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"},
          %{"optionId" => "deny", "name" => "Deny", "kind" => "reject_once"}
        ]

    call = Map.put(call, "sessionUpdate", "tool_call")
    params = %{"sessionId" => session, "toolCall" => call, "options" => options}
    request(id, "session/request_permission", params)
  end

  @doc "It asks the owner to fill in a form with fields of any kind. Built from the protocol."
  @spec form(String.t(), String.t(), String.t(), map()) :: step()
  def form(session, id, message, schema) do
    params = %{
      "mode" => "form",
      "sessionId" => session,
      "message" => message,
      "requestedSchema" => Map.put(schema, "type", "object")
    }

    request(id, "elicitation/create", params)
  end

  @doc "It asks its client for something."
  @spec request(String.t() | integer(), String.t(), map()) :: step()
  def request(id, method, params),
    do: {:say, %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}}

  @doc "It says something its client need not answer."
  @spec notifies(String.t(), map()) :: step()
  def notifies(method, params),
    do: {:say, %{"jsonrpc" => "2.0", "method" => method, "params" => params}}

  @doc "One row of its list of sessions."
  @spec row(String.t(), String.t(), String.t(), String.t()) :: map()
  def row(id, cwd, title, at),
    do: %{"sessionId" => id, "cwd" => cwd, "title" => title, "updatedAt" => at}
end
