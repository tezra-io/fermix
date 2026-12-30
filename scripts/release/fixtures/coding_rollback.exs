defmodule Fermix.CodingRollback do
  @moduledoc """
  The candidate's half of the packaged rollback rehearsal, run inside an
  isolated release eval; the target's half is `coding_target.exs`.

  Its settings step writes what the target's registry lacks, taken from the
  two registries (the seed wrote the target's beside the home): one key, and
  one value a guard of the target's refuses where a value outside it does
  not stop the boot, each the first this build reads and saves as written;
  and one key a declaration of this build records (`settings_requires/0`) at
  a table the target knows. Each must come back, with its record entry,
  after the target's save.
  """
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.{Home.Cutover, Home.Sync, Protocol}
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Harness.{Config, Ledger, MachineStore, VendorConfig}
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.{ConfigStore, SettingsRegistry}

  # The values a key the target lacks is tried with, in turn, and the most
  # settings the step tries before it gives up.
  @probes ["true", "1", ~s("rehearsal")]
  @max_tries 60

  @spec main(String.t()) :: :ok
  def main(stage) when stage in ~w(upgrade forward) do
    {:ok, _} = Application.ensure_all_started(:exqlite)
    home = System.fetch_env!("FERMIX_HOME")
    settings(home, stage)
    {:ok, history} = Spool.open(Spool.path(home))
    :ok = Sqlite3.close(history)

    {:ok, store} =
      MachineStore.start_link(
        name: nil,
        path: MachineStore.path(home),
        open?: true,
        recover: true
      )

    try do
      run_home(stage, store, home)
    after
      GenServer.stop(store)
    end
  end

  defp run_home(stage, store, home) do
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        enabled: true,
        history_server?: false,
        history_recorder?: false,
        coding_store: store,
        database_path: Path.join(home, "memory.db")
      )

    try do
      check(stage, repo, store, Path.join(home, "checkout"))
    after
      GenServer.stop(repo)
    end
  end

  defp settings(home, "upgrade") do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    false = config.fermix_core[:harness][:approved]
    target = Jason.decode!(File.read!(beside_home("target_registry.json")))

    written =
      for {kind, candidates} <- [
            {"key", newer_keys(target)},
            {"value", newer_values(target)},
            {"record", recorded(target)}
          ],
          item = written(home, candidates),
          do: Map.put(item, "kind", kind)

    File.write!(beside_home("rehearsal_settings.json"), Jason.encode!(written))
    settings(home, "roundtrip")
  end

  # What the step wrote, which the target may not know, survived the target's
  # save, each with its record entry, beside the setting the target saved.
  defp settings(home, stage) do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    false = config.fermix_core[:harness][:approved]
    if stage == "forward", do: true = config.fermix_core[:agent][:name] == "Garden"

    for item <- Jason.decode!(File.read!(beside_home("rehearsal_settings.json"))) do
      :ok = kept(File.read!(Path.join(home, item["file"])), item)
    end

    :ok
  end

  defp beside_home(name), do: Path.join(System.user_home!(), name)

  defp kept(text, %{"table" => table, "key" => key, "raw" => raw} = item) do
    held? = ConfigText.value(text, table, key) == {:ok, raw}
    if held? and recorded?(text, item["entry"]), do: :ok, else: {:missing, item}
  end

  defp recorded?(_text, nil), do: true

  # The file's record, as this build decodes it, holds the entry's fields.
  defp recorded?(text, entry) do
    text
    |> ConfigStore.decode()
    |> get_in(["fermix_core", "settings", "requires"])
    |> List.wrap()
    |> Enum.any?(&(is_map(&1) and Map.take(&1, Map.keys(entry)) == entry))
  end

  # The first of `candidates` this build reads and saves as written, nil when
  # there are none; each that is not goes back as the files were.
  defp written(_home, []), do: nil

  defp written(home, candidates) do
    files = Map.new(~w(config.toml machine.toml), &{&1, File.read!(Path.join(home, &1))})

    candidates
    |> Enum.take(@max_tries)
    |> Enum.find(&probe(home, files, &1)) ||
      raise "none of the #{length(candidates)} settings the target lacks could be written: " <>
              inspect(Enum.take(candidates, 3))
  end

  defp probe(home, files, %{"file" => file, "table" => table, "key" => key, "raw" => raw} = item) do
    path = Path.join(home, file)
    File.write!(path, ConfigText.put(File.read!(path), table, key, raw))

    if saved?(path, item) do
      true
    else
      Enum.each(files, fn {name, text} -> File.write!(Path.join(home, name), text) end)
      false
    end
  end

  # A refusal is this build's answer that the value is not one it reads.
  defp saved?(path, item) do
    with {:ok, config} <- ConfigStore.load_runtime_config(resolve_secrets: false),
         :ok <- ConfigStore.save_snapshot(config) do
      kept(File.read!(path), item) == :ok
    else
      _refused -> false
    end
  rescue
    ArgumentError -> false
  end

  # Each key of a table this build names whole that the target's registry
  # does not hold for that file, with each probe value; not one this build
  # records as refused, which stops the target by design.
  defp newer_keys(target) do
    for file <- SettingsRegistry.files(),
        refused = refused_keys(file),
        {table, keys} <- own_tables(file),
        known = get_in(target, [file, "files", table]),
        known != "any",
        key <- keys -- List.wrap(known),
        not Enum.any?(refused, fn {pattern, name} ->
          name == key and same_table?(pattern, String.split(table, "."))
        end),
        raw <- @probes,
        do: %{"file" => file, "table" => table, "key" => key, "raw" => raw}
  end

  # Each value a guard of this build accepts and the target's guard on the
  # same key does not, where a value outside the target's does not stop it.
  defp newer_values(target) do
    for file <- SettingsRegistry.files(),
        {path, guards} <- Enum.sort(SettingsRegistry.guards(file)),
        table = Enum.join(path, "."),
        "*" not in path,
        guard <- guards,
        {key, domain} <- Enum.sort(elem(guard, 1)),
        %{"refuse" => false} = theirs <- [get_in(target, [file, "guards", table, key])],
        raw <- newer_raw(domain_json(domain), theirs),
        do: %{"file" => file, "table" => table, "key" => key, "raw" => raw}
  end

  defp newer_raw(%{"values" => ours}, %{"values" => theirs}),
    do: for(value <- ours -- theirs, raw = toml(value), raw != nil, do: raw)

  defp newer_raw(%{"each" => ours}, %{"each" => theirs}),
    do: for(raw <- newer_raw(ours, theirs), do: "[#{raw}]")

  defp newer_raw(_ours, _theirs), do: []

  defp domain_json({kind, values}) when kind in [:exact, :folded],
    do: %{"values" => Jason.decode!(Jason.encode!(values))}

  defp domain_json({:each, inner}), do: %{"each" => domain_json(inner)}
  defp domain_json(_other), do: %{}

  # Each key this build declares a requirement for, at a table it names that
  # the target knows with the key, with the first value the declaration names.
  defp recorded(target) do
    for file <- SettingsRegistry.files(),
        {pattern, keys} <- Enum.sort(SettingsRegistry.requires(file)),
        {key, {action, [value | _]}} <- Enum.sort(keys),
        raw = toml(value),
        raw != nil,
        {table, _keys} <- own_tables(file),
        path = String.split(table, "."),
        same_table?(pattern, path),
        key in List.wrap(get_in(target, [file, "files", table])),
        do: %{
          "file" => file,
          "table" => table,
          "key" => key,
          "raw" => raw,
          "entry" => entry(path, key, action)
        }
  end

  defp refused_keys(file) do
    for {pattern, keys} <- SettingsRegistry.requires(file),
        {key, {:refuse, _values}} <- keys,
        do: {pattern, key}
  end

  defp entry(path, key, :refuse), do: %{"path" => path, "key" => key, "action" => "refuse"}

  defp entry(path, key, {:off, switch}),
    do: %{"path" => path, "key" => key, "action" => "off", "switch" => switch}

  defp same_table?(pattern, path),
    do:
      length(pattern) == length(path) and
        Enum.all?(Enum.zip(pattern, path), fn {a, b} -> a in [b, "*"] end)

  # This build's tables of `file` it names whole, with their keys, in order;
  # the stamp's table is the engine's own.
  defp own_tables(file) do
    for {path, keys} <- Enum.sort(SettingsRegistry.tables(file)),
        "*" not in path,
        path != ["fermix_core", "settings"],
        is_list(keys),
        do: {Enum.join(path, "."), keys}
  end

  defp toml(value) when is_binary(value), do: Jason.encode!(value)
  defp toml(value) when is_boolean(value) or is_integer(value), do: to_string(value)
  defp toml(_value), do: nil

  defp check(stage, repo, store, root) do
    {:ok, %{home: h} = base} = Cutover.ensure(server: repo, epoch: 1)

    scope =
      Map.merge(base, %{
        device: "phone",
        owner: "main",
        actor: "phone",
        generation: "phone",
        binding_revision: 1,
        epoch: 1,
        client: :phone,
        pairing: "authorized"
      })

    {:ok, %{"claude" => %{run_id: "existing"}}} = MachineStore.marks(server: store)
    {:ok, %{status: "completed"}} = Ledger.get("existing", server: repo)
    turn = claim(h, root)
    if stage == "upgrade", do: write(scope, turn, repo)
    true = Protocol.available?()
    verify_switch()
    {:ok, 0} = machine(store, {:turn, :recover})
    {:ok, 0} = Sync.flush(base, server: repo)
    {:ok, true} = Repo.coding({:device, scope}, server: repo)

    {:ok, %{entries: [%{kind: "result", status: "completed", unread: 1, notice_id: id}]}} =
      Repo.coding({:inbox, scope, nil, 50}, server: repo)

    {:ok, {:duplicate, %{turn_id: "turn", thread_id: "thread"}}} =
      machine(store, {:turn, {:begin, turn}})

    {:ok, %{status: "completed", native_id: "native"}} =
      machine(store, {:catalog, {:open, scope, "task"}})

    verify_guards(store, root, turn)
    verify_message(stage, repo)
    switch_after_verification(stage)

    IO.puts(
      "verified-#{stage} #{FermixCore.BuildInfo.identity().source_commit} #{scope.executor_id} #{id}"
    )
  end

  defp verify_guards(store, root, turn) do
    {:ok, [%{"operation" => "turn", "open" => false, "baseline" => %{}}]} =
      machine(store, {:config_review, {:checks, root}})

    {:error, :vendor_config_changed} =
      machine(store, {:reserve, %{turn | holder: "guard", request_id: "guard", digest: "guard"}})

    {:error, {:workspace_locked, _}} =
      machine(
        store,
        {:reserve,
         %{
           turn
           | holder: "conflict",
             source: :one_shot,
             roots: [root <> "-fenced"],
             request_id: "other",
             digest: "different"
         }}
      )
  end

  # What the target wrote while it held the home comes back here.
  defp verify_message(stage, repo) do
    selector = %{
      agent_id: "main",
      channel: "rehearsal",
      chat_id: "rollback",
      thread_scope: "main"
    }

    {:ok, rows} = Repo.get_messages(selector, server: repo)
    written = if stage == "forward", do: ["Saved by the rollback target"], else: []
    ^written = Enum.map(rows, & &1.content)
  end

  defp verify_switch do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    true = Config.enabled?(config.fermix_core[:harness])
  end

  # A drained host is taken out of service before changing the writer; the
  # target restores the operator setting once it has started cleanly.
  defp switch_after_verification("forward"), do: :ok

  defp switch_after_verification("upgrade") do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    :ok = ConfigStore.save_snapshot(put_in(config, [:fermix_core, :harness, :enabled], false))
  end

  defp write(s, c, repo) do
    store = s.store
    source = Map.merge(s, %{vendor: c.agent, account_id: "account", generation: "profile"})
    {:ok, :active} = machine(store, {:catalog, {:activate, source}})
    folder = %{folder_id: "folder", project_id: "project", cwd: c.cwd}
    {:ok, [_]} = machine(store, {:catalog, {:folders, source, [folder]}})
    {:ok, :approved} = machine(store, {:catalog, {:grant, source, "folder", 1}})
    {:ok, :pending} = Repo.coding({:begin_continue, s, "fixture"}, server: repo)
    {:ok, :granted} = Repo.coding({:grant_device, s, "fixture"}, server: repo)
    {:ok, {:new, r}} = machine(store, {:turn, {:begin, c}})
    {:ok, :dispatching} = machine(store, {:dispatch, "thread", "lease", "worker", 12_345})

    {:ok, :running} =
      machine(store, {:turn, {:transition, r, {:bound, "native", "model", "openai", %{}}}})

    {:ok, :reaped} = machine(store, {:reaped, "thread", "lease", "worker", 12_345})
    File.write!(Path.join(c.cwd, ".mcp.json"), ~s({"mcpServers":{}}))
    after_config = VendorConfig.fingerprint(c.roots, c.cwd)
    finished = Map.put(r, :after_config, after_config)
    {:ok, _} = machine(store, {:turn, {:settle, finished, "completed", :release}})
    {:ok, 1} = Sync.flush(s, server: repo)
    File.mkdir!(c.cwd <> "-fenced")

    # An uncertain writer, fenced the way the product fences one: a preset that
    # ends while its group is still recorded. The group is this stage's own,
    # which it shares with the rehearsal's driver for every stage, so the
    # forward stage's boot fence check finds it present and its folder stays
    # locked across the rollback; a group that is gone would free it there.
    preset = %{
      holder: "unconfirmed",
      generation: "orphan",
      source: :one_shot,
      action: "preset",
      actor: c.actor,
      home: c.home,
      roots: [c.cwd <> "-fenced"],
      request_id: "uncertain",
      digest: "unconfirmed",
      expected_rev: 0,
      limit: 1
    }

    {:ok, {:new, _}} = machine(store, {:reserve, preset})

    {:ok, :dispatching} =
      machine(store, {:dispatch, "unconfirmed", "orphan", "worker", own_group()})

    {:ok, :fenced} = machine(store, {:finish_preset, "unconfirmed", "orphan"})
  end

  defp own_group do
    {pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])
    pgid |> String.trim() |> String.to_integer()
  end

  defp claim(home, root) do
    %{
      actor: "phone",
      home: home,
      owner: "main",
      source: :code,
      roots: [root],
      cwd: root,
      folder_revision: 2,
      vendor_config: %{root => %{}},
      profile: "profile",
      holder: "thread",
      generation: "lease",
      request_id: "send",
      action: "start",
      digest: Protocol.digest(%{text: "temporary"}),
      limit: 1,
      expected_rev: 0,
      task_id: "task",
      turn_id: "turn",
      agent: "codex",
      project_id: "project",
      folder_id: "folder",
      title: "Disposable"
    }
  end

  defp machine(store, op), do: MachineStore.operation(op, server: store)
end

[_, stage] = System.argv()
:ok = Fermix.CodingRollback.main(stage)
