defmodule FermixCore.Coding.Executor.CodexHost do
  @moduledoc """
  Ask Codex, through an app server of its own, which models and settings apply on the
  executor, name a session in Codex itself, and ask a copy of one a question. None of them
  sends a user message to a session. It says too what a session of it is told. `CodexRPC` speaks the protocol.
  """
  require Logger

  alias FermixCoding.Text
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.SessionNote
  alias FermixCore.Harness.Vendors

  @model_pages 5
  # The local calls of `facts/3` after initialize: its two config reads, its modes and its skills. Every
  # model page may come from the network.
  @local 4
  # A version: one `-`-separated segment of a model's id that is digits and dots, such as
  # `6`, `6.2` or `5.6.1` (`overflow/1`).
  @version_segment ~r/\A[0-9]+(?:\.[0-9]+)*\z/
  # The tier Codex's `/fast` runs a model on, by its ID, and the words the owner's own
  # settings have for it when it is on.
  @fast_tier "priority"
  @fast_settings ["fast", @fast_tier]
  # The longest line Codex has on a tier that an app is told.
  @note_bytes 200
  # How many lines the answer to a question may take: Codex streams what it thinks and says
  # in small parts.
  @answer_lines 65_536

  # Nothing of the owner's may act for a copy.
  @quiet %{
    "notify" => [],
    "web_search" => "disabled",
    "features.hooks" => false,
    "features.apps" => false,
    "features.plugins" => false,
    "features.shell_tool" => false,
    "features.unified_exec" => false
  }

  # Codex runs a command in a sandbox that blocks both the network and the
  # keychain, where Claude Code keeps its login on a Mac.
  @claude_installed """
  Claude Code is installed on this computer as the `claude` command. When the person asks for \
  Claude, run it yourself: `claude -p "<what to do>"`, adding `--model` when they name one. It \
  needs its own login and the network, so ask from the start to run it outside your sandbox. It \
  sees the project but not this conversation, so tell it what it needs to know. It can work for \
  many minutes: wait until it ends before you answer. Do not use it unless the person asks.\
  """

  @doc """
  What Fermix tells a session of Codex's (`SessionNote`): that Claude Code is there to
  ask, when it is, and of the person's other sessions.
  """
  @spec note(keyword()) :: String.t() | nil
  def note(opts) when is_list(opts) do
    installed = if Vendors.available?("claude", opts), do: [@claude_installed], else: []
    SessionNote.tell(installed, opts)
  end

  @doc """
  What Codex says of itself in the folder of `task`: its models, its settings there, what an
  administrator allows, whether a turn can be run in its plan mode (`plan_mode`) and the skills
  a message there can be given.
  """
  @spec facts(Path.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def facts(exe, %{cwd: cwd} = task, opts)
      when is_binary(exe) and is_binary(cwd) and is_list(opts) do
    session = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(@local, @model_pages))

    case CodexRPC.open(exe, session) do
      {:ok, conn} ->
        try do
          information(conn, task)
        after
          CodexRPC.close(conn)
        end

      {:error, reason} ->
        {:error, {"open", reason}}
    end
  end

  defp information(conn, task) do
    with {:ok, %{"config" => config}, conn} <-
           step(
             "config read",
             CodexRPC.call(conn, 2, "config/read", %{cwd: task.cwd, includeLayers: false})
           ),
         {:ok, %{"requirements" => requirements}, conn}
         when is_nil(requirements) or is_map(requirements) <-
           step("requirements read", CodexRPC.call(conn, 3, "configRequirements/read", %{})),
         {:ok, models, conn} <- models(conn, nil, @model_pages, []),
         {:ok, plans?, conn} <- step("modes read", plan_mode(conn)) do
      values =
        Map.take(
          config,
          ~w(approval_policy approvals_reviewer sandbox_mode model_provider model model_reasoning_effort sandbox_workspace_write)
        )

      policy =
        Map.take(
          requirements || %{},
          ~w(allowedApprovalPolicies allowedSandboxModes allowedPermissionProfiles autoReview)
        )

      {:ok,
       %{
         models: overflow(models),
         default_model: config["model"],
         config: values,
         requirements: policy,
         plan_mode: plans?,
         fast: config["service_tier"] in @fast_settings
       }
       |> Map.merge(skills(conn, task.cwd))}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, {"settings answer", :unreadable_answer}}
    end
  end

  # Codex marks its modes as experimental, and one from before them does not know the
  # question, which is an answer: it has none.
  defp plan_mode(conn) do
    with {:ok, answer, next} <- CodexRPC.ask(conn, 4, "collaborationMode/list", %{}),
         do: {:ok, plans?(answer), next}
  end

  defp plans?(%{"data" => modes}) when is_list(modes),
    do: Enum.any?(modes, &match?(%{"mode" => "plan"}, &1))

  defp plans?(_refused_or_another), do: false

  # A failed exchange names its step for the log (`Provider`).
  defp step(name, {:error, reason}), do: {:error, {name, reason}}
  defp step(_name, result), do: result

  defp models(_, _, 0, _), do: {:error, :model_limit}

  defp models(conn, cursor, left, prior) do
    args = %{limit: 50, includeHidden: false, cursor: cursor}

    case CodexRPC.call(conn, 10 + left, "model/list", args) do
      {:ok, %{"data" => rows} = page, next} when is_list(rows) and length(rows) <= 50 ->
        options =
          for %{"model" => name, "displayName" => label} = model <- rows,
              is_binary(name) and is_binary(label),
              model["hidden"] != true,
              do: choice(model)

        all = prior ++ options

        if page["nextCursor"],
          do: models(next, page["nextCursor"], left - 1, all),
          else: {:ok, all, next}

      _ ->
        {:error, :models_unavailable}
    end
  end

  defp choice(model) do
    efforts =
      for %{"reasoningEffort" => value} <- model["supportedReasoningEfforts"] || [],
          is_binary(value),
          do: value

    %{
      model: model["model"],
      label: model["displayName"],
      efforts: efforts,
      default: model["isDefault"] == true
    }
    |> Map.merge(fast(model["serviceTiers"]))
  end

  # A model that can be run faster has that tier among its own, with Codex's line on what it
  # gives and costs.
  defp fast(tiers) when is_list(tiers) do
    case Enum.find(tiers, &match?(%{"id" => @fast_tier}, &1)) do
      nil -> %{}
      tier -> %{fast: noted(tier["description"])}
    end
  end

  defp fast(_none), do: %{}

  defp noted(line) when is_binary(line) and line != "", do: %{note: Text.cut(line, @note_bytes)}
  defp noted(_none), do: %{}

  # The skills that are on in the folder, in Codex's order. It is the last that is asked, and
  # whatever comes of it the menus stand: one that refuses the question, as a Codex from before
  # it does, or fails at it has no list to keep, and runs turns as ever.
  defp skills(conn, cwd) do
    case CodexRPC.call(conn, 5, "skills/list", %{cwds: [cwd]}) do
      {:ok, %{"data" => [%{"skills" => rows}]}, _conn} when is_list(rows) ->
        %{commands: Commands.kept("codex", on(rows))}

      {:ok, _other, _conn} ->
        unlisted("an answer it cannot read")

      {:error, reason} ->
        unlisted(unanswered(reason))
    end
  end

  defp unlisted(answer) do
    Logger.warning("Code has no list of Codex's skills: it got #{answer}")
    %{}
  end

  # A reason can hold what Codex wrote, so the log has a word of Fermix's for each.
  defp unanswered(:rpc_rejected), do: "a refusal"
  defp unanswered(:rpc_timeout), do: "no answer in time"
  defp unanswered(:unexpected_request), do: "a question of its own"
  defp unanswered(_reason), do: "no answer"

  defp on(rows) do
    for %{"name" => name, "path" => path, "enabled" => true} = row <- rows, is_binary(path) do
      %{
        name: name,
        description: about(row),
        kind: "skill",
        source: row["scope"],
        sign: "$",
        path: path
      }
    end
  end

  # What a skill says of itself in short, where it does, now or the way it did before.
  defp about(%{"interface" => %{"shortDescription" => line}}) when is_binary(line), do: line
  defp about(%{"shortDescription" => line}) when is_binary(line), do: line
  defp about(row), do: row["description"]

  @doc """
  What a turn is given beside `text` to run a skill: the skill by its name and file, where the
  text still says its name as Codex's own screen writes it. A message that was changed to say
  it no more is words alone.
  """
  @spec skill(Commands.entry(), String.t()) :: map()
  def skill(%{name: name, path: path}, text) when is_binary(text) do
    said = ~r/(?<![\w$])\$#{Regex.escape(name)}(?![\w-]|:\w)/u
    if text =~ said, do: %{skill: %{name: name, path: path}}, else: %{}
  end

  @doc """
  Codex's model rows, each marked `overflow`, drawn under More models,
  unless it is the newest version of its line, wherever Codex lists it. A
  row's line is its id with its one version segment taken out, so
  `gpt-6.3-astra` and `gpt-6.2-astra` share the line `gpt--astra` and the
  second is overflow. Versions compare as numbers, part by part, so `6.10`
  is above `6.9`; of equal ones the first listed stays on top. An id with
  no version segment, more than one, or nothing but a version has no line,
  and is never overflow.
  """
  @spec overflow([map()]) :: [map()]
  def overflow(rows) when is_list(rows) do
    lined =
      Enum.with_index(rows, fn %{model: id} = row, at when is_binary(id) ->
        {row, at, line(id)}
      end)

    newest = Enum.reduce(lined, %{}, &newest/2)
    for {row, at, found} <- lined, do: Map.put(row, :overflow, older?(found, at, newest))
  end

  # Each line's newest row: its highest version, the first listed of equal ones.
  defp newest({_row, _at, nil}, lines), do: lines

  defp newest({_row, at, {line, version}}, lines) do
    case lines do
      %{^line => {best, _at}} when best >= version -> lines
      _ -> Map.put(lines, line, {version, at})
    end
  end

  defp older?(nil, _at, _lines), do: false
  defp older?({line, _version}, at, lines), do: elem(Map.fetch!(lines, line), 1) != at

  # An id's line and version, nil unless it has exactly one version segment
  # and a name beside it.
  defp line(id) do
    segments = String.split(id, "-")
    name = Enum.map_join(segments, "-", &if(version_segment?(&1), do: "", else: &1))

    with [version] <- Enum.filter(segments, &version_segment?/1),
         true <- String.trim(name, "-") != "" do
      {name, number(version)}
    else
      _ -> nil
    end
  end

  defp version_segment?(segment), do: Regex.match?(@version_segment, segment)

  # A version's parts as numbers, trailing zeros dropped so `6.0` equals
  # `6`: two such lists compare part by part.
  defp number(version) do
    version
    |> String.split(".")
    |> Enum.map(&String.to_integer/1)
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == 0))
    |> Enum.reverse()
  end

  @doc "Name the thread of `session` `title`, from an app server that opens no session."
  @spec rename(map(), Path.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def rename(%{native_id: id}, exe, title, opts)
      when is_binary(id) and is_binary(exe) and is_binary(title) and is_list(opts) do
    case CodexRPC.open(exe, Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(1))) do
      {:ok, conn} ->
        try do
          set_name(conn, id, title)
        after
          CodexRPC.close(conn)
        end

      {:error, reason} ->
        {:error, {"open", reason}}
    end
  end

  defp set_name(conn, id, title) do
    case CodexRPC.call(conn, 2, "thread/name/set", %{threadId: id, name: title}) do
      {:ok, _, _} -> :ok
      {:error, reason} -> {:error, {"rename", reason}}
    end
  end

  @doc """
  What a session's agent answers `question`, with the whole session in view and on the
  session's own model, asked in an ephemeral fork that Codex saves nowhere. The copy keeps
  what Codex sent for the session the same, so the provider still holds most of it, and
  what would act outside the copy is off. A Codex too old for such a fork has no answer
  (`:recap_unsupported`), and one that has not come within `answer_ms` is `:recap_timeout`.
  """
  @spec aside(map(), Path.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def aside(%{native_id: id, cwd: cwd} = session, exe, question, opts)
      when is_binary(id) and is_binary(cwd) and is_binary(exe) and is_binary(question) and
             is_list(opts) do
    limit = Keyword.fetch!(opts, :answer_ms)
    timed = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(2, 1) + limit)

    with {:ok, conn} <- CodexRPC.open(exe, timed) do
      try do
        copied(conn, session, question, limit)
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp copied(conn, job, question, limit) do
    with {:ok, servers, conn} <- servers(conn, job.cwd),
         {:ok, %{"thread" => %{"id" => copy} = thread} = forked, conn} <-
           CodexRPC.call(conn, 3, "thread/fork", copy_of(job, servers)),
         :ok <- unsaved(thread),
         {:ok, _turn, conn} <- CodexRPC.call(conn, 4, "turn/start", turn(copy, question)) do
      spoken(conn, copy, limit, %{text: nil, model: forked["model"], tokens: tokens(nil)})
    else
      {:ok, _other, _conn} -> {:error, :unverified_cli}
      {:error, reason} -> {:error, reason}
    end
  end

  # A Codex from before `ephemeral` saves the copy as a session of the owner's.
  defp unsaved(%{"ephemeral" => true}), do: :ok
  defp unsaved(_saved), do: {:error, :recap_unsupported}

  # Every MCP server the folder's own settings name, each switched off by name.
  defp servers(conn, cwd) do
    with {:ok, %{"config" => %{} = config}, conn} <-
           CodexRPC.call(conn, 2, "config/read", %{cwd: cwd, includeLayers: false}) do
      {:ok, Map.keys(config["mcp_servers"] || %{}), conn}
    end
  end

  defp copy_of(job, servers) do
    config = Map.new(servers, &{"mcp_servers.#{key(&1)}.enabled", false}) |> Map.merge(@quiet)

    %{
      threadId: job.native_id,
      model: job.model,
      ephemeral: true,
      excludeTurns: true,
      sandbox: "read-only",
      approvalPolicy: "never",
      config: config
    }
  end

  # A server's name with a dot in it is one key of the path, not two.
  defp key(name), do: if(name =~ ~r/\A[A-Za-z0-9_-]+\z/, do: name, else: Jason.encode!(name))

  defp turn(copy, question),
    do: %{threadId: copy, input: [%{type: "text", text: question}], effort: "low"}

  # The copy's last message and its tokens come before its turn's end.
  defp spoken(conn, copy, limit, heard) do
    until = System.monotonic_time(:millisecond) + limit
    listen(conn, copy, until, heard)
  end

  defp listen(conn, copy, until, heard) do
    left = until - System.monotonic_time(:millisecond)

    with true <- left > 0,
         {:ok, news, conn} <- CodexRPC.next(conn, &news(&1, copy), left, @answer_lines) do
      case news do
        {:ended, "completed"} -> said(heard)
        {:ended, _failed} -> {:error, :recap_failed}
        {:used, more} -> listen(conn, copy, until, %{heard | tokens: added(heard.tokens, more)})
        %{text: text} -> listen(conn, copy, until, %{heard | text: text})
      end
    else
      false -> {:error, :recap_timeout}
      {:error, :rpc_timeout} -> {:error, :recap_timeout}
      {:error, reason} -> {:error, reason}
    end
  end

  # The copy may ask for nothing: a request of its own ends it.
  defp news(%{"id" => _, "method" => _}, _copy), do: {:error, :unexpected_request}

  defp news(%{"method" => method, "params" => %{"threadId" => copy} = params}, copy) do
    case {method, params} do
      {"item/completed", %{"item" => %{"type" => "agentMessage", "text" => text}}} ->
        {:done, %{text: text}}

      # `total` counts what the copied session used too, `last` this one request.
      {"thread/tokenUsage/updated", %{"tokenUsage" => %{"last" => %{} = last}}} ->
        {:done, {:used, tokens(last)}}

      {"turn/completed", %{"turn" => %{"status" => status}}} ->
        {:done, {:ended, status}}

      _ ->
        :skip
    end
  end

  defp news(_other, _copy), do: :skip

  defp said(%{text: text} = heard) when is_binary(text), do: {:ok, heard}
  defp said(_nothing), do: {:error, :empty_recap}

  defp added(used, more), do: Map.merge(used, more, fn _kind, one, other -> one + other end)

  defp tokens(%{"inputTokens" => input, "cachedInputTokens" => cached, "outputTokens" => output})
       when is_integer(input) and is_integer(cached) and is_integer(output),
       do: %{input: input, cached: cached, output: output}

  defp tokens(_none), do: %{input: 0, cached: 0, output: 0}
end
