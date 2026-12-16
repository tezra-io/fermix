defmodule FermixCoding.Wire do
  @moduledoc """
  Private length-prefixed JSON between the engine and its child. A worker
  never receives a pid, an atom to intern, an Erlang term or a database.
  The OS pipe is private to the engine. Native byte chunks use Base64.
  """
  @revision 1
  @max 1_048_576

  @spec encode(map()) :: {:ok, binary()} | {:error, atom()}
  def encode(message) when is_map(message) do
    case Jason.encode(Map.put(message, "v", @revision)) do
      {:ok, data} when byte_size(data) <= @max -> {:ok, data}
      {:ok, _} -> {:error, :frame_too_large}
      {:error, _} -> {:error, :invalid_frame}
    end
  end

  @spec decode(term()) :: {:ok, map()} | {:error, atom()}
  def decode(data) when is_binary(data) and byte_size(data) <= @max do
    case Jason.decode(data) do
      {:ok, %{"v" => @revision, "type" => type, "generation" => g} = msg}
      when is_binary(type) and is_binary(g) and byte_size(g) in 1..128 ->
        {:ok, msg}

      _ ->
        {:error, :invalid_frame}
    end
  end

  def decode(_data), do: {:error, :invalid_frame}

  @spec send_frame(port(), map()) :: :ok | {:error, atom()}
  def send_frame(port, frame) when is_port(port) and is_map(frame) do
    with {:ok, data} <- encode(frame) do
      if :erlang.port_command(port, data, [:nosuspend]), do: :ok, else: {:error, :backpressure}
    end
  rescue
    ArgumentError -> {:error, :port_closed}
  end

  @doc "Port options remove the parent's environment including provider secrets."
  @spec environment(map()) :: [{charlist(), charlist() | false}]
  def environment(env) when is_map(env) do
    remove =
      for key <- Map.keys(System.get_env()),
          not Map.has_key?(env, key),
          do: {String.to_charlist(key), false}

    Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end) ++ remove
  end

  @spec command(String.t(), [String.t()]) :: {String.t(), [String.t()]}
  def command(program, args) when is_binary(program) and is_list(args) do
    case :os.type() do
      {:unix, :darwin} -> {Application.app_dir(:fermix_nif, "priv/disclaim"), [program | args]}
      {:unix, :linux} -> {program, args}
    end
  end
end
