defmodule FermixCoding.Stream do
  @moduledoc """
  Bounded, line-oriented native codecs. Keep the unprojected frame and
  request handles in this VM. Only typed events can cross the private pipe.

  A launch names the module that speaks with its program (`driver`), so no list of
  them is kept here. Any module of this application that is a driver
  (`FermixCoding.Driver`) is taken, and no other name is.
  """
  alias FermixCoding.Driver

  # One control from the engine, and one native line as the history reader
  # bounds it. A longer native line is skipped, and the driver says what shows
  # in its place.
  @frame 4_194_304
  @line_cap 16_777_216
  @typedoc "Why a turn ends on what its program wrote: the driver's word, or a line that is no JSON object."
  @type error :: Driver.error() | {:unreadable, binary()}
  @type t :: %{
          codec: module(),
          state: map(),
          tail: iodata(),
          size: non_neg_integer(),
          skipping: boolean()
        }

  @doc "The codec of a launch that names a driver, nil for one whose lines go through as they are."
  @spec new(map()) :: {:ok, t() | nil} | {:error, String.t()}
  def new(%{"driver" => name, "mode" => mode} = spec) when mode in ["interactive", "account"] do
    codec = driver(name)

    if codec && (mode == "interactive" or reads?(codec)),
      do: {:ok, %{codec: codec, state: codec.new(spec), tail: [], size: 0, skipping: false}},
      else: {:error, "invalid_launch"}
  end

  def new(spec) when is_map(spec) and is_map_key(spec, "driver"), do: {:error, "invalid_launch"}
  def new(spec) when is_map(spec), do: {:ok, nil}

  # Looked for among the modules there are, so a name from the pipe makes no atom and
  # nothing that is no driver is called.
  defp driver(name) do
    :fermix_coding
    |> Application.spec(:modules)
    |> Enum.find(&(Atom.to_string(&1) == name and driver?(&1)))
  end

  defp driver?(module) do
    behaviours = module.module_info(:attributes) |> Keyword.get_values(:behaviour)
    Driver in List.flatten(behaviours)
  end

  # Which drivers read with no turn (`c:FermixCoding.Driver.reads?/0`).
  defp reads?(codec), do: function_exported?(codec, :reads?, 0) and codec.reads?()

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

  @doc "What the driver still had to say of the turn when its CLI ended or is made to."
  @spec exited(t()) :: {:ok, t(), [Driver.action()]} | {:error, Driver.error()}
  def exited(%{codec: codec} = s) do
    with {:ok, next, actions} <- codec.exited(s.state), do: {:ok, %{s | state: next}, actions}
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
    with true <- Path.type(path) == :absolute and (limit == :infinity or size <= limit),
         {:ok, %File.Stat{type: :regular, size: ^size}} <- File.lstat(path),
         {:ok, bytes} when byte_size(bytes) == size <- File.read(path) do
      {:ok, %{"media_type" => type, "data" => Base.encode64(bytes)}}
    else
      _ -> {:error, :input_failed}
    end
  end

  defp picture(_, _limit), do: {:error, :invalid_control}

  @spec output(t(), binary()) :: {:ok, t(), [Driver.action()]} | {:error, error()}
  def output(%{skipping: true} = s, data) when is_binary(data) do
    case :binary.split(data, "\n") do
      [_inside] ->
        {:ok, s, []}

      [_end, rest] ->
        with {:ok, state, shown} <- s.codec.oversized(s.state),
             {:ok, next, actions} <- output(%{s | state: state, skipping: false}, rest),
             do: {:ok, next, shown ++ actions}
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

  defp decode(s, lines, partial) do
    batch =
      Enum.reduce_while(lines, {:ok, s.state, []}, fn line, acc -> step(s.codec, line, acc) end)

    with {:ok, next, actions} <- batch,
         do: {:ok, grow(%{s | state: next}, partial), Enum.reverse(actions)}
  end

  defp step(_codec, "", acc), do: {:cont, acc}

  defp step(codec, line, {:ok, state, out}) do
    case read(codec, line, state) do
      {:ok, next, actions} -> {:cont, {:ok, next, Enum.reverse(actions, out)}}
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  defp read(codec, line, state) when byte_size(line) > @line_cap, do: codec.oversized(state)

  # Every program here speaks JSON objects, so a line that is none is no driver's to read.
  defp read(codec, line, state) do
    case object(line) do
      {:ok, msg} -> codec.native(state, msg)
      :error -> {:error, {:unreadable, line}}
    end
  end

  defp message(bytes) when byte_size(bytes) <= @frame do
    with :error <- object(bytes), do: {:error, :invalid_native_frame}
  end

  defp message(_), do: {:error, :frame_limit}

  defp object(bytes) do
    case Jason.decode(bytes, strings: :copy) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> :error
    end
  end
end
