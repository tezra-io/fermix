defmodule FermixCore.Coding.ReviewTest do
  # A store or git fault during a second opinion is reported as itself; only
  # a preview whose selection or evidence really changed reads as stale.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Review
  alias FermixCore.Coding.Executor.ReviewSnapshot
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm

  @fault {:store_unavailable, :disk_io}

  setup do
    root = SafeRm.make_tmp_dir!("coding-review")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    active = :"code_review_active_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    %{root: root, active: active}
  end

  defp scope(ctx, answer) do
    %{
      store: CatalogStub.start!(answer),
      opts: [active: ctx.active, protected: [], home: Path.join(ctx.root, "private")],
      home: "home",
      owner: "owner",
      actor: "owner",
      executor_id: "lab",
      binding_revision: 1
    }
  end

  # A checkout that is gone: git cannot read its commit.
  defp gone(ctx) do
    dir = Path.join(ctx.root, "gone")

    %{
      task_id: "t1",
      revision: 3,
      root: dir,
      cwd: dir,
      folder_id: "f1",
      project_id: "p1",
      account_id: "a",
      generation: "g"
    }
  end

  defp original do
    %{
      "task_id" => "t1",
      "expected_rev" => 3,
      "reviewer_id" => "claude",
      "source_turn_id" => "turn1",
      "files" => ["file"],
      "text" => "Check the retry.",
      "evidence_digest" => "e1"
    }
  end

  defp ticket(s, req) do
    id = "preview1"
    name = {:via, Registry, {s.opts[:active], {:review, s.actor, s.executor_id, req["task_id"]}}}
    start_supervised!({Review, {name, s.opts[:active], id, req, "d1"}})
    id
  end

  defp evidence(id, digest),
    do: %{
      "type" => "coding_review_evidence",
      "preview_id" => id,
      "preview_digest" => digest,
      "offset" => 0
    }

  test "reading a preview's evidence when git cannot read the checkout says so", ctx do
    s = scope(ctx, fn op -> flunk("unexpected catalog call #{inspect(op)}") end)
    id = ticket(s, original())

    assert Review.call(s, gone(ctx), evidence(id, "d1")) == {:error, :invalid_git_directory}
    assert Review.call(s, gone(ctx), evidence(id, "other")) == {:error, :stale_preview}
  end

  test "confirming a review while its session cannot be opened says the store failed", ctx do
    s = scope(ctx, fn {:open, _, "t1"} -> {:error, @fault} end)
    id = ticket(s, original())

    confirm =
      Map.merge(original(), %{
        "intent" => "review_once",
        "preview_id" => id,
        "preview_digest" => "d1"
      })

    assert Review.confirm(s, confirm) == {:error, @fault}
    assert Review.confirm(s, %{confirm | "text" => "Other."}) == {:error, :stale_preview}
  end

  test "a review's prompt names a git fault, and selected findings name a store fault", ctx do
    s = scope(ctx, fn {:review, {:read, _, "r1"}} -> {:error, @fault} end)
    review = %{source: gone(ctx), request: original(), fingerprint: "e1"}

    assert Review.instruction(s, %{review: review}, "Check.") == {:error, :invalid_git_directory}

    forward = Map.put(gone(ctx), :forward, {"r1", ["f1"]})
    assert Review.instruction(s, forward, "Fix.") == {:error, @fault}
    send = %{"review_id" => "r1", "finding_ids" => ["f1"]}
    assert Review.selection_for_send(s, gone(ctx), send) == {:error, @fault}
  end

  test "evidence naming a specification says the store failed, or that it is another project's",
       ctx do
    File.mkdir_p!(Path.join(ctx.root, "repo"))
    # Files open only a checkout's physical path (macOS's tmp is a link).
    {:ok, dir} = PathPolicy.resolve_links(Path.join(ctx.root, "repo"))
    File.write!(Path.join(dir, "notes.txt"), "The retry waits.\n")
    git(dir, ~w(init -q))
    git(dir, ~w(add notes.txt))
    git(dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m init))

    s =
      scope(ctx, fn
        :seal_key -> {:ok, "seal"}
        {:folder, _, "f1"} -> {:ok, %{approved: true, revision: 1, cwd: dir}}
        {:spec, {:get, _, "s1"}} -> {:error, @fault}
        {:spec, {:get, _, "s2"}} -> {:ok, %{project_id: "p2", folder_id: "f9"}}
        {:folder, _, "f9"} -> {:error, @fault}
      end)

    t = %{gone(ctx) | root: dir, cwd: dir}
    assert {:ok, %{files: [%{file_id: file}]}} = Files.page(s, t, %{})
    req = %{"files" => [file], "text" => "Check the retry."}

    assert {:ok, %{files: [%{name: "notes.txt"}]}} = ReviewSnapshot.capture(s, t, req)
    assert ReviewSnapshot.capture(s, t, Map.put(req, "spec_id", "s1")) == {:error, @fault}
    # A specification from another project is refused as such.
    assert ReviewSnapshot.capture(s, t, Map.put(req, "spec_id", "s2")) == {:error, :wrong_project}
  end

  # A stored review is stale when its commit moved or a reviewed file
  # changed; a checkout git cannot read, or a file the computer cannot
  # read, is that fault, never a stale review.
  test "a stored review names a git or file fault; only a moved commit or file is stale", ctx do
    {dir, s, t, file} = reviewed_checkout(ctx)
    {:ok, snapshot} = ReviewSnapshot.capture(s, t, %{"files" => [file], "text" => "Check."})
    manifest = Enum.map(snapshot.files, &Map.new(&1, fn {k, v} -> {Atom.to_string(k), v} end))
    stored = [%{id: "f1", text: "Retry."}]
    row = %{base: snapshot.base, manifest: manifest, findings: stored, status: "completed"}
    s = %{s | store: CatalogStub.start!(fn {:review, {:read, _, "r1"}} -> {:ok, row} end)}
    findings = %{"type" => "coding_findings", "review_id" => "r1"}
    send = %{"review_id" => "r1", "finding_ids" => ["f1"]}

    assert {:ok, %{stale: false, status: "completed"}} = Review.call(s, t, findings)
    # A review that was stopped reads as every other stopped turn does.
    stopped = %{row | status: "interrupted"}

    halted = %{
      s
      | store: CatalogStub.start!(fn {:review, {:read, _, "r1"}} -> {:ok, stopped} end)
    }

    assert {:ok, %{status: "stopped"}} = Review.call(halted, t, findings)
    assert {:ok, %{forward: {"r1", ["f1"]}}} = Review.selection_for_send(s, t, send)

    assert Review.call(s, gone(ctx), findings) == {:error, :invalid_git_directory}
    assert Review.selection_for_send(s, gone(ctx), send) == {:error, :invalid_git_directory}

    path = Path.join(dir, "notes.txt")
    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o644) end)
    assert Review.call(s, t, findings) == {:error, :eacces}
    forward = Map.put(t, :forward, {"r1", ["f1"]})
    assert Review.instruction(s, forward, "Fix.") == {:error, :eacces}

    File.chmod!(path, 0o644)
    File.write!(path, "The retry waits twice.\n")
    assert {:ok, %{stale: true}} = Review.call(s, t, findings)
    assert Review.selection_for_send(s, t, send) == {:error, :invalid_finding}
  end

  defp reviewed_checkout(ctx) do
    File.mkdir_p!(Path.join(ctx.root, "repo"))
    {:ok, dir} = PathPolicy.resolve_links(Path.join(ctx.root, "repo"))
    File.write!(Path.join(dir, "notes.txt"), "The retry waits.\n")
    git(dir, ~w(init -q))
    git(dir, ~w(add notes.txt))
    git(dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m init))

    s =
      scope(ctx, fn
        :seal_key -> {:ok, "seal"}
        {:folder, _, "f1"} -> {:ok, %{approved: true, revision: 1, cwd: dir}}
      end)

    t = %{gone(ctx) | root: dir, cwd: dir}
    {:ok, %{files: [%{file_id: file}]}} = Files.page(s, t, %{})
    {dir, s, t, file}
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
