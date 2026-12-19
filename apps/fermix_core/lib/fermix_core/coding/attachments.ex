defmodule FermixCore.Coding.Attachments do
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

  The copies belong to the turn: the store's own file is shared, durable and
  can be evicted, so it is never handed out. They are removed when the turn
  ends or is refused (`release/1`). The attach id itself stays valid as long
  as the store keeps it, so a later message can name the same file again.
  """

  require Logger

  alias FermixCore.Attachments.GifFrame
  alias FermixCore.Setup.ConfigStore

  @max_files 8
  @block "\n\nAttached files:\n"
  @attaching ~w(start build continue fork)
  @agents %{"claude" => "Claude", "codex" => "Codex"}
  @extensions %{
    "image/png" => ".png",
    "image/jpeg" => ".jpg",
    "image/gif" => ".gif",
    "image/webp" => ".webp"
  }
  @sof [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]

  @type file :: %{
          path: String.t(),
          name: String.t() | nil,
          size: non_neg_integer(),
          image: String.t() | nil
        }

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
  for this computer, while its store runs, for a turn that sends a message,
  at most #{@max_files} and each once.
  """
  @spec admit(map(), map()) :: :ok | {:error, term()}
  def admit(_scope, req) when not is_map_key(req, "attach_ids"), do: :ok

  def admit(scope, %{"intent" => intent, "attach_ids" => ids}) do
    cond do
      intent not in @attaching or Map.has_key?(scope, :peer) or offer(scope.opts) == nil ->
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
  Copy and check every file `req` names for a turn of `agent`. Every copy is
  removed again on a refusal.
  """
  @spec take(map(), map(), String.t()) :: {:ok, [file()] | nil} | {:error, term()}
  def take(_scope, req, _agent) when not is_map_key(req, "attach_ids"), do: {:ok, nil}

  def take(scope, req, agent) do
    with :ok <- admit(scope, req),
         %{copy: copy} when is_function(copy, 1) <- Keyword.get(scope.opts, :attachments) do
      collect(req["attach_ids"], copy, agent)
    else
      {:error, _} = error -> error
      _ -> {:error, :attachments_unsupported}
    end
  end

  defp collect(ids, copy, agent) do
    taken =
      Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, files} ->
        case copied(copy, id) do
          {:ok, file} -> {:cont, {:ok, [file | files]}}
          {:error, reason, file} -> {:halt, {:error, reason, [file | files]}}
          {:error, reason} -> {:halt, {:error, reason, files}}
        end
      end)

    case taken do
      {:ok, files} -> checked(Enum.reverse(files), agent)
      {:error, reason, files} -> refuse(files, reason)
    end
  end

  defp checked(files, agent) do
    case fits(files, agent) do
      :ok -> {:ok, Enum.map(files, &Map.take(&1, [:path, :name, :size, :image]))}
      {:error, reason} -> refuse(files, reason)
    end
  end

  defp refuse(files, reason) do
    :ok = release(files)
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

  defp classify(%{path: path} = stored) do
    file = %{path: path, name: name(stored[:file_name]), size: 0, image: nil}

    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         file = %{file | size: size},
         {:ok, head} <- head(path) do
      picture(file, head)
    else
      _ -> {:error, {:attachment_copy_failed, :unreadable}, file}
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
           {:ok, mime, dims, animated} <- sniff(bytes),
           {:ok, path} <- extension(file.path, mime) do
        {:ok, Map.merge(%{file | path: path, image: mime}, %{dims: dims, animated: animated})}
      else
        _ -> {:error, unreadable(file), file}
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

  # An agent reads a picture's type from its name, so the copy is named for
  # its bytes.
  defp extension(path, mime) do
    wanted = @extensions[mime]

    if String.downcase(Path.extname(path)) == wanted do
      {:ok, path}
    else
      named = Path.rootname(path) <> wanted

      case File.rename(path, named) do
        :ok -> {:ok, named}
        {:error, _} = error -> error
      end
    end
  end

  defp fits(files, agent) do
    limits = limits(agent)
    pictures = Enum.filter(files, & &1.image)

    with :ok <- each(pictures, &fits_one(&1, agent, limits)) do
      total = pictures |> Enum.map(& &1.size) |> Enum.sum()

      if limits[:total] && total > limits.total,
        do:
          invalid(
            "These pictures are too large together for #{@agents[agent]}: it takes up to " <>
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
        "#{@agents[agent]} cannot take the animation #{label(file)}. Attach a still picture instead."
      )

  defp fits_one(file, agent, %{bytes: max}) when file.size > max,
    do: too_large(file, agent, "pictures of up to #{megabytes(max)}")

  defp fits_one(%{dims: {w, h}} = file, agent, %{side: side}) when w > side or h > side,
    do: too_large(file, agent, "pictures of up to #{side} pixels a side")

  defp fits_one(_file, _agent, _limits), do: :ok

  defp too_large(file, agent, what),
    do: invalid("#{capital(label(file))} is too large for #{@agents[agent]}: it takes #{what}.")

  defp limits("claude"), do: FermixCoding.Claude.image_limits()
  defp limits("codex"), do: FermixCoding.Codex.image_limits()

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

  # A client's name for its file, without anything that could break a line.
  defp name(value) when is_binary(value) do
    clean =
      if String.valid?(value),
        do: value |> String.replace(~r/[\x00-\x1F\x7F]/u, " ") |> String.trim(),
        else: ""

    if clean == "", do: nil, else: String.slice(clean, 0, 120)
  end

  defp name(_), do: nil

  @doc """
  The worker's `send` record. Pictures travel as the path, type and size of
  their copies (the worker reads them for an agent that takes bytes); other
  files are named after the message with the path of each copy.
  """
  @spec send(String.t(), [file()] | nil) :: map()
  def send(text, nil), do: %{type: "send", text: text}

  def send(text, files) when is_list(files) do
    {pictures, others} = Enum.split_with(files, & &1.image)

    images = Enum.map(pictures, &%{path: &1.path, media_type: &1.image, bytes: &1.size})
    record = %{type: "send", text: text <> block(others)}
    if images == [], do: record, else: Map.put(record, :images, images)
  end

  defp block([]), do: ""

  defp block(files) do
    lines =
      files
      |> Enum.with_index(1)
      |> Enum.map(fn {file, n} -> "- #{file.name || "File #{n}"}: #{file.path}" end)

    @block <> Enum.join(lines, "\n")
  end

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

  @doc """
  The owner's words and the file names of the block `send/2` added after
  them, read back from history. The block is Fermix's own only when every
  line names a copy directly in `copies`, the folder copies are made in;
  otherwise, or with no folder known, the text is the owner's as it stands.
  """
  @spec detach(String.t(), String.t() | nil) :: {String.t(), [String.t()]}
  def detach(text, nil) when is_binary(text), do: {text, []}

  def detach(text, "/" <> _ = copies) when is_binary(text) do
    with [_ | _] = found <- :binary.matches(text, @block),
         {at, size} = List.last(found),
         lines = String.split(binary_part(text, at + size, byte_size(text) - at - size), "\n"),
         names = Enum.map(lines, &copy_name(&1, ": " <> copies <> "/")),
         false <- nil in names do
      {binary_part(text, 0, at), names}
    else
      _ -> {text, []}
    end
  end

  defp copy_name("- " <> line, separator) do
    with [_ | _] = found <- :binary.matches(line, separator),
         {at, size} = List.last(found),
         name = binary_part(line, 0, at),
         file = binary_part(line, at + size, byte_size(line) - at - size),
         true <- name != "" and file != "" and not String.contains?(file, "/") do
      name
    else
      _ -> nil
    end
  end

  defp copy_name(_line, _separator), do: nil

  @doc "Remove a turn's copies. A copy already gone is not an error."
  @spec release([file()] | nil) :: :ok
  def release(nil), do: :ok

  def release(files) when is_list(files) do
    Enum.each(files, fn %{path: "/" <> _ = path} ->
      case File.rm(path) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Logger.error("Cannot remove a Code attachment copy: #{inspect(reason)}")
      end
    end)
  end
end
