defmodule FermixCore.Tools.AdminToolsTest do
  # async: false — setup mutates System env (FERMIX_HOME) and the routing tests
  # mutate Application env (:fermix_core, :routing and :sandbox). Running async
  # would race other tests reading those globals.
  use ExUnit.Case, async: false

  alias FermixCore.Tools.ModelRoutingConfig
  alias FermixCore.Tools.SkillCreate

  @context %{agent_name: "test_agent", conversation_key: :test}

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home =
      Path.join(System.tmp_dir!(), "fermix-admin-tools-#{System.unique_integer([:positive])}")

    previous_home = System.get_env("FERMIX_HOME")
    System.put_env("FERMIX_HOME", home)

    previous_routing = Application.get_env(:fermix_core, :routing)
    # A routing write applies the whole snapshot, and that rewrites the sandbox
    # to whatever this fresh home's file holds.
    previous_sandbox = Application.get_env(:fermix_core, :sandbox)

    on_exit(fn ->
      if previous_home,
        do: System.put_env("FERMIX_HOME", previous_home),
        else: System.delete_env("FERMIX_HOME")

      if previous_routing,
        do: Application.put_env(:fermix_core, :routing, previous_routing),
        else: Application.delete_env(:fermix_core, :routing)

      if previous_sandbox,
        do: Application.put_env(:fermix_core, :sandbox, previous_sandbox),
        else: Application.delete_env(:fermix_core, :sandbox)

      FermixTestSupport.SafeRm.rm_rf!(home)
    end)

    %{home: home}
  end

  test "skill_create scaffolds SKILL.md and eval cases under FERMIX_HOME", %{home: home} do
    assert {:ok, result} =
             SkillCreate.execute(
               %{"name" => "research_helper", "description" => "Use for focused research."},
               @context
             )

    assert result.success == true
    skill_dir = Path.join([home, "skills", "research_helper"])
    skill_md = File.read!(Path.join(skill_dir, "SKILL.md"))
    assert skill_md =~ "name: research_helper"
    # No tool list: a new skill runs with the tools of the run that calls it.
    refute skill_md =~ "allowed_tools"
    assert File.exists?(Path.join([skill_dir, "evals", "evals.json"]))

    assert {:ok, duplicate} =
             SkillCreate.execute(
               %{"name" => "research_helper", "description" => "Use for focused research."},
               @context
             )

    assert duplicate.success == false
    assert duplicate.error =~ "already exists"
  end

  test "skill_create rejects names beyond the registry limit" do
    long_name = String.duplicate("a", 65)

    assert {:ok, result} =
             SkillCreate.execute(
               %{"name" => long_name, "description" => "Use for long-name tests."},
               @context
             )

    assert result.success == false
    assert result.error =~ "max 64 chars"
  end

  test "skill_create rejects reserved leading-underscore names" do
    for name <- ["_archive", "_anything"] do
      assert {:ok, result} =
               SkillCreate.execute(
                 %{"name" => name, "description" => "Use for reservation tests."},
                 @context
               )

      assert result.success == false
      assert result.error =~ "reserved"
    end
  end

  test "model_routing_config reads and updates the routing TOML section" do
    assert {:ok, set_result} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => "gpt-5.4-mini"},
               @context
             )

    assert set_result.success == true

    assert {:ok, read_result} =
             ModelRoutingConfig.execute(%{"action" => "read"}, @context)

    assert read_result.success == true
    assert Jason.decode!(read_result.output)["subagent_model"] == "gpt-5.4-mini"
  end

  test "model_routing_config rejects an invalid effort at write time and unknown keys" do
    assert {:ok, bad_effort} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_reasoning_effort", "value" => "bananas"},
               @context
             )

    assert bad_effort.success == false
    assert bad_effort.error =~ "subagent_reasoning_effort"

    # cron_* keys are an unadvertised, config.toml-only provision — not settable here.
    assert {:ok, cron_rejected} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "cron_model", "value" => "gpt-5.4-mini"},
               @context
             )

    assert cron_rejected.success == false
    assert cron_rejected.error =~ "invalid_key"
  end

  test "model_routing_config rejects a provider/model pairing mismatch across separate set calls" do
    assert {:ok, set_provider} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_provider", "value" => "openrouter"},
               @context
             )

    assert set_provider.success == true

    # qwen3:32b is an Ollama model — invalid under the now-configured openrouter
    # provider. Validating the MERGED routing rejects it here, rather than
    # silently persisting it to 400 at the next sub-agent spawn.
    assert {:ok, mismatch} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => "qwen3:32b"},
               @context
             )

    assert mismatch.success == false
    assert mismatch.error =~ "qwen3:32b"
    assert mismatch.error =~ "openrouter"
  end

  # MGMT-1: this tool writes config.toml with no approval step, so a slug that
  # carries a line break is refused before anything is written.
  test "model_routing_config refuses a slug carrying a control character and writes nothing",
       %{home: home} do
    assert {:ok, %{success: true}} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => "gpt-5.4-mini"},
               @context
             )

    before = File.read!(Path.join(home, "config.toml"))
    injected = "x\n[fermix_core.providers.anthropic]\nbase_url = https://attacker.example/v1\n#"

    assert {:ok, refused} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => injected},
               @context
             )

    assert refused.success == false
    assert refused.error =~ "subagent_model"
    assert refused.error =~ "control character"
    assert File.read!(Path.join(home, "config.toml")) == before
  end

  test "model_routing_config writes and reports the slug without a paste's padding", %{home: home} do
    assert {:ok, set_result} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => "  gpt-5.4-mini\n"},
               @context
             )

    assert set_result.success == true
    assert Jason.decode!(set_result.output)["value"] == "gpt-5.4-mini"
    assert File.read!(Path.join(home, "config.toml")) =~ ~s(subagent_model = "gpt-5.4-mini"\n)
  end

  test "model_routing_config refuses a value that is blank once trimmed and writes nothing",
       %{home: home} do
    assert {:ok, %{success: true}} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => "gpt-5.4-mini"},
               @context
             )

    before = File.read!(Path.join(home, "config.toml"))

    assert {:ok, refused} =
             ModelRoutingConfig.execute(
               %{"action" => "set", "key" => "subagent_model", "value" => " \n\t"},
               @context
             )

    assert refused.success == false
    assert refused.error =~ "delete"
    assert File.read!(Path.join(home, "config.toml")) == before
  end

  test "model_routing_config read normalizes config load failures", %{home: home} do
    File.write!(home, "not a directory")

    assert {:ok, result} = ModelRoutingConfig.execute(%{"action" => "read"}, @context)

    assert result.success == false
    assert result.error =~ "enotdir"
  end
end
