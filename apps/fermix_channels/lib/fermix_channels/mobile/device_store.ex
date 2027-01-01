defmodule FermixChannels.Mobile.DeviceStore do
  @moduledoc """
  Serialized custody for paired mobile devices.

  Runtime callers use the supervised GenServer facade. Explicit `root:` calls
  are the hermetic test/one-shot seam and never consult the host's real
  `FERMIX_HOME`.

  The supervised store keeps the parsed file in memory and answers from it
  while the file's inode, size, mtime and mode are unchanged, so the per-frame
  authorization check costs two `lstat`s rather than a TOML parse. Its own
  writes drop the copy; a file replaced or edited outside the daemon is seen on
  the next call. Reads never create the mobile directory.
  """

  use GenServer

  require Logger

  alias FermixChannels.Mobile.AppAttest
  alias FermixChannels.Mobile.PushRelay
  alias FermixCore.Setup.ConfigStore

  defmodule Device do
    @moduledoc """
    A paired device authenticated by its Noise static public key.

    `kind` is `:phone` (a row that names none, as every row written before
    M75 does) or `:desktop`, a desktop engine paired by the move (M75 §3). A
    phone has its push salt (`apns_key_salt`); a desktop has no push or
    attestation field at all.

    `platform` is a phone's `android` or `ios`, as its key attestation proved
    it, or a computer's `macos` or `linux` (M97 §3.2), as the computer itself
    said it when its row was written or at its `hello`; `nil` on a row that
    has not said it yet. `backups` is a computer's alone: whether it keeps
    copies of the home's snapshots (M97 D7), absent meaning it does, as every
    computer did before the flag existed.

    `signer_role`, `version_code`, `boot_state` and `device_locked` are what
    an Android phone's key attestation proved when it was approved; a phone
    paired before attestation was verified has them `nil`.

    An iPhone's App Attest proves other things (M19 section 6.5), and its row
    holds them instead: `signer_role` as an Android phone's does, `app_id` the
    app it is (Apple's Team ID, a dot, the bundle ID), `app_attest_pk` its
    App Attest key (a P-256 SubjectPublicKeyInfo, on no other row),
    `app_attest_env` the environment the key was made in, and
    `app_attest_counter` the counter of the last assertion it was served
    with, which only grows. The four are set together, on an `ios` row
    alone, with none of an Android phone's `version_code`, `boot_state` or
    `device_locked`. `app_validation_category` and `app_bundle_version` are
    what an iPhone on iOS 27 or later says of its build, `nil` before.
    `relay_list_rev` is the relay list revision the device last acknowledged
    in its `hello` (M62 §3.1), `nil` until it names one.

    A phone has one push registration (M99 §14), its push address in
    `push_token`: an APNs token while `push_service`, `push_p256dh` and
    `push_auth` are `nil`, or, when all three are set, a subscription through
    Fermix's push relay, whose address is the phone's at Google (its
    Firebase Installation ID, as `PushRelay.valid_address?/1` takes one):
    the service it is at (one of `PushRelay.services/0`), the phone's 65-byte
    uncompressed P-256 public key and its 16-byte auth secret. The three are
    never set apart, and a registration is written whole.
    """

    @enforce_keys [:device_id, :name, :model, :noise_pk, :created_at]
    defstruct @enforce_keys ++
                [
                  kind: :phone,
                  apns_key_salt: nil,
                  push_token: nil,
                  push_service: nil,
                  push_p256dh: nil,
                  push_auth: nil,
                  last_seen: nil,
                  platform: nil,
                  signer_role: nil,
                  version_code: nil,
                  boot_state: nil,
                  device_locked: nil,
                  app_id: nil,
                  app_attest_pk: nil,
                  app_attest_env: nil,
                  app_attest_counter: nil,
                  app_validation_category: nil,
                  app_bundle_version: nil,
                  relay_list_rev: nil,
                  code_notices: nil,
                  backups: nil
                ]

    @type t :: %__MODULE__{
            device_id: String.t(),
            name: String.t(),
            model: String.t(),
            noise_pk: <<_::256>>,
            kind: :phone | :desktop,
            push_token: String.t() | nil,
            push_service: String.t() | nil,
            push_p256dh: <<_::520>> | nil,
            push_auth: <<_::128>> | nil,
            created_at: DateTime.t(),
            last_seen: DateTime.t() | nil,
            apns_key_salt: <<_::256>> | nil,
            platform: String.t() | nil,
            signer_role: :development | :release | nil,
            version_code: non_neg_integer() | nil,
            boot_state: :verified | nil,
            device_locked: true | nil,
            app_id: String.t() | nil,
            app_attest_pk: <<_::728>> | nil,
            app_attest_env: :development | :production | nil,
            app_attest_counter: non_neg_integer() | nil,
            app_validation_category: non_neg_integer() | nil,
            app_bundle_version: String.t() | nil,
            relay_list_rev: String.t() | nil,
            code_notices: 1 | nil,
            backups: boolean() | nil
          }
  end

  @type server :: GenServer.server()
  @type result(value) :: {:ok, value} | {:error, term()}

  @file_mode 0o600
  @dir_mode 0o700
  @required_fields [:device_id, :name, :model, :noise_pk, :created_at]
  @optional_fields [
    :kind,
    :apns_key_salt,
    :push_token,
    :push_service,
    :push_p256dh,
    :push_auth,
    :last_seen,
    :platform,
    :signer_role,
    :version_code,
    :boot_state,
    :device_locked,
    :app_id,
    :app_attest_pk,
    :app_attest_env,
    :app_attest_counter,
    :app_validation_category,
    :app_bundle_version,
    :relay_list_rev,
    :code_notices,
    :backups
  ]
  # A row's `platform`, by its kind: what a phone's attestation proved, or the
  # system a computer runs.
  @phone_platforms ~w(android ios)
  @desktop_platforms ~w(macos linux)
  # The one-time backfill of a computer row written before it had a platform
  # (`backfill_platforms/1`): the system its `model` names, as the move wrote
  # it (`FermixChannels.Home.MoveWorker`).
  @model_platforms %{"macOS desktop" => "macos", "Linux desktop" => "linux"}
  @signer_roles %{"development" => :development, "release" => :release}
  @app_attest_envs %{"development" => :development, "production" => :production}
  # What an iPhone's App Attest key is on its row: set together, or not at all.
  @app_attest_fields [:app_id, :app_attest_pk, :app_attest_env, :app_attest_counter]
  # What an iPhone on iOS 27 or later says of its build, beside its key.
  @app_build_fields [:app_validation_category, :app_bundle_version]
  # What only an Android phone's key attestation proves.
  @keymint_fields [:version_code, :boot_state, :device_locked]
  @max_counter 0xFFFFFFFF
  @kinds %{"phone" => :phone, "desktop" => :desktop}
  # What only a phone has: its push salt and registration, and what its
  # attestation proved. A desktop row carries none of them.
  @phone_only_fields [
    :code_notices,
    :apns_key_salt,
    :push_token,
    :push_service,
    :push_p256dh,
    :push_auth,
    :signer_role,
    :version_code,
    :boot_state,
    :device_locked,
    :app_id,
    :app_attest_pk,
    :app_attest_env,
    :app_attest_counter,
    :app_validation_category,
    :app_bundle_version
  ]
  # What only a computer has: whether it keeps the home's backup copies.
  @desktop_only_fields [:backups]
  # A subscription beside its address in `push_token` (M99 §14): all three
  # set, or none.
  @subscription_fields [:push_service, :push_p256dh, :push_auth]
  @registration_fields [:push_token | @subscription_fields]
  # An iPhone's hello moves its counter, and its build when the phone says it.
  @update_fields [
    :name,
    :model,
    :last_seen,
    :relay_list_rev,
    :code_notices,
    :app_attest_counter,
    :app_validation_category,
    :app_bundle_version,
    :platform | @registration_fields
  ]
  @relay_list_rev_regex ~r/\A[0-9a-f]{16}\z/
  # last_seen is informational, and every hello records it: a newer value
  # inside this window is not worth a durable, fsync'd rewrite of the store.
  @last_seen_granularity_s 300
  @uuid_regex ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

  @doc "Start the serialized store for one Fermix home."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Absolute path of the durable trust store for one Fermix home."
  @spec store_path(String.t()) :: String.t()
  def store_path(root) when is_binary(root) and root != "",
    do: Path.join(mobile_dir(root), "devices.toml")

  @doc "List all paired devices in stable device-id order."
  @spec list() :: result([Device.t()])
  def list, do: list(__MODULE__)

  @spec list(server() | keyword()) :: result([Device.t()])
  def list(opts) when is_list(opts), do: with_root(opts, &read_devices/1)
  def list(server), do: GenServer.call(server, :list)

  @doc "Fetch one device by UUID."
  @spec fetch(String.t()) :: result(Device.t())
  def fetch(device_id) when is_binary(device_id), do: fetch(__MODULE__, device_id)

  @spec fetch(String.t(), keyword()) :: result(Device.t())
  def fetch(device_id, opts) when is_binary(device_id) and is_list(opts) do
    with_root(opts, &fetch_from_root(&1, device_id))
  end

  @spec fetch(server(), String.t()) :: result(Device.t())
  def fetch(server, device_id) when is_binary(device_id),
    do: GenServer.call(server, {:fetch, device_id})

  @doc "Add a new identity, rejecting duplicate UUIDs and Noise keys."
  @spec add(map()) :: result(Device.t())
  def add(attrs) when is_map(attrs), do: add(__MODULE__, attrs)

  @spec add(map(), keyword()) :: result(Device.t())
  def add(attrs, opts) when is_map(attrs) and is_list(opts) do
    with {:ok, device} <- validate_new(attrs),
         {:ok, result} <- with_root(opts, &add_to_root(&1, device)) do
      {:ok, result}
    end
  end

  @spec add(server(), map()) :: result(Device.t())
  def add(server, attrs) when is_map(attrs), do: GenServer.call(server, {:add, attrs})

  @doc """
  Add a device the owner just approved. An earlier approval of the same phone
  (same Noise key) that never completed a `hello` is replaced: that phone never
  received its device id, so the row is an orphan nothing else can reach. A
  phone that has connected is still refused as a duplicate identity.
  """
  @spec add_approved(map(), keyword()) :: result(Device.t())
  def add_approved(attrs, opts) when is_map(attrs) and is_list(opts) do
    with {:ok, device} <- validate_new(attrs) do
      with_root(opts, &approve_at_root(&1, device))
    end
  end

  @spec add_approved(server(), map()) :: result(Device.t())
  def add_approved(server, attrs) when is_map(attrs),
    do: GenServer.call(server, {:add_approved, attrs})

  @doc """
  Update mutable device metadata. Identity and creation time are immutable.
  An iPhone's `app_attest_counter` only grows: an update that names one not
  greater than the row's is refused whole, read and written in one step, so
  two sockets of one phone cannot both be served with one assertion's counter.
  """
  @spec update(String.t(), map()) :: result(Device.t())
  def update(device_id, attrs) when is_binary(device_id) and is_map(attrs) do
    update(__MODULE__, device_id, attrs)
  end

  @spec update(String.t(), map(), keyword()) :: result(Device.t())
  def update(device_id, attrs, opts)
      when is_binary(device_id) and is_map(attrs) and is_list(opts) do
    with_root(opts, &update_at_root(&1, device_id, attrs))
  end

  @spec update(server(), String.t(), map()) :: result(Device.t())
  def update(server, device_id, attrs) when is_binary(device_id) and is_map(attrs) do
    GenServer.call(server, {:update, device_id, attrs})
  end

  @doc "Delete one paired device."
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(device_id) when is_binary(device_id), do: delete(__MODULE__, device_id)

  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(device_id, opts) when is_binary(device_id) and is_list(opts) do
    with_root(opts, &delete_at_root(&1, device_id))
  end

  @spec delete(server(), String.t()) :: :ok | {:error, term()}
  def delete(server, device_id) when is_binary(device_id),
    do: GenServer.call(server, {:delete, device_id})

  @doc """
  Delete every desktop row (each computer's) of the list at `root:`, in one
  write, keeping every phone's: a staged home taken back from a server
  (M102 D6). A list with no desktop row, or no list, is left as it is.
  """
  @spec delete_desktops(keyword()) :: :ok | {:error, term()}
  def delete_desktops(opts) when is_list(opts), do: with_root(opts, &delete_desktops_at_root/1)

  @doc "Resolve the device authenticated by a raw 32-byte Noise public key."
  @spec find_by_noise_pk(binary()) :: result(Device.t())
  def find_by_noise_pk(noise_pk) when is_binary(noise_pk),
    do: find_by_noise_pk(__MODULE__, noise_pk)

  @spec find_by_noise_pk(binary(), keyword()) :: result(Device.t())
  def find_by_noise_pk(noise_pk, opts) when is_binary(noise_pk) and is_list(opts) do
    with_root(opts, &find_noise_at_root(&1, noise_pk))
  end

  @spec find_by_noise_pk(server(), binary()) :: result(Device.t())
  def find_by_noise_pk(server, noise_pk) when is_binary(noise_pk) do
    GenServer.call(server, {:find_by_noise_pk, noise_pk})
  end

  @doc """
  Gives each computer row written before rows had a platform (M97 §3.2) the
  system its `model` names (`macOS desktop` or `Linux desktop`, as the move
  writes it, `FermixChannels.Home.MoveWorker`). Once, as the store starts on
  the primary, so every later reader takes a row's `platform` as it is and
  none reads `model` for it. A row whose model names neither keeps no
  platform, said in the log; the computer's next `hello` names it
  (`Mobile.Session`). Rows only: nothing else is written.
  """
  @spec backfill_platforms(keyword()) :: :ok | {:error, term()}
  def backfill_platforms(opts) when is_list(opts), do: with_root(opts, &backfill_at_root/1)

  defp backfill_at_root(root) do
    with {:ok, devices} <- read_devices(root) do
      case Enum.map(devices, &backfilled/1) do
        ^devices -> :ok
        filled -> write_devices(root, filled)
      end
    end
  end

  defp backfilled(%Device{kind: :desktop, platform: nil, model: model} = device) do
    case Map.fetch(@model_platforms, model) do
      {:ok, platform} ->
        %{device | platform: platform}

      :error ->
        Logger.warning(
          "computer #{device.device_id} has no platform yet, and its model names none; " <>
            "its next hello names it"
        )

        device
    end
  end

  defp backfilled(device), do: device

  @impl true
  def init(opts) do
    with {:ok, root} <- resolve_root(opts),
         {:ok, _devices} <- read_devices(root),
         :ok <- backfill_at_root(root) do
      {:ok, %{root: root, cache: nil}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:list, _from, state) do
    {reply, state} = cached_devices(state)
    {:reply, reply, state}
  end

  def handle_call({:fetch, id}, _from, state),
    do: reply_found(state, validate_device_id(id), &find_device(&1, id))

  def handle_call({:find_by_noise_pk, key}, _from, state),
    do: reply_found(state, validate_binary32(:noise_pk, key), &find_noise(&1, key))

  def handle_call({:add, attrs}, _from, state),
    do: write_reply(state, add_validated(state.root, attrs, &add_to_root/2))

  def handle_call({:add_approved, attrs}, _from, state),
    do: write_reply(state, add_validated(state.root, attrs, &approve_at_root/2))

  def handle_call({:update, id, attrs}, _from, state),
    do: write_reply(state, update_at_root(state.root, id, attrs))

  def handle_call({:delete, id}, _from, state),
    do: write_reply(state, delete_at_root(state.root, id))

  # Any write, even a refused one, may have replaced the file, so the next
  # read parses it again rather than trusting a copy taken before the call.
  defp write_reply(state, reply), do: {:reply, reply, %{state | cache: nil}}

  defp reply_found(state, {:error, _reason} = invalid, _find), do: {:reply, invalid, state}

  defp reply_found(state, :ok, find) do
    case cached_devices(state) do
      {{:ok, devices}, state} -> {:reply, find.(devices), state}
      {error, state} -> {:reply, error, state}
    end
  end

  defp cached_devices(state) do
    path = store_path(state.root)

    with :ok <- inspect_mobile_dir(state.root),
         {:ok, stat} <- store_stat(path) do
      cached_or_read(state, path, stat)
    else
      :absent -> {{:ok, []}, %{state | cache: nil}}
      {:error, _reason} = error -> {error, %{state | cache: nil}}
    end
  end

  defp cached_or_read(state, path, stat) do
    key = stat_key(stat)

    case state.cache do
      %{key: ^key, devices: devices} -> {{:ok, devices}, state}
      _stale -> read_and_cache(state, path, stat.mode, key)
    end
  end

  defp read_and_cache(state, path, mode, key) do
    case decode_store(path, mode) do
      {:ok, devices} -> {{:ok, devices}, %{state | cache: %{key: key, devices: devices}}}
      {:error, _reason} = error -> {error, %{state | cache: nil}}
    end
  end

  defp store_stat(path) do
    case File.lstat(path, time: :posix) do
      {:error, :enoent} -> :absent
      {:ok, %{type: :regular} = stat} -> {:ok, stat}
      {:ok, %{type: type}} -> {:error, {:unsafe_file_type, path, type, :regular}}
      {:error, reason} -> {:error, {:devices_unreadable, path, reason}}
    end
  end

  # The mode is part of the key so a permission change is validated again.
  # mtime has one-second resolution: an in-place edit that keeps the size and
  # lands in the same second as the last read is the one change it misses.
  defp stat_key(stat), do: {stat.inode, stat.size, stat.mtime, stat.mode}

  defp add_validated(root, attrs, add) do
    with {:ok, device} <- validate_new(attrs) do
      add.(root, device)
    end
  end

  defp add_to_root(root, device) do
    with {:ok, devices} <- read_devices(root),
         :ok <- reject_duplicate_id(devices, device),
         :ok <- reject_duplicate_noise(devices, device),
         :ok <- reject_duplicate_app_attest(devices, device),
         :ok <- write_devices(root, [device | devices]) do
      {:ok, device}
    end
  end

  defp approve_at_root(root, device) do
    with {:ok, devices} <- read_devices(root),
         :ok <- reject_duplicate_id(devices, device),
         {:ok, kept} <- drop_orphan(devices, device),
         :ok <- reject_duplicate_noise(kept, device),
         :ok <- reject_duplicate_app_attest(kept, device),
         :ok <- write_devices(root, [device | kept]) do
      {:ok, device}
    end
  end

  defp drop_orphan(devices, device) do
    case Enum.split_with(devices, &orphan_of?(&1, device)) do
      {[], kept} ->
        {:ok, kept}

      {[orphan], kept} ->
        Logger.warning(
          "mobile pairing replaced device #{orphan.device_id}: the same phone was approved " <>
            "before and never connected with that id"
        )

        {:ok, kept}
    end
  end

  defp orphan_of?(existing, device),
    do: existing.noise_pk == device.noise_pk and is_nil(existing.last_seen)

  defp update_at_root(root, device_id, attrs) do
    with :ok <- validate_device_id(device_id),
         {:ok, updates} <- validate_updates(attrs),
         {:ok, devices} <- read_devices(root),
         {:ok, existing} <- find_device(devices, device_id),
         {:ok, updated} <- apply_updates(existing, updates) do
      persist_update(root, devices, existing, updated)
    end
  end

  defp persist_update(_root, _devices, existing, existing), do: {:ok, existing}

  defp persist_update(root, devices, _existing, updated) do
    with :ok <- write_devices(root, replace_device(devices, updated)) do
      {:ok, updated}
    end
  end

  defp delete_at_root(root, device_id) do
    with :ok <- validate_device_id(device_id),
         {:ok, devices} <- read_devices(root),
         {:ok, _device} <- find_device(devices, device_id),
         :ok <- write_devices(root, Enum.reject(devices, &(&1.device_id == device_id))) do
      :ok
    end
  end

  defp delete_desktops_at_root(root) do
    with {:ok, devices} <- read_devices(root) do
      case Enum.reject(devices, &(&1.kind == :desktop)) do
        ^devices -> :ok
        kept -> write_devices(root, kept)
      end
    end
  end

  defp fetch_from_root(root, device_id) do
    with :ok <- validate_device_id(device_id),
         {:ok, devices} <- read_devices(root) do
      find_device(devices, device_id)
    end
  end

  defp find_noise_at_root(root, noise_pk) do
    with :ok <- validate_binary32(:noise_pk, noise_pk),
         {:ok, devices} <- read_devices(root) do
      find_noise(devices, noise_pk)
    end
  end

  defp find_noise(devices, noise_pk) do
    case Enum.find(devices, &(&1.noise_pk == noise_pk)) do
      %Device{} = device -> {:ok, device}
      nil -> {:error, {:noise_identity_not_found, Base.encode64(noise_pk)}}
    end
  end

  defp read_devices(root) do
    case inspect_mobile_dir(root) do
      :ok -> read_store(store_path(root))
      :absent -> {:ok, []}
      {:error, _reason} = error -> error
    end
  end

  defp read_store(path) do
    case store_stat(path) do
      {:ok, stat} -> decode_store(path, stat.mode)
      :absent -> {:ok, []}
      {:error, _reason} = error -> error
    end
  end

  defp decode_store(path, mode) do
    with :ok <- validate_mode(path, mode, @file_mode),
         {:ok, contents} <- read_file(path),
         {:ok, document} <- decode_toml(path, contents),
         {:ok, devices} <- decode_rows(path, document) do
      validate_loaded_uniqueness(path, devices)
    end
  end

  # An encoded store is never empty (no devices is `devices = []`), so zero
  # bytes is what a crash between an unsynced write and its rename leaves, and
  # reading it as "no paired devices" would silently unpair every phone.
  defp read_file(path) do
    case File.read(path) do
      {:ok, ""} -> {:error, {:devices_store_empty, path}}
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, {:devices_unreadable, path, reason}}
    end
  end

  defp decode_toml(path, contents) do
    case TomlElixir.decode(contents) do
      {:ok, document} -> {:ok, document}
      {:error, reason} -> {:error, {:devices_decode_failed, path, reason}}
    end
  end

  defp decode_rows(path, %{"devices" => rows}) when is_list(rows) do
    rows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, devices} ->
      case decode_device(row) do
        {:ok, device} -> {:cont, {:ok, [device | devices]}}
        {:error, reason} -> {:halt, {:error, {:invalid_device_row, path, index, reason}}}
      end
    end)
    |> then(fn
      {:ok, devices} -> {:ok, Enum.reverse(devices)}
      {:error, _reason} = error -> error
    end)
  end

  defp decode_rows(_path, %{} = document) when map_size(document) == 0, do: {:ok, []}
  defp decode_rows(path, document), do: {:error, {:invalid_devices_document, path, document}}

  defp decode_device(row) when is_map(row) do
    attrs = %{
      device_id: row["device_id"],
      name: row["name"],
      model: row["model"],
      noise_pk: decode_base64(row["noise_pk"]),
      kind: decode_kind(row["kind"]),
      push_token: row["push_token"],
      push_service: row["push_service"],
      push_p256dh: decode_optional_base64url(row["push_p256dh"]),
      push_auth: decode_optional_base64url(row["push_auth"]),
      created_at: decode_datetime(row["created_at"]),
      last_seen: decode_optional_datetime(row["last_seen"]),
      apns_key_salt: decode_optional_base64(row["apns_key_salt"]),
      platform: row["platform"],
      signer_role: decode_signer_role(row["signer_role"]),
      version_code: row["version_code"],
      boot_state: decode_boot_state(row["boot_state"]),
      device_locked: row["device_locked"],
      app_id: row["app_id"],
      app_attest_pk: decode_optional_base64(row["app_attest_pk"]),
      app_attest_env: decode_app_attest_env(row["app_attest_env"]),
      app_attest_counter: row["app_attest_counter"],
      app_validation_category: row["app_validation_category"],
      app_bundle_version: row["app_bundle_version"],
      relay_list_rev: row["relay_list_rev"],
      code_notices: row["code_notices"],
      backups: row["backups"]
    }

    validate_decoded(attrs)
  end

  defp decode_device(row), do: {:error, {:invalid_row_type, row}}

  defp validate_decoded(attrs) do
    case Enum.find(attrs, fn {_key, value} -> match?({:decode_error, _}, value) end) do
      {field, {:decode_error, reason}} -> {:error, {:invalid_device, field, reason}}
      nil -> validate_new(attrs)
    end
  end

  defp decode_base64(value) when is_binary(value) do
    case Base.decode64(value) do
      {:ok, decoded} -> decoded
      :error -> {:decode_error, :invalid_base64}
    end
  end

  defp decode_base64(value), do: {:decode_error, {:invalid_base64_value, value}}
  defp decode_optional_base64(nil), do: nil
  defp decode_optional_base64(value), do: decode_base64(value)

  # A subscription's key and secret are written as the phone sent them:
  # base64url with no padding.
  defp decode_optional_base64url(nil), do: nil

  defp decode_optional_base64url(value) when is_binary(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, decoded} -> decoded
      :error -> {:decode_error, :invalid_base64url}
    end
  end

  defp decode_optional_base64url(value), do: {:decode_error, {:invalid_base64url_value, value}}

  # A row that names no kind was written before M75, when every device was a
  # phone.
  defp decode_kind(nil), do: :phone
  defp decode_kind(value) when is_map_key(@kinds, value), do: Map.fetch!(@kinds, value)
  defp decode_kind(value), do: {:decode_error, {:invalid_kind, value}}

  defp decode_datetime(%DateTime{} = value), do: value

  defp decode_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> datetime
      _other -> {:decode_error, :invalid_datetime}
    end
  end

  defp decode_datetime(value), do: {:decode_error, {:invalid_datetime_value, value}}
  defp decode_optional_datetime(nil), do: nil
  defp decode_optional_datetime(value), do: decode_datetime(value)

  defp decode_signer_role(nil), do: nil

  defp decode_signer_role(value) when is_map_key(@signer_roles, value),
    do: Map.fetch!(@signer_roles, value)

  defp decode_signer_role(value), do: {:decode_error, {:invalid_signer_role, value}}

  defp decode_boot_state(nil), do: nil
  defp decode_boot_state("verified"), do: :verified
  defp decode_boot_state(value), do: {:decode_error, {:invalid_boot_state, value}}

  defp decode_app_attest_env(nil), do: nil

  defp decode_app_attest_env(value) when is_map_key(@app_attest_envs, value),
    do: Map.fetch!(@app_attest_envs, value)

  defp decode_app_attest_env(value), do: {:decode_error, {:invalid_app_attest_env, value}}

  defp validate_new(attrs) do
    with :ok <- validate_keys(attrs, @required_fields, @optional_fields),
         :ok <- validate_device_id(attrs[:device_id]),
         :ok <- validate_text(:name, attrs[:name]),
         :ok <- validate_text(:model, attrs[:model]),
         :ok <- validate_binary32(:noise_pk, attrs[:noise_pk]),
         :ok <- validate_datetime(:created_at, attrs[:created_at]),
         :ok <- validate_optional_datetime(:last_seen, attrs[:last_seen]),
         :ok <- validate_relay_list_rev(:relay_list_rev, attrs[:relay_list_rev]),
         :ok <- validate_kind_fields(attrs) do
      {:ok, struct!(Device, Map.take(attrs, @required_fields ++ @optional_fields))}
    end
  end

  # Each kind's own fields: a phone has its push salt and one registration; a
  # desktop has none of a phone's fields.
  defp validate_kind_fields(attrs) do
    case Map.get(attrs, :kind, :phone) do
      :phone -> validate_phone(attrs)
      :desktop -> validate_desktop(attrs)
      _other -> {:error, {:invalid_device, :kind, :invalid_kind}}
    end
  end

  defp validate_code_notices(v) when v in [nil, 1], do: :ok

  defp validate_code_notices(_),
    do: {:error, {:invalid_device, :code_notices, :unsupported_version}}

  defp validate_phone(attrs) do
    with :ok <- validate_binary32(:apns_key_salt, attrs[:apns_key_salt]),
         :ok <- validate_registration(attrs),
         :ok <- validate_code_notices(attrs[:code_notices]),
         :ok <- absent_fields(attrs, @desktop_only_fields, :phone_field) do
      validate_attestation_facts(attrs)
    end
  end

  # An APNs token is bounded as every short text field is; a subscription's
  # address is one the relay takes, at a service it knows.
  defp validate_registration(attrs) do
    case Enum.split_with(@subscription_fields, &is_nil(attrs[&1])) do
      {[], _all_set} -> validate_subscription(attrs)
      {_all_missing, []} -> validate_optional_text(:push_token, attrs[:push_token])
      {[missing | _rest], _set} -> {:error, {:invalid_device, missing, :incomplete_subscription}}
    end
  end

  defp validate_subscription(attrs) do
    cond do
      attrs[:push_service] not in PushRelay.services() ->
        invalid_subscription(:push_service)

      not PushRelay.valid_address?(attrs[:push_token]) ->
        invalid_subscription(:push_token)

      not match?(<<4, _point::binary-64>>, attrs[:push_p256dh]) ->
        invalid_subscription(:push_p256dh)

      not match?(<<_auth::binary-16>>, attrs[:push_auth]) ->
        invalid_subscription(:push_auth)

      true ->
        :ok
    end
  end

  defp invalid_subscription(field), do: {:error, {:invalid_device, field, :invalid_subscription}}

  defp validate_desktop(attrs) do
    with :ok <- absent_fields(attrs, @phone_only_fields, :desktop_field) do
      cond do
        attrs[:platform] not in [nil | @desktop_platforms] -> invalid_desktop(:platform)
        attrs[:backups] not in [nil, true, false] -> invalid_desktop(:backups)
        true -> :ok
      end
    end
  end

  defp absent_fields(attrs, fields, reason) do
    case Enum.find(fields, &(not is_nil(attrs[&1]))) do
      nil -> :ok
      field -> {:error, {:invalid_device, field, reason}}
    end
  end

  defp invalid_desktop(field), do: {:error, {:invalid_device, field, :invalid_desktop_fact}}

  # What a verified attestation can have proved; absent on a row from before
  # attestation was verified.
  defp validate_attestation_facts(attrs) do
    cond do
      attrs[:platform] not in [nil | @phone_platforms] -> invalid_fact(:platform)
      attrs[:signer_role] not in [nil | Map.values(@signer_roles)] -> invalid_fact(:signer_role)
      not valid_version_code?(attrs[:version_code]) -> invalid_fact(:version_code)
      attrs[:boot_state] not in [nil, :verified] -> invalid_fact(:boot_state)
      attrs[:device_locked] not in [nil, true] -> invalid_fact(:device_locked)
      true -> validate_app_attest_facts(attrs)
    end
  end

  defp valid_version_code?(nil), do: true
  defp valid_version_code?(value), do: is_integer(value) and value >= 0

  # An App Attest key is whole or absent. A row with none carries no build
  # fact either; a row with one is an iPhone's, with its role, and with none
  # of what an Android phone's attestation proves.
  defp validate_app_attest_facts(attrs) do
    case Enum.split_with(@app_attest_fields, &is_nil(attrs[&1])) do
      {_all_missing, []} -> absent_fields(attrs, @app_build_fields, :invalid_attestation_fact)
      {[], _all_set} -> validate_app_attest_key(attrs)
      {[missing | _rest], _set} -> invalid_fact(missing)
    end
  end

  defp validate_app_attest_key(attrs) do
    cond do
      attrs[:platform] != "ios" ->
        invalid_fact(:platform)

      is_nil(attrs[:signer_role]) ->
        invalid_fact(:signer_role)

      not AppAttest.public_key?(attrs[:app_attest_pk]) ->
        invalid_fact(:app_attest_pk)

      attrs[:app_attest_env] not in Map.values(@app_attest_envs) ->
        invalid_fact(:app_attest_env)

      not valid_counter?(attrs[:app_attest_counter]) ->
        invalid_fact(:app_attest_counter)

      not valid_category?(attrs[:app_validation_category]) ->
        invalid_fact(:app_validation_category)

      true ->
        validate_app_texts(attrs)
    end
  end

  defp validate_app_texts(attrs) do
    with :ok <- validate_text(:app_id, attrs[:app_id]),
         :ok <- validate_optional_text(:app_bundle_version, attrs[:app_bundle_version]) do
      absent_fields(attrs, @keymint_fields, :invalid_attestation_fact)
    end
  end

  defp valid_counter?(value), do: is_integer(value) and value in 0..@max_counter

  defp valid_category?(nil), do: true
  defp valid_category?(value), do: is_integer(value) and value in 0..@max_counter

  defp invalid_fact(field), do: {:error, {:invalid_device, field, :invalid_attestation_fact}}

  defp validate_updates(attrs) do
    unknown = Map.keys(attrs) -- @update_fields

    with true <- map_size(attrs) > 0 or {:error, {:invalid_device_update, :empty}},
         true <- unknown == [] or {:error, {:invalid_device_update_fields, unknown}},
         :ok <- validate_present(attrs, :name, &validate_text/2),
         :ok <- validate_present(attrs, :model, &validate_text/2),
         :ok <- validate_present(attrs, :last_seen, &validate_optional_datetime/2),
         :ok <- validate_present(attrs, :relay_list_rev, &validate_relay_list_rev/2) do
      {:ok, attrs}
    end
  end

  defp validate_present(attrs, key, validator) do
    if Map.has_key?(attrs, key), do: validator.(key, attrs[key]), else: :ok
  end

  defp validate_keys(attrs, required, optional) do
    keys = Map.keys(attrs)
    missing = required -- keys
    unknown = keys -- (required ++ optional)

    cond do
      missing != [] -> {:error, {:invalid_device, :missing_fields, missing}}
      unknown != [] -> {:error, {:invalid_device, :unknown_fields, unknown}}
      true -> :ok
    end
  end

  defp validate_device_id(id) when is_binary(id) do
    if Regex.match?(@uuid_regex, id),
      do: :ok,
      else: {:error, {:invalid_device, :device_id, :invalid_uuid}}
  end

  defp validate_device_id(_id), do: {:error, {:invalid_device, :device_id, :invalid_uuid}}

  # Intake decides how long device-supplied text may be: `PairManager` bounds
  # name/model/app_version at 128 bytes before anything is persisted. This is
  # the wider durable-store assertion, which also covers `push_token`.
  defp validate_text(_field, value) when is_binary(value) and byte_size(value) in 1..255, do: :ok
  defp validate_text(field, _value), do: {:error, {:invalid_device, field, :invalid_text}}

  defp validate_optional_text(_field, nil), do: :ok
  defp validate_optional_text(field, value), do: validate_text(field, value)

  defp validate_binary32(_field, value) when is_binary(value) and byte_size(value) == 32, do: :ok
  defp validate_binary32(field, _value), do: {:error, {:invalid_device, field, :invalid_length}}

  defp validate_datetime(_field, %DateTime{}), do: :ok
  defp validate_datetime(field, _value), do: {:error, {:invalid_device, field, :invalid_datetime}}

  defp validate_optional_datetime(_field, nil), do: :ok
  defp validate_optional_datetime(field, value), do: validate_datetime(field, value)

  defp validate_relay_list_rev(_field, nil), do: :ok

  defp validate_relay_list_rev(field, value) when is_binary(value) do
    if Regex.match?(@relay_list_rev_regex, value),
      do: :ok,
      else: {:error, {:invalid_device, field, :invalid_relay_list_rev}}
  end

  defp validate_relay_list_rev(field, _value),
    do: {:error, {:invalid_device, field, :invalid_relay_list_rev}}

  defp apply_updates(device, updates) do
    updates = settle_last_seen(device.last_seen, updates)
    updated = struct!(device, updates)

    with :ok <- validate_registration_update(device, updates),
         :ok <- validate_counter_update(device, updates),
         :ok <- validate_text(:name, updated.name),
         :ok <- validate_text(:model, updated.model),
         :ok <- validate_optional_datetime(:last_seen, updated.last_seen),
         :ok <- validate_relay_list_rev(:relay_list_rev, updated.relay_list_rev),
         :ok <- validate_kind_fields(Map.from_struct(updated)) do
      {:ok, updated}
    end
  end

  # One registration per phone, the last written winning, so a registration is
  # written whole: an update names all four of its fields, or the token alone
  # on a phone that holds no subscription (an APNs `push_register` or
  # `push_unregister`). A token alone never re-points a subscription.
  defp validate_registration_update(device, updates) do
    case Enum.filter(@registration_fields, &Map.has_key?(updates, &1)) do
      [] -> :ok
      @registration_fields -> :ok
      [:push_token] when is_nil(device.push_service) -> :ok
      _partial -> {:error, {:invalid_device_update, :partial_push_registration}}
    end
  end

  # An App Attest counter only grows (M19 section 6.5): the row is read and
  # written inside one call of the serialized store, so of two sessions that
  # present one counter, or counters out of order, the later is refused here.
  defp validate_counter_update(_device, updates)
       when not is_map_key(updates, :app_attest_counter),
       do: :ok

  defp validate_counter_update(%Device{app_attest_counter: stored}, %{app_attest_counter: new})
       when is_integer(stored) and is_integer(new) and new > stored,
       do: :ok

  defp validate_counter_update(_device, _updates),
    do: {:error, {:invalid_device_update, :app_attest_counter_not_greater}}

  # last_seen never moves backwards and never refuses an update: a wall clock
  # that stepped back keeps the later time, and a hello that records it must
  # not fail over an informational field. A newer value inside the granularity
  # keeps the stored one, so an unchanged device is not written at all.
  defp settle_last_seen(nil, updates), do: updates
  defp settle_last_seen(_existing, updates) when not is_map_key(updates, :last_seen), do: updates

  defp settle_last_seen(existing, %{last_seen: %DateTime{} = attempted} = updates) do
    if DateTime.diff(attempted, existing) >= @last_seen_granularity_s,
      do: updates,
      else: keep_last_seen(existing, attempted, updates)
  end

  defp settle_last_seen(existing, %{last_seen: nil} = updates),
    do: keep_last_seen(existing, nil, updates)

  defp keep_last_seen(existing, attempted, updates) do
    if is_nil(attempted) or DateTime.compare(attempted, existing) == :lt do
      Logger.warning(
        "mobile device last_seen went backwards (#{inspect(attempted)} before " <>
          "#{DateTime.to_iso8601(existing)}); keeping the later time"
      )
    end

    Map.put(updates, :last_seen, existing)
  end

  defp reject_duplicate_id(devices, device) do
    if Enum.any?(devices, &(&1.device_id == device.device_id)),
      do: {:error, {:duplicate_device_id, device.device_id}},
      else: :ok
  end

  defp reject_duplicate_noise(devices, device) do
    if Enum.any?(devices, &(&1.noise_pk == device.noise_pk)),
      do: {:error, {:duplicate_noise_identity, Base.encode64(device.noise_pk)}},
      else: :ok
  end

  # An App Attest key is one phone's Secure Enclave key: two rows with one
  # key would be one phone paired twice, or a copy.
  defp reject_duplicate_app_attest(_devices, %Device{app_attest_pk: nil}), do: :ok

  defp reject_duplicate_app_attest(devices, device) do
    if Enum.any?(devices, &(&1.app_attest_pk == device.app_attest_pk)),
      do: {:error, {:duplicate_app_attest_key, device.device_id}},
      else: :ok
  end

  defp validate_loaded_uniqueness(path, devices) do
    ids = Enum.map(devices, & &1.device_id)
    keys = Enum.map(devices, & &1.noise_pk)
    app_attest_keys = for %Device{app_attest_pk: key} when not is_nil(key) <- devices, do: key

    cond do
      length(Enum.uniq(ids)) != length(ids) ->
        {:error, {:duplicate_device_ids_on_disk, path}}

      length(Enum.uniq(keys)) != length(keys) ->
        {:error, {:duplicate_noise_identities_on_disk, path}}

      length(Enum.uniq(app_attest_keys)) != length(app_attest_keys) ->
        {:error, {:duplicate_app_attest_keys_on_disk, path}}

      true ->
        {:ok, Enum.sort_by(devices, & &1.device_id)}
    end
  end

  defp find_device(devices, device_id) do
    case Enum.find(devices, &(&1.device_id == device_id)) do
      %Device{} = device -> {:ok, device}
      nil -> {:error, {:device_not_found, device_id}}
    end
  end

  defp replace_device(devices, updated) do
    Enum.map(devices, fn device ->
      if device.device_id == updated.device_id, do: updated, else: device
    end)
  end

  defp write_devices(root, devices) do
    path = store_path(root)
    temp = temp_path(path)

    with :ok <- ensure_mobile_dir(root),
         {:ok, encoded} <- encode_devices(path, devices),
         :ok <- write_temp(path, temp, encoded),
         :ok <- rename_temp(path, temp) do
      :ok
    else
      {:error, reason} -> cleanup_temp(temp, reason)
    end
  end

  defp encode_devices(path, devices) do
    document = %{
      "devices" => devices |> Enum.sort_by(& &1.device_id) |> Enum.map(&encode_device/1)
    }

    case TomlElixir.encode(document) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, reason} -> {:error, {:devices_encode_failed, path, reason}}
    end
  end

  defp encode_device(device) do
    %{
      "device_id" => device.device_id,
      "name" => device.name,
      "model" => device.model,
      "noise_pk" => Base.encode64(device.noise_pk),
      "created_at" => DateTime.to_iso8601(device.created_at)
    }
    |> maybe_put("kind", encode_kind(device.kind))
    |> maybe_put("apns_key_salt", encode_optional_base64(device.apns_key_salt))
    |> maybe_put("push_token", device.push_token)
    |> maybe_put("push_service", device.push_service)
    |> maybe_put("push_p256dh", encode_optional_base64url(device.push_p256dh))
    |> maybe_put("push_auth", encode_optional_base64url(device.push_auth))
    |> maybe_put("last_seen", encode_datetime(device.last_seen))
    |> maybe_put("platform", device.platform)
    |> maybe_put("signer_role", encode_atom(device.signer_role))
    |> maybe_put("version_code", device.version_code)
    |> maybe_put("boot_state", encode_atom(device.boot_state))
    |> maybe_put("device_locked", device.device_locked)
    |> maybe_put("app_id", device.app_id)
    |> maybe_put("app_attest_pk", encode_optional_base64(device.app_attest_pk))
    |> maybe_put("app_attest_env", encode_atom(device.app_attest_env))
    |> maybe_put("app_attest_counter", device.app_attest_counter)
    |> maybe_put("app_validation_category", device.app_validation_category)
    |> maybe_put("app_bundle_version", device.app_bundle_version)
    |> maybe_put("relay_list_rev", device.relay_list_rev)
    |> maybe_put("code_notices", device.code_notices)
    |> maybe_put("backups", device.backups)
  end

  # A phone's row names no kind, as every row written before M75 does, so it
  # reads and writes back byte for byte.
  defp encode_kind(:phone), do: nil
  defp encode_kind(:desktop), do: "desktop"
  defp encode_optional_base64(nil), do: nil
  defp encode_optional_base64(value), do: Base.encode64(value)
  defp encode_optional_base64url(nil), do: nil
  defp encode_optional_base64url(value), do: Base.url_encode64(value, padding: false)

  defp encode_atom(nil), do: nil
  defp encode_atom(value) when is_atom(value), do: Atom.to_string(value)

  defp encode_datetime(nil), do: nil
  defp encode_datetime(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # The bytes are synced before the rename publishes them: a rename that
  # reaches the disk ahead of its data is how a power loss leaves an empty
  # store. The BEAM cannot open a directory to sync the rename itself, so after
  # a crash the store is the old version or the new one, never neither.
  defp write_temp(path, temp, encoded) do
    with :ok <- write_synced(temp, encoded),
         :ok <- File.chmod(temp, @file_mode) do
      :ok
    else
      {:error, reason} -> {:error, {:devices_write_failed, path, reason}}
    end
  end

  defp write_synced(temp, encoded) do
    case File.open(temp, [:write, :binary, :exclusive]) do
      {:ok, io} -> write_and_close(io, encoded)
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_and_close(io, encoded) do
    result =
      with :ok <- IO.binwrite(io, encoded) do
        :file.sync(io)
      end

    case {result, File.close(io)} do
      {:ok, :ok} -> :ok
      {:ok, {:error, reason}} -> {:error, reason}
      {{:error, reason}, _close} -> {:error, reason}
    end
  end

  defp rename_temp(path, temp) do
    case File.rename(temp, path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:devices_write_failed, path, reason}}
    end
  end

  defp cleanup_temp(temp, original_reason) do
    case File.rm(temp) do
      :ok ->
        {:error, original_reason}

      {:error, :enoent} ->
        {:error, original_reason}

      {:error, cleanup_reason} ->
        {:error, {:devices_cleanup_failed, original_reason, temp, cleanup_reason}}
    end
  end

  defp ensure_mobile_dir(root) do
    case inspect_mobile_dir(root) do
      :absent -> create_mobile_dir(mobile_dir(root))
      result -> result
    end
  end

  defp inspect_mobile_dir(root) do
    dir = mobile_dir(root)

    case File.lstat(dir) do
      {:error, :enoent} -> :absent
      {:ok, %{type: :directory, mode: mode}} -> validate_mode(dir, mode, @dir_mode)
      {:ok, %{type: type}} -> {:error, {:unsafe_file_type, dir, type, :directory}}
      {:error, reason} -> {:error, {:devices_dir_unwritable, dir, reason}}
    end
  end

  defp create_mobile_dir(dir) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, @dir_mode) do
      :ok
    else
      {:error, reason} -> {:error, {:devices_dir_unwritable, dir, reason}}
    end
  end

  defp validate_mode(path, mode, expected) do
    actual = Bitwise.band(mode, 0o777)
    if actual == expected, do: :ok, else: {:error, {:unsafe_permissions, path, actual, expected}}
  end

  defp with_root(opts, callback) do
    with {:ok, root} <- resolve_root(opts), do: callback.(root)
  end

  defp resolve_root(opts) do
    unknown = Keyword.keys(opts) -- [:root, :name]
    root = Keyword.get(opts, :root) || ConfigStore.fermix_home()

    cond do
      unknown != [] -> {:error, {:invalid_device_store_options, unknown}}
      not is_binary(root) or root == "" -> {:error, {:invalid_device_store_root, root}}
      true -> {:ok, Path.expand(root)}
    end
  end

  defp mobile_dir(root), do: Path.join(root, "mobile")

  defp temp_path(path) do
    suffix = System.unique_integer([:positive, :monotonic])
    "#{path}.tmp.#{suffix}"
  end
end
