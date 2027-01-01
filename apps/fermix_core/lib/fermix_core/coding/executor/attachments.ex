defmodule FermixCore.Coding.Executor.Attachments do
  @moduledoc """
  Files a Code message carries to its agent (`coding_turn.attach_ids`).

  The owner's app hands each file to the home's media store first, as a chat
  attachment, and names it by its attach id. Only this home's own computer
  takes them, and only for a turn that sends a message (`start`, `build`,
  `continue`): the connection supplies the source in its options
  (`attachments: %{max_bytes: n, copy: fun}`), present only while the
  store runs, and a linked computer has none. An app on another computer
  hands in no files. The folder the store copies files into is this
  computer's own (`copies_dir/1`), so history reads its names back the
  same on every app, whether or not the store runs.

  Before a turn starts, every named file is copied out of the store, read and
  checked against what the chosen agent takes. A picture (PNG, JPEG, GIF or
  WebP, known by its bytes, never its name) goes to the agent as a picture;
  any other file is named with the path of its copy in one short block after
  the message. A refusal starts nothing and keeps no copy.

  Each turn's copies sit in a folder of its own in the copies folder, each
  under the name its owner gave it, made one plain file name (`taken`): the
  agent then names the file as the owner does, and the turn's agent can be
  let read exactly these files.

  The copies belong to the turn: the store's own file is shared, durable and
  can be evicted, so it is never handed out. They are removed with their
  folder when the turn ends or is refused (`release/1`). The attach id itself
  stays valid as long as the store keeps it, so a later message can name the
  same file again.
  """

  require Logger

  alias FermixCoding.AttachedFiles
  alias FermixCore.Attachments.GifFrame
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Text

  @max_files 8
  # The names an agent reads each picture's type from, the first the one a
  # picture named otherwise is given.
  @extensions %{
    "image/png" => [".png"],
    "image/jpeg" => [".jpg", ".jpeg"],
    "image/gif" => [".gif"],
    "image/webp" => [".webp"]
  }
  # A copy's file name: at most this many bytes, its extension kept when it
  # is at most 16. Claude Code reads the path of a rule as a gitignore
  # pattern, so no character a pattern reads otherwise is kept, and no
  # parenthesis, which would end the rule (`c:FermixCore.Coding.Harness.readable/1`).
  @name_bytes 120
  @extension_bytes 16
  @unruly ~r/[*?\[\]\\()]/u
  @sof [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]

  @type file :: %{
          path: String.t(),
          name: String.t() | nil,
          size: non_neg_integer(),
          image: String.t() | nil
        }
  @typedoc """
  A turn's copies and the folder of its own they sit in. `real` is that folder by the path it
  has with every link on the way to it followed, which is `dir` where there is none.
  """
  @type taken :: %{dir: String.t(), real: String.t(), files: [file()]}

  @doc """
  What `coding_hello` tells the owner about this computer's target: how many
  files one message carries and the largest file the store takes. `nil` when
  no store runs here.
  """
  @spec offer(keyword()) :: %{max_files: pos_integer(), max_bytes: pos_integer()} | nil
  def offer(opts) when is_list(opts) do
    case Keyword.get(opts, :attachments) do
      %{max_bytes: max} when is_integer(max) and max > 0 ->
        %{max_files: @max_files, max_bytes: max}

      _ ->
        nil
    end
  end

  @doc """
  The home's checks before a request is claimed: a message names files only
  for this computer, while its store runs, at most #{@max_files} and each
  once.
  """
  @spec admit(map(), map()) :: :ok | {:error, term()}
  def admit(_scope, req) when not is_map_key(req, "attach_ids"), do: :ok

  def admit(scope, %{"attach_ids" => ids}) do
    cond do
      Map.has_key?(scope, :peer) or offer(scope.opts) == nil ->
        {:error, :attachments_unsupported}

      length(ids) > @max_files ->
        invalid("A message carries up to #{@max_files} files. Remove some and send again.")

      Enum.uniq(ids) != ids ->
        invalid("This message names the same file twice. Remove the copy and send again.")

      true ->
        :ok
    end
  end

  @doc """
  Copy and check every file `req` names for a turn of `agent`, each into
  the turn's own folder in `copies_dir/1`. Every copy and the folder are
  removed again on a refusal. A harness that says nothing of the pictures it
  takes (`c:FermixCore.Coding.Harness.image_limits/0`) takes no file, so none is
  copied for it.
  """
  @spec take(map(), map(), String.t()) :: {:ok, taken() | nil} | {:error, term()}
  def take(_scope, req, _agent) when not is_map_key(req, "attach_ids"), do: {:ok, nil}

  def take(scope, req, agent) do
    with :ok <- admit(scope, req),
         true <- Harnesses.can?(agent, :image_limits),
         %{copy: copy} when is_function(copy, 1) <- Keyword.get(scope.opts, :attachments),
         {:ok, place} <- folder(scope.opts) do
      collect(req["attach_ids"], copy, agent, place)
    else
      {:error, _} = error -> error
      _ -> {:error, :attachments_unsupported}
    end
  end

  # A folder of the turn's own, named at random. It is new, so the links on the way to it are
  # those on the way to the folder it is made in.
  defp folder(opts) do
    copies = copies_dir(opts)
    name = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    with {:ok, real} <- PathPolicy.resolve_links(copies),
         :ok <- File.mkdir(Path.join(copies, name)) do
      {:ok, %{dir: Path.join(copies, name), real: Path.join(real, name)}}
    else
      {:error, reason} -> {:error, {:attachment_copy_failed, {:folder, reason}}}
    end
  end

  defp collect(ids, copy, agent, %{dir: dir} = place) do
    taken =
      Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, files} ->
        case copied(copy, id) do
          {:ok, file} -> placed(file, dir, files)
          {:error, reason} -> {:halt, {:error, reason, files}}
        end
      end)

    case taken do
      {:ok, files} -> checked(Map.put(place, :files, Enum.reverse(files)), agent)
      {:error, reason, files} -> refuse(Map.put(place, :files, files), reason)
    end
  end

  # The store's copy moves into the turn's folder under its own name, or is
  # removed.
  defp placed(file, dir, files) do
    named = Path.join(dir, unique(stored_name(file), files))

    case File.rename(file.path, named) do
      :ok ->
        {:cont, {:ok, [%{file | path: named} | files]}}

      {:error, reason} ->
        :ok = remove(file.path)
        {:halt, {:error, {:attachment_copy_failed, reason}, files}}
    end
  end

  defp checked(%{files: files} = taken, agent) do
    case fits(files, agent) do
      :ok ->
        {:ok, %{taken | files: Enum.map(files, &Map.take(&1, [:path, :name, :size, :image]))}}

      {:error, reason} ->
        refuse(taken, reason)
    end
  end

  defp refuse(taken, reason) do
    :ok = release(taken)
    {:error, reason}
  end

  defp copied(copy, id) do
    case copy.(id) do
      {:ok, %{path: "/" <> _} = stored} -> classify(stored)
      {:ok, _} -> {:error, {:attachment_copy_failed, :no_path}}
      {:error, :unknown_attachment} -> {:error, :attachment_missing}
      {:error, :store_not_running} -> {:error, :attachments_unsupported}
      {:error, reason} -> {:error, {:attachment_copy_failed, reason}}
    end
  catch
    :exit, reason -> {:error, {:attachment_copy_failed, {:exit, reason}}}
  end

  # A copy the store made that cannot be taken is removed where it lies.
  defp classify(%{path: path} = stored) do
    raw = clean(stored[:file_name])
    file = %{path: path, name: name(raw), raw: raw, size: 0, image: nil}

    case read(file) do
      {:ok, file} ->
        {:ok, file}

      {:error, reason} ->
        :ok = remove(path)
        {:error, reason}
    end
  end

  defp read(%{path: path} = file) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         file = %{file | size: size},
         {:ok, head} <- head(path) do
      picture(file, head)
    else
      _ -> {:error, {:attachment_copy_failed, :unreadable}}
    end
  end

  defp head(path) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(io, 16) do
          data when is_binary(data) -> {:ok, data}
          _ -> {:ok, ""}
        end
      after
        File.close(io)
      end
    end
  end

  # A picture is read whole: its size and its frames are in its bytes.
  defp picture(file, head) do
    if signature(head) do
      with {:ok, bytes} <- File.read(file.path),
           {:ok, mime, dims, animated} <- sniff(bytes) do
        {:ok, Map.merge(%{file | image: mime}, %{dims: dims, animated: animated})}
      else
        _ -> {:error, unreadable(file)}
      end
    else
      {:ok, file}
    end
  end

  defp signature(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: true
  defp signature(<<0xFF, 0xD8, 0xFF, _::binary>>), do: true
  defp signature(<<"GIF8", v, "a", _::binary>>) when v in [?7, ?9], do: true
  defp signature(<<"RIFF", _::32, "WEBP", _::binary>>), do: true
  defp signature(_), do: false

  defp sniff(<<0x89, "PNG\r\n", 0x1A, "\n", _::32, "IHDR", w::32, h::32, _::binary>> = bytes),
    do: {:ok, "image/png", {w, h}, apng?(bytes)}

  defp sniff(<<0xFF, 0xD8, rest::binary>>) do
    with {:ok, dims} <- jpeg(rest), do: {:ok, "image/jpeg", dims, false}
  end

  defp sniff(<<"GIF8", _, "a", w::little-16, h::little-16, _::binary>> = bytes),
    do: {:ok, "image/gif", {w, h}, GifFrame.animated?(bytes)}

  defp sniff(<<"RIFF", _::32, "WEBP", chunk::binary>>), do: webp(chunk)
  defp sniff(_), do: :error

  # An animated PNG names its animation control before its first image data.
  defp apng?(bytes) do
    case :binary.match(bytes, "IDAT") do
      {at, _} -> :binary.match(binary_part(bytes, 0, at), "acTL") != :nomatch
      :nomatch -> false
    end
  end

  defp jpeg(<<0xFF, 0xFF, rest::binary>>), do: jpeg(<<0xFF, rest::binary>>)

  defp jpeg(<<0xFF, marker, _::16, _, h::16, w::16, _::binary>>) when marker in @sof,
    do: {:ok, {w, h}}

  defp jpeg(<<0xFF, marker, size::16, rest::binary>>)
       when marker not in [0xD8, 0xD9, 0xDA] and size >= 2 do
    case rest do
      <<_::binary-size(size - 2), more::binary>> -> jpeg(more)
      _ -> :error
    end
  end

  defp jpeg(_), do: :error

  defp webp(<<"VP8 ", _::32, _::24, 0x9D, 0x01, 0x2A, w::little-16, h::little-16, _::binary>>),
    do: {:ok, "image/webp", {Bitwise.band(w, 0x3FFF), Bitwise.band(h, 0x3FFF)}, false}

  defp webp(<<"VP8L", _::32, 0x2F, bits::little-32, _::binary>>) do
    w = Bitwise.band(bits, 0x3FFF) + 1
    h = Bitwise.band(Bitwise.bsr(bits, 14), 0x3FFF) + 1
    {:ok, "image/webp", {w, h}, false}
  end

  defp webp(<<"VP8X", _::32, flags, _::24, w::little-24, h::little-24, _::binary>>),
    do: {:ok, "image/webp", {w + 1, h + 1}, Bitwise.band(flags, 0x02) != 0}

  defp webp(_), do: :error

  # The owner's name as one plain file name: its last part, with no leading
  # dot that hides it and no character a rule reads otherwise, composed as
  # Unicode's NFC, "File" when nothing is left. An agent reads a
  # picture's type from its name, so a picture's extension is its bytes'.
  defp stored_name(%{raw: raw, image: mime}) do
    plain =
      (raw || "")
      |> String.split(["/", "\\"])
      |> List.last()
      |> :unicode.characters_to_nfc_binary()
      |> String.replace(@unruly, "_")
      |> String.replace(~r/\A[.\s]+/u, "")
      |> String.trim()

    {stem, extension} = split(plain)
    {stem, extension} = typed(stem, extension, @extensions[mime])
    {if(stem == "", do: "File", else: stem), extension}
  end

  defp split(plain) do
    extension = Path.extname(plain)

    if byte_size(extension) in 2..@extension_bytes and not String.contains?(extension, " "),
      do: {binary_part(plain, 0, byte_size(plain) - byte_size(extension)), extension},
      else: {plain, ""}
  end

  defp typed(stem, extension, nil), do: {stem, extension}

  defp typed(stem, extension, [first | _] = wanted),
    do: if(String.downcase(extension) in wanted, do: {stem, extension}, else: {stem, first})

  # A name no earlier copy of the turn has, as a file system that folds
  # case compares them: the second "notes.md" is "notes 2.md". Each name
  # tried differs, so with n earlier copies one of the first n + 1 is free.
  defp unique({stem, extension}, files) do
    used = MapSet.new(files, &String.downcase(Path.basename(&1.path)))

    1..(length(files) + 1)
    |> Enum.map(&bounded(stem, extension, if(&1 == 1, do: "", else: " #{&1}")))
    |> Enum.find(&(String.downcase(&1) not in used))
  end

  defp bounded(stem, extension, suffix) do
    room = @name_bytes - byte_size(extension) - byte_size(suffix)
    String.trim_trailing(Text.truncate_utf8(stem, room)) <> suffix <> extension
  end

  defp fits(files, agent) do
    limits = Harnesses.fetch!(agent).image_limits()
    pictures = Enum.filter(files, & &1.image)

    with :ok <- each(pictures, &fits_one(&1, agent, limits)) do
      total = pictures |> Enum.map(& &1.size) |> Enum.sum()

      if limits[:total] && total > limits.total,
        do:
          invalid(
            "These pictures are too large together for #{short_label(agent)}: it takes up to " <>
              "#{megabytes(limits.total)} of pictures in one message."
          ),
        else: :ok
    end
  end

  defp each(items, check) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case check.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp fits_one(%{animated: true} = file, agent, %{animation: false}),
    do:
      invalid(
        "#{short_label(agent)} cannot take the animation #{label(file)}. Attach a still picture instead."
      )

  defp fits_one(file, agent, %{bytes: max}) when file.size > max,
    do: too_large(file, agent, "pictures of up to #{megabytes(max)}")

  defp fits_one(%{dims: {w, h}} = file, agent, %{side: side}) when w > side or h > side,
    do: too_large(file, agent, "pictures of up to #{side} pixels a side")

  defp fits_one(_file, _agent, _limits), do: :ok

  defp too_large(file, agent, what),
    do:
      invalid("#{capital(label(file))} is too large for #{short_label(agent)}: it takes #{what}.")

  defp short_label(agent), do: Harnesses.fetch!(agent).short_label()

  defp unreadable(file),
    do:
      {:attachment_invalid,
       "Fermix could not read #{label(file, "the picture")}. Attach it again."}

  defp invalid(sentence), do: {:error, {:attachment_invalid, sentence}}

  defp label(file, nameless \\ "a picture")
  defp label(%{name: nil}, nameless), do: nameless
  defp label(%{name: name}, _nameless), do: "“#{name}”"

  defp capital(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp megabytes(bytes) do
    whole = div(bytes, 1_000_000)
    tenths = div(rem(bytes, 1_000_000), 100_000)
    if tenths == 0, do: "#{whole} MB", else: "#{whole}.#{tenths} MB"
  end

  # A client's name for its file, without anything that could break a line,
  # and the shorter one a person reads.
  defp clean(value) when is_binary(value) do
    clean =
      if String.valid?(value),
        do: value |> String.replace(~r/[\x00-\x1F\x7F]/u, " ") |> String.trim(),
        else: ""

    if clean == "", do: nil, else: clean
  end

  defp clean(_), do: nil

  defp name(nil), do: nil
  defp name(clean), do: String.slice(clean, 0, 120)

  @doc """
  The worker's `send` record. Pictures travel as the path, type and size of
  their copies (the worker reads them for an agent that takes bytes); other
  files are named after the message with the path of each copy. The same
  paths go beside the message (`files`), for the driver of a program that
  asks before it reads one: each as the message names it, and as it is with
  every link followed where that is another path, since such a program may
  ask by either.
  """
  @spec send(String.t(), taken() | nil) :: map()
  def send(text, nil), do: %{type: "send", text: text}

  def send(text, %{files: files} = taken) when is_list(files) do
    {pictures, others} = Enum.split_with(files, & &1.image)

    images = Enum.map(pictures, &%{path: &1.path, media_type: &1.image, bytes: &1.size})

    %{type: "send", text: text <> AttachedFiles.block(others)}
    |> put_any(:images, images)
    |> put_any(:files, spelled(taken))
  end

  defp spelled(%{dir: dir, real: real} = taken) do
    named = named(taken)
    if real == dir, do: named, else: named ++ Enum.map(named, &Path.join(real, Path.basename(&1)))
  end

  defp put_any(record, _key, []), do: record
  defp put_any(record, key, some), do: Map.put(record, key, some)

  @doc "What history names of a turn's files: each picture by kind, then each file by name."
  @spec shown(taken() | nil) :: [map()]
  def shown(nil), do: []

  def shown(%{files: files}) when is_list(files) do
    {pictures, others} = Enum.split_with(files, & &1.image)

    named =
      for {file, n} <- Enum.with_index(others, 1),
          do: %{kind: "file", name: file.name || "File #{n}"}

    Enum.map(pictures, fn _ -> %{kind: "picture"} end) ++ named
  end

  @doc "The copies a turn's agent reads by their paths: every one not sent as a picture."
  @spec named(taken() | nil) :: [String.t()]
  def named(nil), do: []
  def named(%{files: files}) when is_list(files), do: for(%{image: nil, path: p} <- files, do: p)

  @doc """
  The folder the home's media store copies a message's files into, under
  this computer's Fermix home (`opts[:home]`): the media store's
  `<home>/mobile` root, its `materialized` folder.
  """
  @spec copies_dir(keyword()) :: String.t()
  def copies_dir(opts) when is_list(opts),
    do:
      Path.join([
        Keyword.get_lazy(opts, :home, &ConfigStore.fermix_home/0),
        "mobile",
        "materialized"
      ])

  @doc "Remove a turn's copies and their folder. One already gone is not an error."
  @spec release(taken() | nil) :: :ok
  def release(nil), do: :ok

  def release(%{dir: "/" <> _ = dir, files: files}) when is_list(files) do
    Enum.each(files, fn %{path: "/" <> _ = path} -> :ok = remove(path) end)

    case File.rmdir(dir) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error("Cannot remove a Code attachment folder: #{inspect(reason)}")
    end
  end

  defp remove(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> Logger.error("Cannot remove a Code attachment copy: #{inspect(reason)}")
    end
  end
end
