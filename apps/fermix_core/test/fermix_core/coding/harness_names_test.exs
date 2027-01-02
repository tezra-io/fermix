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
      @executor <> "antigravity_account.ex",
      @executor <> "antigravity_usage.ex"
    ],
    "claude" => [
      @executor <> "claude_account.ex",
      @executor <> "claude_branch.ex",
      @executor <> "claude_evidence.ex",
      @executor <> "claude_flags.ex",
      @executor <> "claude_history.ex",
      @executor <> "claude_host.ex",
      @executor <> "claude_permissions.ex",
      @executor <> "claude_record.ex",
      @executor <> "claude_rewind.ex",
      @executor <> "claude_source.ex",
      @executor <> "claude_terminal_plugin.ex",
      @executor <> "claude_terminal_request.ex",
      @executor <> "claude_terminal_steps.ex",
      @executor <> "claude_terminal_supervisor.ex",
      @executor <> "claude_terminal_switch.ex",
      @executor <> "claude_transcript.ex",
      @executor <> "claude_usage.ex",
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
      @executor <> "codex_goal.ex",
      @executor <> "codex_history.ex",
      @executor <> "codex_holds.ex",
      @executor <> "codex_host.ex",
      @executor <> "codex_items.ex",
      @executor <> "codex_login.ex",
      @executor <> "codex_permissions.ex",
      @executor <> "codex_reader.ex",
      @executor <> "codex_rewind.ex",
      @executor <> "codex_rpc.ex",
      @executor <> "codex_server.ex",
      @executor <> "codex_server_asks.ex",
      @executor <> "codex_server_calls.ex",
      @executor <> "codex_server_socket.ex",
      @executor <> "codex_server_state.ex",
      @executor <> "codex_server_threads.ex",
      @executor <> "codex_source.ex",
      @executor <> "codex_usage.ex",
      @executor <> "codex_watch.ex",
      @worker <> "codex.ex",
      @worker <> "codex/"
    ]
  }

  @others [
    # A run that a chat, a job or a preset starts once, by an adapter of its own
    # (`FermixCore.Harness.Adapter`) or a command named after the program: what the
    # adapters do and why one refuses, and the names the table of those runs took at first.
    {"a run started once",
     [
       @core <> "coding/executor/preset.ex",
       @core <> "harness/adapters/",
       @core <> "memory/repo.ex",
       @core <> "sandbox/command_capabilities.ex",
       @core <> "sandbox/command_tool.ex",
       @core <> "tools/harness_support.ex"
     ]},
    # The model provider that signs in with the same account, and its models.
    {"a model provider",
     [
       "apps/fermix_core/lib/fermix/cli/auth_command.ex",
       "apps/fermix_core/lib/fermix/cli/doctor/checks.ex",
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
    # The one list of which harnesses a chat or a job can start, the models Codex offers a
    # run, and the ChatGPT sign-in that a model provider takes over. The rest of the file
    # finds any harness's program, folder and files.
    (@core <> "harness/vendors.ex") => 13,
    # What two migrations made of the sessions a store had when there were two harnesses.
    # A migration that ran is never rewritten.
    (@core <> "coding/store/schema.ex") => 2,
    # What a migration renamed: the two tools that each started one harness.
    (@core <> "memory/repo/coding_run_rename_sql.ex") => 1,
    # Two targets of `setup.detect`, by the names released apps ask for them: whether the
    # program of a model provider's vendor has a sign-in here that the provider can take over.
    (@core <> "management/detect.ex") => 7,
    # The same two model providers on the setup page: how each signs in, and the sign-in it
    # can take over.
    (@web <> "setup_live.ex") => 8,
    (@web <> "setup_live/components.ex") => 6
  }

  # The tools that each started one harness, before one tool started any (`Tools.CodingRun`),
  # and the one file that may still say them: the migration that renamed them in a home.
  @old_tools ~r/\b(codex_run|claude_code_run)\b/
  @old_tools_renamed @core <> "memory/repo/coding_run_rename_sql.ex"

  setup_all do
    sources =
      for app <- @apps,
          path <- files(app),
          into: %{},
          do: {TestSourceScan.relative_path(path), TestSourceScan.read!(path)}

    named =
      for {path, source} <- sources,
          lines = naming(source),
          lines != [],
          into: %{},
          do: {path, lines}

    refute named == %{}, "the scan found no name at all, so it would pass whatever the code says"
    %{named: named, sources: sources}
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

  test "a tool that started one harness is named by the migration that renamed it alone", ctx do
    saying = for {path, source} <- ctx.sources, source =~ @old_tools, do: path

    assert saying == [@old_tools_renamed],
           "one tool starts any harness (`FermixCore.Tools.CodingRun`), and no code or doc " <>
             "says the two before it: #{Enum.join(saying -- [@old_tools_renamed], ", ")}"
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
    |> TestSourceScan.code_lines()
    |> Enum.filter(fn {_at, line} -> line =~ name end)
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
