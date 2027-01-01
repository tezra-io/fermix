defmodule FermixCore.Coding.AttachmentsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.AttachmentFixtures, as: Fixtures
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("code-attach")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    copies = Attachments.copies_dir(home: root)
    File.mkdir_p!(copies)
    %{copies: copies, home: root}
  end

  # The media store as a Code message sees it: each copy is a new file in
  # the copies folder named for the type the client declared, as
  # `materialize_attachment/2` makes it.
  defp source(dir, held) do
    copy = fn id ->
      case Map.fetch(held, id) do
        {:ok, {name, bytes}} ->
          path = Path.join(dir, "#{id}-#{System.unique_integer([:positive])}.bin")
          File.write!(path, bytes)
          {:ok, %{attach_id: id, file_name: name, path: path}}

        :error ->
          {:error, :unknown_attachment}
      end
    end

    %{max_bytes: 20_971_520, copy: copy}
  end

  defp scope(dir, held),
    do: %{opts: [home: dir |> Path.dirname() |> Path.dirname(), attachments: source(dir, held)]}

  defp turn(ids), do: %{"type" => "coding_turn", "intent" => "start", "attach_ids" => ids}

  defp png(w, h, extra \\ <<>>),
    do:
      <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", w::32, h::32, 8, 6, 0, 0, 0, 0::32,
        extra::binary, 0::32, "IDAT", 0::32, 0::32, "IEND", 0::32>>

  defp jpeg(w, h),
    do:
      <<0xFF, 0xD8, 0xFF, 0xE0, 16::16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0xFF, 0xC0, 17::16,
        8, h::16, w::16, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xFF, 0xD9>>

  defp webp(w, h, flags \\ 0),
    do:
      <<"RIFF", 30::little-32, "WEBP", "VP8X", 10::little-32, flags, 0::24, w - 1::little-24,
        h - 1::little-24>>

  test "the hello offers files only while a store is supplied" do
    assert Attachments.offer([]) == nil

    assert Attachments.offer(attachments: source("/unused", %{})) == %{
             max_files: 8,
             max_bytes: 20_971_520
           }
  end

  test "the home refuses files for a linked computer, a missing store, a ninth or a repeat",
       ctx do
    s = scope(ctx.copies, %{})
    assert :ok = Attachments.admit(s, %{"type" => "coding_turn", "intent" => "start"})
    assert :ok = Attachments.admit(s, turn(~w(a b c)))

    for {scope, req} <- [
          {Map.put(s, :peer, %{device_id: "studio"}), turn(["a"])},
          {%{opts: []}, turn(["a"])}
        ] do
      assert {:error, :attachments_unsupported} = Attachments.admit(scope, req)
    end

    assert {:error,
            {:attachment_invalid, "A message carries up to 8 files. Remove some and send again."}} =
             Attachments.admit(s, turn(Enum.map(1..9, &"f#{&1}")))

    assert {:error, {:attachment_invalid, sentence}} = Attachments.admit(s, turn(~w(a b a)))
    assert sentence == "This message names the same file twice. Remove the copy and send again."
  end

  test "pictures are known by their bytes and their copies named for them", ctx do
    held = %{
      "shot" => {"shot.png", png(40, 30)},
      "photo" => {"photo", jpeg(64, 48)},
      "still" => {"still.gif", Fixtures.still_gif()},
      "web" => {"web.webp", webp(20, 10)},
      "report" => {"report.pdf", Fixtures.pdf()},
      "raw" => {<<0xFF, 0xFE>>, "plain text"}
    }

    ids = ~w(shot photo still web report raw)
    assert {:ok, nil} = Attachments.take(scope(ctx.copies, held), %{"intent" => "start"}, "codex")

    assert {:ok, %{dir: dir, files: files} = taken} =
             Attachments.take(scope(ctx.copies, held), turn(ids), "codex")

    assert Enum.map(files, & &1.image) ==
             ["image/png", "image/jpeg", "image/gif", "image/webp", nil, nil]

    assert Enum.map(files, &Path.basename(&1.path)) ==
             ~w(shot.png photo.jpg still.gif web.webp report.pdf File)

    assert Enum.map(files, & &1.name) == [
             "shot.png",
             "photo",
             "still.gif",
             "web.webp",
             "report.pdf",
             nil
           ]

    assert Enum.all?(files, &File.regular?(&1.path))
    assert File.ls!(ctx.copies) == [Path.basename(dir)]
    assert length(File.ls!(dir)) == 6

    assert :ok = Attachments.release(taken)
    assert File.ls!(ctx.copies) == []
    assert :ok = Attachments.release(taken)
  end

  # The agent names a file as the owner did: each keeps its owner's name,
  # as one plain file name, in a folder of the turn's own.
  test "a turn's files sit in a folder of its own, each under its owner's name made safe", ctx do
    held = %{
      "readme" => {"README.md", "# Orchard"},
      "again" => {"readme.MD", "# Second"},
      "up" => {"../x", "up"},
      "hidden" => {".hidden", "hidden"},
      "long" => {String.duplicate("a", 300) <> ".txt", "long"},
      "unicode" => {"Re\u0301sume\u0301 履歴書.pdf", "unicode"},
      "glob" => {"notes [draft]*?.md", "glob"},
      "dots" => {" .. ", "dots"}
    }

    ids = ~w(readme again up hidden long unicode glob dots)

    assert {:ok, %{dir: dir, files: files} = taken} =
             Attachments.take(scope(ctx.copies, held), turn(ids), "claude")

    assert Path.dirname(dir) == ctx.copies
    assert Path.basename(dir) =~ ~r/\A[0-9a-f]{16}\z/
    assert Enum.all?(files, &(Path.dirname(&1.path) == dir))

    assert Enum.map(files, &Path.basename(&1.path)) == [
             "README.md",
             "readme 2.MD",
             "x",
             "hidden",
             String.duplicate("a", 116) <> ".txt",
             "R\u00e9sum\u00e9 履歴書.pdf",
             "notes _draft___.md",
             "File"
           ]

    assert File.read!(Path.join(dir, "readme 2.MD")) == "# Second"

    assert Enum.map(Enum.take(files, 4), & &1.name) == [
             "README.md",
             "readme.MD",
             "../x",
             ".hidden"
           ]

    assert File.ls!(ctx.copies) == [Path.basename(dir)]

    assert %{text: "Read them\n\nAttached files:\n" <> block} =
             Attachments.send("Read them", taken)

    assert String.starts_with?(
             block,
             "- README.md: #{dir}/README.md\n- readme.MD: #{dir}/readme 2.MD\n"
           )

    assert :ok = Attachments.release(taken)
    assert File.ls!(ctx.copies) == []
  end

  # Claude Code splits its list of rules at a comma or a space outside
  # parentheses and does not count how deep it is, so one closing parenthesis
  # in a name would end the file's rule and let the rest be rules of its own.
  test "no name can end the rule that lets Claude read its file", ctx do
    names = ["a),Bash,Read(b.txt", "a) Bash Read(b.txt", "Invoice (3), final.pdf", "x)"]
    held = Map.new(Enum.with_index(names), fn {name, at} -> {"f#{at}", {name, "text"}} end)

    assert {:ok, taken} =
             Attachments.take(scope(ctx.copies, held), turn(~w(f0 f1 f2 f3)), "claude")

    assert Enum.map(taken.files, &Path.basename(&1.path)) == [
             "a_,Bash,Read_b.txt",
             "a_ Bash Read_b.txt",
             "Invoice _3_, final.pdf",
             "x_"
           ]

    assert Enum.map(taken.files, & &1.name) == names
    assert :ok = Attachments.release(taken)
  end

  test "a message shows live with the words and files history will show it with", ctx do
    copy = &Path.join([ctx.copies, "t1", &1])
    picture = %{path: copy.("a.png"), name: "a.png", size: 9, image: "image/png"}
    notes = %{path: copy.("notes.txt"), name: "notes.txt", size: 9, image: nil}
    nameless = %{path: copy.("file"), name: nil, size: 9, image: nil}
    long = String.duplicate("é", 5_000)

    for text <- ["Check these", long],
        files <- [[], [notes], [notes, picture, nameless, picture]] do
      dir = Path.join(ctx.copies, "t1")
      taken = if files != [], do: %{dir: dir, real: dir, files: files}
      sent = Attachments.send(text, taken)
      images = for _ <- Map.get(sent, :images, []), do: %{"type" => "image"}

      row = %{
        "type" => "user",
        "uuid" => "u-1",
        "message" => %{"content" => images ++ [%{"type" => "text", "text" => sent.text}]}
      }

      assert [said] = Claude.items(row, :desktop, %{copies: ctx.copies})
      live = Items.message(text, Attachments.shown(taken))
      assert live == Map.delete(said, :item_id)

      content = for _ <- images, do: %{"type" => "localImage", "path" => "a.png"}
      words = %{"type" => "text", "text" => sent.text}
      item = %{"type" => "userMessage", "id" => "u-1", "content" => content ++ [words]}
      assert [said] = Codex.items(item, :desktop, %{copies: ctx.copies})
      assert live == Map.delete(said, :item_id)
    end
  end

  # The driver of a program that asks before it reads one answers by the same paths.
  test "the send record carries pictures by path and names every other file after the text" do
    picture = %{path: "/copies/a.png", name: "a.png", size: 120, image: "image/png"}
    report = %{path: "/copies/r.pdf", name: "report.pdf", size: 40, image: nil}
    nameless = %{path: "/copies/n.bin", name: nil, size: 4, image: nil}

    assert Attachments.send("Fix it", nil) == %{type: "send", text: "Fix it"}

    assert Attachments.send("Fix it", %{dir: "/copies", real: "/copies", files: [picture]}) == %{
             type: "send",
             text: "Fix it",
             images: [%{path: "/copies/a.png", media_type: "image/png", bytes: 120}]
           }

    taken = %{dir: "/copies", real: "/copies", files: [report, picture, nameless]}

    assert Attachments.send("Fix it", taken) == %{
             type: "send",
             text:
               "Fix it\n\nAttached files:\n- report.pdf: /copies/r.pdf\n- File 2: /copies/n.bin",
             images: [%{path: "/copies/a.png", media_type: "image/png", bytes: 120}],
             files: ["/copies/r.pdf", "/copies/n.bin"]
           }
  end

  # A program that asks before it reads a file names it as the message does in some of what it
  # says, and by the path the file has with every link followed where it asks. A home that is
  # reached through a link has both names for a copy.
  test "the send record has each other file's path as the message names it and as it really is",
       ctx do
    {:ok, root} = PathPolicy.resolve_links(ctx.home)
    home = Path.join(root, "kept")
    File.mkdir_p!(Attachments.copies_dir(home: home))
    linked = Path.join(root, "reached")
    File.ln_s!(home, linked)
    held = %{"report" => {"report.pdf", Fixtures.pdf()}, "shot" => {"shot.png", png(40, 30)}}

    for {by, same?} <- [{linked, false}, {home, true}] do
      copies = Attachments.copies_dir(home: by)

      assert {:ok, %{dir: dir, real: real, files: [file, _picture]} = taken} =
               Attachments.take(scope(copies, held), turn(~w(report shot)), "codex")

      assert Path.dirname(dir) == copies
      assert real == Path.join(Attachments.copies_dir(home: home), Path.basename(dir))
      assert real == dir == same?
      assert file.path == Path.join(dir, "report.pdf")

      # The message names it one way only. Beside it are both, and no picture, which goes as
      # its bytes.
      sent = Attachments.send("Read it", taken)
      assert sent.text == "Read it\n\nAttached files:\n- report.pdf: #{file.path}"
      assert sent.files == Enum.uniq([file.path, Path.join(real, "report.pdf")])
      assert length(sent.files) == if(same?, do: 1, else: 2)
      assert :ok = Attachments.release(taken)
      assert File.ls!(copies) == []
    end
  end

  test "each agent's picture limits are refused with a sentence and leave no copy", ctx do
    big = png(10, 10, :binary.copy(<<0>>, 7_500_001))
    part = png(10, 10, :binary.copy(<<0>>, 6_700_000))

    held = %{
      "spin" => {"spin.gif", Fixtures.animated_gif()},
      "moving" => {"moving.png", png(10, 10, <<8::32, "acTL", 0::64>>)},
      "frames" => {"frames.webp", webp(10, 10, 0x02)},
      "wide" => {"wide.png", png(8_001, 10)},
      "big" => {nil, big},
      "a" => {"a.png", part},
      "b" => {"b.png", part},
      "c" => {"c.png", part},
      "bad" => {"bad\nname.png", <<0x89, "PNG\r\n", 0x1A, "\n", "torn">>},
      "fine" => {"fine.png", png(10, 10)}
    }

    s = scope(ctx.copies, held)

    cases = [
      {["fine", "spin"], "codex",
       "Codex cannot take the animation “spin.gif”. Attach a still picture instead."},
      {["moving"], "codex",
       "Codex cannot take the animation “moving.png”. Attach a still picture instead."},
      {["frames"], "codex",
       "Codex cannot take the animation “frames.webp”. Attach a still picture instead."},
      {["wide"], "claude",
       "“wide.png” is too large for Claude: it takes pictures of up to 8000 pixels a side."},
      {["big"], "claude",
       "A picture is too large for Claude: it takes pictures of up to 7.5 MB."},
      {["a", "b", "c"], "claude",
       "These pictures are too large together for Claude: it takes up to 20 MB of pictures in one message."},
      {["fine", "bad"], "codex", "Fermix could not read “bad name.png”. Attach it again."}
    ]

    for {ids, agent, sentence} <- cases do
      assert {:error, {:attachment_invalid, ^sentence}} = Attachments.take(s, turn(ids), agent)
      assert File.ls!(ctx.copies) == []
    end

    assert {:ok, %{files: [%{image: "image/gif"}]}} =
             Attachments.take(s, turn(["spin"]), "claude")

    assert {:ok, %{files: [%{image: "image/png"}]}} = Attachments.take(s, turn(["wide"]), "codex")

    # One that names no limit takes each of those that are pictures at all.
    takes = ~w(spin moving frames wide big a b c)
    assert {:ok, %{files: files}} = Attachments.take(s, turn(takes), "antigravity")
    assert length(files) == length(takes) and Enum.all?(files, & &1.image)
  end

  test "a file the store no longer holds, a store that stopped or a failed copy starts nothing",
       ctx do
    held = %{"fine" => {"fine.png", png(10, 10)}}
    s = scope(ctx.copies, held)
    assert {:error, :attachment_missing} = Attachments.take(s, turn(~w(fine gone)), "codex")
    assert File.ls!(ctx.copies) == []

    {:ok, %{copy: copy}} = Keyword.fetch(s.opts, :attachments)

    for {failure, reason} <- [
          {fn _ -> {:error, :store_not_running} end, :attachments_unsupported},
          {fn _ -> {:error, {:materialize_failed, :enospc}} end,
           {:attachment_copy_failed, {:materialize_failed, :enospc}}},
          {fn _ -> exit(:timeout) end, {:attachment_copy_failed, {:exit, :timeout}}}
        ] do
      second = fn
        "fine" -> copy.("fine")
        id -> failure.(id)
      end

      stopped = %{opts: [home: ctx.home, attachments: %{max_bytes: 1, copy: second}]}
      assert {:error, ^reason} = Attachments.take(stopped, turn(~w(fine next)), "codex")
      assert File.ls!(ctx.copies) == []
    end

    assert {:error, :attachments_unsupported} =
             Attachments.take(%{opts: []}, turn(["fine"]), "codex")
  end

  test "a copy that cannot be removed is logged, not raised", ctx do
    dir = Path.join(ctx.copies, "held")
    inside = Path.join(dir, "inside")
    File.mkdir_p!(inside)
    held = %{dir: dir, files: [%{path: inside, name: nil, size: 0, image: nil}]}
    log = capture_log(fn -> assert :ok = Attachments.release(held) end)
    assert log =~ "Cannot remove a Code attachment copy"
    assert log =~ "Cannot remove a Code attachment folder"
  end
end
