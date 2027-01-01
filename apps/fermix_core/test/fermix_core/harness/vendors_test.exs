defmodule FermixCore.Harness.VendorsTest do
  # async: false — the binary-detection cases mutate the process PATH so the real
  # System.find_executable resolves the fake CLIs (a sync test never runs
  # concurrently with another). Version probing runs the fakes with
  # supervised: false (no CommandHost tree). Auth-state cases inject the config
  # dirs so nothing reads the operator's real ~/.codex / ~/.claude.
  use ExUnit.Case, async: false

  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Vendors
  alias FermixTestSupport.PaperAdapter

  setup do
    bin = FermixTestSupport.SafeRm.make_tmp_dir!("harness-vendors-bin")
    write_fake(bin, "codex", "codex-cli 9.9.9")
    write_fake(bin, "claude", "9.9.9 (Claude Code)")

    original_path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> (original_path || ""))

    on_exit(fn ->
      restore_path(original_path)
      FermixTestSupport.SafeRm.rm_rf!(bin)
    end)

    %{bin: bin}
  end

  describe "detect/2 — binary + version on a temp PATH" do
    test "a missing worker never launches the version command in the engine", %{bin: bin} do
      worker = {:global, {:missing_worker, make_ref()}}
      result = Vendors.detect("codex", worker: worker, supervised: true, codex_home: bin)
      assert result.available?
      assert is_nil(result.version)
    end

    test "codex resolves to the fake binary and its version line", %{bin: bin} do
      codex_home = home_with_auth("harness-vendors-codex")

      detection = Vendors.detect("codex", supervised: false, codex_home: codex_home)

      assert detection.vendor == "codex"
      assert detection.binary == Path.join(bin, "codex")
      assert detection.available? == true
      assert detection.version == "codex-cli 9.9.9"
      assert detection.auth == :authenticated
    end

    test "claude resolves to the fake binary and its version line", %{bin: bin} do
      config_dir = FermixTestSupport.SafeRm.make_tmp_dir!("harness-vendors-claude-cfg")
      File.write!(Path.join(config_dir, ".credentials.json"), ~s({"claudeAiOauth":{}}))
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(config_dir) end)

      detection = Vendors.detect("claude", supervised: false, claude_config_dir: config_dir)

      assert detection.binary == Path.join(bin, "claude")
      assert detection.available? == true
      assert detection.version == "9.9.9 (Claude Code)"
      assert detection.auth == :authenticated
    end

    test "available?/2 reflects PATH presence" do
      assert Vendors.available?("codex")
      assert Vendors.available?("claude")
    end
  end

  describe "detect/2 — a missing binary" do
    test "reports unavailable with no version and no probe" do
      detection = Vendors.detect("codex", find_executable: fn _name -> nil end)

      assert detection.binary == nil
      assert detection.available? == false
      assert detection.version == nil
    end

    test "available?/2 is false with an injected miss" do
      refute Vendors.available?("codex", find_executable: fn _name -> nil end)
    end
  end

  describe "network-free auth state" do
    test "codex is :authenticated only with a non-empty refresh token" do
      with_token = home_with_auth("harness-vendors-codex-auth")
      without = FermixTestSupport.SafeRm.make_tmp_dir!("harness-vendors-codex-noauth")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(without) end)

      assert Vendors.detect("codex", find_executable: fn _ -> nil end, codex_home: with_token).auth ==
               :authenticated

      assert Vendors.detect("codex", find_executable: fn _ -> nil end, codex_home: without).auth ==
               :absent
    end

    # The file `codex login --with-api-key` writes (codex-cli 0.166.0, captured in a
    # throwaway CODEX_HOME with an invented key): two keys, no tokens.
    test "codex is :authenticated with an API-key sign-in" do
      home = home_with_file("harness-vendors-codex-apikey", api_key_auth())

      assert Vendors.auth_state("codex", codex_home: home) == :authenticated
    end

    test "codex is :absent with neither ChatGPT tokens nor an API key" do
      for body <- [
            ~s({"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":null}),
            ~s({"auth_mode":"apikey","OPENAI_API_KEY":""}),
            ~s({"tokens":{"refresh_token":""}}),
            ~s({"OPENAI_API_KEY":42}),
            "not json",
            ""
          ] do
        home = home_with_file("harness-vendors-codex-none", body)

        assert Vendors.auth_state("codex", codex_home: home) == :absent, body
      end
    end

    test "a ChatGPT-only check counts ChatGPT tokens and never an API key" do
      chatgpt = home_with_auth("harness-vendors-codex-chatgpt")
      api_key = home_with_file("harness-vendors-codex-chatgpt-key", api_key_auth())

      assert Vendors.codex_chatgpt_signed_in?(Path.join(chatgpt, "auth.json"))
      refute Vendors.codex_chatgpt_signed_in?(Path.join(api_key, "auth.json"))
    end

    test "claude is :unverified when the config dir exists but carries no credentials file" do
      config_dir = FermixTestSupport.SafeRm.make_tmp_dir!("harness-vendors-claude-unverified")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(config_dir) end)

      detection =
        Vendors.detect("claude", find_executable: fn _ -> nil end, claude_config_dir: config_dir)

      assert detection.auth == :unverified
    end

    test "claude is :absent when the config dir does not exist" do
      missing =
        Path.join(
          System.tmp_dir!(),
          "fermix-vendors-absent-#{System.unique_integer([:positive])}"
        )

      detection =
        Vendors.detect("claude", find_executable: fn _ -> nil end, claude_config_dir: missing)

      assert detection.auth == :absent
    end
  end

  describe "settings_files/2" do
    # Named whether or not they are there, so one that appears is a change.
    test "names the owner's and the administrator's settings files of each agent" do
      root = FermixTestSupport.SafeRm.make_tmp_dir!("vendors-settings")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)
      managed = Path.join(root, "etc/claude-code/managed-settings.d")
      File.mkdir_p!(managed)
      for name <- ~w(20-b.json 10-a.json notes.txt), do: File.write!(Path.join(managed, name), "")
      opts = [system_root: root, user: "wren", codex_home: "/state", claude_config_dir: "/config"]
      under = fn files -> Enum.map(files, &Path.join(root, &1)) end

      assert Vendors.settings_files("codex", opts) ==
               ["/state/config.toml"] ++
                 under.([
                   "etc/codex/config.toml",
                   "etc/codex/managed_config.toml",
                   "etc/codex/requirements.toml",
                   "Library/Managed Preferences/com.openai.codex.plist",
                   "Library/Managed Preferences/wren/com.openai.codex.plist"
                 ])

      assert Vendors.settings_files("claude", opts) ==
               ["/config/settings.json", "/config/remote-settings.json"] ++
                 under.([
                   "Library/Application Support/ClaudeCode/managed-settings.json",
                   "etc/claude-code/managed-settings.json",
                   "etc/claude-code/managed-settings.d/10-a.json",
                   "etc/claude-code/managed-settings.d/20-b.json",
                   "Library/Managed Preferences/com.anthropic.claudecode.plist",
                   "Library/Managed Preferences/wren/com.anthropic.claudecode.plist"
                 ])

      assert "/etc/codex/requirements.toml" in Vendors.settings_files("codex",
               codex_home: "/state"
             )
    end
  end

  # M98 G1b: the file a sign-in mark compares against, never its contents.
  describe "sign_in_file/2" do
    test "names each agent's sign-in file where it is there, and nil where it is not" do
      codex_home = home_with_auth("harness-vendors-sign-in-codex")
      claude_dir = FermixTestSupport.SafeRm.make_tmp_dir!("harness-vendors-sign-in-claude")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(claude_dir) end)
      opts = [codex_home: codex_home, claude_config_dir: claude_dir]

      assert Vendors.sign_in_file("codex", opts) == Path.join(codex_home, "auth.json")
      assert Vendors.sign_in_file("claude", opts) == nil

      credentials = Path.join(claude_dir, ".credentials.json")
      File.write!(credentials, "{}")
      assert Vendors.sign_in_file("claude", opts) == credentials

      FermixTestSupport.SafeRm.rm!(Path.join(codex_home, "auth.json"))
      assert Vendors.sign_in_file("codex", opts) == nil
    end
  end

  describe "binary/2 — absolute resolution with no version/auth probe" do
    test "resolves the injected absolute path" do
      resolver = fn "codex" -> "/opt/fake/bin/codex" end
      assert Vendors.binary("codex", find_executable: resolver) == {:ok, "/opt/fake/bin/codex"}
    end

    test "a miss is a clean cli_unavailable" do
      assert Vendors.binary("codex", find_executable: fn _ -> nil end) ==
               {:error, :cli_unavailable}
    end
  end

  describe "detect_all/1" do
    test "keys every supported vendor" do
      all = Vendors.detect_all(find_executable: fn _ -> nil end)
      assert Map.keys(all) |> Enum.sort() == ["antigravity", "claude", "codex"]
    end
  end

  # The one list of what a chat or a job can start, and the one answer to which of them runs.
  describe "vendors/1 and adapter/2" do
    test "each harness on the list is started by the adapter that names it" do
      assert Vendors.vendors() != []

      for name <- Vendors.vendors() do
        assert {:ok, adapter} = Vendors.adapter(name)
        assert adapter.vendor() == name
        assert Harnesses.member?(name)
      end

      assert Vendors.adapter("paper") == :error
    end

    test "a list handed in is the whole list" do
      opts = [adapters: [PaperAdapter]]

      assert Vendors.vendors(opts) == ["paper"]
      assert Vendors.adapter("paper", opts) == {:ok, PaperAdapter}
      assert Vendors.adapter("codex", opts) == :error
    end
  end

  describe "found/1" do
    test "is the list's harnesses whose program is there, in the list's order" do
      assert Vendors.found(installed(["claude", "codex"])) == ["codex", "claude"]
      assert Vendors.found(installed(["claude"])) == ["claude"]
      assert Vendors.found(installed([])) == []
    end

    test "asks the static detector where one is set" do
      prior = Application.get_env(:fermix_core, :harness_vendor_detector)
      on_exit(fn -> restore_env(:harness_vendor_detector, prior) end)
      detections = %{"claude" => %{vendor: "claude", available?: true}}
      Application.put_env(:fermix_core, :harness_vendor_detector, fn -> detections end)

      assert Vendors.found() == ["claude"]
    end
  end

  describe "offered/1" do
    test "is the adapters of those whose program is there, in the list's order" do
      assert [claude] = Vendors.offered(installed(["claude"]))
      assert claude.vendor() == "claude"
      assert Vendors.offered(installed(["claude", "codex"])) == Vendors.adapters()
    end

    test "is the whole list where none is there" do
      assert Vendors.offered(installed([])) == Vendors.adapters()
    end
  end

  describe "resolve/3" do
    test "a run that goes on from another keeps its harness, whatever the default is" do
      opts = installed(["codex", "claude"], default_vendor: "codex")

      assert Vendors.resolve(nil, "claude", opts) == {:ok, "claude"}
      assert Vendors.resolve("claude", "claude", opts) == {:ok, "claude"}
    end

    test "a run that goes on from another starts no other harness, and is told both" do
      assert {:error, reason} = Vendors.resolve("codex", "claude", installed(["codex", "claude"]))

      assert reason == {:other_harness, "codex", "claude"}
      sentence = Vendors.refusal(reason)
      assert sentence =~ "Codex"
      assert sentence =~ "Claude Code"
    end

    test "a named harness is the one, over the default" do
      opts = installed(["codex", "claude"], default_vendor: "codex")
      assert Vendors.resolve("claude", nil, opts) == {:ok, "claude"}
    end

    # The plan says so with the run's own row, which is what tells the owner of a job.
    test "a named harness that is not installed is still the one" do
      assert Vendors.resolve("claude", nil, installed(["codex"])) == {:ok, "claude"}
    end

    test "a name that is not on the list is refused with the list" do
      opts = installed(["codex", "claude"])

      for name <- ["paper", "antigravity", "Codex", ""] do
        assert {:error, reason} = Vendors.resolve(name, nil, opts)
        sentence = Vendors.refusal(reason)
        assert sentence =~ "`codex` (Codex)"
        assert sentence =~ "`claude` (Claude Code)"
      end
    end

    test "with none named, the owner's default runs where its program is there" do
      assert Vendors.resolve(nil, nil, installed(["codex", "claude"], default_vendor: "claude")) ==
               {:ok, "claude"}
    end

    test "with none named and no default that can run, the only one installed runs" do
      for config <- [[], [default_vendor: "claude"], [default_vendor: "antigravity"]] do
        assert Vendors.resolve(nil, nil, installed(["codex"], config)) == {:ok, "codex"}
      end
    end

    test "with several installed and no default that can run, it asks which, with the names" do
      for config <- [[], [default_vendor: "antigravity"]] do
        assert {:error, {:harness_unnamed, ["codex", "claude"]} = reason} =
                 Vendors.resolve(nil, nil, installed(["codex", "claude"], config))

        sentence = Vendors.refusal(reason)
        assert sentence =~ "`harness`"
        assert sentence =~ "`codex` (Codex)"
        assert sentence =~ "`claude` (Claude Code)"
      end
    end

    test "with none installed there is no program to run" do
      for config <- [[], [default_vendor: "codex"]] do
        assert Vendors.resolve(nil, nil, installed([], config)) == {:error, :cli_unavailable}
      end
    end

    test "a harness added to the list is resolved as the others are" do
      adapters = [PaperAdapter | Vendors.adapters()]
      opts = [adapters: adapters] ++ installed(["paper"], [])

      assert Vendors.resolve(nil, nil, opts) == {:ok, "paper"}
      assert Vendors.resolve("paper", nil, opts) == {:ok, "paper"}

      both = [adapters: adapters] ++ installed(["paper", "codex"], default_vendor: "paper")
      assert Vendors.resolve(nil, nil, both) == {:ok, "paper"}
      assert {:error, reason} = Vendors.resolve("codex", "paper", both)
      assert Vendors.refusal(reason) =~ "Paper Harness"
    end
  end

  # The options of a computer with these programs and these coding harness settings.
  defp installed(programs, config \\ []) do
    [
      find_executable: fn name -> if name in programs, do: "/opt/harnesses/" <> name end,
      config: config
    ]
  end

  defp restore_env(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore_env(key, value), do: Application.put_env(:fermix_core, key, value)

  defp write_fake(bin, name, version_line) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\necho \"#{version_line}\"\n")
    File.chmod!(path, 0o755)
  end

  defp home_with_auth(prefix) do
    home = FermixTestSupport.SafeRm.make_tmp_dir!(prefix)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)
    File.write!(Path.join(home, "auth.json"), ~s({"tokens":{"refresh_token":"rt-abc"}}))
    home
  end

  defp home_with_file(prefix, body) do
    home = FermixTestSupport.SafeRm.make_tmp_dir!(prefix)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)
    File.write!(Path.join(home, "auth.json"), body)
    home
  end

  defp api_key_auth, do: ~s({"auth_mode":"apikey","OPENAI_API_KEY":"sk-invented-q4t7"})

  defp restore_path(nil), do: System.delete_env("PATH")
  defp restore_path(value), do: System.put_env("PATH", value)
end
