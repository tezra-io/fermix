defmodule FermixChannels.Companion.ApprovalBackfill do
  @moduledoc """
  Gives the user's rows that answered a skill proposal's card before a row
  kept the card it answered (`answers_approval`, `priv/companion/PROTOCOL.md`,
  *Approvals*) the card they answered.

  A skill proposal is the one card whose record outlives its answer: a
  sandbox or soul token is gone with its daemon. At each start of the home's
  daemon this task reads the rows whose text is the command a tap on such a
  card sent (`/skills approve TOKEN`, `/skills deny TOKEN`) and whose
  proposal ended the way the command says, and keeps the card the proposal was
  (`SkillCuration.AppCard.spec/2`) and that end, as a row answered today does
  (`Companion.Output.answered_approval/3`), on the one row that settled it: the
  last such row written before the proposal was settled. A row that came after,
  whose token was spent, and one whose proposal is gone, waits still, or ended
  any other way, are left as they were: an end is never made up.

  One bounded read and one short write per row; a row filled in is not read
  again, so a pass stopped at its bound carries on at the next start, and
  later passes find nothing. Each row filled in is announced to the Mac as a
  row that changed, since a client may have read it before this pass did.

  Channels' and not Core's, as the card and its id are built here. `:temporary`:
  a crash is not run again before the next start. `run/1` takes `:repo`,
  `:limit` and `:announce` (`Companion.Fanout.announce/2` by default).
  """

  use Task, restart: :temporary

  require Logger

  alias FermixChannels.Companion.Fanout
  alias FermixChannels.Companion.Output
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo
  alias FermixCore.SkillCuration.AppCard

  @limit 500
  @outcomes %{"approved" => "approved", "declined" => "denied"}

  @spec start_link(keyword()) :: {:ok, pid()}
  def start_link(opts) when is_list(opts), do: Task.start_link(__MODULE__, :run, [opts])

  @doc "Keeps the card on every such row it can, at most `:limit`: how many it wrote."
  @spec run(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def run(opts \\ []) when is_list(opts) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Keyword.get(opts, :limit, @limit)
    announce = Keyword.get(opts, :announce, &Fanout.announce/2)

    with {:ok, rows} <- Repo.mobile_unrecorded_skill_answers(limit, server: repo) do
      keep_all(rows, repo, announce)
    end
    |> report()
  end

  defp keep_all(rows, repo, announce) do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, kept} ->
      case keep(row, repo) do
        {:ok, _row} ->
          :ok = announce.(row.profile_id, Output.row_updated(row.profile_id, row.server_seq))
          {:cont, {:ok, kept + 1}}

        {:error, reason} ->
          {:halt, {:error, {row.server_seq, reason}}}
      end
    end)
  end

  defp keep(row, repo) do
    card = row.summary |> AppCard.spec(row.token) |> Output.approval()
    answer = Output.answered_approval(card, Map.fetch!(@outcomes, row.status))

    Timeline.record_answered_approval(row.profile_id, row.server_seq, answer,
      agent_id: row.agent_id,
      owner_id: row.owner_id,
      repo: repo
    )
  end

  # Memory off: there is no timeline to fill in.
  defp report({:error, :disabled}), do: {:ok, 0}
  defp report({:ok, 0} = done), do: done

  defp report({:ok, kept} = done) do
    Logger.info("Answered approvals: gave #{kept} earlier answer(s) the card they answered")
    done
  end

  defp report({:error, reason} = failed) do
    Logger.error("Answered approvals: stopped (#{inspect(reason)})")
    failed
  end
end
