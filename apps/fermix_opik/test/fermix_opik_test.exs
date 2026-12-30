defmodule FermixOpikTest do
  # async: false — these tests set process env and app env, which every test in
  # the umbrella's one VM shares.
  use ExUnit.Case, async: false

  @env_names ~w(
    FERMIX_OPIK_ENABLED
    FERMIX_OPIK_BASE_URL
    FERMIX_OPIK_PROJECT
    FERMIX_OPIK_API_KEY
    FERMIX_OPIK_WORKSPACE
    FERMIX_ARIZE_PHOENIX_ENABLED
    FERMIX_ARIZE_PHOENIX_BASE_URL
    FERMIX_ARIZE_PHOENIX_PROJECT
  )
  @app_keys [:enabled, :arize_phoenix_enabled, :project_name, :base_url, :api_key, :workspace]

  setup do
    saved_env = Map.new(@env_names, &{&1, System.get_env(&1)})
    saved_app = Map.new(@app_keys, &{&1, Application.fetch_env(:fermix_opik, &1)})

    # Every test starts from the code defaults: no switch set anywhere.
    Enum.each(@env_names, &System.delete_env/1)
    Enum.each(@app_keys, &Application.delete_env(:fermix_opik, &1))

    on_exit(fn ->
      Enum.each(saved_env, fn {name, value} -> restore_env(name, value) end)
      Enum.each(saved_app, fn {key, value} -> restore_app(key, value) end)
    end)

    :ok
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp restore_app(key, :error), do: Application.delete_env(:fermix_opik, key)
  defp restore_app(key, {:ok, value}), do: Application.put_env(:fermix_opik, key, value)

  test "enabled? is force-off under :test even when the flag is set" do
    # The dev/prod environment gate must win over the flag so a developer's
    # exported FERMIX_OPIK_ENABLED=1 never exports test telemetry to Opik.
    System.put_env("FERMIX_OPIK_ENABLED", "1")
    refute FermixOpik.enabled?()
  end

  test "enabled_by_flag? honors the env var over config" do
    System.delete_env("FERMIX_OPIK_ENABLED")
    refute FermixOpik.enabled_by_flag?()

    System.put_env("FERMIX_OPIK_ENABLED", "1")
    assert FermixOpik.enabled_by_flag?()

    System.put_env("FERMIX_OPIK_ENABLED", "false")
    refute FermixOpik.enabled_by_flag?()
  end

  test "client_config takes base_url from the env" do
    System.put_env("FERMIX_OPIK_BASE_URL", "http://localhost:9999/api")
    assert FermixOpik.client_config().base_url == "http://localhost:9999/api"
  end

  test "defaults to a local Opik with no auth headers" do
    System.delete_env("FERMIX_OPIK_BASE_URL")
    config = FermixOpik.client_config()
    assert config.base_url == "http://localhost:5173/api"
    assert config.api_key == nil
    assert config.workspace == nil
  end

  describe "configured_destinations/0" do
    test "neither switch set resolves no destination" do
      assert FermixOpik.configured_destinations() == []
    end

    test "FERMIX_OPIK_ENABLED alone resolves only Opik, with its own settings" do
      System.put_env("FERMIX_OPIK_ENABLED", "1")

      assert FermixOpik.configured_destinations() == [
               %{
                 name: :opik,
                 label: "Opik",
                 client: FermixOpik.Client,
                 config: %{base_url: "http://localhost:5173/api", api_key: nil, workspace: nil},
                 project: "fermix"
               }
             ]
    end

    test "FERMIX_ARIZE_PHOENIX_ENABLED alone resolves only Arize Phoenix, on its defaults" do
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "true")

      assert FermixOpik.configured_destinations() == [
               %{
                 name: :arize_phoenix,
                 label: "Arize Phoenix",
                 client: FermixOpik.ArizePhoenix.Client,
                 config: %{base_url: "http://localhost:6006", project: "fermix"},
                 project: "fermix"
               }
             ]
    end

    test "both switches resolve both destinations, each with its own address and project" do
      System.put_env("FERMIX_OPIK_ENABLED", "yes")
      System.put_env("FERMIX_OPIK_PROJECT", "opik-side")
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "1")
      System.put_env("FERMIX_ARIZE_PHOENIX_BASE_URL", "http://127.0.0.1:6116")
      System.put_env("FERMIX_ARIZE_PHOENIX_PROJECT", "phoenix-side")

      assert [opik, phoenix] = FermixOpik.configured_destinations()
      assert %{name: :opik, project: "opik-side"} = opik
      assert opik.config.base_url == "http://localhost:5173/api"

      assert phoenix == %{
               name: :arize_phoenix,
               label: "Arize Phoenix",
               client: FermixOpik.ArizePhoenix.Client,
               config: %{base_url: "http://127.0.0.1:6116", project: "phoenix-side"},
               project: "phoenix-side"
             }
    end

    test "the Arize Phoenix switch parses like Opik's and falls back to :arize_phoenix_enabled" do
      for value <- ["1", "true", "TRUE", "yes", "y"] do
        System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", value)
        assert [%{name: :arize_phoenix}] = FermixOpik.configured_destinations(), value
      end

      Application.put_env(:fermix_opik, :arize_phoenix_enabled, true)

      for value <- ["0", "false", "FALSE", "no", "n"] do
        System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", value)
        assert FermixOpik.configured_destinations() == [], value
      end

      System.delete_env("FERMIX_ARIZE_PHOENIX_ENABLED")
      assert [%{name: :arize_phoenix}] = FermixOpik.configured_destinations()

      Application.put_env(:fermix_opik, :arize_phoenix_enabled, false)
      assert FermixOpik.configured_destinations() == []
    end

    test "the Phoenix project defaults to the exporter's project name, never FERMIX_OPIK_PROJECT" do
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "1")
      System.put_env("FERMIX_OPIK_PROJECT", "opik-only")
      Application.put_env(:fermix_opik, :project_name, "fermix-dev")

      assert [%{project: "fermix-dev", config: %{project: "fermix-dev"}}] =
               FermixOpik.configured_destinations()
    end

    test "an invalid Phoenix project name fails loudly when it is resolved" do
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "1")

      for project <- ["team/fermix", "fermix?x=1", "fermix#2"] do
        System.put_env("FERMIX_ARIZE_PHOENIX_PROJECT", project)

        assert_raise ArgumentError, ~r/Arize Phoenix project name .* cannot contain/, fn ->
          FermixOpik.configured_destinations()
        end
      end
    end
  end

  describe "destination!/2" do
    test "configured_destinations/0 builds each switched-on entry through it" do
      System.put_env("FERMIX_OPIK_ENABLED", "1")
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "1")

      assert FermixOpik.configured_destinations() == [
               FermixOpik.destination!(:opik),
               FermixOpik.destination!(:arize_phoenix)
             ]
    end

    test "Opik: override, then env, then app config, then the default" do
      assert %{config: %{base_url: "http://localhost:5173/api"}, project: "fermix"} =
               FermixOpik.destination!(:opik)

      Application.put_env(:fermix_opik, :base_url, "http://opik.config:5173/api")
      Application.put_env(:fermix_opik, :project_name, "from-config")

      assert %{config: %{base_url: "http://opik.config:5173/api"}, project: "from-config"} =
               FermixOpik.destination!(:opik)

      System.put_env("FERMIX_OPIK_BASE_URL", "http://opik.env:5173/api")
      System.put_env("FERMIX_OPIK_PROJECT", "from-env")

      assert %{config: %{base_url: "http://opik.env:5173/api"}, project: "from-env"} =
               FermixOpik.destination!(:opik)

      assert %{config: %{base_url: "http://127.0.0.1:5999/api"}, project: "flag"} =
               FermixOpik.destination!(:opik,
                 base_url: "http://127.0.0.1:5999/api",
                 project: "flag"
               )
    end

    test "Opik's API key and workspace come from the env, never from an override" do
      System.put_env("FERMIX_OPIK_API_KEY", "key-from-env")
      System.put_env("FERMIX_OPIK_WORKSPACE", "ws-from-env")

      assert %{config: %{api_key: "key-from-env", workspace: "ws-from-env"}} =
               FermixOpik.destination!(:opik, base_url: "http://127.0.0.1:5999/api")
    end

    test "Arize Phoenix: override, then env, then the default" do
      assert %{config: %{base_url: "http://localhost:6006", project: "fermix"}} =
               FermixOpik.destination!(:arize_phoenix)

      System.put_env("FERMIX_ARIZE_PHOENIX_BASE_URL", "http://phoenix.internal:6006")
      System.put_env("FERMIX_ARIZE_PHOENIX_PROJECT", "from-env")

      assert %{
               config: %{base_url: "http://phoenix.internal:6006", project: "from-env"},
               project: "from-env"
             } = FermixOpik.destination!(:arize_phoenix)

      assert %{config: %{base_url: "http://127.0.0.1:7007", project: "flag"}, project: "flag"} =
               FermixOpik.destination!(:arize_phoenix,
                 base_url: "http://127.0.0.1:7007",
                 project: "flag"
               )
    end

    test "an override is held to Phoenix's project-name rule" do
      for project <- ["a/b", ""] do
        assert_raise ArgumentError, ~r/Arize Phoenix project name/, fn ->
          FermixOpik.destination!(:arize_phoenix, project: project)
        end
      end
    end

    test "a nil override means no override" do
      assert FermixOpik.destination!(:arize_phoenix, base_url: nil, project: nil) ==
               FermixOpik.destination!(:arize_phoenix)

      assert FermixOpik.destination!(:opik, base_url: nil, project: nil) ==
               FermixOpik.destination!(:opik)
    end

    test "a task's string is parsed once into the same destination" do
      assert FermixOpik.destination!("opik", project: "p") ==
               FermixOpik.destination!(:opik, project: "p")

      assert FermixOpik.destination!("arize_phoenix", project: "p") ==
               FermixOpik.destination!(:arize_phoenix, project: "p")
    end

    test "an unknown destination or override key fails loudly" do
      assert_raise ArgumentError,
                   ~r/unknown trace destination "langfuse": use opik or arize_phoenix/,
                   fn ->
                     FermixOpik.destination!("langfuse")
                   end

      assert_raise ArgumentError, ~r/unknown keys \[:api_key\]/, fn ->
        FermixOpik.destination!(:opik, api_key: "secret")
      end
    end
  end

  describe "the :test gate" do
    test "keeps both destinations off under :test even with both switches set" do
      System.put_env("FERMIX_OPIK_ENABLED", "1")
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "1")

      assert length(FermixOpik.configured_destinations()) == 2
      assert FermixOpik.destinations() == []
      refute FermixOpik.enabled?()
    end
  end
end
