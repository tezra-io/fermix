defmodule FermixCore.Coding.Executor.ObservedPolicy do
  @moduledoc """
  The permissions another app runs a session with, as its harness finds them in the
  session's own record (`c:FermixCore.Coding.Harness.ran_with/2`). They are shown, and a
  session Fermix has yet to run has them for its first choice where Code offers them
  (`Options`). Where the record says two things, or more than one short name can tell, the
  answer is that it is not known, or "custom": never less than the session can do. A harness
  that cannot tell has none that is known.
  """
  require Logger

  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses

  @doc """
  What `read/2` says, and nil for a record it cannot read, which is logged at
  `level`: an app that follows a session asks again and again.
  """
  @spec known(map(), map(), :warning | :debug) :: Harness.permissions() | nil
  def known(source, %{task_id: task} = session, level) when level in [:warning, :debug] do
    case read(source, session) do
      {:ok, values} ->
        values

      {:error, why} ->
        Logger.log(
          level,
          "Code cannot read what another app runs session #{task} with: #{inspect(why)}"
        )

        nil
    end
  end

  @doc "What a session of `source` runs with, nil where its record does not say."
  @spec read(map(), map()) :: {:ok, Harness.permissions() | nil} | {:error, term()}
  def read(%{vendor: vendor} = source, session) when is_map(session) do
    if Harnesses.can?(vendor, :ran_with),
      do: Harnesses.fetch!(vendor).ran_with(source, session),
      else: {:ok, nil}
  end
end
