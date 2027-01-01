defmodule FermixCore.Prompt.RuntimeSectionsHarnessTest do
  # async: false — reads the global [fermix_core :harness] keys (`enabled`,
  # `approved`, `default_vendor`), which decide whether the harness section renders
  # at all (design §23.4) and which harness it says runs by itself (§7.4), and the
  # detection seam, which says what is installed. Each test establishes both itself,
  # never inheriting global state.
  use ExUnit.Case, async: false

  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Prompt.RuntimeSections
  alias FermixCore.Tools.CodingRun

  @steer "When the request does not name a harness, "
  @no_default "No installed harness is the owner's default, so name `harness` for every new run."

  setup do
    previous = for key <- [:harness, :harness_vendor_detector], do: {key, get_env(key)}
    put_harness(enabled: true, approved: true)
    installed(["codex", "claude"])

    on_exit(fn -> Enum.each(previous, &restore/1) end)
    :ok
  end

  test "renders the coding-harness section with the owner-authored preamble when tools present" do
    content = RuntimeSections.build([], capabilities: [coding_run()])

    assert content =~ "### Coding Harness"
    assert content =~ "Delegating repository work."
    assert content =~ "a real fix needs root-cause analysis"
    assert content =~ "your own hands are for the small, non-repo touches."
    assert content =~ "`coding_run`"
  end

  # Delegation is the default, and the user can override it. On 2026-09-22
  # gpt-6-astra delegated all fifteen hand-coding eval trials, each of which said
  # "do this yourself", because "my operating instructions require it for
  # repository bug fixes, despite your request not to delegate".
  test "an explicit request to do the work directly outranks the delegation default" do
    content = RuntimeSections.build([], capabilities: [coding_run()])

    assert content =~
             "An explicit request outranks this default: when the user asks you to do " <>
               "the work yourself, do it with your own hands."
  end

  # §7.4: the routing principle lives in the section preamble, not in tool lines.
  # A run tool once restated it without the preamble's exception, so the section
  # said "instead of editing files yourself" again and again.
  test "the run tool's own line names the tool without restating the steer" do
    content = RuntimeSections.build([], capabilities: [coding_run()])

    assert [line] = Regex.run(~r/^- `coding_run` — .*$/m, content)
    refute line =~ "yourself"
  end

  test "omits the coding-harness section when no harness tools are registered" do
    content = RuntimeSections.build([], capabilities: [non_harness_cap()])

    refute content =~ "### Coding Harness"
    refute content =~ "Delegating repository work."
  end

  # §23.4: the run tools are seeded on CLI detection alone but advertise only when
  # the harness is usable, so an unapproved (or disabled) host must render NO
  # steering — otherwise the model is told to route repo work to tools it cannot see.
  test "omits the section entirely when the owner has not approved coding agents" do
    put_harness(enabled: true, approved: false)

    content = RuntimeSections.build([], capabilities: [coding_run()])

    refute content =~ "### Coding Harness"
    refute content =~ "Delegating repository work."
    refute content =~ "`coding_run`"
  end

  test "omits the section entirely when the harness is disabled" do
    put_harness(enabled: false, approved: true)

    content = RuntimeSections.build([], capabilities: [coding_run()])

    refute content =~ "### Coding Harness"
    refute content =~ "Delegating repository work."
  end

  test "an unusable harness leaves the rest of the catalog untouched" do
    put_harness(enabled: true, approved: false)

    content = RuntimeSections.build([], capabilities: [coding_run(), non_harness_cap()])

    refute content =~ "### Coding Harness"
    assert content =~ "`content_search`"
  end

  test "says the owner's default runs where no harness is named, when there is a choice" do
    put_harness(default_vendor: "claude", enabled: true, approved: true)

    assert section() =~
             "When the request does not name a harness, leave `harness` out and the owner's " <>
               "default, Claude Code, runs; run another only on an explicit request."
  end

  test "says nothing of a default when one harness is installed: there is no other to run" do
    for default <- ["codex", "claude", nil] do
      put_harness(default_vendor: default, enabled: true, approved: true)
      installed(["codex"])
      refute section() =~ @steer
      refute section() =~ @no_default
    end
  end

  # The tool refuses a call that names none there (`Vendors.resolve/3`), so the first one
  # has to name it: where the owner chose none, or one that no chat can start.
  test "says to name one where several are installed and none of them is the default" do
    for default <- [nil, "paper"] do
      put_harness(default_vendor: default, enabled: true, approved: true)
      installed(["codex", "claude", "paper"])
      assert section() =~ @no_default
      refute section() =~ @steer
    end
  end

  defp section do
    content = RuntimeSections.build([], capabilities: [coding_run()])
    assert content =~ "Delegating repository work."
    content
  end

  defp put_harness(config), do: Application.put_env(:fermix_core, :harness, config)

  defp installed(vendors) do
    Application.put_env(:fermix_core, :harness_vendor_detector, fn ->
      Map.new(vendors, &{&1, %{vendor: &1, available?: true}})
    end)
  end

  defp get_env(key), do: Application.get_env(:fermix_core, key)

  defp restore({key, nil}), do: Application.delete_env(:fermix_core, key)
  defp restore({key, value}), do: Application.put_env(:fermix_core, key, value)

  defp coding_run, do: Builtin.from_tool_module(CodingRun)

  defp non_harness_cap do
    Capability.new(%{
      name: "content_search",
      description: "Search file contents.",
      parameters: %{"type" => "object"},
      kind: :builtin,
      executor: {__MODULE__, :unused, []},
      policy_class: :read_only,
      metadata: %{category: :file, when_to_use: "Search file contents."}
    })
  end
end
