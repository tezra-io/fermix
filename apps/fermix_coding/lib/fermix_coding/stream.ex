defmodule FermixCoding.Stream do
  @moduledoc """
  Bounded, line-oriented native codecs. Keep the unprojected frame and
  request handles in this VM. Only typed events can cross the private pipe.
  """
  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCoding.Driver

  # One control from the engine, and one native line as the history reader
  # bounds it. A longer native line is skipped and becomes a gap.
  @frame 4_194_304
  @line_cap 16_777_216
  @type t :: %{
          codec: module(),
          state: map(),
          tail: iodata(),
          size: non_neg_integer(),
          skipping: boolean()
        }

  @spec new(map()) :: t() | nil
  def new(%{"driver" => "claude", "vendor" => "claude", "mode" => "interactive"} = spec),
    do: %{codec: Claude, state: Claude.new(spec), tail: [], size: 0, skipping: false}

  def new(%{"driver" => "codex", "vendor" => "codex", "mode" => "interactive"} = spec),
    do: %{codec: Codex, state: Codex.new(spec), tail: [], size: 0, skipping: false}

  def new(spec) when is_map(spec) and not is_map_key(spec, "driver"), do: nil

  @spec control(t(), binary()) :: {:ok, t(), [Driver.action()]} | {:error, Driver.error()}
  def control(%{codec: codec} = s, data) when is_binary(data) and byte_size(data) <= @frame do
    with {:ok, cmd} <- message(data),
         {:ok, cmd} <- pictures(codec, cmd),
         {:ok, next, actions} <- codec.control(s.state, cmd) do
      {:ok, %{s | state: next}, actions}
    end
  end

  @doc "Hands a control the driver scheduled with `{:after, ms, control}` back to it."
  @spec expired(t(), map()) :: {:ok, t(), [Driver.action()]} | {:error, Driver.error()}
  def expired(%{codec: codec} = s, control) when is_map(control) do
    with {:ok, next, actions} <- codec.control(s.state, control),
         do: {:ok, %{s | state: next}, actions}
  end

  # A provider that takes a picture's bytes inline gets them read here, next
  # to the agent: a picture is larger than the engine's frame bound, so the
  # engine names its stored copy.
  defp pictures(codec, %{"type" => "send", "images" => entries} = cmd) when is_list(entries) do
    case codec.inline_picture_bytes() do
      nil -> {:ok, cmd}
      limit -> inline(cmd, entries, limit)
    end
  end

  defp pictures(_codec, cmd), do: {:ok, cmd}

  defp inline(cmd, entries, limit) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, read} ->
      case picture(entry, limit) do
        {:ok, image} -> {:cont, {:ok, [image | read]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, %{cmd | "images" => Enum.reverse(read)}}
      error -> error
    end
  end

  defp picture(%{"path" => path, "media_type" => type, "bytes" => size}, limit)
       when is_binary(path) and is_binary(type) and is_integer(size) and size > 0 do
    with true <- Path.type(path) == :absolute and size <= limit,
         {:ok, %File.Stat{type: :regular, size: ^size}} <- File.lstat(path),
         {:ok, bytes} when byte_size(bytes) == size <- File.read(path) do
      {:ok, %{"media_type" => type, "data" => Base.encode64(bytes)}}
    else
      _ -> {:error, :input_failed}
    end
  end

  defp picture(_, _limit), do: {:error, :invalid_control}

  @spec output(t(), binary()) :: {:ok, t(), [Driver.action()]} | {:error, Driver.error()}
  def output(%{skipping: true} = s, data) when is_binary(data) do
    case :binary.split(data, "\n") do
      [_inside] ->
        {:ok, s, []}

      [_end, rest] ->
        with {:ok, next, actions} <- output(%{s | skipping: false}, rest),
             do: {:ok, next, [gap() | actions]}
    end
  end

  # A line still open is kept as received, so a long one is copied once.
  def output(s, data) when is_binary(data) do
    if :binary.match(data, "\n") == :nomatch,
      do: {:ok, grow(s, data), []},
      else: lines(s, IO.iodata_to_binary([s.tail, data]))
  end

  defp lines(s, data) do
    {partial, lines} = :binary.split(data, "\n", [:global]) |> List.pop_at(-1)

    if length(lines) <= 8192 do
      decode(%{s | tail: [], size: 0}, lines, :binary.copy(partial))
    else
      {:error, :frame_limit}
    end
  end

  defp grow(%{size: size} = s, data) when size + byte_size(data) > @line_cap,
    do: %{s | tail: [], size: 0, skipping: true}

  defp grow(s, data), do: %{s | tail: [s.tail, data], size: s.size + byte_size(data)}

  # A gap is an item like any other, kept by its kind and ID. The line it
  # stands for was never read, so its ID is its own: history names the same
  # place by where it lies in the transcript, which the stream cannot know.
  defp gap, do: Driver.item("gap", %{"reason" => "item_too_large", "item_id" => Driver.token()})

  defp decode(s, lines, partial) do
    batch =
      Enum.reduce_while(lines, {:ok, s.state, []}, fn line, acc -> step(s.codec, line, acc) end)

    with {:ok, next, actions} <- batch,
         do: {:ok, grow(%{s | state: next}, partial), Enum.reverse(actions)}
  end

  defp step(_codec, "", acc), do: {:cont, acc}

  defp step(_codec, line, {:ok, state, out}) when byte_size(line) > @line_cap,
    do: {:cont, {:ok, state, [gap() | out]}}

  defp step(codec, line, {:ok, state, out}) do
    with {:ok, msg} <- native_message(line),
         {:ok, next, actions} <- codec.native(state, msg) do
      {:cont, {:ok, next, Enum.reverse(actions, out)}}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  defp message(bytes) when byte_size(bytes) <= @frame, do: native_message(bytes)
  defp message(_), do: {:error, :frame_limit}

  defp native_message(bytes) do
    case Jason.decode(bytes, strings: :copy) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_native_frame}
    end
  end
end
