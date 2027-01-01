defmodule FermixCore.Coding.Store.ProgramOffers do
  @moduledoc """
  What a harness's program offered to choose from as it last opened a session on this computer
  (`FermixCoding.Wire.offer/1`), one for each harness, with the account it was signed in to.
  A program that says it only then has said it for the next menu too, which reads it here and
  starts nothing (`Coding.Executor.ProgramOffers`).

  It is an answer to one account. Another account's is none of that one, and takes its place.
  """
  require Logger
  alias FermixCore.Coding.Harnesses
  alias FermixCore.StoreSql, as: DB

  @save """
  INSERT INTO coding_program_offers(agent,account,offer,offered_at) VALUES(?,?,?,?)
  ON CONFLICT(agent) DO UPDATE SET account=excluded.account,offer=excluded.offer,
    offered_at=excluded.offered_at
  """

  @doc """
  Keep `offer` as what the program of `agent` offers `account`, said at `now`. Answers whether
  that account is offered anything else than before. One with no offer kept was offered nothing.
  """
  @spec save(term(), String.t(), String.t(), [map()], integer()) ::
          {:ok, :changed | :same} | {:error, term()}
  def save(conn, agent, account, offer, now)
      when is_binary(account) and is_list(offer) and is_integer(now) do
    DB.in_transaction(conn, fn ->
      with {:ok, before} <- read(conn, agent, account),
           {:ok, json} <- Jason.encode(offer),
           :ok <- DB.execute(conn, @save, [agent, account, json, now]),
           do: {:ok, if((before || []) == offer, do: :same, else: :changed)}
    end)
  end

  @doc "The offer kept of `agent` for `account`. Nil where there is none, or no account is known."
  @spec read(term(), String.t(), String.t() | nil) :: {:ok, [map()] | nil} | {:error, term()}
  def read(_conn, agent, nil) when is_binary(agent), do: {:ok, nil}

  def read(conn, agent, account) when is_binary(account) do
    agent = Harnesses.known!(agent)
    sql = "SELECT offer FROM coding_program_offers WHERE agent=? AND account=?"

    case DB.query_all(conn, sql, [agent, account]) do
      {:ok, []} -> {:ok, nil}
      {:ok, [[json]]} -> {:ok, decoded(json, agent)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only `save/5` writes it: what it could not have written reads as none, until the program
  # says it again.
  defp decoded(json, agent) do
    case Jason.decode(json) do
      {:ok, offer} when is_list(offer) ->
        offer

      _unreadable ->
        Logger.warning("What #{agent} offered to choose from could not be read")
        nil
    end
  end

  @doc "Keep no offer of `agent`, whose program refused what was chosen from it. Answers whether there was one."
  @spec drop(term(), String.t()) :: {:ok, :changed | :same} | {:error, term()}
  def drop(conn, agent) do
    sql = "DELETE FROM coding_program_offers WHERE agent=?"

    case DB.execute_changes(conn, sql, [Harnesses.known!(agent)]) do
      {:ok, 0} -> {:ok, :same}
      {:ok, 1} -> {:ok, :changed}
      {:error, reason} -> {:error, reason}
    end
  end
end
