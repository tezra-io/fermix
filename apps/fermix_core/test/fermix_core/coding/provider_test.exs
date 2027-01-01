defmodule FermixCore.Coding.ProviderTest do
  # What Fermix marks on the models a CLI lists: the row a new session starts
  # on, and the ones under More models.
  #
  # Codex's `model/list` says nothing of which of its models are older: a
  # row goes under More models unless it is the newest version of its line,
  # its id with its version segment taken out, wherever Codex lists it.
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.CodexHost
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.SafeRm

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  defp marked(ids) do
    rows = for id <- ids, do: %{model: id, label: id, efforts: [], default: false}
    CodexHost.overflow(rows)
  end

  defp under_more(ids), do: for(%{model: id, overflow: true} <- marked(ids), do: id)
  defp on_top(ids), do: for(%{model: id, overflow: false} <- marked(ids), do: id)

  test "the newest model of each line stays on top and the older ones go under More models" do
    listed = ~w(gpt-6.3-astra gpt-6.2-astra gpt-6.2-sol gpt-6.1-terra gpt-6.1-sol gpt-6-astra
                gpt-6-sol gpt-6-luna gpt-5.6-sol gpt-5.6-terra gpt-5.6-luna)

    assert on_top(listed) == ~w(gpt-6.3-astra gpt-6.2-sol gpt-6.1-terra gpt-6-luna)

    assert under_more(listed) ==
             ~w(gpt-6.2-astra gpt-6.1-sol gpt-6-astra gpt-6-sol gpt-5.6-sol gpt-5.6-terra
                gpt-5.6-luna)

    assert on_top(Enum.reverse(listed)) == ~w(gpt-6-luna gpt-6.1-terra gpt-6.2-sol gpt-6.3-astra)
  end

  test "a line seen again further down goes under More models however far apart" do
    listed = ~w(orbit-3 gpt-6.2-sol orbit-2.5 kestrel-1-mini gpt-6.1-sol orbit-1 kestrel-0.9-mini)
    assert on_top(listed) == ~w(orbit-3 gpt-6.2-sol kestrel-1-mini)
    assert under_more(listed) == ~w(orbit-2.5 gpt-6.1-sol orbit-1 kestrel-0.9-mini)
  end

  # Codex promises no order: the highest version stays on top wherever it
  # is listed, versions compare as numbers part by part, and of two equal
  # ones the first listed stays.
  test "the highest version stays on top wherever it is listed, compared as numbers" do
    assert under_more(~w(gpt-6.2-astra gpt-6.3-astra)) == ["gpt-6.2-astra"]
    assert under_more(~w(gpt-6.9-sol gpt-6.10-sol gpt-6.1.1-sol)) == ~w(gpt-6.9-sol gpt-6.1.1-sol)

    assert under_more(~w(gpt-6-luna gpt-6.0-luna gpt-5.9.9-luna)) ==
             ~w(gpt-6.0-luna gpt-5.9.9-luna)

    assert under_more(~w(gpt-6.1-terra gpt-6.1-terra)) == ["gpt-6.1-terra"]
  end

  # A model whose id the rule cannot read stays on top: one with no version
  # segment, one with two, one that is only a version, and a version with a
  # letter in it.
  test "an id with no single version segment is never under More models" do
    listed =
      ~w(gpt-6.3-astra astra-latest gpt-astra gpt-6-0611-astra gpt-6-0611-astra 7 6 gpt-6.2o-astra
         gpt-6..1-astra gpt-.6-astra)

    assert under_more(listed) == []
    assert under_more(~w(gpt-6.3-astra astra-latest gpt-6.2-astra)) == ["gpt-6.2-astra"]
  end

  test "a list of one model keeps it on top" do
    assert on_top(["gpt-6.2-astra"]) == ["gpt-6.2-astra"]
    assert on_top([]) == []
  end

  # A Codex whose `model/list` answers in two pages: the rule reads the
  # whole list, so a line on one page marks a row on the other, both ways.
  test "the settings probe marks rows across model/list pages", %{worker: worker} do
    {%{models: models}, home} = inspected(worker, "codex", two_pages(), %{"config" => "{}"})

    assert Enum.map(models, &{&1.model, &1.overflow}) == [
             {"gpt-6.3-astra", false},
             {"gpt-6.2-sol", true},
             {"gpt-6.2-astra", true},
             {"gpt-6.4-sol", false},
             {"gpt-6-luna", false}
           ]

    assert File.read!(Path.join(home, "pages")) == "first\nsecond\n"
  end

  # A model of Codex's says which speeds it has beside its own, each by an ID. `priority` is
  # the one its `/fast` turns on.
  test "a Codex model that can be run faster says so, with Codex's own line on it", %{
    worker: worker
  } do
    fast = &%{"id" => "priority", "name" => "Fast", "description" => &1}
    slow = %{"id" => "flex", "name" => "Flex", "description" => "Slower, for less"}

    tiers = %{
      "gpt-6.3-astra" => [slow, fast.("1.5x speed, increased usage")],
      "gpt-6.2-sol" => [slow],
      "gpt-6.2-astra" => [fast.(String.duplicate("é", 101))],
      "gpt-6.4-sol" => [fast.("")]
    }

    files = for {model, said} <- tiers, into: %{}, do: {model <> ".tiers", Jason.encode!(said)}
    read = &elem(inspected(worker, "codex", two_pages(), Map.put(files, "config", &1)), 0)
    %{models: models} = facts = read.("{}")
    said = Map.new(models, &{&1.model, &1[:fast]})

    assert said == %{
             "gpt-6.3-astra" => %{note: "1.5x speed, increased usage"},
             "gpt-6.2-sol" => nil,
             "gpt-6.2-astra" => %{note: String.duplicate("é", 100)},
             "gpt-6.4-sol" => %{},
             "gpt-6-luna" => nil
           }

    # What the owner's own settings say of it, which Codex writes in either word.
    assert facts.fast == false
    assert read.(~s({"service_tier":null})).fast == false
    assert read.(~s({"service_tier":"flex"})).fast == false
    for on <- ~w(fast priority), do: assert(read.(~s({"service_tier":"#{on}"})).fast == true)
  end

  # Codex marks the model it runs for an owner whose config names none. A model
  # the config names is the one it runs, listed or not.
  test "a new Codex session starts on the model its config names, or on Codex's own when it names none",
       %{worker: worker} do
    starts_on = fn config ->
      {facts, _home} = inspected(worker, "codex", two_pages(), %{"config" => config})
      default(facts)
    end

    assert starts_on.(~s({"model":"gpt-6.2-astra"})) == ["gpt-6.2-astra"]
    assert starts_on.(~s({"model":"gpt-6.3-astra"})) == ["gpt-6.3-astra"]
    assert starts_on.("{}") == ["gpt-6.3-astra"]
    assert starts_on.(~s({"model":"orchard-large"})) == []
  end

  # The rows Claude Code 2.1.353 lists, whose own `default` row resolves to
  # Opus 5.5 whatever model the owner's settings run.
  test "a new Claude session starts on the row that runs the model its settings run",
       %{worker: worker} do
    capture = Path.expand("../../fixtures/harness/claude_2_1_353_initialize_models.json", __DIR__)
    recorded = capture |> File.read!() |> Jason.decode!()

    starts_on = fn rows, model ->
      said = %{"rows" => Jason.encode!(rows), "model" => Jason.encode!(model)}
      {facts, _home} = inspected(worker, "claude", settings(), said)
      refute Enum.any?(facts.models, &(&1.model == "default"))
      default(facts)
    end

    assert starts_on.(recorded, "claude-fable-5-2") == ["fable"]
    assert starts_on.(recorded, "claude-opus-5-5") == ["opus"]
    assert starts_on.(recorded, "claude-opus-4-8") == ["claude-opus-4-8"]
    assert starts_on.(recorded, "orchard-large") == []
    assert starts_on.(recorded, nil) == []

    # Of two rows that run it, the one that goes by the model's own id.
    row = &%{"value" => &1, "displayName" => &1, "resolvedModel" => "meadow-5-2"}
    assert starts_on.([row.("meadow"), row.("meadow-5-2")], "meadow-5-2") == ["meadow-5-2"]
  end

  defp default(facts), do: for(%{model: id, default: true} <- facts.models, do: id)

  # What `agent` says of itself when `script` is its CLI, which finds what it
  # answers in the `files` of its home, and that home.
  defp inspected(worker, agent, script, files) do
    home = SafeRm.make_tmp_dir!("code-provider-#{agent}")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    for {name, body} <- Map.put(files, agent, script),
        do: File.write!(Path.join(home, name), body)

    File.chmod!(Path.join(home, agent), 0o700)

    opts = [
      worker: worker,
      home: home,
      user: "fixture",
      path: "/bin:/usr/bin",
      codex_home: Path.join(home, "codex-state"),
      claude_config_dir: Path.join(home, "claude-state"),
      find_executable: fn name ->
        file = Path.join(home, name)
        if File.exists?(file), do: file
      end
    ]

    task = %{agent: agent, cli_version: "0.177.4", native_id: nil, cwd: home}
    assert {:ok, facts} = Provider.inspect_agent(task, opts)
    {facts, home}
  end

  defp settings do
    ~S"""
    #!/bin/sh
    set -eu
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      case "$line" in
        *'"subtype":"initialize"'*) body=$(printf '{"models":%s,"current_permission_mode":"default"}' "$(cat "$HOME/rows")") ;;
        *'"subtype":"get_settings"'*) body=$(printf '{"applied":{"model":%s},"effective":{}}' "$(cat "$HOME/model")") ;;
      esac
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$body"
    done
    """
  end

  defp two_pages do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo 'codex-cli 0.177.4'; exit 0; fi
    row() {
      tiers=null
      if [ -f "$HOME/$1.tiers" ]; then tiers=$(cat "$HOME/$1.tiers"); fi
      printf '{"model":"%s","displayName":"%s","supportedReasoningEfforts":[],"isDefault":%s,"serviceTiers":%s}' "$1" "$1" "$2" "$tiers"
    }
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      case "$line" in
        *'"method":"initialized"'*) ;;
        *'"method":"initialize"'*)
          printf '{"id":%s,"result":{"userAgent":"fermix/0.177.4"}}\n' "$id" ;;
        *'"method":"config/read"'*)
          printf '{"id":%s,"result":{"config":%s}}\n' "$id" "$(cat "$HOME/config")" ;;
        *'"method":"configRequirements/read"'*)
          printf '{"id":%s,"result":{"requirements":null}}\n' "$id" ;;
        *'"cursor":"page-2"'*)
          printf 'second\n' >> "$HOME/pages"
          printf '{"id":%s,"result":{"data":[%s,%s,%s],"nextCursor":null}}\n' "$id" \
            "$(row gpt-6.2-astra false)" "$(row gpt-6.4-sol false)" "$(row gpt-6-luna false)" ;;
        *'"method":"model/list"'*)
          printf 'first\n' >> "$HOME/pages"
          printf '{"id":%s,"result":{"data":[%s,%s],"nextCursor":"page-2"}}\n' "$id" \
            "$(row gpt-6.3-astra true)" "$(row gpt-6.2-sol false)" ;;
      esac
    done
    """
  end
end
