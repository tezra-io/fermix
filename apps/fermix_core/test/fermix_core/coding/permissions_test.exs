defmodule FermixCore.Coding.PermissionsTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Harnesses

  # Two models. Claude Code has Auto on the first alone.
  @alpha %{model: "alpha", resolved: nil, label: "Alpha", efforts: [], auto: true}
  @beta %{model: "beta", resolved: "beta-1", label: "Beta", efforts: [], auto: false}
  @models for row <- [@alpha, @beta], do: Map.merge(row, %{default: false, overflow: false})

  # Codex's first choice where nobody sits, which its owner's settings go before.
  @first %{
    "sandbox" => "workspace-write",
    "approval" => "on-request",
    "reviewer" => "auto_review"
  }
  @own_policy %{"granular" => %{"rules" => true}}

  defp codex(config, policy \\ %{}),
    do: %{models: @models, default_model: "alpha", config: config, requirements: policy}

  # `reported` is the mode Claude Code says it runs in, and `set` the one its settings name.
  defp claude(reported, set, auto \\ true) do
    config = %{"mode" => reported, "set_mode" => set, "bash_sandbox" => nil}
    %{models: @models, default_model: "alpha", auto: auto, config: config}
  end

  defp pencil(side), do: %{models: [], default_model: nil, config: %{"side" => side}}
  defp bare, do: %{models: [], default_model: nil, config: %{}}

  describe "the owner's menu" do
    test "of Codex has what its settings and an administrator leave" do
      read = [{"Read-only · You", set("read-only", "user")}]
      write = [{"Workspace write · You", set("workspace-write", "user")}]
      read_reviewed = [{"Read-only · Auto-review", set("read-only", "auto_review")}]
      write_reviewed = [{"Workspace write · Auto-review", set("workspace-write", "auto_review")}]
      every = own() ++ read ++ read_reviewed ++ write ++ write_reviewed

      named = %{
        "sandbox_mode" => "workspace-write",
        "approval_policy" => "untrusted",
        "approvals_reviewer" => "auto_review",
        "sandbox_workspace_write" => %{"network_access" => true}
      }

      never = %{"sandbox_mode" => "danger-full-access", "approval_policy" => "never"}
      narrow = %{"allowedSandboxModes" => ["read-only"], "allowedApprovalPolicies" => ["never"]}
      reviewed = %{"autoReview" => %{"requiredOnModels" => ["beta"]}}

      for {facts, sets} <- [
            {codex(%{}), own() ++ read ++ write},
            {codex(named), every},
            {codex(never), read ++ write},
            {codex(%{}, narrow), []},
            {codex(%{}, Map.delete(narrow, "allowedApprovalPolicies")), read},
            {codex(named, %{"allowedPermissionProfiles" => [":workspace"]}), own()},
            {codex(%{}, reviewed), every}
          ],
          do: assert(menu("codex", facts) == sets)

      # A model on which Codex must review its own requests takes no other reviewer.
      assert runs("codex", codex(%{}, reviewed), "beta") == read_reviewed ++ write_reviewed
      assert runs("codex", codex(%{}, reviewed), "alpha") == own() ++ read ++ write

      assert runs("codex", codex(named, reviewed), "beta") ==
               own() ++ read_reviewed ++ write_reviewed

      assert runs("codex", codex(named), nil) == every

      assert reported("codex", codex(never)) ==
               [{"sandbox", "danger-full-access"}, {"approval", "never"}, {"reviewer", nil}] ++
                 [{"network", nil}]
    end

    test "of Claude Code is the same whatever mode its settings name, and whether they name one" do
      modes = [
        {"Manual", %{"mode" => "manual"}},
        {"Accept edits", %{"mode" => "acceptEdits"}},
        {"Auto", %{"mode" => "auto"}},
        {"Plan", %{"mode" => "plan"}}
      ]

      without = List.delete_at(modes, 2)

      for set <- [nil, "manual", "plan", "acceptEdits", "auto", "bypassPermissions"] do
        assert menu("claude", claude("plan", set)) == own() ++ modes
        assert menu("claude", claude("plan", set, false)) == own() ++ without
        assert runs("claude", claude("plan", set), "beta") == own() ++ without
        # What its settings have it do is then Auto, which this model has not.
        assert runs("claude", claude("auto", set), "beta") == without
        shown = [{"mode", "plan"}, {"bash_sandbox", nil}]
        assert reported("claude", claude("plan", set)) == shown
        refute is_map_key(described("claude", claude("plan", set)).host, "set_mode")
      end
    end

    test "of Antigravity has the modes its program offered, and Pencil's its two sides" do
      modes = ["default", "accept-edits", "auto", "plan"]
      names = ["Default", "Accept edits", "Auto", "Plan"]

      facts = %{
        models: @models,
        default_model: "alpha",
        config: %{"mode" => "auto"},
        modes: modes
      }

      sets = Enum.zip(names, Enum.map(modes, &%{"mode" => &1}))
      assert menu("antigravity", facts) == own() ++ sets
      assert menu("antigravity", %{facts | config: %{}, modes: []}) == own()

      sides = [{"Draw on front", %{"side" => "front"}}, {"Draw on both", %{"side" => "both"}}]
      assert menu("pencil", pencil("front")) == own() ++ sides
      for name <- ~w(paper chalk), do: assert(menu(name, bare()) == [])
    end
  end

  describe "with nobody there, Codex" do
    test "is let do its first choice, but for each part its owner's settings name" do
      assert alone("codex", codex(%{})) == [@first]

      for {part, key, words} <- [
            {"sandbox", "sandbox_mode", ~w(read-only workspace-write danger-full-access)},
            {"approval", "approval_policy", ["on-request", "untrusted", "never", @own_policy]},
            {"reviewer", "approvals_reviewer", ~w(user auto_review)}
          ],
          word <- words,
          do: assert(alone("codex", codex(%{key => word})) == [Map.delete(@first, part)])

      free = %{"sandbox_mode" => "danger-full-access", "approval_policy" => "never"}
      assert alone("codex", codex(free)) == [%{"reviewer" => "auto_review"}]
      asked = %{"sandbox_mode" => "read-only", "approval_policy" => "untrusted"}
      every = Map.put(asked, "approvals_reviewer", "user")
      assert alone("codex", codex(every)) == [%{}]
      assert alone("codex", codex(Map.put(free, "approvals_reviewer", "user"))) == [%{}]
      # The network is its settings' alone, and no part of any set.
      reach = %{"sandbox_workspace_write" => %{"network_access" => true}}
      assert alone("codex", codex(reach)) == [@first]
    end

    test "is let do nothing that an administrator took" do
      modes = &%{"allowedSandboxModes" => &1}
      approvals = &%{"allowedApprovalPolicies" => &1}
      never = %{"approval_policy" => "never"}
      read = %{"sandbox_mode" => "read-only"}
      made = %{"approval_policy" => @own_policy}
      all = Map.merge(read, %{"approval_policy" => "on-request", "approvals_reviewer" => "user"})
      profiles = %{"allowedPermissionProfiles" => [":workspace"]}
      [no_sandbox, no_approval] = for part <- ~w(sandbox approval), do: Map.delete(@first, part)

      for {config, policy, answer} <- [
            {%{}, modes.(["read-only"]), []},
            {%{}, modes.(["read-only", "workspace-write"]), [@first]},
            {read, modes.(["read-only"]), [no_sandbox]},
            {read, modes.(["workspace-write"]), []},
            {%{}, approvals.(["untrusted", "never"]), []},
            {%{}, approvals.(["on-request"]), [@first]},
            {never, approvals.(["untrusted", "never"]), [no_approval]},
            {never, approvals.(["on-request"]), []},
            {made, approvals.(["never", @own_policy]), [no_approval]},
            {made, approvals.(["never", "on-request"]), []},
            {%{}, profiles, []},
            {read, profiles, [no_sandbox]},
            {all, profiles, [%{}]}
          ],
          do: assert(alone("codex", codex(config, policy)) == answer, inspect({config, policy}))

      assert alone("codex", Map.delete(codex(%{}), :requirements)) == [@first]
    end

    test "has its own reviewer on a model that must have it, or does not run" do
      policy = %{"autoReview" => %{"requiredOnModels" => ["beta"]}}
      user = codex(%{"approvals_reviewer" => "user"}, policy)
      assert alone("codex", codex(%{}, policy), "beta") == [@first]
      assert alone("codex", user, "beta") == []
      assert alone("codex", user, "alpha") == [Map.delete(@first, "reviewer")]
      # No model named is the one its settings run.
      assert alone("codex", user) == [Map.delete(@first, "reviewer")]
      assert alone("codex", %{user | default_model: "beta"}) == []
    end
  end

  describe "with nobody there, Claude Code" do
    test "is left the mode its owner set, and given one only where they set none" do
      for set <- ~w(manual plan acceptEdits auto),
          model <- [nil, "alpha"],
          do: assert(alone("claude", claude(set, set), model) == [%{}])

      # Auto is no mode for a turn on a model that has none, whatever mode it reports.
      for reported <- ~w(manual auto) do
        for model <- ["beta", "beta-1", "gone"],
            do: assert(alone("claude", claude(reported, "auto"), model) == [])

        facts = claude(reported, "auto")
        assert alone("claude", %{facts | default_model: "beta"}) == []
      end

      for set <- ~w(manual plan acceptEdits),
          do: assert(alone("claude", claude("auto", set), "beta") == [%{}])

      edits = %{"mode" => "acceptEdits"}

      # The mode it reports decides nothing: it reports one in every case.
      for reported <- ~w(manual plan acceptEdits auto) do
        facts = claude(reported, nil)
        for model <- [nil, "alpha"], do: assert(alone("claude", facts, model) == [auto(), edits])

        for model <- ["beta", "beta-1", "gone"],
            do: assert(alone("claude", facts, model) == [edits])

        assert alone("claude", %{facts | default_model: "beta"}) == [edits]
      end
    end

    # It goes before what its settings have, and is a word that is never chosen here.
    test "is never let do more than that by itself" do
      assert alone("claude", claude("manual", "bypassPermissions")) == [%{}]

      for auto <- [true, false],
          %{"mode" => mode} <- alone("claude", claude("manual", nil, auto)),
          do: assert(mode in ~w(auto acceptEdits))
    end

    defp auto, do: %{"mode" => "auto"}
  end

  describe "with nobody there, a harness" do
    test "that has no permissions to choose runs as it is" do
      assert alone("paper", bare()) == [%{}]
    end

    test "answers in words of its own, for the model that runs" do
      both = [%{"side" => "both"}, %{"side" => "front"}]
      assert alone("pencil", pencil(nil)) == both
      assert alone("pencil", pencil(nil), "8B") == tl(both)
      assert alone("pencil", pencil("front")) == [%{}]
    end

    test "that has no answer is none that can be started so, and a name on no list fails" do
      assert Permissions.unattended("chalk", bare(), nil) == nil

      assert_raise ArgumentError, ~r/no coding harness/, fn ->
        Permissions.unattended("cursor", bare(), nil)
      end
    end
  end

  # What a harness answers, in which each set has only parts that a choice of its own menus
  # sets, and words it has for them.
  defp alone(agent, facts, model \\ nil) do
    sets = Permissions.unattended(agent, facts, model)
    asked = Harnesses.can?(agent, :permission_fields)
    fields = if asked, do: Harnesses.fetch!(agent).permission_fields(), else: []

    words =
      for %{set_by: by} = field <- fields, by != :settings, into: %{}, do: {field.id, field.words}

    for set <- sets, {part, word} <- set, do: assert(is_map_key(Map.fetch!(words, part), word))
    sets
  end

  defp described(agent, facts),
    do: Permissions.describe(%{agent: agent}, facts, "key", "host", %{})

  defp menu(agent, facts),
    do: for(%{label: label, values: set} <- described(agent, facts).permissions, do: {label, set})

  # Those of the menu that a turn on `model` may run with.
  defp runs(agent, facts, model),
    do:
      for(
        {_, set} = row <- menu(agent, facts),
        Permissions.eligible?(agent, facts, set, model),
        do: row
      )

  defp reported(agent, facts),
    do:
      for(%{id: id, reported: word} <- described(agent, facts).permission_fields, do: {id, word})

  defp own, do: [{"Use host settings", %{}}]

  defp set(sandbox, reviewer),
    do: %{"sandbox" => sandbox, "approval" => "on-request", "reviewer" => reviewer}
end
