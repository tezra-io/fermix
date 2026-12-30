defmodule FermixCore.Coding.DictationTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Home.Clip
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  defmodule Backend do
    def name, do: :custom
    def configured?(_), do: :ok

    def transcribe(path, opts) do
      send(opts[:test], {:audio, self(), path, opts[:agent]})

      receive do
        :done -> {:ok, "Allow, then check the tests."}
      after
        15_000 -> raise "test did not complete transcription"
      end
    end
  end

  setup do
    root = SafeRm.make_tmp_dir!("code-voice")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         database_path: Path.join(root, "memory.db"),
         coding_store: store}
      )

    absent = fn v, _ -> %{vendor: v, ready: false, state: :missing} end
    index = start_supervised!({Index, name: nil, store: store, enabled?: fn -> true end})

    opts =
      CodingDriver.options() ++
        [
          repo: repo,
          enabled?: fn -> true end,
          check: absent,
          passive: absent,
          index: index,
          computers: fn -> {:ok, []} end,
          always_on?: false,
          computer_name: "Home",
          home: root,
          transcription: [backend: Backend, test: self()]
        ]

    phone = pair(opts, "a")
    other = pair(opts, "b")
    %{phone: phone, other: other, opts: opts, root: root}
  end

  defp pair(opts, id) do
    identity = %{role: :primary, owner: "main", device: id, client: :phone, caller: :independent}
    {:ok, s, h} = Service.open(identity, opts)
    assert %{available: true, formats: formats} = h.dictation
    assert "audio/ogg" in formats
    assert {:ok, _} = Service.call(s, CodingDriver.request(s, "continue", %{"expected_rev" => 0}))
    s
  end

  defp wav do
    pcm = :binary.copy(<<1, 0>>, 4000)

    <<"RIFF", 8036::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
      16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data", 8000::little-32,
      pcm::binary>>
  end

  defp start(s, bytes, fields \\ %{}) do
    attrs = %{
      "draft_id" => "unsent",
      "draft_revision" => 4,
      "expected_rev" => 0,
      "mime" => "audio/wav",
      "size" => byte_size(bytes),
      "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    }

    req = CodingDriver.request(s, "dictation_begin", Map.merge(attrs, fields))
    assert {:ok, %{"upload_id" => id}} = Service.call(s, req)
    id
  end

  defp command(s, what, id, extra) do
    fields = Map.merge(%{"upload_id" => id, "action_window" => s.window}, extra)
    CodingDriver.request(s, "dictation_" <> what, fields)
  end

  defp upload(s, bytes, fields \\ %{}) do
    id = start(s, bytes, fields)
    attrs = %{"offset" => 0, "data" => Base.encode64(bytes)}
    req = command(s, "chunk", id, attrs)
    assert {:ok, %{"offset" => size}} = Service.call(s, req)
    assert size == byte_size(bytes)
    {id, command(s, "finish", id, %{"expected_rev" => 1})}
  end

  test "Android Ogg Opus needs a single stream, consecutive pages, bounded duration and an end marker" do
    header = page(2, 0, 0, <<"OpusHead", 1, 1, 312::little-16, 48_000::little-32, 0::16, 0>>)
    meta = page(0, 1, 0, <<"OpusTags", 0::64>>)
    data = page(4, 2, 1272, <<248, 255, 254>>)
    assert :ok = ogg(header <> meta <> data)

    for invalid <- [
          header <> meta,
          header <> data,
          header <> meta <> data <> data,
          header <> meta <> page(4, 2, 29_000_000, <<248, 255, 254>>)
        ] do
      assert {:error, :invalid_audio} = ogg(invalid)
    end

    assert {:error, :invalid_audio} = Clip.validate(wav(), "audio/wav", String.duplicate("0", 64))
  end

  test "a recording for a session the computer cannot open keeps that session's own word", ctx do
    bytes = wav()

    attrs = %{
      "draft_id" => "unsent",
      "draft_revision" => 4,
      "expected_rev" => 1,
      "task_id" => String.duplicate("0", 32),
      "mime" => "audio/wav",
      "size" => byte_size(bytes),
      "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    }

    # A session that is not there is that session's matter: this device
    # keeps its Code access, so the refusal is never not_authorized.
    req = CodingDriver.request(ctx.phone, "dictation_begin", attrs)
    assert {:error, :not_found} = Service.call(ctx.phone, req)
  end

  # The text goes to a draft and changes nothing in the session.
  test "a session that moves while the owner speaks or the words are heard takes them", ctx do
    s = ctx.phone
    source = %{home: s.home, owner: s.owner, vendor: "claude", generation: "profile"}
    source = Map.merge(source, %{account_id: "account", executor_id: s.executor_id})
    catalog = &MachineStore.operation({:catalog, &1}, server: s.store)
    assert {:ok, :active} = catalog.({:activate, source})
    project = SafeRm.make_tmp_dir!("code-voice-work")
    on_exit(fn -> SafeRm.rm_rf!(project) end)
    assert {:ok, folder} = Folders.folder(project, source, ctx.opts)
    session = Map.merge(folder, %{native_id: "native-1", agent: "claude", source: "cli"})

    titled = fn title ->
      row = Map.merge(session, %{title: title, holder: "idle", updated_at: 5})
      assert {:ok, 1} = catalog.({:delta, source, [row]})
      assert {:ok, %{"rows" => [row]}} = Service.call(s, CodingDriver.request(s, "list"))
      {row["task_id"], row["revision"]}
    end

    {task, _new} = titled.("Count the totals")
    assert {:ok, :approved} = catalog.({:grant, source, folder.folder_id, 1})
    {^task, seen} = titled.("Round the totals")
    assert {^task, moved} = titled.("Cut the totals")
    assert moved > seen

    {_id, finish} = upload(s, wav(), %{"task_id" => task, "expected_rev" => seen})
    answer = Task.async(fn -> Service.call(s, finish) end)
    assert_receive {:audio, pid, _path, _}, 10_000
    assert {^task, later} = titled.("Trim the totals")
    assert later > moved
    send(pid, :done)
    assert {:ok, %{"text" => "Allow, then check the tests."}} = Task.await(answer, 10_000)

    # One whose folder the owner withdrew meanwhile gives nothing.
    {_id, finish} = upload(s, wav(), %{"task_id" => task, "expected_rev" => seen})
    answer = Task.async(fn -> Service.call(s, finish) end)
    assert_receive {:audio, pid, _path, _}, 10_000
    assert {:ok, {:revoked, _}} = catalog.({:ungrant, source, folder.folder_id, 2})
    send(pid, :done)
    assert {:error, :access_required} = Task.await(answer, 10_000)
  end

  test "an expired upload deletes its private file and cannot be completed", ctx do
    {id, finish} = upload(ctx.phone, wav())
    [{pid, _}] = Registry.lookup(ctx.opts[:active], {:dictation, id})
    ref = Process.monitor(pid)
    file = Path.join([ctx.root, "device", "coding-clips", id <> ".wav"])
    assert File.exists?(file)
    send(pid, :expire)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
    refute File.exists?(file)
    assert {:error, :upload_closed} = Service.call(ctx.phone, finish)
    refute_received {:audio, _, _, _}
  end

  defp page(flag, seq, pos, packet),
    do:
      <<"OggS", 0, flag, pos::little-64, 1::little-32, seq::little-32, 0::32, 1,
        byte_size(packet), packet::binary>>

  defp ogg(data),
    do: Clip.validate(data, "audio/ogg", Base.encode16(:crypto.hash(:sha256, data), case: :lower))

  test "only the initiating device gets text and the recording is removed without a model turn",
       ctx do
    s = ctx.phone
    {id, finish} = upload(s, wav())

    assert {:error, :upload_closed} =
             Service.call(ctx.other, command(ctx.other, "finish", id, %{"expected_rev" => 1}))

    task = Task.async(fn -> Service.call(s, finish) end)
    assert_receive {:audio, pid, path, "code_dictation"}, 10_000
    assert File.read!(path) == wav()
    send(pid, :done)

    assert {:ok,
            %{
              "text" => "Allow, then check the tests.",
              "draft_id" => "unsent",
              "draft_revision" => 4
            }} =
             Task.await(task, 10_000)

    refute File.exists?(path)
    assert {:error, :already_consumed} = Service.call(s, finish)
    assert {:ok, %{"rows" => []}} = Service.call(s, CodingDriver.request(s, "list"))
    refute_received {:audio, _, _, _}
  end

  test "cancellation while the backend owns the clip discards the answer and removes the file",
       ctx do
    s = ctx.phone
    {id, finish} = upload(s, wav())
    task = Task.async(fn -> Service.call(s, finish) end)
    assert_receive {:audio, pid, path, _}, 10_000

    assert {:ok, %{"cancelled" => true}} =
             Service.call(s, command(s, "cancel", id, %{"expected_rev" => 1}))

    send(pid, :done)
    assert {:error, :cancelled} = Task.await(task, 10_000)
    refute File.exists?(path)
  end

  test "a revoked device gets no late transcript", ctx do
    s = ctx.phone
    {_, finish} = upload(s, wav())
    task = Task.async(fn -> Service.call(s, finish) end)
    assert_receive {:audio, pid, path, _}, 10_000
    :ok = Service.revoke(s.device, s.opts)
    send(pid, :done)
    assert {:error, :not_authorized} = Task.await(task, 10_000)
    refute File.exists?(path)
  end

  test "bad framing, a repeated offset and a declared size mismatch cannot start transcription",
       ctx do
    s = ctx.phone
    {_, finish} = upload(s, String.duplicate("x", 64))
    assert {:error, :invalid_audio} = Service.call(s, finish)
    id = start(s, wav())
    chunk = command(s, "chunk", id, %{"offset" => 0, "data" => Base.encode64("short")})
    assert {:ok, %{"offset" => 5}} = Service.call(s, chunk)
    assert {:error, :invalid_offset} = Service.call(s, chunk)

    assert {:error, :incomplete_upload} =
             Service.call(s, command(s, "finish", id, %{"expected_rev" => 1}))

    refute_received {:audio, _, _, _}
  end
end
