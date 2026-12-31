defmodule FermixCore.Coding.Executor.Recap do
  @moduledoc """
  Asks one session's agent for a recap of the whole session. A temporary copy
  of the session is asked the same question whichever agent it is
  (`Executor.RecapQuestion`), on the model the session uses: Claude Code as a
  question beside its session (`ClaudeHost.aside/4`), Codex in an ephemeral
  fork. The copy may run nothing, neither CLI saves it, and the session's own
  file is only read.

  The provider still holds most of a session shortly after its last turn, so
  the copy keeps what the CLI sent for it the same: its model, its tools and
  its instructions. What would act outside the copy is off, its hooks, its
  notifications and its MCP servers.
  """
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Executor.RecapQuestion
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Recap
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Harness.Vendors

  # What an ask takes beside its answer at the most: the looks before it, and its
  # CLI's start and end. The answer has the rest of what the store gives an ask.
  # Long sessions' answers were cut at a minute and a half, each paid for and
  # lost, so that is far more.
  @around_s 300
  # How many lines Codex's answer may take: it streams what it thinks and says in
  # small parts.
  @answer_lines 65_536
  # A Codex session's file can say its turn still runs. One that has written
  # nothing for this long has stopped, or waits on one long command.
  @running_s 1_800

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

  @type tokens :: %{
          input: non_neg_integer(),
          cached: non_neg_integer(),
          output: non_neg_integer()
        }
  @type answer :: %{
          text: String.t(),
          next_step: String.t() | nil,
          settled: [String.t()],
          branch: String.t() | nil,
          outcome: String.t() | nil,
          model: String.t() | nil,
          tokens: tokens()
        }

  @doc """
  The session's recap, or why there is none. It is `:later` while the session's
  agent is still at work in its own terminal, or a change to its folder's
  startup files waits for a review, since the copy starts a CLI there: looked
  at before any CLI starts, as a review can wait for days, and once more right
  before the copy does. Whoever else works in the folder holds nothing back: a
  copy writes nothing. The question carries what the agent
  wrote before (`job.last`). `:recap_unsupported` is a CLI too old to give one,
  whatever the session. `:recap_timeout` is an agent that took the question and
  had not answered when its time was over.
  """
  @spec ask(map(), Recaps.job(), keyword()) :: {:ok, answer()} | :later | {:error, term()}
  def ask(%{store: _, executor_id: _} = s, %{agent: agent, native_id: id} = job, opts)
      when is_binary(id) and is_list(opts) do
    harness = Harnesses.fetch!(agent)
    opts = Keyword.put_new(opts, :answer_ms, (Recaps.asking_s() - @around_s) * 1_000)

    with :ok <- on_its_model(job),
         {:ok, last} <- Recap.from_kept(job.last),
         {:ok, exe} <- Vendors.binary(agent, opts),
         :ok <- reviewed(s, job),
         {:ended, outcome} <- outcome(harness, s, job, opts),
         :ok <- reviewed(s, job),
         {:ok, said} <- answered(job, exe, RecapQuestion.ask(last), opts),
         {:ok, recap} <- RecapQuestion.read(said.text) do
      facts = %{outcome: outcome, branch: branch(job, opts)}
      {:ok, said |> Map.take([:model, :tokens]) |> Map.merge(recap) |> Map.merge(facts)}
    end
  end

  # Claude Code's copy keeps the session's model unasked. Codex starts one that
  # names none on the account's default, which can be a far dearer one.
  defp on_its_model(%{agent: "codex", model: nil}), do: {:error, :unknown_model}
  defp on_its_model(_job), do: :ok

  defp reviewed(s, job) do
    case ConfigReview.before_launch(s, job.root || job.cwd) do
      {:error, :vendor_config_changed} -> :later
      answer -> answer
    end
  end

  # How the last turn ended is Fermix's to know for a turn it ran. A turn of a
  # terminal is read from its session's file. A harness that can be asked who is at work
  # in its sessions says that too, so a turn that ended nowhere and that no app works on
  # was cut off. Where it cannot be asked, or cannot tell of this one, the turn is waited
  # for until its session has long been quiet.
  defp outcome(_harness, _s, %{outcome: known}, _opts) when is_binary(known),
    do: {:ended, known}

  defp outcome(harness, s, job, opts) do
    if Harnesses.can?(harness.name(), :holds),
      do: asked(harness, s, job, opts),
      else: quiet(job, opts)
  end

  defp asked(harness, s, %{native_id: id} = job, opts) do
    read_at = System.os_time(:second)

    with {:ok, %{held: held}} <- harness.holds(opts),
         :ok <- taken(harness, s, {held, read_at}) do
      case Map.get(held, id, :free) do
        :working -> :later
        rests when rests in [:quiet, :free] -> {:ended, written(job, "interrupted", opts)}
        _untold -> quiet(job, opts)
      end
    end
  end

  defp quiet(%{quiet_s: quiet} = job, opts) do
    case written(job, :running, opts) do
      :running when quiet < @running_s -> :later
      :running -> {:ended, nil}
      outcome -> {:ended, outcome}
    end
  end

  # No app may have a session open, so this is when a hold that ended is seen.
  defp taken(harness, s, held) do
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)
    source = Map.put(Map.take(s, [:home, :owner, :executor_id]), :vendor, harness.name())
    Shown.take(source, held, s.store, registry)
  end

  defp written(job, running, opts) do
    case NativeEvidence.read(job, nil, opts) do
      {:ok, %{outcome: :running}} -> running
      {:ok, %{outcome: outcome}} -> outcome
      {:error, _unverified} -> nil
    end
  end

  defp branch(%{root: root}, opts) when is_binary(root) do
    case Changes.branch(root, opts) do
      {:ok, name} -> name
      {:error, _no_repository} -> nil
    end
  end

  defp branch(_job, _opts), do: nil

  defp answered(%{agent: "claude"} = job, exe, question, opts),
    do: ClaudeHost.aside(job, exe, question, opts)

  defp answered(%{agent: "codex"} = job, exe, question, opts) do
    limit = Keyword.fetch!(opts, :answer_ms)
    session = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(2, 1) + limit)

    with {:ok, conn} <- CodexRPC.open(exe, session) do
      try do
        copied(conn, job, question, limit)
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp copied(conn, job, question, limit) do
    with {:ok, servers, conn} <- servers(conn, job.cwd),
         {:ok, %{"thread" => %{"id" => copy} = thread} = forked, conn} <-
           CodexRPC.call(conn, 3, "thread/fork", fork(job, servers)),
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

  defp fork(job, servers) do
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
