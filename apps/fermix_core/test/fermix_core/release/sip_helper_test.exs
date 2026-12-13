defmodule FermixCore.Release.SipHelperTest do
  # The placing itself is `Release.PinnedHelper`'s, which the fermix-iroh
  # twin's test holds in full; this holds what is the phone helper's own: its
  # name, its priv directory, its pin and the words that name it.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.Release.SipHelper
  alias FermixTestSupport.SafeRm

  @targets ~w(macos_aarch64 macos_x86_64 linux_aarch64 linux_x86_64)
  @release "https://github.com/tezra-io/fermix-sip/releases/download/v0.7.3/"
  @url @release <> "fermix-sip-linux-x86_64"
  @notices_url @release <> "fermix-sip-THIRD-PARTY-NOTICES.txt"
  @notices "THIRD-PARTY NOTICES\n\ninvented notices for a phone helper\n"

  setup do
    root = SafeRm.make_tmp_dir!("sip-helper")
    on_exit(fn -> SafeRm.rm_rf!(root) end)

    priv = Path.join(root, "priv")
    File.mkdir_p!(priv)

    %{root: root, priv: priv, pin_path: write_pin!(root)}
  end

  test "places the pinned phone helper and its notices in sip_helper", context do
    {:ok, calls} = Agent.start_link(fn -> [] end)

    assert %{action: :placed, path: path, notices: notices, version: "0.7.3"} =
             SipHelper.place(:linux_x86_64, context.priv,
               pin_path: context.pin_path,
               fetch: serve(calls, linux_assets())
             )

    assert path == Path.join(context.priv, "sip_helper/bin/fermix-sip")
    assert File.read!(path) == helper_bytes("linux_x86_64")
    assert mode(path) == 0o755

    assert notices == %{
             action: :placed,
             path: Path.join(context.priv, "sip_helper/THIRD-PARTY-NOTICES.txt")
           }

    assert File.read!(notices.path) == @notices
    assert mode(notices.path) == 0o644
    assert Agent.get(calls, & &1) == [@url, @notices_url]
    refute File.exists?(Path.join(context.priv, "iroh_helper"))
  end

  # The engine spawns the helper from its own priv; a release that put it
  # anywhere else would read as carrying none.
  test "places the helper where the phone leg looks for it", context do
    {:ok, calls} = Agent.start_link(fn -> [] end)

    %{path: path} =
      SipHelper.place(:linux_x86_64, context.priv,
        pin_path: context.pin_path,
        fetch: serve(calls, linux_assets())
      )

    expected =
      Path.relative_to(PhoneLeg.default_binary_path(), Application.app_dir(:fermix_core, "priv"))

    assert Path.relative_to(path, context.priv) == expected
  end

  test "names fermix-sip in a refusal of fetched bytes", context do
    error =
      assert_raise RuntimeError, fn ->
        SipHelper.place(:linux_x86_64, context.priv,
          pin_path: context.pin_path,
          fetch: fn @url -> {:ok, "not the pinned helper"} end
        )
      end

    assert error.message ==
             "the fermix-sip helper fetched for linux_x86_64 has digest " <>
               "#{digest("not the pinned helper")}, and the pin names " <>
               digest(helper_bytes("linux_x86_64"))
  end

  test "names fermix-sip for an unknown target and an invalid pin", context do
    error =
      assert_raise RuntimeError, fn ->
        SipHelper.place(:windows_x86_64, context.priv,
          pin_path: context.pin_path,
          fetch: fn url -> flunk("fetched #{url} for an unknown target") end
        )
      end

    assert error.message ==
             "fermix-sip has no pinned build for target windows_x86_64; the pin names " <>
               "linux_aarch64, linux_x86_64, macos_aarch64 and macos_x86_64"

    pin = context.pin_path |> File.read!() |> Jason.decode!()
    File.write!(context.pin_path, Jason.encode!(Map.delete(pin, "notices")))

    assert_raise RuntimeError,
                 "#{context.pin_path} is not a valid fermix-sip pin: notices needs an asset and a sha256",
                 fn ->
                   SipHelper.place(:linux_x86_64, context.priv, pin_path: context.pin_path)
                 end
  end

  test "the Burrito step places the target's helper and returns the context", context do
    work_dir = Path.join(context.root, "work")
    File.mkdir_p!(Path.join(work_dir, "lib/fermix_core-0.15.0/priv"))
    burrito = %{target: %{alias: :linux_x86_64}, work_dir: work_dir}
    {:ok, calls} = Agent.start_link(fn -> [] end)

    log =
      capture_io(fn ->
        assert SipHelper.run(burrito,
                 pin_path: context.pin_path,
                 fetch: serve(calls, linux_assets())
               ) ==
                 burrito
      end)

    priv = Path.join(work_dir, "lib/fermix_core-0.15.0/priv")
    path = Path.join(priv, "sip_helper/bin/fermix-sip")
    assert File.read!(path) == helper_bytes("linux_x86_64")
    assert log =~ "fermix: fermix-sip 0.7.3 for linux_x86_64 placed at #{path}"

    assert log =~
             "fermix: its third-party notices placed at " <>
               Path.join(priv, "sip_helper/THIRD-PARTY-NOTICES.txt")

    assert function_exported?(SipHelper, :execute, 1)
  end

  test "the app-engine step places the compiled target's helper in the assembled priv", context do
    path = Path.join(context.root, "rel/fermix_app_engine")
    File.mkdir_p!(Path.join(path, "lib/fermix_core-0.15.0/priv"))
    release = %{path: path, applications: %{fermix_core: [vsn: ~c"0.15.0"]}}
    url = @release <> "fermix-sip-macos-aarch64"
    {:ok, calls} = Agent.start_link(fn -> [] end)

    log =
      capture_io(fn ->
        assert SipHelper.place_in_release(release,
                 target: "macos_aarch64",
                 pin_path: context.pin_path,
                 fetch:
                   serve(calls, %{url => helper_bytes("macos_aarch64"), @notices_url => @notices})
               ) == release
      end)

    helper = Path.join(path, "lib/fermix_core-0.15.0/priv/sip_helper/bin/fermix-sip")
    assert File.read!(helper) == helper_bytes("macos_aarch64")
    assert log =~ "fermix: fermix-sip 0.7.3 for macos_aarch64 placed at #{helper}"
  end

  test "the checked-in pin sits beside the protocol the helper speaks, in the source priv" do
    assert SipHelper.pin_path() == Path.join(SipHelper.source_priv_dir(), "sip_helper/PIN.json")
    assert File.regular?(Path.join(SipHelper.source_priv_dir(), "sip_helper/PROTOCOL.md"))
    assert SipHelper.read_pin!()["repository"] == "tezra-io/fermix-sip"
  end

  defp helper_bytes(target), do: "fake fermix-sip for #{target}\n"

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp write_pin!(root) do
    targets =
      Map.new(@targets, fn target ->
        asset = "fermix-sip-" <> String.replace(target, "_", "-", global: false)
        {target, %{"asset" => asset, "sha256" => digest(helper_bytes(target))}}
      end)

    pin = %{
      "schema_version" => 2,
      "repository" => "tezra-io/fermix-sip",
      "tag" => "v0.7.3",
      "version" => "0.7.3",
      "protocol_version" => 1,
      "notices" => %{
        "asset" => "fermix-sip-THIRD-PARTY-NOTICES.txt",
        "sha256" => digest(@notices)
      },
      "targets" => targets
    }

    path = Path.join(root, "PIN.json")
    File.write!(path, Jason.encode!(pin))
    path
  end

  defp serve(calls, bodies) do
    fn url ->
      Agent.update(calls, &(&1 ++ [url]))
      {:ok, Map.fetch!(bodies, url)}
    end
  end

  defp linux_assets, do: %{@url => helper_bytes("linux_x86_64"), @notices_url => @notices}

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
