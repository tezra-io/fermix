defmodule FermixCore.Coding.ClaudeFlagsTest do
  @moduledoc "How Claude Code last ran a session, read from the session's own file."
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.ClaudeFlags
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.ClaudeRequests
  alias FermixTestSupport.SafeRm

  @id "0a1b2c3d-1111-4222-8333-444455556666"

  setup do
    dir = SafeRm.make_tmp_dir!("claude-flags")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    work = Path.join(dir, "work")
    project = Path.join([dir, "projects", "-orchard"])
    for folder <- [work, project], do: File.mkdir_p!(folder)
    {:ok, work} = PathPolicy.resolve_links(work)
    file = Path.join(project, @id <> ".jsonl")
    opened = %{type: "user", uuid: "u1", sessionId: @id, cwd: work, message: %{content: "Count"}}
    ClaudeRequests.append!(file, [opened])
    %{transcript: file, session: %{native_id: @id, cwd: work}, opts: [claude_config_dir: dir]}
  end

  defp last(c), do: ClaudeFlags.last(c.session, c.opts)
  defp ran(c, rows), do: ClaudeRequests.append!(c.transcript, rows)

  test "a session says whether it ran with the flags, in a terminal and driven", c do
    for from <- ~w(repl_main_thread sdk), flags <- [:off, :on] do
      ran(c, ClaudeRequests.rows(flags, from))
      assert last(c) == {:ok, flags}
    end
  end

  # Claude Code writes a shape once, however often it is asked for again.
  test "the newest turn's request counts, whose shape can stand far before it", c do
    ran(c, ClaudeRequests.rows(:off))
    ran(c, ClaudeRequests.rows(:on))
    ran(c, List.duplicate(%{type: "assistant", message: %{content: "pear"}}, 5_000))
    [_shape, again] = ClaudeRequests.rows(:off)
    ran(c, [again])
    assert last(c) == {:ok, :off}
  end

  test "a helper's or an errand's request is not the session's own", c do
    ran(c, ClaudeRequests.rows(:off))
    for from <- ["agent:general-purpose", "compact"], do: ran(c, ClaudeRequests.rows(:on, from))
    assert last(c) == {:ok, :off}
  end

  test "words in a message that look like such a row are no row", c do
    ran(c, ClaudeRequests.rows(:off))
    [shape, request] = for row <- ClaudeRequests.rows(:on), do: Jason.encode!(row)
    ran(c, [%{type: "user", message: %{content: shape <> "\n" <> request}}])
    ran(c, [%{type: "user", toolUseResult: Enum.map([shape, request], &Jason.decode!/1)}])
    assert last(c) == {:ok, :off}
  end

  # An older Claude Code writes no such rows, and a newer one can write others.
  test "a file that does not say so tells nothing", c do
    assert last(c) == {:error, :not_told}

    %{on: on, off: off} = Map.new([:on, :off], &{&1, ClaudeRequests.tools(&1)})
    [marked, header] = [["oauth-2030-01-02"], ClaudeRequests.betas(:off)]

    for {name, tools, betas} <- [{"both", on, header}, {"neither", off, marked}] do
      ran(c, [ClaudeRequests.shape(name, tools), ClaudeRequests.request(name, betas, "sdk")])
      assert last(c) == {:error, :not_told}
    end
  end

  test "a row of another form tells nothing, and no older one is asked instead", c do
    [shape, request] = ClaudeRequests.rows(:off)

    for other <- [
          [%{request | params: "none"}],
          [%{request | params: %{betas: nil}}],
          [Map.delete(request, :shapeHash)],
          [%{request | shapeHash: "never-written"}],
          [
            %{shape | shapeHash: "other", shape: %{tools: "none"}},
            %{request | shapeHash: "other"}
          ]
        ] do
      ran(c, ClaudeRequests.rows(:off))
      assert last(c) == {:ok, :off}
      ran(c, other)
      assert last(c) == {:error, :not_told}
    end
  end

  test "a session without a file on this computer has none to ask", c do
    SafeRm.rm!(c.transcript)
    assert last(c) == {:error, :history_unavailable}
  end
end
