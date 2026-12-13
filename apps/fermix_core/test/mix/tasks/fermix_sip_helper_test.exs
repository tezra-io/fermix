defmodule Mix.Tasks.Fermix.SipHelperTest do
  # async: false — the Mix shell is global.
  use ExUnit.Case, async: false

  alias FermixTestSupport.SafeRm
  alias Mix.Tasks.Fermix.SipHelper, as: SipHelperTask

  @bytes "fake fermix-sip for macos_aarch64\n"
  @release "https://github.com/tezra-io/fermix-sip/releases/download/v0.7.3/"
  @url @release <> "fermix-sip-macos-aarch64"
  @notices "fake phone helper notices\n"
  @notices_url @release <> "fermix-sip-THIRD-PARTY-NOTICES.txt"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    root = SafeRm.make_tmp_dir!("sip-helper-task")

    on_exit(fn ->
      Mix.shell(shell)
      SafeRm.rm_rf!(root)
    end)

    priv = Path.join(root, "priv")
    File.mkdir_p!(priv)

    %{priv: priv, pin_path: write_pin!(root)}
  end

  test "installs the host's pinned phone helper and its notices and says so, then keeps them",
       context do
    fetch = fn
      @url -> {:ok, @bytes}
      @notices_url -> {:ok, @notices}
    end

    path = Path.join(context.priv, "sip_helper/bin/fermix-sip")
    notices = Path.join(context.priv, "sip_helper/THIRD-PARTY-NOTICES.txt")

    assert SipHelperTask.execute([], host_opts(context, fetch: fetch)) == :ok
    assert File.read!(path) == @bytes
    assert File.read!(notices) == @notices
    assert_received {:mix_shell, :info, [placed]}
    assert placed == "Placed fermix-sip 0.7.3 for macos_aarch64 at #{path}."
    assert_received {:mix_shell, :info, [placed_notices]}
    assert placed_notices == "Placed its third-party notices at #{notices}."

    kept_opts = host_opts(context, fetch: fn url -> flunk("fetched #{url} again") end)

    assert SipHelperTask.execute([], kept_opts) == :ok
    assert_received {:mix_shell, :info, [kept]}
    assert kept == "fermix-sip 0.7.3 for macos_aarch64 is already at #{path}; kept it."
    assert_received {:mix_shell, :info, [kept_notices]}
    assert kept_notices == "Its third-party notices are already at #{notices}; kept them."
  end

  test "refuses a host no helper is built for, before fetching anything", context do
    opts =
      host_opts(context,
        os_type: {:unix, :linux},
        system_architecture: ~c"riscv64-unknown-linux-gnu",
        fetch: fn url -> flunk("fetched #{url} for an unsupported host") end
      )

    error = assert_raise Mix.Error, fn -> SipHelperTask.execute([], opts) end

    assert error.message ==
             "fermix-sip is built for macOS and Linux on aarch64 and x86_64, and this host " <>
               "is {:unix, :linux} riscv64-unknown-linux-gnu"

    refute File.exists?(Path.join(context.priv, "sip_helper"))
  end

  test "takes no arguments", context do
    assert_raise Mix.Error, "usage: mix fermix.sip_helper", fn ->
      SipHelperTask.execute(["--force"], host_opts(context, []))
    end
  end

  test "installs into the source tree's fermix_core priv by default" do
    assert SipHelperTask.default_priv_dir() == FermixCore.Release.SipHelper.source_priv_dir()
    assert File.regular?(Path.join(SipHelperTask.default_priv_dir(), "sip_helper/PIN.json"))
  end

  defp host_opts(context, overrides) do
    Keyword.merge(
      [
        priv_dir: context.priv,
        pin_path: context.pin_path,
        os_type: {:unix, :darwin},
        system_architecture: ~c"aarch64-apple-darwin25.0.0"
      ],
      overrides
    )
  end

  defp write_pin!(root) do
    targets =
      Map.new(~w(macos_aarch64 macos_x86_64 linux_aarch64 linux_x86_64), fn target ->
        asset = "fermix-sip-" <> String.replace(target, "_", "-", global: false)
        bytes = "fake fermix-sip for #{target}\n"
        {target, %{"asset" => asset, "sha256" => sha256(bytes)}}
      end)

    path = Path.join(root, "PIN.json")

    File.write!(
      path,
      Jason.encode!(%{
        "schema_version" => 2,
        "repository" => "tezra-io/fermix-sip",
        "tag" => "v0.7.3",
        "version" => "0.7.3",
        "protocol_version" => 1,
        "notices" => %{
          "asset" => "fermix-sip-THIRD-PARTY-NOTICES.txt",
          "sha256" => sha256(@notices)
        },
        "targets" => targets
      })
    )

    path
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
