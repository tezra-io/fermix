defmodule FermixCore.Coding.HarnessNamesTest do
  @moduledoc """
  Holds the harness boundary (`FermixCore.Coding.Harness`): shared code asks a
  harness what it can do and never names one. This reads the apps' own source and
  counts the lines of code that hold a harness's name, as a string, an atom, a
  pattern, a list, a module or a function. A word that starts with one counts too,
  such as `codex_page` or `:claude_config_dir`; prose in a comment or a doc does not.

  Shared code has no such line, and there is no budget for one: a line that names a
  harness is a question the behaviour has yet to be asked, however small it looks.
  The names come from the list, so the next harness is held to this the day it is
  added.

  A harness's own modules may name it (`@own`). They go with it when it is removed.
  Some other code speaks of a different thing that has the same name (`@others`), and
  each such place says what. Both lists only shrink: a path that no longer names a
  harness fails here until it is taken off. A file that is shared but for one such
  thing (`@partly`) may name a harness on the lines that thing takes, and on no other.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Harnesses
  alias FermixTestSupport.TestSourceScan

  @core "apps/fermix_core/lib/fermix_core/"
  @executor @core <> "coding/executor/"
  @worker "apps/fermix_coding/lib/fermix_coding/"
  @web "apps/fermix_web/lib/fermix_web_web/live/"

  @apps ~w(fermix_core fermix_coding fermix_channels fermix_web)

  # The boundary itself: a harness's module, and the list.
  @boundary [@core <> "coding/harness/", @core <> "coding/harnesses.ex"]

  # The modules that speak one program's protocol or read its files, by the harness
  # that owns them.
  @own %{
    "antigravity" => [
      @executor <> "antigravity_account.ex"
    ],
    "claude" => [
      @executor <> "claude_account.ex",
      @executor <> "claude_evidence.ex",
      @executor <> "claude_flags.ex",
      @executor <> "claude_history.ex",
      @executor <> "claude_host.ex",
      @executor <> "claude_permissions.ex",
      @executor <> "claude_record.ex",
      @executor <> "claude_source.ex",
      @executor <> "claude_terminal_plugin.ex",
      @executor <> "claude_terminal_request.ex",
      @executor <> "claude_terminal_steps.ex",
      @executor <> "claude_terminal_supervisor.ex",
      @executor <> "claude_terminal_switch.ex",
      @executor <> "claude_transcript.ex",
      # Its own switch (`ClaudeTerminalSwitch`), as a row an app draws and as a card of the
      # setup page.
      @core <> "management/settings/terminal_requests.ex",
      @web <> "setup_live/terminal_requests.ex",
      @worker <> "claude.ex",
      @worker <> "claude/"
    ],
    "codex" => [
      @executor <> "codex_account.ex",
      @executor <> "codex_evidence.ex",
      @executor <> "codex_history.ex",
      @executor <> "codex_holds.ex",
      @executor <> "codex_host.ex",
      @executor <> "codex_items.ex",
      @executor <> "codex_login.ex",
      @executor <> "codex_permissions.ex",
      @executor <> "codex_reader.ex",
      @executor <> "codex_rpc.ex",
      @executor <> "codex_source.ex",
      @executor <> "codex_watch.ex",
      @worker <> "codex.ex",
      @worker <> "codex/"
    ]
  }

  @others [
    # A run that a chat, a job or a preset starts once, by a tool or a command named
    # after the program. It has adapters of its own (`FermixCore.Harness.Adapter`).
    {"a run started once",
     [
       "apps/fermix_core/lib/fermix/cli/doctor/checks.ex",
       @core <> "capabilities/",
       @core <> "coding/executor/preset.ex",
       @core <> "cues/follow_up_readiness.ex",
       @core <> "harness/adapters/",
       @core <> "harness/delivery.ex",
       @core <> "memory/repo.ex",
       @core <> "prompt/runtime_sections.ex",
       @core <> "sandbox/command_capabilities.ex",
       @core <> "sandbox/command_tool.ex",
       @core <> "tools/"
     ]},
    # The model provider that signs in with the same account, and its models.
    {"a model provider",
     [
       "apps/fermix_core/lib/fermix/cli/auth_command.ex",
       "apps/fermix_core/lib/fermix/cli/voice_command.ex",
       @core <> "agents/turn_runner.ex",
       @core <> "auth/",
       @core <> "management/auth.ex",
       @core <> "management/placement.ex",
       @core <> "prompt/model_overlays.ex",
       @core <> "providers/",
       @core <> "readiness.ex",
       @core <> "setup/doctor.ex"
     ]},
    # Another program's file of tool servers, which the owner imports.
    {"an import from another program", [@core <> "management/mcp_servers/"]}
  ]

  @partly %{
    # Which programs the run tools start once, the models Codex offers one of them, and
    # the ChatGPT sign-in that a model provider takes over. The rest of the file finds
    # any harness's program, folder and files.
    (@core <> "harness/vendors.ex") => 13,
    # What two migrations made of the sessions a store had when there were two harnesses.
    # A migration that ran is never rewritten.
    (@core <> "coding/store/schema.ex") => 2,
    # Two targets of `setup.detect`, by the names released apps ask for them: whether the
    # program of a model provider's vendor has a sign-in here that the provider can take over.
    (@core <> "management/detect.ex") => 7,
    # The same two model providers on the setup page: how each signs in, and the sign-in it
    # can take over.
    (@web <> "setup_live.ex") => 8,
    (@web <> "setup_live/components.ex") => 6
  }

  setup_all do
    named =
      for app <- @apps,
          path <- files(app),
          lines = naming(TestSourceScan.read!(path)),
          lines != [],
          into: %{},
          do: {TestSourceScan.relative_path(path), lines}

    refute named == %{}, "the scan found no name at all, so it would pass whatever the code says"
    %{named: named}
  end

  test "shared code names no harness", ctx do
    others = Enum.flat_map(@others, &elem(&1, 1)) ++ Map.keys(@partly)
    allowed = @boundary ++ Enum.concat(Map.values(@own)) ++ others
    shared = Map.reject(ctx.named, fn {path, _lines} -> under?(path, allowed) end)

    assert shared == %{},
           "shared code names a harness, and there is no budget for that: ask the harness " <>
             "instead (`FermixCore.Coding.Harness`), or give it the question.\n" <> told(shared)
  end

  test "each file that may name a harness is there and still does", ctx do
    others = Enum.flat_map(@others, &elem(&1, 1))

    for path <- @boundary ++ Enum.concat(Map.values(@own)) ++ others do
      assert Enum.any?(ctx.named, fn {named, _lines} -> under?(named, [path]) end),
             "#{path} names no harness any more: take it off the list in this test"
    end
  end

  test "a shared file that also holds one of those names no harness anywhere else", ctx do
    for {path, count} <- @partly do
      named = Map.get(ctx.named, path, [])

      assert length(named) == count,
             "#{path} names a harness on #{length(named)} lines where the one thing that may " <>
               "takes #{count}. A line of that thing changes its count here. Any other asks " <>
               "the harness instead (`FermixCore.Coding.Harness`).\n" <> told(%{path => named})
    end
  end

  test "a harness's own modules are those of one on the list" do
    assert Map.keys(@own) -- Harnesses.names() == []
  end

  test "a line of code counts, and a line of prose does not" do
    source = ~S'''
    defmodule Shared do
      @moduledoc """
      Reads what Codex wrote.
      """
      # Claude Code keeps its own.
      @both ~w(codex claude)
      @doc "What codex says."
      def said(%{vendor: "claude"}), do: ClaudeHost.said()
      def said(%{agent: :codex} = task), do: codex_said(task)
      def named(id), do: {"login.codex", Harness.Codex.name(), id}
      def model, do: {"claude-opus-5-5", :openai_codex}
    end
    '''

    assert source |> naming() |> Enum.map(&elem(&1, 0)) == [6, 8, 9, 10]
  end

  defp files(app) do
    TestSourceScan.umbrella_root()
    |> Path.join("apps/#{app}/lib")
    |> TestSourceScan.files_under([".ex"])
  end

  # The numbered lines of `source` that name a harness, prose left out.
  defp naming(source) do
    name = name()

    source
    |> String.split("\n")
    |> Enum.with_index(&{&2 + 1, &1})
    |> code(nil, [])
    |> Enum.filter(fn {_at, line} -> line =~ name end)
  end

  # `ends` is the line that closes the doc being read, nil outside of one.
  defp code([], _ends, kept), do: Enum.reverse(kept)
  defp code([{_at, ends} | rest], ends, kept), do: code(rest, nil, kept)
  defp code([_prose | rest], ends, kept) when is_binary(ends), do: code(rest, ends, kept)

  defp code([{_at, line} = numbered | rest], nil, kept) do
    cond do
      doc = Regex.run(~r/^(\s*)@(?:module|type)?doc (?:~[sS])?"""/, line) ->
        code(rest, Enum.at(doc, 1) <> ~S("""), kept)

      line =~ ~r/^\s*(#(?!\{)|@(module|type)?doc\b)/ ->
        code(rest, nil, kept)

      true ->
        code(rest, nil, [numbered | kept])
    end
  end

  # A harness's name where a word starts, but for a model's id (`claude-opus-5-5`),
  # which is the vendor's and no harness's.
  defp name do
    names = Enum.map_join(Harnesses.names(), "|", &Regex.escape/1)
    Regex.compile!("(?<![A-Za-z0-9_-])(#{names})(?!-)", "i")
  end

  defp under?(path, places), do: Enum.any?(places, &String.starts_with?(path, &1))

  defp told(files) do
    lines =
      for {path, lines} <- Enum.sort(files), {at, line} <- lines, do: "  #{path}:#{at}: #{line}"

    Enum.join(lines, "\n")
  end
end
