defmodule FermixCore.Coding.Executor.CodexPermissions do
  @moduledoc """
  What Codex may do in a turn, as its app server's settings and requirements have it
  (`FermixCore.Coding.Executor.CodexHost.facts/3`) and in its own words, and what another
  app ran a session with, as Codex wrote it when that session's newest turn began.
  """
  alias FermixCore.Coding.Executor.SessionFile
  alias FermixCore.Coding.Harness

  @words %{
    "default" => "Default",
    "plan" => "Plan",
    "read-only" => "Read-only",
    "workspace-write" => "Workspace write",
    "on-request" => "On request",
    "user" => "You",
    "auto_review" => "Auto-review",
    "untrusted" => "Untrusted commands",
    # What only another app may run a session with.
    "danger-full-access" => "Full access",
    "never" => "Never",
    "on-failure" => "On failure",
    "custom" => "Custom"
  }

  # The approvals that put a request to a reviewer.
  @asking ~w(on-request untrusted on-failure custom)

  # With nobody there, it may write in its folder, and its own reviewer answers what it asks.
  @unattended %{
    "sandbox" => "workspace-write",
    "approval" => "on-request",
    "reviewer" => "auto_review"
  }

  # A record of Codex's names its type before what it holds.
  @type_bytes 256

  @doc "The parts of a set, in the order they are shown. A session's row says its access."
  @spec fields() :: [Harness.permission_field()]
  def fields do
    [
      %{id: "mode", label: "Mode", words: @words, set_by: :choice, without: "default"},
      %{id: "sandbox", label: "Access", words: @words, set_by: :policy, row: true},
      %{id: "approval", label: "Approvals", words: @words, set_by: :choice},
      %{id: "reviewer", label: "Reviewer", words: @words, set_by: :choice},
      %{id: "network", label: "Network access", words: @words, set_by: :settings}
    ]
  end

  @doc """
  What the settings say, and the sets an administrator's requirements leave. A set says
  nothing of the network, which Codex takes from its owner's settings, so one that writes
  in the workspace may bring it. Each is there in both modes of a Codex that has them: in Plan
  it is told to change nothing, and its access stays what it is.
  """
  @spec choices(Harness.facts()) :: Harness.permission_choices()
  def choices(%{config: config} = facts) do
    own = own(config)
    policy = Map.get(facts, :requirements, %{})

    allowed =
      for mode <- modes(facts),
          sandbox <- ~w(read-only workspace-write),
          reviewer <- reviewers(config, policy),
          is_nil(policy["allowedPermissionProfiles"]),
          allowed?(policy["allowedSandboxModes"], sandbox),
          allowed?(policy["allowedApprovalPolicies"], "on-request") do
        sets = %{"sandbox" => sandbox, "reviewer" => reviewer, "approval" => "on-request"}
        %{sets: Map.merge(sets, mode), brings: brings(sandbox, config)}
      end

    choices =
      if compatible?(own, policy), do: [%{sets: %{}, brings: %{}} | allowed], else: allowed

    %{own: own, choices: choices}
  end

  defp modes(%{plan_mode: true}), do: [%{"mode" => "default"}, %{"mode" => "plan"}]
  defp modes(_none), do: [%{}]

  defp brings("workspace-write", config),
    do: if(network(config) == true, do: %{"network" => true}, else: %{})

  defp brings(_access, _config), do: %{}

  defp network(config), do: get_in(config, ["sandbox_workspace_write", "network_access"])

  defp own(c) do
    %{
      "sandbox" => word(c["sandbox_mode"]),
      "approval" => word(c["approval_policy"]),
      "reviewer" => word(c["approvals_reviewer"]),
      "network" => if(c["sandbox_mode"] == "workspace-write", do: network(c))
    }
  end

  defp compatible?(c, policy) do
    s = c["sandbox"]
    a = c["approval"]

    s in [nil, "read-only", "workspace-write"] and a in [nil, "on-request", "untrusted"] and
      c["reviewer"] in [nil, "user", "auto_review"] and
      allowed?(policy["allowedSandboxModes"], s) and
      allowed?(policy["allowedApprovalPolicies"], a)
  end

  defp allowed?(nil, _), do: true
  defp allowed?(allowed, value) when is_list(allowed), do: value in allowed
  defp allowed?(_, _), do: false

  defp reviewers(config, policy) do
    if config["approvals_reviewer"] == "auto_review" or mandatory(policy) != [],
      do: ["user", "auto_review"],
      else: ["user"]
  end

  defp mandatory(policy), do: get_in(policy, ["autoReview", "requiredOnModels"]) || []

  @doc "Whether a turn on `model` may run with `set`: some models take an automatic review alone."
  @spec permits?(Harness.facts(), Harness.permissions(), String.t() | nil) :: boolean()
  def permits?(%{config: config} = facts, set, model) when is_map(set) do
    cond do
      reviewed?(facts, model) ->
        (set["reviewer"] || config["approvals_reviewer"]) == "auto_review"

      set["reviewer"] == "auto_review" ->
        config["approvals_reviewer"] == "auto_review"

      true ->
        true
    end
  end

  defp reviewed?(facts, model),
    do: (model || facts.default_model) in mandatory(Map.get(facts, :requirements, %{}))

  @doc """
  The set for a turn on `model` with nobody there: of the first choice, the parts that the
  settings do not name. There is none where an administrator's requirements do not leave what
  the turn would then run with, its settings' own part of that too.
  """
  @spec unattended(Harness.facts(), String.t() | nil) :: [Harness.permissions()]
  def unattended(%{config: config} = facts, model) do
    own = own(config)
    set = Map.reject(@unattended, fn {part, _word} -> own[part] end)
    allowed = left?(set, config, Map.get(facts, :requirements, %{}))
    review = not reviewed?(facts, model) or permits?(facts, set, model)
    if allowed and review, do: [set], else: []
  end

  # The requirements list a policy of the owner's own making as it was written. A list of
  # profiles is of what gives the access, so it leaves no set that names one.
  defp left?(set, config, policy) do
    (is_nil(policy["allowedPermissionProfiles"]) or not is_map_key(set, "sandbox")) and
      allowed?(policy["allowedSandboxModes"], set["sandbox"] || config["sandbox_mode"]) and
      allowed?(policy["allowedApprovalPolicies"], set["approval"] || config["approval_policy"])
  end

  @doc "What people call a set: Plan first where it is, its access, and who is asked, or that nobody is."
  @spec label(Harness.permissions()) :: String.t()
  def label(%{"mode" => "plan"} = set),
    do: shown("plan") <> " · " <> label(%{set | "mode" => nil})

  def label(%{"sandbox" => access} = set), do: shown(access) <> asks(set)

  # Who is asked is named only where the approval is known to ask someone.
  defp asks(%{"approval" => "never"}), do: " · Never asks"

  defp asks(%{"approval" => how, "reviewer" => who}) when how in @asking,
    do: if(who, do: " · " <> shown(who), else: "")

  defp asks(%{"approval" => how}) when is_binary(how), do: " · " <> shown(how)
  defp asks(_unsaid), do: ""

  defp shown(word), do: Map.get(@words, word, word)

  @doc "What another app ran the newest turn of `session` with, by the session's own file."
  @spec ran_with(map(), map()) :: {:ok, Harness.permissions() | nil} | {:error, term()}
  def ran_with(source, session), do: said(source, session, &values/1)

  @doc """
  The folders Codex could write in during the newest turn of `session`, by the session's own
  file: its own folder, each that was added to it, and those of the owner's settings. Nil
  where the file says nothing of folders, as of a turn that could write nowhere.
  """
  @spec folders(map(), map()) :: {:ok, [Path.t()] | nil} | {:error, term()}
  def folders(source, session), do: said(source, session, &opened/1)

  defp said(source, session, read), do: SessionFile.back(source, session, &look(&1, &2, read))

  # What a turn runs with stands behind its start, so the first start met on the
  # way back is the newest turn's, and says whose the words met before it are.
  defp look(line, met, read) do
    head = binary_part(line, 0, min(byte_size(line), @type_bytes))

    if has?(head, ~s("turn_context")) or has?(head, ~s("task_started")),
      do: line |> Jason.decode() |> newest(met, read),
      else: {:cont, met}
  end

  defp has?(bytes, text), do: :binary.match(bytes, text) != :nomatch

  defp newest(
         {:ok, %{"type" => "turn_context", "payload" => %{"turn_id" => turn} = said}},
         nil,
         read
       ),
       do: {:cont, {turn, read.(said)}}

  defp newest(
         {:ok, %{"type" => "event_msg", "payload" => %{"type" => "task_started"} = began}},
         met,
         _read
       ) do
    case {began, met} do
      {%{"turn_id" => turn}, {turn, values}} -> {:halt, in_mode(values, began)}
      _another_turn -> {:halt, nil}
    end
  end

  defp newest(_other, met, _read), do: {:cont, met}

  # The start of a turn says its mode, from a Codex that has modes.
  defp in_mode(%{} = values, %{"collaboration_mode_kind" => mode}),
    do: Map.put(values, "mode", word(mode))

  defp in_mode(values, _began), do: values

  defp values(%{"sandbox_policy" => %{"type" => kind} = sandbox} = said)
       when is_binary(kind) and kind != "" do
    %{
      "sandbox" => if(made?(said) or wider?(said, sandbox), do: "custom", else: word(kind)),
      "approval" => word(said["approval_policy"]),
      "reviewer" => word(said["approvals_reviewer"]),
      "network" => reach(said, sandbox["network_access"])
    }
  end

  # A policy of a shape Fermix does not know says nothing.
  defp values(_said), do: nil

  defp opened(%{"sandbox_policy" => %{"type" => "workspace-write"} = sandbox} = said) do
    written = written(said["permission_profile"])

    Enum.uniq(
      for place <- List.wrap(sandbox["writable_roots"]) ++ written, folder?(place), do: place
    )
  end

  defp opened(_writes_nowhere_or_anywhere), do: nil

  # `sandbox_policy` is Codex's short name for the access. Beside it stands the
  # profile in effect: Codex's own begin with a colon, any other is one the
  # owner made, whose short name need not tell all of it.
  defp made?(%{"active_permission_profile" => %{"id" => ":" <> _own}}), do: false
  defp made?(%{"active_permission_profile" => %{"id" => id}}), do: is_binary(id)
  defp made?(_said), do: false

  # Whether Codex can write where neither its short name nor a folder's says: read only
  # names no place, and a workspace the temporary ones and each folder it is open to, which
  # is more than the session's own where its owner added some. Full access is every place,
  # and any other name is Codex's own word.
  defp wider?(said, %{"type" => "read-only"}),
    do: Enum.any?(written(said["permission_profile"]), &(&1 != nil))

  defp wider?(said, %{"type" => "workspace-write"} = sandbox) do
    roots = List.wrap(sandbox["writable_roots"])
    Enum.any?(written(said["permission_profile"]) ++ roots, &(not (usual?(&1) or folder?(&1))))
  end

  defp wider?(_said, _sandbox), do: false

  # Where a profile lets Codex write. One that is no list of places can be any.
  defp written(nil), do: []

  defp written(%{
         "type" => "managed",
         "file_system" => %{"type" => "restricted", "entries" => entries}
       })
       when is_list(entries),
       do: Enum.map(entries, &writes/1)

  defp written(_unlisted), do: [:elsewhere]

  defp usual?(place), do: place in [nil, :slash_tmp, :tmpdir]

  # The top of the disk is every place, and no folder of someone's.
  defp folder?("/"), do: false

  defp folder?(place),
    do: is_binary(place) and Path.type(place) == :absolute and Path.expand(place) == place

  # Where an entry lets Codex write, nil for one that does not.
  defp writes(%{"access" => access}) when access in ["read", "deny"], do: nil
  defp writes(%{"path" => %{"type" => "path", "path" => path}}), do: path
  defp writes(%{"path" => %{"value" => %{"kind" => "slash_tmp"}}}), do: :slash_tmp
  defp writes(%{"path" => %{"value" => %{"kind" => "tmpdir"}}}), do: :tmpdir
  defp writes(_elsewhere), do: :elsewhere

  # The word on the network counts where nothing beside it says more or another
  # thing: a list of domains, or the profile in effect.
  defp reach(%{"network" => list}, _access) when list != nil, do: nil

  defp reach(%{"permission_profile" => %{"network" => profile}}, access) do
    case {profile, access} do
      {"restricted", false} -> false
      {"enabled", true} -> true
      _they_differ -> nil
    end
  end

  defp reach(_said, access), do: if(is_boolean(access), do: access)

  # The agent's own word, and one of ours for what is no word: Codex takes a
  # policy of the owner's own making, a rule for each kind of request.
  defp word(unsaid) when unsaid in [nil, ""], do: nil
  defp word(text) when is_binary(text) and byte_size(text) <= 48, do: text
  defp word(_made), do: "custom"
end
