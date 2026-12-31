defmodule FermixCore.Coding.Executor.Recap do
  @moduledoc """
  Asks one session's agent for a recap of the whole session. A temporary copy
  of the session is asked the same question whichever agent it is
  (`Executor.RecapQuestion`), on the model the session uses and in the way its
  harness has for that (`c:FermixCore.Coding.Harness.aside/2`). The copy may run
  nothing, no CLI saves it, and the session's own file is only read.

  The provider still holds most of a session shortly after its last turn, so
  the copy keeps what the CLI sent for it the same: its model, its tools and
  its instructions. What would act outside the copy is off, its hooks, its
  notifications and its MCP servers.
  """
  alias FermixCore.Coding.Executor.Changes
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
  # A session's record can say its turn still runs. One that has written
  # nothing for this long has stopped, or waits on one long command.
  @running_s 1_800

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
  copy writes nothing. The question carries what the agent wrote before
  (`job.last`). `:recap_unsupported` is a CLI too old to give one, whatever the
  session, or a harness with no way to ask a copy. `:recap_timeout` is an agent
  that took the question and had not answered when its time was over.
  """
  @spec ask(map(), Recaps.job(), keyword()) :: {:ok, answer()} | :later | {:error, term()}
  def ask(%{store: _, executor_id: _} = s, %{agent: agent, native_id: id} = job, opts)
      when is_binary(id) and is_list(opts) do
    harness = Harnesses.fetch!(agent)
    opts = Keyword.put_new(opts, :answer_ms, (Recaps.asking_s() - @around_s) * 1_000)

    with {:ok, copy} <- copy(harness, job, opts),
         {:ok, last} <- Recap.from_kept(job.last),
         {:ok, exe} <- Vendors.binary(agent, opts),
         :ok <- reviewed(s, job),
         {:ended, outcome} <- outcome(harness, s, job, opts),
         :ok <- reviewed(s, job),
         {:ok, said} <- copy.(exe, RecapQuestion.ask(last)),
         {:ok, recap} <- RecapQuestion.read(said.text) do
      facts = %{outcome: outcome, branch: branch(job, opts)}
      {:ok, said |> Map.take([:model, :tokens]) |> Map.merge(recap) |> Map.merge(facts)}
    end
  end

  defp copy(harness, job, opts) do
    if Harnesses.can?(harness.name(), :aside),
      do: harness.aside(job, opts),
      else: {:error, :recap_unsupported}
  end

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

  defp branch(%{root: root} = job, opts) when is_binary(root) do
    case Changes.branch(job, opts) do
      {:ok, name} -> name
      {:error, _no_repository} -> nil
    end
  end

  defp branch(_job, _opts), do: nil
end
