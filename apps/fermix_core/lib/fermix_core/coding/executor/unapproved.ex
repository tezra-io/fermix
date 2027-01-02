defmodule FermixCore.Coding.Executor.Unapproved do
  @moduledoc """
  What an app that said it can show one (`runs_v`, `Coding.AppWords`) is told of a run's session
  whose folder its owner has not approved for Code: how it stands, as its row in the list has
  it, and the turn that Fermix runs there now. Any other app is told of it as of any session in
  such a folder, and nothing here is asked (`FermixCore.Coding.Executor`). Of what was
  done in it before, its turns are listed as the store has them, each with how and when it
  ended, its model and what it used, and none of their words. Nothing here reads the folder or
  the harness's record of the session, and nothing starts a program or asks one: that is for an
  approved folder, as is following what another app writes.

  Such a session comes as `{:unapproved, session}` (`Store.Pages.look/4`), and here alone it
  becomes an answer. What `FermixCore.Coding.Executor` does for any other session takes no such
  pair, so none of it runs for this one.
  """
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Harness.MachineStore

  # What a session's row says of it, and the two fields that every open has beside those. What
  # the home knows of the row, such as its project's name, the home adds.
  @row [
    :task_id,
    :revision,
    :title,
    :folder_id,
    :folder_revision,
    :folder_name,
    :project_id,
    :agent,
    :activity,
    :holder,
    :restriction,
    :allowed_actions,
    :needs_input,
    :waiting_for,
    :started_by,
    :active_turn_id,
    :active_agent,
    :last_result,
    :children,
    :configuration_pending,
    :model,
    :model_label,
    :model_state,
    :selected_model,
    :selected_model_label,
    :effective_model,
    :effective_model_label,
    :observed_at,
    :updated_at,
    :git,
    :observed_model,
    :observed_model_label
  ]
  # A turn's own view, without what the owner could ask of it there: no goal and no step to stop.
  @turn [:turn_id, :seq, :items, :pending, :queued, :resync, :observed_at]

  @doc "The answer to an open. An app that asked for its history with it is given none."
  @spec open(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def open(scope, %{} = session, %{} = request) do
    with {:ok, turn} <- turn(scope, session, 0) do
      turn = Map.reject(turn, fn {_, value} -> is_nil(value) end)
      view = session |> Map.take(@row) |> Map.merge(turn)
      view = Map.put(view, :executor_id, scope.executor_id)
      {:ok, if(request["history"], do: Map.put(view, :history, nil), else: view)}
    end
  end

  @doc "The answer to a live view: the turn at work, and an empty view at rest."
  @spec live(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def live(scope, %{} = session, %{} = request) do
    with {:ok, turn} <- turn(scope, session, Map.get(request, "after_seq", 0)),
         do: {:ok, Map.put(turn, :tail, false)}
  end

  @doc "The answer to a request for its details: its turns, as the store alone has them."
  @spec details(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def details(scope, %{} = session, %{} = request) do
    named = Map.take(session, [:task_id, :revision])
    asked = {:details, named, request["before_seq"], Map.get(request, "limit", 25)}
    MachineStore.operation({:catalog, asked}, server: scope.store)
  end

  defp turn(scope, %{task_id: id}, after_seq) do
    if Live.active?(scope, id) do
      with {:ok, view} <- Live.view(scope, id, after_seq),
           do: {:ok, view |> Map.take(@turn) |> Map.update!(:pending, &cards(&1, scope))}
    else
      {:ok, %{pending: [], items: [], seq: 0, resync: after_seq > 0}}
    end
  end

  # An app that cannot send the owner's reason with a no is told of no choice that takes it.
  defp cards(cards, scope) do
    if AppWords.draws?(scope, :reason), do: cards, else: Enum.map(cards, &Decision.unreasoned/1)
  end
end
