defmodule FermixCore.TestSupport.RunTmpDirTest do
  # Tests name their temp files with `System.unique_integer/1`, which begins
  # again with every VM. `config/test.exs` gives each run a folder of its own, so
  # no test opens what a killed run left behind.
  use ExUnit.Case, async: true

  alias FermixTestSupport.SafeRm

  @config Path.expand("../../../../../config/config.exs", __DIR__)

  test "the run has a temp folder of its own, which a re-read of the config leaves in place" do
    own = :persistent_term.get(:fermix_test_tmp_dir)

    assert System.tmp_dir!() == own
    assert Path.basename(own) =~ ~r/\Afx[0-9a-z]{1,3}\z/

    config = Config.Reader.read!(@config, env: :test, target: :host)

    assert System.tmp_dir!() == own
    assert Path.dirname(config[:fermix_core][:memory][:database_path]) == own
  end

  test "a socket named as the tests name them fits a socket's path there" do
    path = Path.join(System.tmp_dir!(), "fermix-companion-device-#{9_999_999}.sock")

    assert byte_size(path) <= 103
  end

  test "a socket in a folder `SafeRm` makes for a test has room for a name" do
    dir = SafeRm.make_tmp_dir!("companion")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)

    assert byte_size(Path.join(dir, "daemon.sock")) <= 103
  end
end
