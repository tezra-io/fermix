defmodule FermixCore.Memory.Repo.CodingBacklog do
  @moduledoc """
  A coding project's backlog: one of the owner's lists (`ChecklistsSql`), which
  the project names by its ID. The first item makes the list, named after the
  project, in the folder "Projects"; a list the owner removed is none, so the
  next item makes another. What an item is and where it goes is
  `Checklists.Ops`, as for every list; the project and its list change in one
  transaction.

  Items come from a session's agent and from the project's page (`execute/2`),
  each change with an ID and once only (`KeptSql.once/4`): one whose answer was
  lost on its way can come again. Fermix adds with the owner's list tools, by
  the project's name where it has no list yet (`begin/4`).
  """
  alias FermixCore.Checklists.Ops
  alias FermixCore.Coding.Store.Projects
  alias FermixCore.Memory.Repo.ChecklistsSql
  alias FermixCore.Memory.Repo.KeptSql
  alias FermixCore.StoreSql, as: DB

  @owner "main"
  @folder "Projects"
  @title 80
  # The names tried for a new list while the owner's other lists hold them.
  @names 9
  # What a list's name may not hold (`Checklists.Registry`).
  @unnamed ~r/[\p{Cc}\p{Zl}\p{Zp}\x{202A}-\x{202E}\x{2066}-\x{2069}]+/u

  @typedoc """
  Whose project it is, the lists' owner as they name them, and who asks: a
  computer's session, or an app that has seen the project's revision.
  """
  @type who :: %{
          home: String.t(),
          owner: String.t(),
          lists: {String.t(), String.t()},
          from: {:computer, String.t()} | {:app, pos_integer()}
        }

  @typedoc """
  What a change did: `:changed`, or `:there` when the list already had it so.
  `linked` is whether it gave the project its list.
  """
  @type outcome :: %{
          what: :changed | :there,
          list: map(),
          row: map(),
          linked: boolean(),
          project_rev: pos_integer()
        }

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:read, who, id}) when is_binary(id) do
    with {:ok, project} <- project(conn, who, id),
         {:ok, list} <- list(conn, who.lists, project),
         do: {:ok, %{project: project, list: list}}
  end

  # The project a list is of, with the list's rows, or the one a name is of,
  # with the title of its list, for Fermix's list tools to tell. Nil when there
  # is none.
  def execute(conn, {:project_of, lists, {:list, id}}) when is_binary(id) do
    sql = "SELECT label FROM coding_projects WHERE list_id=? AND owner=?"

    with {:ok, [[label] | _]} <- DB.query_all(conn, sql, [id, @owner]),
         {:ok, %{rows: rows}} <- list(conn, lists, %{list_id: id}) do
      {:ok, %{label: label, rows: rows}}
    else
      {:ok, _no_project} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:project_of, lists, {:name, name}}) when is_binary(name) do
    with {:ok, {_who, project}} <- named(conn, lists, name),
         {:ok, found} <- list(conn, lists, project),
         do: {:ok, %{label: project.label, title: found && found.list.title}}
  end

  # `change` is `{:add, text, note}` or `{:tick, n}`, and `edit` its own facts
  # as `Checklists.Ops` takes them.
  def execute(conn, {:change, who, id, ask, change, edit})
      when is_binary(id) and is_binary(ask) do
    {owner, agent} = who.lists

    DB.in_transaction(conn, fn ->
      KeptSql.once(conn, {"checklist", owner, agent, ask}, edit.now, fn ->
        changed(conn, who, id, change, edit)
      end)
    end)
  end

  defp changed(conn, who, id, change, edit) do
    with {:ok, project} <- project(conn, who, id),
         {:ok, found} <- list(conn, who.lists, project),
         {:ok, list} <- standing(conn, who, project, found, change, edit),
         {:ok, done} <- apply_change(conn, who.lists, list, change, edit) do
      done = Map.merge(done, %{linked: is_nil(found), project_rev: project.revision})
      {:ok, done, %{id: done.list.id, made: done.row.id}}
    end
  end

  # A computer's sessions reach only a project it has a folder of, and none of
  # one the owner switched off.
  defp project(conn, %{from: {:computer, computer}} = who, id) do
    with {:ok, project} <- Projects.execute(conn, {:get, who, id}) do
      cond do
        not Enum.any?(project.destinations, &(&1["executor_id"] == computer)) ->
          {:error, :project_unavailable}

        not project.recaps ->
          {:error, :switched_off}

        true ->
          {:ok, project}
      end
    end
  end

  defp project(conn, %{from: {:app, seen}} = who, id) do
    with {:ok, project} <- Projects.execute(conn, {:get, who, id}) do
      if project.revision == seen,
        do: {:ok, project},
        else: {:error, {:stale_revision, project.revision}}
    end
  end

  defp list(_conn, _lists, %{list_id: nil}), do: {:ok, nil}

  defp list(conn, {owner, agent}, %{list_id: id}) do
    case ChecklistsSql.handle(conn, {:list_by_id, owner, agent, id, false}) do
      {:ok, %{list: %{removed_at: nil}} = found} -> {:ok, Map.take(found, [:list, :rows])}
      {:ok, _removed} -> {:ok, nil}
      {:error, {:no_such_list, ^id}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- one change -------------------------------------------------------------

  defp standing(_conn, _who, _project, %{} = found, _change, _edit), do: {:ok, found}
  defp standing(_conn, _who, _project, nil, {:tick, _n}, _edit), do: {:error, :no_list}

  defp standing(conn, who, project, nil, {:add, _text, _note}, edit) do
    with {:ok, project} <- make(conn, who, project, edit),
         do: list(conn, who.lists, project)
  end

  defp apply_change(conn, lists, %{list: list, rows: rows}, {:add, text, note}, edit) do
    case Enum.find(rows, &same?(&1, text)) do
      nil ->
        run(
          conn,
          lists,
          list,
          %{op: :add, text: text, note: note, section: nil, after: nil},
          edit
        )

      row ->
        {:ok, %{what: :there, list: list, row: row}}
    end
  end

  defp apply_change(conn, lists, %{list: list, rows: rows}, {:tick, n}, edit) do
    case Enum.find(rows, &(&1.n == n)) do
      %{kind: :item, done: true} = row -> {:ok, %{what: :there, list: list, row: row}}
      _open_or_none -> run(conn, lists, list, %{op: :check, n: n}, edit)
    end
  end

  defp same?(%{kind: :item, done: false, text: text}, asked),
    do: String.downcase(text) == String.downcase(asked)

  defp same?(_row, _asked), do: false

  defp run(conn, lists, list, op, edit) do
    with {:ok, result} <- edit(conn, lists, %{list: list.id, ops: [op]}, edit) do
      [%{rows: [row_id]}] = result.summary
      row = Enum.find(Map.fetch!(result.rows, list.id), &(&1.id == row_id))
      {:ok, %{what: :changed, list: Map.fetch!(result.lists, list.id), row: row}}
    end
  end

  # --- the list ---------------------------------------------------------------

  @doc """
  Makes the list of each project that has none and is named by a change that
  only adds to it, whether or not a `create` for the folder "Projects" comes
  first: Fermix adds the first item as it adds any other, and after outside
  content too, since the name is the owner's own. Runs inside the transaction
  of that edit, and answers its changes, such a `create` marked as done.
  """
  @spec begin(term(), {String.t(), String.t()}, [map()], map()) ::
          {:ok, [map()]} | {:error, term()}
  def begin(conn, lists, changes, edit) when is_list(changes) do
    refs = for %{list: ref} = change <- changes, only_adds?(change), uniq: true, do: ref

    with {:ok, made} <- begin_unknown(conn, lists, refs, edit),
         do: {:ok, Enum.map(changes, &begun(&1, made))}
  end

  defp only_adds?(%{ops: [%{op: :create, folder: folder} | [_ | _] = ops]}),
    do: (is_nil(folder) or same_name?(folder, @folder)) and only_adds?(%{ops: ops})

  defp only_adds?(%{ops: ops}), do: Enum.all?(ops, &(&1.op == :add))

  defp begun(%{list: ref, ops: [%{op: :create} = create | adds]} = change, made) do
    if ref in made and only_adds?(change),
      do: %{change | ops: [Map.put(create, :begun, true) | adds]},
      else: change
  end

  defp begun(change, _made), do: change

  defp begin_unknown(_conn, _lists, [], _edit), do: {:ok, []}

  defp begin_unknown(conn, {owner, agent} = lists, refs, edit) do
    with {:ok, live} <- ChecklistsSql.handle(conn, {:names, owner, agent}) do
      refs
      |> Enum.reject(&match?({:ok, _list}, Ops.resolve(live, &1)))
      |> Enum.reduce_while({:ok, []}, fn ref, {:ok, made} ->
        case begin_one(conn, lists, ref, edit) do
          {:ok, nil} -> {:cont, {:ok, made}}
          {:ok, _project} -> {:cont, {:ok, [ref | made]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp begin_one(conn, lists, ref, edit) do
    with {:ok, {who, project}} <- named(conn, lists, ref),
         {:ok, nil} <- list(conn, lists, project) do
      make(conn, who, project, edit)
    else
      {:error, reason} -> {:error, reason}
      {:ok, _no_project_or_its_list} -> {:ok, nil}
    end
  end

  # A name two projects have is neither's.
  defp named(conn, lists, name) do
    with {:ok, [[home]]} <- DB.query_all(conn, "SELECT home FROM coding_home", []),
         who = %{home: home, owner: @owner, lists: lists},
         {:ok, labels} <- Projects.execute(conn, {:labels, who}),
         [id] <- for({id, label} <- labels, same_name?(label, name), do: id),
         {:ok, project} <- Projects.execute(conn, {:get, who, id}) do
      {:ok, {who, project}}
    else
      {:error, reason} -> {:error, reason}
      _no_such_project -> {:ok, nil}
    end
  end

  # Fermix makes the list, whoever's item is its first: only the item is what a
  # session wrote. One of the project's name in that folder is it already.
  defp make(conn, %{lists: {owner, agent}} = who, project, edit) do
    with {:ok, live} <- ChecklistsSql.handle(conn, {:names, owner, agent}),
         {:ok, free} <- unnamed(conn, who, live) do
      case Enum.find(free, &(&1.folder == @folder and same_name?(&1.title, name(project.label)))) do
        nil -> create(conn, who, project, live, edit)
        list -> Projects.listed(conn, who, project, list.id)
      end
    end
  end

  # The live lists no project has as its own.
  defp unnamed(conn, who, live) do
    sql = "SELECT list_id FROM coding_projects WHERE home=? AND owner=? AND list_id IS NOT NULL"

    with {:ok, rows} <- DB.query_all(conn, sql, [who.home, who.owner]),
         taken = List.flatten(rows),
         do: {:ok, Enum.reject(live, &(&1.id in taken))}
  end

  defp create(conn, who, project, live, edit) do
    with {:ok, title} <- title(name(project.label), live),
         create = %{list: title, ops: [%{op: :create, folder: @folder}]},
         {:ok, result} <- edit(conn, who.lists, create, %{edit | outside?: false}),
         do: Projects.listed(conn, who, project, result.made)
  end

  defp name(label) do
    case label
         |> String.replace(@unnamed, " ")
         |> String.trim()
         |> String.slice(0, @title - 12) do
      "" -> "Project"
      name -> name
    end
  end

  defp title(name, live) do
    numbered = for n <- 2..@names, do: "#{name} backlog #{n}"

    case Enum.find([name, "#{name} backlog" | numbered], &free?(&1, live)) do
      nil -> {:error, {:title_taken, name}}
      title -> {:ok, title}
    end
  end

  defp free?(title, live), do: not Enum.any?(live, &same_name?(&1.title, title))
  defp same_name?(a, b), do: String.downcase(a) == String.downcase(b)

  defp edit(conn, lists, change, edit) do
    case ChecklistsSql.edit(conn, lists, [change], edit) do
      {:error, {:op_failed, _change, _list, _op, reason}} -> {:error, reason}
      answer -> answer
    end
  end
end
