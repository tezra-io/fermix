defmodule FermixCore.Coding.ProviderTest do
  # Codex's `model/list` says nothing of which of its models are older: a
  # row goes under More models unless it is the newest version of its line,
  # its id with its version segment taken out, wherever Codex lists it.
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.SafeRm

  defp marked(ids) do
    rows = for id <- ids, do: %{model: id, label: id, efforts: [], default: false}
    Provider.codex_overflow(rows)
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
  test "the settings probe marks rows across model/list pages" do
    home = SafeRm.make_tmp_dir!("code-provider-pages")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    cli = Path.join(home, "codex")
    File.write!(cli, two_pages())
    File.chmod!(cli, 0o700)

    opts = [
      worker: start_supervised!({WorkerManager, name: nil}),
      home: home,
      user: "fixture",
      path: "/bin:/usr/bin",
      codex_home: Path.join(home, "codex-state"),
      find_executable: fn name ->
        file = Path.join(home, name)
        if File.exists?(file), do: file
      end
    ]

    task = %{agent: "codex", cli_version: "0.177.4", native_id: nil, cwd: home}
    assert {:ok, %{models: models}} = Provider.inspect_agent(task, opts)

    assert Enum.map(models, &{&1.model, &1.overflow}) == [
             {"gpt-6.3-astra", false},
             {"gpt-6.2-sol", true},
             {"gpt-6.2-astra", true},
             {"gpt-6.4-sol", false},
             {"gpt-6-luna", false}
           ]

    assert File.read!(Path.join(home, "pages")) == "first\nsecond\n"
  end

  defp two_pages do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo 'codex-cli 0.177.4'; exit 0; fi
    row() {
      printf '{"model":"%s","displayName":"%s","supportedReasoningEfforts":[],"isDefault":%s}' "$1" "$1" "$2"
    }
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      case "$line" in
        *'"method":"initialized"'*) ;;
        *'"method":"initialize"'*)
          printf '{"id":%s,"result":{"userAgent":"fermix/0.177.4"}}\n' "$id" ;;
        *'"method":"config/read"'*)
          printf '{"id":%s,"result":{"config":{}}}\n' "$id" ;;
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
