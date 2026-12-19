defmodule FermixCore.Coding.SpecTest do
  # A store fault is reported as itself, never as a changed specification:
  # the owner would review an unchanged file while the database is down.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Spec
  alias FermixTestSupport.CatalogStub

  @fault {:store_unavailable, :disk_io}
  @spec_row %{
    project_id: "p1",
    folder_id: "f1",
    folder_revision: 1,
    relative: "plan.md",
    source_task: nil,
    source_revision: 2,
    digest: "d1"
  }

  defp scope(answer) do
    %{
      store: CatalogStub.start!(answer),
      opts: [protected: []],
      home: "home",
      owner: "owner",
      actor: "owner",
      executor_id: "lab",
      binding_revision: 1,
      project_grant: %{"folder_revision" => 1}
    }
  end

  defp build, do: %{action: "build", spec_id: "s1", spec_digest: "d1", source_revision: 2}

  test "approving a specification while the folder lookup fails says the store failed" do
    s = scope(fn {:folder, _, "f1"} -> {:error, @fault} end)

    req = %{
      "type" => "coding_approve_spec",
      "folder_id" => "f1",
      "expected_rev" => 1,
      "file_id" => "file",
      "sha256" => "d1"
    }

    assert Spec.call(s, req) == {:error, @fault}
  end

  # A session named for the approval is read with its project: one from
  # another project is refused there, whatever its folder and revision.
  test "approving a specification from another project's session says so" do
    other = %{project_id: "p2", folder_id: "f1", revision: 1, root: "/w", cwd: "/w"}

    s =
      scope(fn
        {:open, _, "t1"} -> {:ok, other}
        {:folder, _, "f1"} -> {:error, @fault}
      end)

    req = %{
      "type" => "coding_approve_spec",
      "task_id" => "t1",
      "project_id" => "p1",
      "folder_id" => "f1",
      "expected_rev" => 1,
      "file_id" => "file",
      "sha256" => "d1"
    }

    assert Spec.call(s, req) == {:error, :wrong_project}
    assert Spec.call(s, %{req | "expected_rev" => 2}) == {:error, :wrong_project}
  end

  # A build names a specification approved in its own project: one from
  # another project is refused as such, whatever its digest and revision.
  test "a build naming another project's specification says so" do
    s =
      scope(fn
        {:spec, {:get, _, "s1"}} -> {:ok, %{@spec_row | project_id: "p2"}}
        {:folder, _, "f1"} -> {:error, @fault}
      end)

    link = %{
      "intent" => "build",
      "spec_id" => "s1",
      "spec_digest" => "d1",
      "source_revision" => 2
    }

    assert Spec.link(s, %{project_id: "p1"}, link) == {:error, :wrong_project}

    assert Spec.link(s, %{project_id: "p1"}, %{link | "spec_digest" => "d2"}) ==
             {:error, :wrong_project}
  end

  test "a build whose specification cannot be looked up says the store failed" do
    s = scope(fn {:spec, {:get, _, "s1"}} -> {:error, @fault} end)
    task = %{project_id: "p1"}

    link = %{
      "intent" => "build",
      "spec_id" => "s1",
      "spec_digest" => "d1",
      "source_revision" => 2
    }

    assert Spec.link(s, task, link) == {:error, @fault}
    assert Spec.instruction(s, build(), "Implement this.") == {:error, @fault}
  end

  test "a build whose approved file cannot be checked says the store failed" do
    s =
      scope(fn
        {:spec, {:get, _, "s1"}} -> {:ok, @spec_row}
        {:folder, _, "f1"} -> {:error, @fault}
      end)

    assert Spec.verify(s, @spec_row) == {:error, @fault}
    assert Spec.instruction(s, build(), "Implement this.") == {:error, @fault}
  end

  test "a changed specification is still stale" do
    s = scope(fn {:spec, {:get, _, "s1"}} -> {:ok, %{@spec_row | digest: "d2"}} end)

    assert Spec.instruction(s, build(), "Implement this.") == {:error, :stale_spec}

    assert Spec.link(s, %{project_id: "p1"}, %{"intent" => "build", "spec_id" => "s1"}) ==
             {:error, :stale_spec}
  end
end
