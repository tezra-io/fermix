defmodule FermixCoding.Stream do
  @moduledoc """
  Bounded, line-oriented native codecs. Keep the unprojected frame and
  request handles in this VM. Only typed events can cross the private pipe.
  """
  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCoding.Driver

  @frame 4_194_304
  @type t :: %{codec: module(), state: map(), tail: binary()}

  @spec new(map()) :: t() | nil
  def new(%{"driver" => "claude", "vendor" => "claude", "mode" => "interactive"} = spec),
    do: %{codec: Claude, state: Claude.new(spec), tail: ""}

  def new(%{"driver" => "codex", "vendor" => "codex", "mode" => "interactive"} = spec),
    do: %{codec: Codex, state: Codex.new(spec), tail: ""}

  def new(spec) when is_map(spec) and not is_map_key(spec, "driver"), do: nil

  @spec control(t(), binary()) :: {:ok, t(), [Driver.action()]} | {:error, atom()}
  def control(%{codec: codec} = s, data) when is_binary(data) and byte_size(data) <= @frame do
    with {:ok, cmd} <- message(data),
         {:ok, cmd} <- pictures(codec, cmd),
         {:ok, next, actions} <- codec.control(s.state, cmd) do
      {:ok, %{s | state: next}, actions}
    end
  end

  @doc "Hands a control the driver scheduled with `{:after, ms, control}` back to it."
  @spec expired(t(), map()) :: {:ok, t(), [Driver.action()]} | {:error, atom()}
  def expired(%{codec: codec} = s, control) when is_map(control) do
    with {:ok, next, actions} <- codec.control(s.state, control),
         do: {:ok, %{s | state: next}, actions}
  end

  # Claude takes a picture's bytes inline. A picture is larger than the
  # engine's frame bound, so the engine names its stored copy and the bytes
  # are read here, next to the agent.
  defp pictures(Claude, %{"type" => "send", "images" => entries} = cmd) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, read} ->
      case picture(entry) do
        {:ok, image} -> {:cont, {:ok, [image | read]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, %{cmd | "images" => Enum.reverse(read)}}
      error -> error
    end
  end

  defp pictures(_codec, cmd), do: {:ok, cmd}

  defp picture(%{"path" => path, "media_type" => type, "bytes" => size})
       when is_binary(path) and is_binary(type) and is_integer(size) and size > 0 do
    with true <- Path.type(path) == :absolute and size <= Claude.image_limits().bytes,
         {:ok, %File.Stat{type: :regular, size: ^size}} <- File.lstat(path),
         {:ok, bytes} when byte_size(bytes) == size <- File.read(path) do
      {:ok, %{"media_type" => type, "data" => Base.encode64(bytes)}}
    else
      _ -> {:error, :input_failed}
    end
  end

  defp picture(_), do: {:error, :invalid_control}

  @spec output(t(), binary()) :: {:ok, t(), [Driver.action()]} | {:error, atom()}
  def output(%{tail: tail} = s, data) when is_binary(data) do
    {partial, lines} = :binary.split(tail <> data, "\n", [:global]) |> List.pop_at(-1)

    if byte_size(partial) <= @frame and length(lines) <= 8192 do
      decode(s, lines, :binary.copy(partial))
    else
      {:error, :frame_limit}
    end
  end

  defp decode(s, lines, partial) do
    batch =
      Enum.reduce_while(lines, {:ok, s.state, []}, fn line, acc -> step(s.codec, line, acc) end)

    with {:ok, next, actions} <- batch,
         do: {:ok, %{s | state: next, tail: partial}, Enum.reverse(actions)}
  end

  defp step(_codec, "", acc), do: {:cont, acc}

  defp step(codec, line, {:ok, state, out}) do
    with {:ok, msg} <- message(line),
         {:ok, next, actions} <- codec.native(state, msg) do
      {:cont, {:ok, next, Enum.reverse(actions, out)}}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  defp message(bytes) when byte_size(bytes) <= @frame do
    case Jason.decode(bytes, strings: :copy) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_native_frame}
    end
  end

  defp message(_), do: {:error, :frame_limit}
end
