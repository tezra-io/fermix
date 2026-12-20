defmodule FermixCore.Coding.ChangeReaderLogTest do
  # Reads the log, which every test in this VM writes to: it runs alone.
  # A read no page waits for (a refresh's) logs a fault, and says nothing
  # of a folder outside Git, past its limits or not approved. A page waits
  # for a read that starts after it, so the refresh's has ended by then.
  # Every Git call a test makes names its own throwaway repository.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("coding-change-log")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    {:ok, base} = PathPolicy.resolve_links(root)
    repo = Path.join(base, "orchard")
    File.mkdir_p!(repo)
    n = System.unique_integer([:positive])
    active = :"code_change_log_active_#{n}"
    clients = :"code_change_log_clients_#{n}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: clients})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    answer = fn
      :seal_key -> {:ok, "seal"}
      {:folder, _, "f1"} -> {:ok, %{approved: true, revision: 1, cwd: repo}}
      {:folder, _, "f2"} -> {:ok, %{approved: false, revision: 1, cwd: repo}}
      {:git, %{owner: "owner"}, "t1", _git} -> {:ok, :same}
    end

    s = %{
      store: CatalogStub.start!(answer),
      opts: [
        protected: [],
        home: Path.join(base, "private"),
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
      authorized?: fn -> true end
    }

    task = %{
      task_id: "t1",
      revision: 3,
      root: repo,
      cwd: repo,
      folder_id: "f1",
      project_id: "p1",
      account_id: "a",
      generation: "g"
    }

    %{repo: repo, s: s, task: task}
  end

  test "a refresh says nothing of a folder outside Git, past its limits or not approved", ctx do
    log =
      capture_log(fn ->
        assert read(ctx.s, ctx.task) == {:error, :no_commit}
        assert read(ctx.s, %{ctx.task | folder_id: "f2"}) == {:error, :access_required}

        write(ctx.repo, %{"a.md" => "One.\n"})
        commit(ctx.repo)
        write(ctx.repo, %{"b.md" => "Two.\n", "c.md" => "Three.\n"})
        few = %{ctx.s | opts: Keyword.put(ctx.s.opts, :change_caps, %{files: 2})}
        assert read(few, ctx.task) == {:error, :directory_too_large}
      end)

    refute log =~ "could not list"
  end

  test "a refresh logs a folder whose Git it cannot read", ctx do
    File.write!(Path.join(ctx.repo, ".git"), "")

    log = capture_log(fn -> assert read(ctx.s, ctx.task) == {:error, :invalid_git_directory} end)

    assert log =~ "Code could not list a session folder's changes: :invalid_git_directory"
  end

  # A refresh, then a page whose read starts once the refresh's has ended.
  defp read(s, task) do
    assert Changes.refresh(s, task) == :ok
    Changes.page(s, task, %{})
  end

  defp write(repo, files) do
    for {name, bytes} <- files, do: File.write!(Path.join(repo, name), bytes)
  end

  defp commit(repo) do
    git(repo, ~w(init -q -b main))
    git(repo, ~w(add -A))
    who = ~w(-c user.name=Fixture -c user.email=fixture@example.test)
    git(repo, who ++ ~w(commit -q -m init))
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
