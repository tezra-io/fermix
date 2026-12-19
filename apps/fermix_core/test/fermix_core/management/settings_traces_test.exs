defmodule FermixCore.Management.SettingsTracesTest do
  @moduledoc """
  The `traces` settings section: Traces, under the Memory pane right after
  Memory, with one switch that keeps every trace
  (`[fermix_core.trace_retention] keep_all`). Its footer states the store's
  bounds from `Trace.Retention.limits/0`, and on an Always On server, where
  Trace keeps the text of prompts and replies apart, that the switch keeps it
  too. A write goes through the settings door into `config.toml` and back.
  Every case runs in its own home. A write saves and applies the whole
  settings file, so every application environment it can touch is put back on
  exit, keys it added included.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Management.Settings
  alias FermixCore.Setup.RestartState
  alias FermixCore.Trace.Retention
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub

  @apps [:fermix_core, :fermix_channels, :fermix_web]
  @footer "Off, Fermix keeps 14 days of traces and at most 1 GiB. " <>
            "On, it removes none, and they grow until you delete them."
  @server_footer @footer <>
                   " On this server that includes the text of prompts and replies, " <>
                   "which otherwise goes after about a day."

  setup do
    home = System.get_env("FERMIX_HOME")
    envs = Map.new(@apps, &{&1, Application.get_all_env(&1)})

    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    tmp = SafeRm.make_tmp_dir!("management_settings_traces")
    System.put_env("FERMIX_HOME", tmp)
    :ok = RestartState.record_persisted_baseline()

    on_exit(fn ->
      Enum.each(envs, fn {app, env} -> restore(app, env) end)
      if home, do: System.put_env("FERMIX_HOME", home), else: System.delete_env("FERMIX_HOME")
      SafeRm.rm_rf!(tmp)
      :ok = RestartState.record_persisted_baseline()
    end)

    %{home: tmp}
  end

  test "Traces is listed under the Memory pane, right after Memory" do
    for opts <- [[macos?: true, server_primary?: false], [macos?: false, server_primary?: true]] do
      ids = opts |> Settings.sections() |> Enum.map(& &1.id)
      memory = Enum.find_index(ids, &(&1 == "memory"))

      assert Enum.at(ids, memory + 1) == "traces", inspect(opts)

      assert %{id: "traces", pane: "memory", title: "Traces"} in Settings.sections(opts)
    end
  end

  test "one switch, off by default, applied without a restart" do
    assert {:ok, %{"id" => "traces", "title" => "Traces", "rows" => [row]}} =
             Settings.get("traces", server_primary?: false)

    assert %{
             "key" => "trace_retention_keep_all",
             "kind" => "toggle",
             "label" => "Keep every trace",
             "value" => false,
             "restart" => false,
             "footer" => @footer
           } = row
  end

  test "on an Always On server the footer says the switch keeps the text of prompts and replies" do
    assert {:ok, %{"rows" => [row]}} = Settings.get("traces", server_primary?: true)
    assert row["footer"] == @server_footer
  end

  test "the footer's bounds are the store's own" do
    limits = Retention.limits()

    assert limits.max_age_days == 14
    assert limits.max_bytes == 1_073_741_824
    assert limits.body_max_age_days == 1
  end

  test "a write lands in config.toml, reads back in the row and is in force at once", %{
    home: home
  } do
    path = Path.join(home, "config.toml")

    assert {:ok, result} =
             Settings.apply("traces", %{"trace_retention_keep_all" => true},
               server_primary?: false
             )

    assert result["applied"] == ["trace_retention_keep_all"]
    # Other sections of this home differ from the tree's boot, so the write may
    # report their restart; it reports none for this one.
    refute Enum.any?(result["restart"]["reasons"], &(&1["section"] =~ "trace"))
    assert File.read!(path) =~ "[fermix_core.trace_retention]\nkeep_all = true"
    assert Application.get_env(:fermix_core, :trace_retention) == [keep_all: true]

    assert {:ok, %{"rows" => [%{"value" => true}]}} =
             Settings.get("traces", server_primary?: false)

    assert {:ok, _result} =
             Settings.apply("traces", %{"trace_retention_keep_all" => false},
               server_primary?: false
             )

    refute File.read!(path) =~ "keep_all"
    assert Application.get_env(:fermix_core, :trace_retention) == []

    assert {:ok, %{"rows" => [%{"value" => false}]}} =
             Settings.get("traces", server_primary?: false)
  end

  test "a value that is not a switch's is refused and writes nothing", %{home: home} do
    assert {:error, {:invalid_params, "trace_retention_keep_all", _sentence}} =
             Settings.apply("traces", %{"trace_retention_keep_all" => "forever"},
               server_primary?: false
             )

    refute File.exists?(Path.join(home, "config.toml"))
  end

  defp restore(app, env) do
    for {key, _value} <- Application.get_all_env(app),
        not Keyword.has_key?(env, key),
        do: Application.delete_env(app, key)

    Enum.each(env, fn {key, value} -> Application.put_env(app, key, value) end)
  end
end
