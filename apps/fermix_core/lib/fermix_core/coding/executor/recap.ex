defmodule FermixCore.Coding.Executor.Recap do
  @moduledoc """
  Asks one session's agent for a recap of the whole session. A temporary copy
  of the session is asked, on the model the session uses: Claude Code by its
  own `/recap` (`ClaudeHost.recap/3`), Codex by a question of Fermix's to an
  ephemeral fork. The copy may run nothing, neither CLI saves it, and the
  session's own file is only read.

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
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Recap
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Harness.Vendors

  # How long Codex may think and answer, once it took the question, and how many
  # lines that may take: it streams what it thinks and says in small parts.
  @answer_ms 90_000
  @answer_lines 65_536
  # A Codex session's file can say its turn still runs. One that has written
  # nothing for this long has stopped, or waits on one long command.
  @running_s 1_800

  @question "Write a recap of this whole session for someone who comes back to it later: what " <>
              "it is about, what is finished, and what is still open or failed. Use only what " <>
              "happened in this session. At most 80 words of plain text. As next_action, give " <>
              "the agreed next step or the question that waits for an answer, or null when " <>
              "there is none. This request brought settings of its own, such as a workspace that " <>
              "can only be read: they are no part of the session, so leave them out. Use no tools."
  @schema %{
    type: "object",
    properties: %{summary: %{type: "string"}, next_action: %{type: ["string", "null"]}},
    required: ["summary", "next_action"],
    additionalProperties: false
  }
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
  copy writes nothing. `:recap_unsupported` is a CLI too old to give one,
  whatever the session.
  """
  @spec ask(map(), Recaps.job(), keyword()) :: {:ok, answer()} | :later | {:error, term()}
  def ask(%{store: _, executor_id: _} = s, %{agent: agent, native_id: id} = job, opts)
      when agent in ~w(claude codex) and is_binary(id) and is_list(opts) do
    with :ok <- on_its_model(job),
         {:ok, exe} <- Vendors.binary(agent, opts),
         :ok <- reviewed(s, job),
         {:ended, outcome} <- outcome(s, job, exe, opts),
         :ok <- reviewed(s, job),
         {:ok, said} <- answered(job, exe, opts),
         {:ok, recap} <- Recap.clean(said.text, said.next_step) do
      facts = %{outcome: outcome, branch: branch(job, opts)}
      {:ok, said |> Map.take([:model, :tokens]) |> Map.merge(recap) |> Map.merge(facts)}
    end
  end

  # Claude Code's copy keeps the session's model unasked. Codex starts one that
  # names none on the account's default, which can be a far dearer one.
  defp on_its_model(%{agent: "codex", model: nil}), do: {:error, :unknown_model}
  defp on_its_model(_job), do: :ok

  defp reviewed(s, job) do
    case ConfigReview.before_copy(s, job.root || job.cwd) do
      {:error, :vendor_config_changed} -> :later
      answer -> answer
    end
  end

  # How the last turn ended is Fermix's to know for a turn it ran. A turn of a
  # terminal is read from its session's file. Claude Code also lists the
  # processes at work in its sessions, so a turn that ended nowhere and that
  # none of them works on was cut off. Codex lists nothing of the kind.
  defp outcome(_s, %{outcome: known}, _exe, _opts) when is_binary(known), do: {:ended, known}

  defp outcome(s, %{agent: "claude", native_id: id} = job, exe, opts) do
    read_at = System.os_time(:second)

    with {:ok, entries} <- ClaudeHost.agents(exe, opts),
         live = ClaudeHost.live(entries),
         :ok <- held(s, live, read_at) do
      if live[id] == :working,
        do: :later,
        else: {:ended, written(job, "interrupted", opts)}
    end
  end

  defp outcome(_s, %{agent: "codex", quiet_s: quiet} = job, _exe, opts) do
    case written(job, :running, opts) do
      :running when quiet < @running_s -> :later
      :running -> {:ended, nil}
      outcome -> {:ended, outcome}
    end
  end

  # No app may have a session open, so this is when a hold that ended is seen.
  defp held(s, live, read_at) do
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)
    Shown.take({s.home, s.owner, s.executor_id}, {live, read_at}, s.store, registry)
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

  defp answered(%{agent: "claude"} = job, exe, opts), do: ClaudeHost.recap(job, exe, opts)

  defp answered(%{agent: "codex"} = job, exe, opts) do
    limit = Keyword.get(opts, :answer_ms, @answer_ms)
    session = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(2, 1) + limit)

    with {:ok, conn} <- CodexRPC.open(exe, session) do
      try do
        copied(conn, job, limit)
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp copied(conn, job, limit) do
    with {:ok, servers, conn} <- servers(conn, job.cwd),
         {:ok, %{"thread" => %{"id" => copy} = thread} = forked, conn} <-
           CodexRPC.call(conn, 3, "thread/fork", fork(job, servers)),
         :ok <- unsaved(thread),
         {:ok, _turn, conn} <- CodexRPC.call(conn, 4, "turn/start", turn(copy)) do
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

  defp turn(copy) do
    %{
      threadId: copy,
      input: [%{type: "text", text: @question}],
      effort: "low",
      outputSchema: @schema
    }
  end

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
        {:ended, "completed"} -> summary(heard)
        {:ended, _failed} -> {:error, :recap_failed}
        {:used, more} -> listen(conn, copy, until, %{heard | tokens: added(heard.tokens, more)})
        %{text: text} -> listen(conn, copy, until, %{heard | text: text})
      end
    else
      false -> {:error, :rpc_timeout}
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

  defp summary(%{text: text} = heard) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"summary" => said, "next_action" => next}}
      when is_binary(said) and (is_binary(next) or is_nil(next)) ->
        {:ok, %{heard | text: said} |> Map.put(:next_step, next)}

      _ ->
        {:error, :empty_recap}
    end
  end

  defp summary(_nothing), do: {:error, :empty_recap}

  defp added(used, more), do: Map.merge(used, more, fn _kind, one, other -> one + other end)

  defp tokens(%{"inputTokens" => input, "cachedInputTokens" => cached, "outputTokens" => output})
       when is_integer(input) and is_integer(cached) and is_integer(output),
       do: %{input: input, cached: cached, output: output}

  defp tokens(_none), do: %{input: 0, cached: 0, output: 0}
end
