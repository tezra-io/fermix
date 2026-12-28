defmodule FermixCore.Coding.PreviewTest do
  # Each chunk of a preview is served only while the file is still the one
  # it opened. A file that moved, went or was edited ends the stream as
  # `file_changed`; a fault that kept the computer from checking (the
  # store, the file system, Git) ends it as that fault, never as a change.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Preview
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm

  @fault {:store_unavailable, :disk_io}
  # Five steps of a phone's.
  @large 200_000

  setup do
    root = SafeRm.make_tmp_dir!("coding-preview")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, "repo/docs"))
    # Files open only a checkout's physical path (macOS's tmp is a link).
    {:ok, dir} = PathPolicy.resolve_links(Path.join(root, "repo"))
    n = System.unique_integer([:positive])
    active = :"code_preview_active_#{n}"
    clients = :"code_preview_clients_#{n}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: clients})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    # The store fails every folder read after the one `limit` names.
    reads = :counters.new(1, [])
    limit = :atomics.new(1, [])
    :atomics.put(limit, 1, 1_000_000)

    answer = fn
      :seal_key ->
        {:ok, "seal"}

      {:folder, _, "f1"} ->
        :counters.add(reads, 1, 1)

        if :counters.get(reads, 1) > :atomics.get(limit, 1),
          do: {:error, @fault},
          else: {:ok, %{approved: true, revision: 1, cwd: dir}}
    end

    s = %{
      store: CatalogStub.start!(answer),
      # Every file is read within its stamp's second here, so what the stamp
      # may not show is checked; `settled/1` is a file written long before.
      opts: [
        now_s: fn -> 0 end,
        protected: [],
        home: Path.join(root, "private"),
        active: active,
        registry: clients,
        sessions: sessions
      ],
      home: "home",
      owner: "owner",
      actor: "owner",
      executor_id: "lab",
      binding_revision: 1,
      device: "phone",
      client: :phone,
      authorized?: fn -> true end
    }

    task = %{
      task_id: "t1",
      revision: 3,
      root: dir,
      cwd: dir,
      folder_id: "f1",
      project_id: "p1",
      generation: "g"
    }

    fail_after_next = fn -> :atomics.put(limit, 1, :counters.get(reads, 1) + 1) end
    asked = fn -> :counters.get(reads, 1) end
    %{dir: dir, s: s, task: task, fail_after_next: fail_after_next, asked: asked}
  end

  defp settled(ctx) do
    later = System.os_time(:second) + 10
    put_in(ctx.s.opts[:now_s], fn -> later end)
  end

  # Text whose every step differs from every other.
  defp text(size),
    do:
      binary_part(Enum.map_join(1..(div(size, 8) + 1), &String.pad_leading("#{&1}", 8)), 0, size)

  for {client, size, steps} <- [
        {:desktop, 1_100_000, [524_288, 524_288, 51_424]},
        {:phone, 100_000, [45_000, 45_000, 10_000]},
        {:phone, 90_000, [45_000, 45_000]},
        {:desktop, 0, [0]}
      ] do
    test "a #{client}'s steps of #{size} bytes hold chunk_bytes each but the last", ctx do
      text = text(unquote(size))
      File.write!(Path.join(ctx.dir, "docs/plan.md"), text)
      s = %{ctx.s | client: unquote(client)}
      req = %{"file_id" => file_id(%{ctx | s: s}, "plan.md"), "view" => "file"}

      assert {:ok, %{chunk_bytes: step, size: unquote(size)} = open} =
               Preview.open(s, ctx.task, req)

      assert step == %{desktop: 524_288, phone: 45_000}[unquote(client)]
      fetch = %{"blob_id" => open.blob_id, "sha256" => open.sha256}
      last = length(unquote(steps)) - 1

      parts =
        for {bytes, n} <- Enum.with_index(unquote(steps)) do
          at = n * step
          assert {:ok, page} = Preview.fetch(s, ctx.task, Map.put(fetch, "offset", at))
          assert page.offset == at and page.done == (n == last)
          assert page.next_offset == if(n < last, do: at + step)
          part = Base.decode64!(page.data)
          assert byte_size(part) == bytes
          part
        end

      assert IO.iodata_to_binary(parts) == text
      assert Preview.fetch(s, ctx.task, Map.put(fetch, "offset", 0)) == {:error, :expired_blob}
    end
  end

  test "four steps at once in any order serve the file, and the last one left ends it", ctx do
    text = text(@large)
    File.write!(Path.join(ctx.dir, "docs/plan.md"), text)
    fetch = opened(ctx, file_id(ctx, "plan.md"), "file")
    pull = &Preview.fetch(ctx.s, ctx.task, %{fetch | "offset" => &1})

    for wrong <- [1, 44_999, 45_001, @large, 225_000],
        do: assert(pull.(wrong) == {:error, :invalid_offset})

    # The end of the file comes first here, and one step twice.
    early =
      [180_000, 45_000, 90_000, 0]
      |> Task.async_stream(&{&1, pull.(&1)}, max_concurrency: 4, timeout: 10_000)
      |> Map.new(fn {:ok, {at, {:ok, page}}} -> {at, Base.decode64!(page.data)} end)

    assert {:ok, %{offset: 45_000}} = pull.(45_000)
    assert {:ok, %{done: false, next_offset: 180_000, data: left}} = pull.(135_000)

    parts =
      early |> Map.put(135_000, Base.decode64!(left)) |> Enum.sort() |> Enum.map(&elem(&1, 1))

    assert IO.iodata_to_binary(parts) == text
    assert pull.(0) == {:error, :expired_blob}
  end

  test "a release ends a preview whatever steps are still asked", ctx do
    File.write!(Path.join(ctx.dir, "docs/plan.md"), text(@large))
    fetch = opened(ctx, file_id(ctx, "plan.md"), "file")
    pull = &Preview.fetch(ctx.s, ctx.task, %{fetch | "offset" => &1})
    asked = for at <- [0, 45_000, 90_000], do: Task.async(fn -> pull.(at) end)
    assert :ok = Preview.close(ctx.s, {ctx.task.task_id, fetch["blob_id"]})

    for answer <- Task.await_many(asked, 10_000),
        do: assert(match?({:ok, _}, answer) or answer == {:error, :expired_blob})

    assert pull.(135_000) == {:error, :expired_blob}
  end

  # A step asks the store for the folder's grant once, and once more when the
  # file is read whole again.
  test "a file is read whole again once at most, and not at all when its stamp shows any edit",
       ctx do
    for {scope, again} <- [{ctx.s, 1}, {settled(ctx).s, 0}] do
      File.write!(Path.join(ctx.dir, "docs/plan.md"), text(@large))
      ctx = %{ctx | s: scope}
      fetch = opened(ctx, file_id(ctx, "plan.md"), "file")
      before = ctx.asked.()

      for at <- [0, 45_000, 90_000, 135_000, 180_000],
          do: assert({:ok, _} = Preview.fetch(scope, ctx.task, %{fetch | "offset" => at}))

      assert ctx.asked.() - before == 5 + again
    end
  end

  test "an edit ends the preview at the next step, whatever its size", ctx do
    path = Path.join(ctx.dir, "docs/plan.md")
    File.write!(path, text(@large))
    fetch = opened(ctx, file_id(ctx, "plan.md"), "file")
    pull = &Preview.fetch(ctx.s, ctx.task, %{fetch | "offset" => &1})
    assert {:ok, _} = pull.(0)
    File.write!(path, "Another plan.\n")
    assert pull.(45_000) == {:error, :file_changed}
    assert pull.(90_000) == {:error, :expired_blob}
  end

  test "a chunk names a folder the computer may not read as that; an edited file is changed",
       ctx do
    docs = Path.join(ctx.dir, "docs")
    File.write!(Path.join(docs, "plan.md"), String.duplicate("Retry.\n", div(@large, 7)))
    File.write!(Path.join(docs, "note.md"), "The retry waits.\n")
    note = file_id(ctx, "note.md")

    # A step before the last one left checks the file's stamp only.
    first = opened(ctx, file_id(ctx, "plan.md"), "file")
    assert {:ok, %{next_offset: middle}} = Preview.fetch(ctx.s, ctx.task, first)
    unsearchable(docs)

    assert Preview.fetch(ctx.s, ctx.task, %{first | "offset" => middle}) ==
             {:error, :folder_unreadable}

    # The step that completes a preview reads the file again.
    File.chmod!(docs, 0o755)
    fetch = opened(ctx, note, "file")
    File.chmod!(docs, 0o000)
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :folder_unreadable}

    File.chmod!(docs, 0o755)
    fetch = opened(ctx, note, "file")
    File.write!(Path.join(docs, "note.md"), "The retry waits twice.\n")
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :file_changed}
  end

  test "a chunk names a store fault as the store's", ctx do
    File.write!(Path.join(ctx.dir, "docs/note.md"), "The retry waits.\n")
    fetch = opened(ctx, file_id(ctx, "note.md"), "file")

    # `fetch/3` checks the grant, then the chunk reads the file again.
    ctx.fail_after_next.()
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, @fault}
  end

  test "a diff's chunk names a Git fault as Git's", ctx do
    committed(ctx, "first\nbefore\n")
    File.write!(Path.join(ctx.dir, "docs/code.txt"), "first\nafter\n")

    fetch = opened(ctx, file_id(ctx, "code.txt"), "diff")
    dot = Path.join(ctx.dir, ".git")
    File.chmod!(dot, 0o000)
    on_exit(fn -> File.chmod(dot, 0o755) end)
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :invalid_git_directory}
  end

  test "a diff asks Git once where the checkout stands, and ends once it moved", ctx do
    test = self()

    git = fn name ->
      send(test, {:started, name})
      System.find_executable(name)
    end

    ctx = put_in(ctx.s.opts[:find_executable], git)
    committed(ctx, "before\n")
    File.write!(Path.join(ctx.dir, "docs/code.txt"), text(100_000) <> "\n")

    fetch = opened(ctx, file_id(ctx, "code.txt"), "diff")
    pull = &Preview.fetch(ctx.s, ctx.task, %{fetch | "offset" => &1})
    assert {:ok, %{done: false}} = pull.(0)
    assert {:ok, %{done: false}} = pull.(45_000)
    refute_received {:started, _}
    assert {:ok, %{done: true}} = pull.(90_000)
    assert_received {:started, "git"}
    refute_received {:started, _}

    fetch = opened(ctx, file_id(ctx, "code.txt"), "diff")
    git(ctx.dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test
                     commit -q --allow-empty -m next))

    for at <- [0, 45_000],
        do: assert({:ok, _} = Preview.fetch(ctx.s, ctx.task, %{fetch | "offset" => at}))

    assert Preview.fetch(ctx.s, ctx.task, %{fetch | "offset" => 90_000}) ==
             {:error, :file_changed}
  end

  # What the step did stays readable once the file is another one, or gone.
  test "a step's file opens as that step changed it, from the agent's own record", ctx do
    old = Enum.map(1..4, &"-old #{&1}")
    new = Enum.map(1..4, &"+new #{&1}")
    ctx = edited(ctx, "docs/code.txt", old ++ new)
    refute File.exists?(Path.join(ctx.dir, "docs/code.txt"))

    assert %{files: [%{name: "docs/code.txt", more: true, file_id: id, lines: lines}]} =
             change(ctx)

    assert length(lines) == 5
    fetch = opened(ctx, id, "diff")
    assert {:ok, %{done: true, data: data}} = Preview.fetch(ctx.s, ctx.task, fetch)

    assert Base.decode64!(data) ==
             Enum.join(
               ["--- a/docs/code.txt", "+++ b/docs/code.txt", "@@ -1,4 +1,4 @@"] ++ old ++ new,
               "\n"
             ) <>
               "\n"

    # It is no file of the folder's, and no output.
    for view <- ["file", "output"],
        do:
          assert({:error, _} = Preview.open(ctx.s, ctx.task, %{"file_id" => id, "view" => view}))

    rewritten = edited(ctx, "docs/code.txt", old)
    asked = %{"file_id" => id, "view" => "diff"}
    assert Preview.open(rewritten.s, rewritten.task, asked) == {:error, :output_changed}
  end

  # A Claude session whose one step gave `docs/code.txt` these lines.
  defp edited(ctx, name, lines) do
    id = "70000000-0000-4000-8000-000000000002"
    config = Path.join(Path.dirname(ctx.dir), "claude")
    file = Path.join([config, "projects/orders", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))

    row = %{
      "type" => "user",
      "uuid" => "u-1",
      "sessionId" => id,
      "message" => %{"content" => [%{"type" => "tool_result", "tool_use_id" => "e1"}]},
      "toolUseResult" => %{
        "filePath" => Path.join(ctx.dir, name),
        "structuredPatch" => [%{"oldStart" => 1, "newStart" => 1, "lines" => lines}]
      }
    }

    File.write!(file, Jason.encode!(row) <> "\n")
    ctx = put_in(ctx.s.opts[:vendor_opts], claude_config_dir: config)
    %{ctx | task: Map.merge(ctx.task, %{agent: "claude", native_id: id, source_path: file})}
  end

  defp change(ctx) do
    assert {:ok, reference} = Reference.context(ctx.s, ctx.task)
    opts = [reference: reference] ++ ctx.s.opts[:vendor_opts]
    assert {:ok, %{items: [%{change: change}]}} = History.page(ctx.task, :phone, %{}, opts)
    change
  end

  # `docs/code.txt` with `text` in the checkout's one commit.
  defp committed(ctx, text) do
    File.write!(Path.join(ctx.dir, "docs/code.txt"), text)
    git(ctx.dir, ~w(init -q))
    git(ctx.dir, ~w(add -- docs/code.txt))
    git(ctx.dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m init))
  end

  # Opens the file and answers the request for its first chunk.
  defp opened(ctx, id, view) do
    req = %{"file_id" => id, "view" => view}
    assert {:ok, %{blob_id: blob, sha256: sha}} = Preview.open(ctx.s, ctx.task, req)
    %{"blob_id" => blob, "sha256" => sha, "offset" => 0}
  end

  # The handle of `name` in `docs/`.
  defp file_id(ctx, name) do
    assert {:ok, %{files: entries}} = Files.page(ctx.s, ctx.task, %{})
    docs = Enum.find(entries, &(&1.name == "docs"))
    page = %{"directory_id" => docs.file_id}
    assert {:ok, %{files: files}} = Files.page(ctx.s, ctx.task, page)
    Enum.find(files, &(&1.name == name)).file_id
  end

  # The computer can no longer look inside `dir`.
  defp unsearchable(dir) do
    File.chmod!(dir, 0o000)
    on_exit(fn -> File.chmod(dir, 0o755) end)
  end

  defp git(dir, args) do
    opts = [
      cwd: dir,
      env_mode: :replace,
      env: [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}],
      timeout_ms: 10_000
    ]

    assert {:ok, %{exit: 0}} =
             CommandRunner.run(System.find_executable("git"), ["-C", dir | args], opts)
  end
end
