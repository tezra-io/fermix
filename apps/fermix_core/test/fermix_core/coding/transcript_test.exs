defmodule FermixCore.Coding.TranscriptTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.RawFile
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-0000000000b1"

  setup do
    root = SafeRm.make_tmp_dir!("transcript")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    %{path: Path.join(root, @id <> ".jsonl")}
  end

  # Past the most folders it looks through, a session whose file is not known is not
  # found, wherever it is.
  test "a session is looked for in 2,048 project folders, and in no more", ctx do
    home = Path.dirname(ctx.path)
    [_ | rest] = folders = for n <- 1..2_048, do: Path.join([home, "projects", "p#{n}"])
    Enum.each(folders, &(:ok = RawFile.mkdir_p(&1)))
    path = Path.join(List.last(rest), @id <> ".jsonl")
    said = %{type: "user", sessionId: @id, cwd: home, message: %{content: "Count the crates"}}
    File.write!(path, Jason.encode!(said) <> "\n")

    find = fn ->
      ClaudeTranscript.resolve(%{native_id: @id, cwd: home}, claude_config_dir: home)
    end

    {:ok, real} = PathPolicy.resolve_links(path)
    assert find.() == {:ok, real}
    :ok = RawFile.mkdir_p(Path.join([home, "projects", "one-more"]))
    assert find.() == {:error, :history_unavailable}
  end

  test "a place's turn is the last prompt before it, and where that prompt is", ctx do
    lines = [
      line("u1", "user", "Count the crates"),
      line("a1", "assistant", "Twelve"),
      line("u2", "user", [%{type: "text", text: "And the baskets?"}]),
      line("r1", "user", [%{type: "tool_result", tool_use_id: "c1", content: "four"}]),
      line("r2", "user", [
        %{type: "tool_result", tool_use_id: "c2", content: [%{type: "text", text: "six"}]}
      ]),
      Jason.encode!(%{type: "user", uuid: "s1", isSidechain: true, message: %{content: "Aside"}}) <>
        "\n",
      line("a2", "assistant", "Six")
    ]

    [first, reply, second | _] = places(lines)
    fd = opened(ctx.path, lines)
    size = byte_size(IO.iodata_to_binary(lines))
    assert before(fd, size, @id) == {:ok, {second, "u2"}}
    assert before(fd, second, @id) == {:ok, {first, "u1"}}
    assert before(fd, reply, @id) == {:ok, {first, "u1"}}
    assert before(fd, 0, @id) == {:ok, {0, nil}}
    # A row of another session's is not this one's prompt.
    other = "70000000-0000-4000-8000-0000000000b2"
    assert before(fd, size, other) == {:ok, {0, nil}}
  end

  # The words of a prompt can be anything, the names of a result's fields among them.
  test "a prompt that says tool_result is a prompt", ctx do
    lines = [line("u1", "user", "tool_result"), line("a1", "assistant", "What about it?")]
    fd = opened(ctx.path, lines)
    assert {:ok, {0, "u1"}} = before(fd, Enum.at(places(lines), 1), @id)
  end

  test "past a line that cannot be read a place has no turn", ctx do
    prompt = line("u1", "user", "Count the crates")
    after_it = line("a1", "assistant", "Twelve")

    for broken <- [~s(broken "user" line\n), "cut off\n", ~s({"type":"user"\n)] do
      lines = [prompt, broken, after_it]
      [_, at, stop] = places(lines)
      fd = opened(ctx.path, lines)
      assert before(fd, stop, @id) == {:ok, {at, nil}}
      assert before(fd, at, @id) == {:ok, {0, "u1"}}
    end

    huge = line("a0", "assistant", String.duplicate("h", 16_800_000))
    lines = [prompt, huge, after_it]
    [_, _, stop] = places(lines)
    fd = opened(ctx.path, lines)
    assert before(fd, stop, @id) == {:ok, {stop, nil}}
  end

  # A command opens a turn once Claude answers it; one nobody answered, such
  # as one that sets a model, leaves the turn it was run in as it was.
  test "a command is a turn only when Claude answered it", ctx do
    prompt = line("u1", "user", "Count the crates")
    reply = line("a1", "assistant", "Twelve")
    command = &line(&1, "user", "<command-name>/orchard</command-name>")
    printed = line("o1", "user", "<local-command-stdout>Set</local-command-stdout>")
    shell = line("b1", "user", "<bash-input>ls</bash-input>")
    listed = line("b2", "user", "<bash-stdout>crates</bash-stdout>")

    report =
      Jason.encode!(%{
        type: "user",
        uuid: "r1",
        sessionId: @id,
        origin: %{kind: "task-notification"},
        message: %{content: "<task-notification>done</task-notification>"}
      }) <> "\n"

    own = line("s1", "assistant", "No response requested.", %{model: "<synthetic>"})

    for {rows, turn} <- [
          {[command.("c1"), reply], "c1"},
          {[shell, listed, reply], "b1"},
          {[command.("c1"), printed], "u1"},
          {[command.("c1"), printed, own], "u1"},
          {[shell, listed], "u1"},
          {[command.("c1"), printed, command.("c2"), reply], "c2"},
          {[command.("c1"), printed, report, reply], "u1"},
          {[command.("c1"), reply, report, reply], "c1"}
        ] do
      lines = [prompt, reply | rows]
      fd = opened(ctx.path, lines)
      size = byte_size(IO.iodata_to_binary(lines))
      assert {:ok, {_, ^turn}} = before(fd, size, @id)
      decoded = lines |> Enum.reverse() |> Enum.map(&Jason.decode!/1)
      assert ClaudeTranscript.latest_turn(decoded) == turn
    end

    # A place between a command and its answer: the row after it says which.
    lines = [prompt, reply, command.("c1"), reply]
    fd = opened(ctx.path, lines)
    at = Enum.at(places(lines), 3)
    assert {:ok, %{id: "c1"}} = ClaudeTranscript.turn_before(fd, at, @id, true)
    assert {:ok, %{id: "u1", asked: asked}} = ClaudeTranscript.turn_before(fd, at, @id, false)
    assert {start, ^at, _line} = asked
    assert start == Enum.at(places(lines), 2)
  end

  test "a turn is looked for in 64 MiB, and past them there is none", ctx do
    step = line("a1", "assistant", String.duplicate("s", 1_000_000))
    prompt = line("u1", "user", "Go on")
    held = for _ <- 1..66, do: step
    fd = opened(ctx.path, [prompt, held])
    size = byte_size(prompt) + 66 * byte_size(step)
    assert {:ok, {0, "u1"}} = before(fd, size, @id)

    fd = opened(ctx.path, [prompt, held, step, step])
    size = size + 2 * byte_size(step)
    assert {:ok, {gave_up, nil}} = before(fd, size, @id)
    assert gave_up in (size - 67_108_864)..size
    assert {:ok, {0, "u1"}} = before(fd, gave_up, @id)
  end

  test "a row's model is the one that wrote it, never Claude Code's own replies'" do
    row = &%{"type" => "assistant", "message" => %{"model" => &1, "content" => []}}
    assert ClaudeTranscript.model([row.("meadow-5-2"), row.("meadow-4-9")]) == "meadow-5-2"
    assert ClaudeTranscript.model([row.("<synthetic>"), row.("meadow-4-9")]) == "meadow-4-9"
    assert ClaudeTranscript.model([%{"type" => "user", "message" => %{"content" => "Go"}}]) == nil
  end

  # The turn a place is in, as the end of a transcript has it.
  defp before(fd, at, id) do
    {:ok, turn} = ClaudeTranscript.turn_before(fd, at, id, false)
    {:ok, {turn.from, turn.id}}
  end

  defp opened(path, data) do
    File.write!(path, data)
    {:ok, fd} = :file.open(path, [:binary, :read, :raw])
    fd
  end

  defp places(lines), do: Enum.scan([0 | lines], &(&2 + byte_size(&1))) |> Enum.drop(-1)

  defp line(uuid, type, content, message \\ %{}) do
    message = Map.put(message, :content, content)
    Jason.encode!(%{type: type, uuid: uuid, sessionId: @id, message: message}) <> "\n"
  end
end
