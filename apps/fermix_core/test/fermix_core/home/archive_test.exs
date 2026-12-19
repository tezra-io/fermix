defmodule FermixCore.Home.ArchiveTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Accessories.P256
  alias FermixCore.Accessories.Record, as: AccessoryRecord
  alias FermixCore.Accessories.Store, as: AccessoryStore
  alias FermixCore.Home.Archive
  alias FermixCore.Home.Archive.Manifest
  alias FermixCore.Home.Archive.Seal
  alias FermixCore.Home.Epoch
  alias FermixCore.Home.Moved
  alias FermixCore.Home.Readable
  alias FermixCore.Memory.Repo.ComputerHistorySql
  alias FermixCore.StoreFloor
  alias FermixTestSupport.SafeRm

  @passphrase "invented-harbour-lantern"
  @not_running {:error, :not_running}
  @now 1_793_083_733_000
  @host "macos-aarch64"

  # Everything that makes a home the primary, with the mode each file carries.
  @included %{
    "config.toml" => 0o600,
    "memory.db" => 0o644,
    "memory.db-wal" => 0o644,
    "memory.db-shm" => 0o644,
    "auth.json" => 0o600,
    "secrets/openai_api_key" => 0o600,
    "mobile/devices.toml" => 0o600,
    "mobile/gateway_key" => 0o400,
    "memory/main/MEMORY.md" => 0o644,
    "bootstrap/main/IDENTITY.md" => 0o644,
    "skills/invented-skill/SKILL.md" => 0o644,
    "journals/2026-10-27.md" => 0o640,
    "plugins/installed/invented/1.0.0/bin/run" => 0o755
  }

  # An installed plugin names its version through a relative link.
  @link {"plugins/installed/invented/current", "1.0.0"}

  # Device-local: present in the home, never in its archive.
  @excluded [
    "logs/fermix.log",
    "traces/2026-10-27/run.jsonl",
    "daemon.sock",
    "mobile/bridge.sock",
    "auth.json.lock",
    "mobile/.identity-transaction",
    "browser/profiles/default/Cookies",
    "imessage/cursor.json",
    "harness/runs/run-1/stdout.log",
    "grants/grant-1793083733-1.json",
    # M97 §4: this computer's own settings, and an interrupted write of them.
    "machine.toml",
    "machine.toml.tmp",
    # M97 D13: a computer's own key, where its home keeps secrets as files.
    "secrets/device.desktop_key"
  ]

  setup do
    tmp = SafeRm.make_tmp_dir!("home_archive")
    on_exit(fn -> SafeRm.rm_rf!(tmp) end)

    home = Path.join(tmp, "home")
    seed_home!(home)
    out = Path.join(tmp, "out")
    File.mkdir_p!(out)

    %{
      tmp: tmp,
      home: home,
      archive: Path.join(out, "home.fxhome"),
      into: Path.join(tmp, "restored")
    }
  end

  describe "a round trip" do
    test "restores every included file with its bytes and mode at epoch + 1",
         %{home: home, archive: archive, into: into} do
      assert {:ok, created} = create(home, archive)
      assert created.path == archive
      assert created.epoch == 3
      # Plus the epoch and the plugin lockfile the seed writes.
      assert created.files == map_size(@included) + 2
      assert created.bytes == File.stat!(archive).size
      assert created.keyring_secrets == 2
      assert mode(archive) == 0o600

      assert restore(archive, into) ==
               {:ok,
                %{
                  files: created.files,
                  epoch: 4,
                  rewritten: ["fermix_core.meetings.recordings"],
                  kept_paths: ["fermix_core.meetings.helper"],
                  secret_store_switched: false,
                  instance_role_dropped: false,
                  # The coding approval is the computer's own (M98 D5).
                  device_settings_dropped: ["fermix_core.harness.approved"],
                  keyring_secrets: 2,
                  source_host: @host,
                  host: @host,
                  plugins_to_reinstall: []
                }}

      # Every file arrives as it was archived but the database: the restore
      # opens it only to give its history a new identity (M97 §8.5, HS-4), and
      # SQLite folds its sidecars into it as it closes.
      for {path, file_mode} <- Map.drop(@included, ["memory.db-wal", "memory.db-shm"]) do
        restored = Path.join(into, path)
        assert mode(restored) == file_mode, path

        if path not in ["config.toml", "memory.db"],
          do: assert(File.read!(restored) == File.read!(Path.join(home, path)), path)
      end

      refute token(Path.join(into, "memory.db")) == "invented-token"

      # The value that named the old home moved and the computer's coding
      # approval was left out (M98 D5); nothing else in the file changed.
      assert File.read!(Path.join(into, "config.toml")) ==
               config_toml(home)
               |> String.replace(
                 ~s("#{home}/workspace/meetings"),
                 ~s("#{into}/workspace/meetings")
               )
               |> String.replace("[fermix_core.harness]\napproved = true\n\n", "")

      # Computer history's notes are the home's and travel with it (M97 §8.6): a
      # restore deletes none of them. A home from before memory.db's migration 59
      # still holds raw events, which its first boot drops (`Memory.Repo`).
      assert history_rows(Path.join(into, "memory.db")) == 3
      assert unrelated_rows(Path.join(into, "memory.db")) == 1
      assert history_rows(Path.join(home, "memory.db")) == 3

      {link, target} = @link
      assert File.read_link(Path.join(into, link)) == {:ok, target}

      for path <- @excluded, do: refute(File.exists?(Path.join(into, path)), path)

      assert Epoch.read(into) == {:ok, 4}
      assert Epoch.read(home) == {:ok, 3}
      assert mode(into) == 0o700
      assert mode(Path.join(into, "mobile")) == 0o700
      refute File.exists?(Path.join(into, "moved.json"))
    end

    # M91 D7: the accessory pairing store travels with the home, and the modes
    # its strict reads require survive the trip, so a restored or moved home
    # keeps its accessories paired; an interrupted write stays behind.
    test "carries the accessory store with the modes its reads require",
         %{home: home, archive: archive, into: into} do
      {:ok, key} = AccessoryStore.ensure_host_key(home)
      {pk, _private} = P256.generate()

      record = %AccessoryRecord{
        accessory_id: P256.id(pk),
        accessory_pk: pk,
        kind: "stackchan",
        name: "StackChan",
        enrolled_at: ~U[2026-11-07 22:04:22Z]
      }

      :ok = AccessoryStore.put(home, record)
      File.write!(AccessoryStore.records_path(home) <> ".tmp.9", "partial")

      assert {:ok, _created} = create(home, archive)
      assert {:ok, _restored} = restore(archive, into)

      assert {:ok, ^key} = AccessoryStore.load_host_key(into)
      assert {:ok, [^record]} = AccessoryStore.list(into)
      assert mode(AccessoryStore.dir(into)) == 0o700
      refute File.exists?(AccessoryStore.records_path(into) <> ".tmp.9")
    end

    test "into the path the home was archived from rewrites nothing",
         %{tmp: tmp, home: home, archive: archive} do
      {:ok, _created} = create(home, archive)
      File.rename!(home, Path.join(tmp, "home-before"))

      assert {:ok, %{rewritten: [], epoch: 4}} = restore(archive, home)

      assert File.read!(Path.join(home, "config.toml")) ==
               String.replace(config_toml(home), "[fermix_core.harness]\napproved = true\n\n", "")
    end

    test "leaves only the archive beside the destination", %{home: home, archive: archive} do
      assert {:ok, _created} = create(home, archive)
      assert File.ls!(Path.dirname(archive)) == [Path.basename(archive)]
    end

    test "restores into an existing empty root and makes it 0700",
         %{home: home, archive: archive, into: into} do
      File.mkdir_p!(into)
      File.chmod!(into, 0o755)
      {:ok, _created} = create(home, archive)

      assert {:ok, %{epoch: 4}} = restore(archive, into)
      assert mode(into) == 0o700
    end

    test "on another OS names the installed plugins to reinstall and installs nothing",
         %{home: home, archive: archive, into: into} do
      {:ok, _created} = create(home, archive)

      assert {:ok, restored} = restore(archive, into, host: "linux-x86_64")
      assert restored.source_host == @host
      assert restored.plugins_to_reinstall == ["github", "invented"]
      assert File.read!(Path.join(into, "plugins/installed.json")) == plugin_lockfile()
    end

    test "on a host without a usable keyring moves a keyring home to the file store",
         %{home: home, archive: archive, into: into} do
      {:ok, _created} = create(home, archive)

      assert {:ok, %{secret_store_switched: true}} =
               restore(archive, into, host: "linux-x86_64", keyring_usable?: fn -> false end)

      assert File.read!(Path.join(into, "config.toml")) =~ ~s(secret_store = "file")
    end
  end

  describe "a restore that fails part-way" do
    test "removes every file, link and directory it wrote, and the root it made",
         %{tmp: tmp, into: into} do
      archive =
        craft!(
          tmp,
          [
            {%{path: "a/one", content: "1"}, "1"},
            {%{path: "b/c/two", content: "2"}, "2"}
          ],
          links: [%{path: "b/c/link", target: "two"}, %{path: "a/one/below-a-file", target: "x"}]
        )

      bad = Path.join(into, "a/one/below-a-file")
      assert restore(archive, into) == {:error, {:file, bad, :enotdir}}
      refute File.exists?(into)
    end

    # M97 §8.5, HS-4: the store gets a new history identity before the home is
    # used, so one that is no database refuses the restore, and nothing stays.
    test "a memory.db that is no database refuses it, and nothing it wrote stays",
         %{tmp: tmp, into: into} do
      archive =
        craft!(tmp, [
          {%{path: "memory.db", content: "not a database"}, "not a database"},
          {%{path: "journals/day.md", content: "an invented day\n"}, "an invented day\n"}
        ])

      assert {:error, {:history_identity, _reason}} = restore(archive, into)
      refute File.exists?(into)
    end

    # A memory.db holding a floor this engine does not know is one it changes
    # nothing in (`StoreFloor`): the restore refuses it before the identity
    # write, and nothing it wrote stays.
    test "a memory.db a newer engine raised a floor in refuses it, and nothing it wrote stays",
         %{tmp: tmp, into: into} do
      bytes = newer_store!(tmp)
      archive = craft!(tmp, [{%{path: "memory.db", content: bytes}, bytes}])

      assert restore(archive, into) ==
               {:error, {:history_identity, {:store_too_new, "memory.db", 9001}}}

      refute File.exists?(into)
    end

    test "leaves an existing root empty", %{tmp: tmp, into: into} do
      File.mkdir_p!(into)

      archive =
        craft!(tmp, [
          {%{path: "a/one", content: "1"}, "1"},
          {%{path: "b/two", content: "2"}, "2"},
          {%{path: "a/one/three", content: "3"}, "3"}
        ])

      assert restore(archive, into) == {:error, {:file, Path.join(into, "a/one/three"), :enotdir}}
      assert File.ls!(into) == []
    end
  end

  describe "what the archive holds" do
    test "manifest first, then every included file and no device-local one",
         %{home: home, archive: archive} do
      {:ok, _created} = create(home, archive)
      {:ok, tar} = Seal.open(File.read!(archive), @passphrase)
      {:ok, names} = :erl_tar.table({:binary, tar})
      names = Enum.map(names, &List.to_string/1)

      assert hd(names) == "manifest.json"

      expected =
        Enum.map(
          Map.keys(@included) ++ ["mobile/primary_epoch", "plugins/installed.json"],
          &("home/" <> &1)
        )

      assert Enum.sort(tl(names)) == Enum.sort(expected)

      {:ok, [{_name, json}]} =
        :erl_tar.extract({:binary, tar}, [:memory, {:files, [~c"manifest.json"]}])

      {:ok, manifest} = Manifest.decode(json)
      assert manifest.primary_epoch == 3
      {link, target} = @link
      assert manifest.links == [%{path: link, target: target}]

      config = Enum.find(manifest.files, &(&1.path == "config.toml"))
      content = File.read!(Path.join(home, "config.toml"))
      assert config.bytes == byte_size(content)
      assert config.sha256 == Base.encode16(:crypto.hash(:sha256, content), case: :lower)
      assert config.mode == 0o600
    end

    # EC2 test 2026-11-08: a dev plugin folder is links to checkouts on this
    # machine, outside the home. It stays here (`DeviceLocal`), so the walk
    # neither carries nor refuses it.
    test "no dev plugin folder, its links out of the home included", %{home: home} do
      File.mkdir_p!(Path.join(home, "dev-plugins"))
      File.ln_s!("/etc", Path.join(home, "dev-plugins/tesla"))

      assert {:ok, found, links} = Archive.collect(home, :infinity)
      paths = Enum.map(found, &elem(&1, 0)) ++ Enum.map(links, & &1.path)
      refute Enum.any?(paths, &String.starts_with?(&1, "dev-plugins"))
    end
  end

  describe "create refuses" do
    test "while the daemon that owns the home answers", %{home: home, archive: archive} do
      assert Archive.create(home, @passphrase, to: archive, hello: fn -> {:ok, %{}} end) ==
               {:error, :daemon_running}

      refute File.exists?(archive)
    end

    test "when the probe cannot tell, naming what it saw", %{home: home, archive: archive} do
      assert Archive.create(home, @passphrase, to: archive, hello: fn -> {:error, :eacces} end) ==
               {:error, {:daemon_probe_failed, :eacces}}

      refute File.exists?(archive)
    end

    # The probe reads the home's real socket. The listener answers `hello` as
    # soon as the frame arrives: the engine's own daemon answers through the
    # management router and this VM's global settings. The reply bound is the
    # test's own: an answer returns at once, and the client's 3 s raced a busy
    # runner (read as "could not tell").
    test "through the daemon socket the CLI's own probe reads" do
      root = short_root!()
      seed_home!(root)
      out = SafeRm.make_tmp_dir!("home_archive_out")
      on_exit(fn -> SafeRm.rm_rf!(out) end)
      archive = Path.join(out, "home.fxhome")
      listen = listening!(Path.join(root, "daemon.sock"))
      test = self()
      start_supervised!({Task, fn -> answer_hello(listen, test) end})

      assert Archive.create(root, @passphrase, to: archive, hello_timeout: 10_000) ==
               {:error, :daemon_running}

      assert_receive {:asked, "hello"}
      refute File.exists?(archive)
    end

    test "a home that moved, before reading anything in it", %{home: home, archive: archive} do
      marker = %{epoch: 3, moved_at: ~U[2026-10-27 09:30:00Z], to: "invented-vm"}
      :ok = Moved.write(home, marker)

      assert create(home, archive) == {:error, {:home_moved, marker}}
      refute File.exists?(archive)
      refute File.exists?(archive <> ".tar.partial")
    end

    test "a home whose moved marker cannot be read", %{home: home, archive: archive} do
      marker = Moved.path(home)
      File.write!(marker, "not a marker")

      assert {:error, {:moved_marker_unreadable, {:invalid_marker, ^marker, _detail}}} =
               create(home, archive)

      refute File.exists?(archive)
    end

    test "a home with no primary epoch", %{home: home, archive: archive} do
      SafeRm.rm!(Epoch.path(home))

      assert create(home, archive) == {:error, :epoch_absent}
      refute File.exists?(archive)
    end

    test "a passphrase under twelve bytes", %{home: home, archive: archive} do
      assert Archive.create(home, "eleven-byte", to: archive, hello: fn -> @not_running end) ==
               {:error, :passphrase_too_short}
    end

    test "a destination that exists or lies inside the home", %{home: home, archive: archive} do
      File.write!(archive, "an earlier archive")
      assert create(home, archive) == {:error, {:destination_exists, archive}}
      assert File.read!(archive) == "an earlier archive"

      inside = Path.join(home, "home.fxhome")
      assert create(home, inside) == {:error, {:destination_inside_home, inside}}
    end

    test "a link that could lead out of the home", %{home: home, archive: archive} do
      File.ln_s!("/etc", Path.join(home, "workspace-escape"))

      assert create(home, archive) == {:error, {:unsupported_link, "workspace-escape", "/etc"}}
      refute File.exists?(archive)
    end

    test "a partial file an interrupted export left, and leaves it for the owner",
         %{home: home, archive: archive} do
      stale = archive <> ".tar.partial"
      File.write!(stale, "left by an export that stopped part-way")

      assert create(home, archive) == {:error, {:stale_partial, stale}}
      assert File.read!(stale) == "left by an export that stopped part-way"
      refute File.exists?(archive)
    end

    test "a home that is not a directory", %{tmp: tmp, archive: archive} do
      missing = Path.join(tmp, "missing")
      assert create(missing, archive) == {:error, {:home_not_found, missing}}
    end
  end

  describe "restore refuses" do
    setup %{home: home, archive: archive} do
      {:ok, _created} = create(home, archive)
      :ok
    end

    test "a wrong passphrase and writes nothing", %{archive: archive, into: into} do
      assert Archive.restore(archive, "another-invented-phrase", into) ==
               {:error, :archive_rejected}

      refute File.exists?(into)
    end

    test "one flipped ciphertext byte", %{archive: archive, into: into} do
      sealed = File.read!(archive)
      offset = div(byte_size(sealed), 2)
      <<head::binary-size(offset), byte, tail::binary>> = sealed
      File.write!(archive, <<head::binary, Bitwise.bxor(byte, 0x80), tail::binary>>)

      assert restore(archive, into) == {:error, :archive_rejected}
      refute File.exists?(into)
    end

    test "a root that is not empty and leaves it as it was", %{archive: archive, into: into} do
      File.mkdir_p!(into)
      File.write!(Path.join(into, "keep.txt"), "mine")

      assert restore(archive, into) == {:error, :root_not_empty}
      assert File.ls!(into) == ["keep.txt"]
    end

    test "a passphrase under twelve bytes", %{archive: archive, into: into} do
      assert restore(archive, into, passphrase: "eleven-byte") == {:error, :passphrase_too_short}
    end

    test "an archive that does not exist", %{tmp: tmp, into: into} do
      missing = Path.join(tmp, "missing.fxhome")
      assert restore(missing, into) == {:error, {:file, missing, :enoent}}
    end
  end

  describe "restore of a crafted archive" do
    test "refuses an entry whose bytes do not match the manifest", %{tmp: tmp, into: into} do
      archive =
        craft!(tmp, [
          {%{path: "config.toml", content: "what the manifest hashed"}, "what the tar holds"}
        ])

      assert restore(archive, into) ==
               {:error, {:corrupt_entry, "config.toml"}}

      refute File.exists?(into)
    end

    test "refuses a path that escapes the root", %{tmp: tmp, into: into} do
      archive = craft!(tmp, [{%{path: "../escape", content: "x"}, "x"}])

      assert restore(archive, into) == {:error, {:unsafe_path, "../escape"}}
      refute File.exists?(into)
      refute File.exists?(Path.join(tmp, "escape"))
    end

    test "refuses a manifest beyond its byte bound", %{tmp: tmp, into: into} do
      archive =
        craft!(tmp, [
          {%{path: "memory.db", content: "x", bytes: Manifest.max_total_bytes() + 1}, "x"}
        ])

      max = Manifest.max_total_bytes()

      assert restore(archive, into) ==
               {:error, {:too_many_bytes, max + 1, max}}
    end

    test "refuses a tar entry the manifest does not list", %{tmp: tmp, into: into} do
      archive = craft!(tmp, [{%{path: "config.toml", content: "x"}, "x"}], extra: "home/stowaway")

      assert restore(archive, into) ==
               {:error, {:unlisted_entry, "home/stowaway"}}
    end

    # M97 D16: a restore reads a home by its format, never by the engine
    # that wrote it.
    test "refuses a home in a newer format, and writes nothing", %{tmp: tmp, into: into} do
      ours = Readable.home_format()
      config = [{%{path: "config.toml", content: "x"}, "x"}]
      archive = craft!(tmp, config, engine_version: "0.0.1", home_format: ours + 1)

      assert restore(archive, into) == {:error, {:newer_home_format, ours + 1, ours}}
      refute File.exists?(into)
    end

    test "restores a home of this format that a newer engine wrote", %{tmp: tmp, into: into} do
      config = [{%{path: "config.toml", content: "x"}, "x"}]
      archive = craft!(tmp, config, engine_version: "99.0.0", home_format: Readable.home_format())

      assert {:ok, %{epoch: 4}} = restore(archive, into)
      assert File.read!(Path.join(into, "config.toml")) == "x"
    end

    # An engine before home formats wrote none; every such engine is older
    # than this one, and its home is format 1, the oldest there is.
    test "restores a home whose manifest names no format", %{tmp: tmp, into: into} do
      config = [{%{path: "config.toml", content: "x"}, "x"}]
      archive = craft!(tmp, config, engine_version: "0.17.0", home_format: :absent)

      assert {:ok, %{epoch: 4}} = restore(archive, into)
    end

    test "refuses a manifest at the highest epoch, which has no next one", %{tmp: tmp, into: into} do
      archive =
        craft!(tmp, [{%{path: "config.toml", content: "x"}, "x"}], epoch: Epoch.max_epoch())

      assert restore(archive, into) == {:error, :epoch_overflow}
      refute File.exists?(into)
    end
  end

  defp create(home, archive),
    do: Archive.create(home, @passphrase, to: archive, hello: fn -> @not_running end, host: @host)

  # This host's facts, pinned: a macOS host whose keyring answers.
  defp restore(archive, into, opts \\ []) do
    {passphrase, opts} = Keyword.pop(opts, :passphrase, @passphrase)
    defaults = [host: @host, keyring_usable?: fn -> true end]
    Archive.restore(archive, passphrase, into, Keyword.merge(defaults, opts))
  end

  defp seed_home!(home) do
    for {path, file_mode} <- @included do
      write!(home, path, "contents of #{path}\n", file_mode)
    end

    write!(home, "config.toml", config_toml(home), @included["config.toml"])
    seed_database!(Path.join(home, "memory.db"))

    # Written after the database, which SQLite would otherwise tidy away.
    for path <- ["memory.db-wal", "memory.db-shm"],
        do: write!(home, path, "contents of #{path}\n", @included[path])

    write!(home, "plugins/installed.json", plugin_lockfile(), 0o644)
    for path <- @excluded, do: write!(home, path, "device-local #{path}\n", 0o600)
    {link, target} = @link
    File.ln_s!(target, Path.join(home, link))
    :ok = Epoch.write(home, 3)
  end

  # Two keyring references, one value under the home and one unrelated path.
  defp config_toml(home) do
    """
    # An invented operator's settings.
    [fermix_core]
    secret_store = "keyring"

    [fermix_core.providers.openai]
    api_key = "@keyring"

    [fermix_channels.telegram]
    bot_token = "@keyring"

    [fermix_core.harness]
    approved = true

    [fermix_core.meetings]
    recordings = "#{home}/workspace/meetings"
    helper = "/opt/invented/tool"
    """
  end

  defp plugin_lockfile,
    do: ~s({"invented": {"version": "1.0.0"}, "github": {"version": "2.0.0"}}\n)

  # A real database in rollback-journal mode, so SQLite never reads the seeded
  # `-wal` and `-shm` text beside it: a home from before migration 59, with two
  # raw computer-history events, one note and one unrelated row.
  defp seed_database!(db) do
    SafeRm.rm!(db)
    {:ok, conn} = Sqlite3.open(db)

    for sql <- [
          ComputerHistorySql.events_schema_sql(),
          ComputerHistorySql.memories_schema_sql(),
          ComputerHistorySql.state_schema_sql(),
          ComputerHistorySql.access_schema_sql(),
          ComputerHistorySql.purges_schema_sql(@now - 86_400_000),
          "CREATE TABLE computer_history_home (id INTEGER PRIMARY KEY, token TEXT NOT NULL); " <>
            "INSERT INTO computer_history_home VALUES (1, 'invented-token');",
          "CREATE TABLE unrelated (id INTEGER); INSERT INTO unrelated VALUES (1);",
          "INSERT INTO computer_history_events (boot_id, source_seq, ts, type) " <>
            "VALUES ('invented', 1, #{@now - 7_200_000}, 'app_switch'), " <>
            "('invented', 2, #{@now - 3_600_000}, 'app_switch');",
          "INSERT INTO computer_history_memories " <>
            "(created_at, provenance_from_ts, provenance_to_ts, summary, model) " <>
            "VALUES (#{@now - 3_600_000}, #{@now - 7_200_000}, #{@now - 3_600_000}, " <>
            "'invented summary', 'invented-model');"
        ] do
      :ok = Sqlite3.execute(conn, sql)
    end

    :ok = Sqlite3.close(conn)
    File.chmod!(db, @included["memory.db"])
  end

  # A store in rollback-journal mode, so its bytes are the whole store, that
  # a newer engine raised a floor in, with the identity a restore renews.
  defp newer_store!(tmp) do
    db = Path.join(tmp, "newer-memory.db")
    {:ok, conn} = Sqlite3.open(db)

    :ok =
      Sqlite3.execute(
        conn,
        StoreFloor.schema() <>
          "INSERT INTO store_floor (floor) VALUES (9001); " <>
          "CREATE TABLE computer_history_home (id INTEGER PRIMARY KEY, token TEXT NOT NULL); " <>
          "INSERT INTO computer_history_home VALUES (1, 'invented-token');"
      )

    :ok = Sqlite3.close(conn)
    File.read!(db)
  end

  defp history_rows(db) do
    count(
      db,
      "SELECT (SELECT COUNT(*) FROM computer_history_events) + " <>
        "(SELECT COUNT(*) FROM computer_history_memories)"
    )
  end

  defp unrelated_rows(db), do: count(db, "SELECT COUNT(*) FROM unrelated")

  defp count(db, sql) do
    {:ok, conn} = Sqlite3.open(db, mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    {:ok, [[count]]} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    :ok = Sqlite3.close(conn)
    count
  end

  defp write!(home, path, contents, file_mode) do
    file = Path.join(home, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, contents)
    File.chmod!(file, file_mode)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # Builds a sealed archive by hand: `{entry, tar_content}` pairs, where the
  # manifest hashes `entry.content` and the tar carries `tar_content`.
  defp craft!(tmp, pairs, opts \\ []) do
    files =
      Enum.map(pairs, fn {entry, _tar_content} ->
        %{
          path: entry.path,
          bytes: Map.get(entry, :bytes, byte_size(entry.content)),
          sha256: Base.encode16(:crypto.hash(:sha256, entry.content), case: :lower),
          mode: 0o600
        }
      end)

    header = %{
      primary_epoch: Keyword.get(opts, :epoch, 3),
      home_root: "/home/invented/.fermix",
      host: @host
    }

    manifest =
      header
      |> Manifest.new(files, Keyword.get(opts, :links, []))
      |> Map.update!(:engine_version, &Keyword.get(opts, :engine_version, &1))
      |> Manifest.encode()
      |> home_format(Keyword.get(opts, :home_format, :as_written))

    tar_path = Path.join(tmp, "crafted.tar")
    {:ok, tar} = :erl_tar.open(String.to_charlist(tar_path), [:write])
    :ok = :erl_tar.add(tar, manifest, ~c"manifest.json", [])

    for {entry, tar_content} <- pairs do
      :ok = :erl_tar.add(tar, tar_content, String.to_charlist("home/" <> entry.path), [])
    end

    if extra = opts[:extra], do: :ok = :erl_tar.add(tar, "x", String.to_charlist(extra), [])
    :ok = :erl_tar.close(tar)

    {:ok, sealed} = Seal.seal(File.read!(tar_path), @passphrase)
    archive = Path.join(tmp, "crafted.fxhome")
    File.write!(archive, sealed)
    archive
  end

  # The manifest's `home_format` as a test states it: as this engine wrote
  # it, another number, or absent (an engine before home formats).
  defp home_format(json, :as_written), do: json

  defp home_format(json, :absent),
    do: json |> Jason.decode!() |> Map.delete("home_format") |> Jason.encode!()

  defp home_format(json, format),
    do: json |> Jason.decode!() |> Map.put("home_format", format) |> Jason.encode!()

  # A unix socket address is capped at 104 bytes on macOS, so a home that hosts
  # a live daemon socket sits directly under the temp dir.
  defp short_root! do
    root = Path.join(System.tmp_dir!(), "fxa-#{System.unique_integer([:positive, :monotonic])}")
    SafeRm.mark!(root)
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    root
  end

  # Listening before the probe dials: `listen/2` returns once the socket is
  # bound and accepting connections into its backlog. The seeded home holds a
  # stale `daemon.sock` (an entry the archive leaves out), which goes first,
  # as the daemon's own start clears it.
  defp listening!(path) do
    SafeRm.rm!(path)

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, packet: 4, ifaddr: {:local, path}])

    on_exit(fn -> :gen_tcp.close(listen) end)
    listen
  end

  # One connection, one v1 answer: the request's own id and an empty result,
  # sent the moment the frame is read. Each wait ends on the socket's event.
  defp answer_hello(listen, test) do
    {:ok, conn} = :gen_tcp.accept(listen)
    {:ok, frame} = :gen_tcp.recv(conn, 0)
    %{"request_id" => id, "method" => method} = Jason.decode!(frame)
    send(test, {:asked, method})
    :ok = :gen_tcp.send(conn, Jason.encode!(%{"request_id" => id, "result" => %{}}))
    :gen_tcp.close(conn)
  end

  defp token(db) do
    {:ok, conn} = Sqlite3.open(db, mode: :readonly)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, "SELECT token FROM computer_history_home")
      {:ok, [[token]]} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      token
    after
      Sqlite3.close(conn)
    end
  end
end
