defmodule FermixCore.Coding.RequestRoutesTest do
  @moduledoc """
  Every request type the contract has (`Coding.Protocol.types/0`) is routed
  exactly once, and each list that picks types out for one treatment holds
  the types the table here says. `Protocol.subset!/1` fails the build for
  a type the contract lacks; this fails, by name, for a type the contract
  has and a list, or every route, left out.

  The home answers a type itself when it is in `Home.Service`'s
  `@answered_here`, through one of its `answer/2` clauses; every other type
  goes to the selected computer, where one `Coding.Executor.call/2` clause
  takes it. The lists are read from the source and evaluated as written,
  and each clause by the type its head matches.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Coding.Protocol
  alias FermixTestSupport.TestSourceScan

  @coding "apps/fermix_core/lib/fermix_core/coding"

  # The lists, by the module that defines them and the name the table uses.
  @lists %{
    "home/service.ex" => %{
      index_changes: :index,
      refreshes: :refresh,
      offering: :offer,
      followed: :follow,
      home_answers: :home,
      project_requests: :project,
      keeping: :keep,
      answered_here: nil
    },
    "home/requests.ex" => %{repeated: :repeat, selecting: :select},
    "executor.ex" => %{
      of_a_run: :run,
      config_requests: nil,
      spec_requests: nil,
      controls: nil
    }
  }

  # Each type: where the home sends it (`:home`, `:executor`, or `:refused`
  # for a type the contract has that no clause takes on purpose, so the
  # computer answers it `unsupported_operation`), and the lists that pick
  # it out.
  #   index    the session list changed: every app is told (`@index_changes`)
  #   refresh  the folders, grants or projects changed: every app reads them
  #            again (`@refreshes`)
  #   offer    what a computer offers may read otherwise after it: every app
  #            is sent the computers again if so (`@offering`)
  #   follow   an app follows the list from its reply, whose cursor also holds
  #            what the home's projects were (`@followed`)
  #   home     the home is its authority, whichever computer it names
  #            (`@home_answers`)
  #   project  a project request the home records (`@project_requests`)
  #   keep     which projects keep recaps may read otherwise after it: each
  #            computer is told (`@keeping`)
  #   repeat   a repeat runs again (`Home.Requests` `@repeated`)
  #   select   it names a project destination (`Home.Requests` `@selecting`)
  #   run      the home's own run may ask it too, and nothing else (`@of_a_run`)
  @routes %{
    "coding_acknowledge" => {:executor, [:refresh]},
    "coding_answer" => {:executor, [:run]},
    "coding_approve_spec" => {:executor, [:select]},
    "coding_blob" => {:executor, []},
    "coding_cancel" => {:executor, [:home, :run]},
    "coding_changed_files" => {:executor, []},
    "coding_changes" => {:executor, [:follow]},
    "coding_check" => {:executor, [:offer]},
    "coding_children" => {:executor, []},
    "coding_close" => {:executor, []},
    "coding_commands" => {:executor, []},
    "coding_configuration" => {:executor, []},
    "coding_continue" => {:executor, []},
    "coding_decision" => {:executor, []},
    "coding_default" => {:home, []},
    "coding_destination" => {:executor, []},
    "coding_details" => {:executor, []},
    "coding_dictation_begin" => {:home, []},
    "coding_dictation_cancel" => {:home, []},
    "coding_dictation_chunk" => {:home, []},
    "coding_dictation_finish" => {:home, []},
    "coding_files" => {:executor, []},
    "coding_folders" => {:executor, []},
    "coding_forget" => {:executor, [:index]},
    "coding_goal" => {:executor, []},
    "coding_grant" => {:home, [:refresh, :project, :offer, :keep]},
    "coding_history" => {:executor, []},
    "coding_inbox" => {:home, [:home]},
    "coding_list" => {:executor, [:follow]},
    "coding_live" => {:executor, []},
    "coding_login_begin" => {:executor, []},
    "coding_login_callback" => {:executor, []},
    "coding_login_cancel" => {:executor, []},
    "coding_login_status" => {:executor, [:offer]},
    "coding_notice" => {:home, [:home]},
    "coding_notify" => {:executor, [:index]},
    "coding_open" => {:executor, []},
    "coding_options" => {:executor, []},
    "coding_permission" => {:executor, []},
    "coding_presented" => {:home, [:home, :repeat]},
    "coding_preview" => {:executor, []},
    "coding_project_attach" => {:home, [:refresh, :project, :offer, :keep]},
    "coding_project_create" => {:home, [:refresh, :project, :offer, :keep]},
    "coding_project_detach" => {:home, [:refresh, :project, :offer, :keep]},
    "coding_project_recaps" => {:home, [:refresh, :project, :offer, :home, :keep]},
    "coding_project_remove" => {:home, [:refresh, :project, :offer, :keep]},
    "coding_project_rename" => {:home, [:refresh, :project, :offer]},
    "coding_projects" => {:home, [:project]},
    "coding_read" => {:home, [:home, :repeat]},
    "coding_refresh" => {:executor, [:offer]},
    "coding_release" => {:executor, []},
    "coding_rewind" => {:executor, []},
    "coding_rule_preview" => {:executor, [:repeat]},
    "coding_spec_files" => {:executor, []},
    "coding_spec_read" => {:executor, []},
    "coding_status" => {:executor, [:home, :run]},
    "coding_steer" => {:executor, []},
    "coding_stop_step" => {:executor, []},
    "coding_turn" => {:executor, [:select, :run]},
    "coding_ungrant" => {:executor, [:refresh]},
    "coding_update" => {:executor, [:index, :select]}
  }

  setup_all do
    root = TestSourceScan.umbrella_root()

    for {file, names} <- @lists, into: %{} do
      path = Path.join(@coding, file)
      ast = TestSourceScan.parse!(path, TestSourceScan.read!(Path.join(root, path)))
      {file, %{ast: ast, lists: lists(ast, Map.keys(names))}}
    end
  end

  test "the table has a row for every request type the contract has, and no other" do
    missing = Protocol.types() -- Map.keys(@routes)
    retired = Map.keys(@routes) -- Protocol.types()

    assert missing == [],
           "Say how the home routes each new request type, and which lists pick it " <>
             "out: #{Enum.join(missing, ", ")}"

    assert retired == [], "The contract no longer has: #{Enum.join(retired, ", ")}"
  end

  test "every request type is answered once, by the home or by the selected computer",
       sources do
    here = sources["home/service.ex"].lists.answered_here
    answers = heads(sources["home/service.ex"], :answer)
    calls = heads(sources["executor.ex"], :call)

    wrong =
      for {type, {route, _lists}} <- Enum.sort(@routes),
          type in Protocol.types(),
          found = route(type, here, answers, calls),
          found != expected(route),
          do: "#{type}: the table says #{route}, the code has #{inspect(found)}"

    assert wrong == [],
           "Each request type goes to the home or to the selected computer, and there " <>
             "exactly one clause takes it ({route, clauses that match}):\n" <>
             Enum.join(wrong, "\n")
  end

  test "each list picks out exactly the request types the table gives it", sources do
    wrong =
      for {file, names} <- @lists,
          {attribute, name} <- names,
          name != nil,
          listed = sources[file].lists |> Map.fetch!(attribute) |> Enum.sort(),
          stated = Enum.sort(for {type, {_, lists}} <- @routes, name in lists, do: type),
          listed != stated,
          do:
            "#{file} @#{attribute} (#{name}): leaves out #{inspect(stated -- listed)}, " <>
              "adds #{inspect(listed -- stated)}"

    assert wrong == [], Enum.join(wrong, "\n")
  end

  test "the clause scan reads a literal type, a prefix and a list a guard names" do
    source = """
    defmodule Planted do
      alias FermixCore.Coding.Protocol
      @family Protocol.subset!(~w(coding_steer coding_answer))
      def call(s, %{"type" => type}) when is_run(s) and type not in @family, do: :refused
      def call(_scope, %{"type" => "coding_turn"} = request), do: request
      def call(scope, %{"type" => "coding_login_" <> _} = req), do: {scope, req}
      def call(s, %{"type" => op, "task_id" => _} = req) when op in @family, do: {s, req}
      def call(_scope, _request), do: :refused
    end
    """

    ast = TestSourceScan.parse!("planted.ex", source)
    source = %{ast: ast, lists: lists(ast, [:family])}
    calls = heads(source, :call)

    assert route("coding_turn", [], [], calls) == {:executor, 1}
    assert route("coding_login_status", [], [], calls) == {:executor, 1}
    assert route("coding_answer", [], [], calls) == {:executor, 1}
    assert route("coding_list", [], [], calls) == {:executor, 0}
    assert route("coding_list", ["coding_list"], [], calls) == {:home, 0}
  end

  defp expected(:refused), do: {:executor, 0}
  defp expected(route), do: {route, 1}

  defp route(type, here, answers, calls) do
    if type in here,
      do: {:home, Enum.count(answers, &matches?(&1, type))},
      else: {:executor, Enum.count(calls, &matches?(&1, type))}
  end

  defp matches?({:type, literal}, type), do: literal == type
  defp matches?({:prefix, prefix}, type), do: String.starts_with?(type, prefix)
  defp matches?({:in, types}, type), do: type in types

  # Each module attribute in `names`, evaluated as its source writes it, in
  # source order, with the file's aliases and its earlier lists in place.
  defp lists(ast, names) do
    aliases = aliases(ast)

    {_ast, found} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [expr]}]} = node, acc ->
          if name in names,
            do: {node, Map.put(acc, name, evaluate(expr, aliases, acc))},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    missing = names -- Map.keys(found)
    assert missing == [], "No list named #{inspect(missing)} is defined any more"
    found
  end

  defp evaluate(expr, aliases, known) do
    expr
    |> Macro.prewalk(fn
      {:@, _, [{name, _, context}]} when is_atom(context) ->
        Macro.escape(Map.fetch!(known, name))

      {:__aliases__, meta, [first | rest]} = node ->
        case aliases do
          %{^first => full} -> {:__aliases__, meta, full ++ rest}
          _absolute -> node
        end

      node ->
        node
    end)
    |> Code.eval_quoted()
    |> elem(0)
  end

  defp aliases(ast) do
    {_ast, found} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), parts)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # What the type in each head of `function/2` matches: a literal type, a
  # prefix, or a list its guard names. A head that names no type (a
  # refusal of everything left) matches none.
  defp heads(%{ast: ast, lists: lists}, function) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head | _]} = node, acc when kind in [:def, :defp] ->
          {node, acc ++ List.wrap(head_type(head, function, lists))}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp head_type({:when, _, [{function, _, [_, pattern]}, guard]}, function, lists),
    do: type_pattern(pattern, guard, lists)

  defp head_type({function, _, [_, pattern]}, function, lists),
    do: type_pattern(pattern, nil, lists)

  defp head_type(_head, _function, _lists), do: nil

  defp type_pattern({:=, _, [left, right]}, guard, lists),
    do: type_pattern(left, guard, lists) || type_pattern(right, guard, lists)

  defp type_pattern({:%{}, _, pairs}, guard, lists) do
    case List.keyfind(pairs, "type", 0) do
      {_, literal} when is_binary(literal) -> {:type, literal}
      {_, {:<>, _, [prefix, _rest]}} when is_binary(prefix) -> {:prefix, prefix}
      {_, {var, _, context}} when is_atom(context) -> guarded(var, guard, lists)
      nil -> nil
    end
  end

  defp type_pattern(_pattern, _guard, _lists), do: nil

  defp guarded(var, {:in, _, [{var, _, _}, {:@, _, [{name, _, _}]}]}, lists),
    do: {:in, Map.fetch!(lists, name)}

  defp guarded(var, {:in, _, [{var, _, _}, types]}, _lists) when is_list(types),
    do: {:in, types}

  # What the home's own run is refused, ahead of the clause that takes the type.
  defp guarded(
         var,
         {:and, _, [{:is_run, _, _}, {:not, _, [{:in, _, [{var, _, _}, _list]}]}]},
         _lists
       ),
       do: nil

  defp guarded(var, guard, _lists),
    do:
      flunk(
        "A clause takes the type as #{var} with a guard the scan cannot read: " <>
          Macro.to_string(guard)
      )
end
