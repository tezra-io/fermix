defmodule FermixCoding.Wire do
  @moduledoc """
  Private length-prefixed JSON between the engine and its child. A worker
  never receives a pid, an atom to intern, an Erlang term or a database.
  The OS pipe is private to the engine. Native byte chunks use Base64.
  """
  @revision 1
  @max 1_048_576
  @exits Map.new(
           ~w(cancelled cli_unavailable input_stalled port_closed invalid_input launch_failed
                    invalid_launch start_failed)a,
           &{Atom.to_string(&1), &1}
         )

  @spec max_frame() :: pos_integer()
  def max_frame, do: @max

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

  @spec exit_frame(map()) :: map()
  def exit_frame(result) when is_map(result) do
    case exit_result(result) do
      {:error, {:cleanup_unconfirmed, :invalid_exit}} ->
        %{"type" => "exit", "error" => "cleanup_unconfirmed"}

      _known ->
        Map.put(result, "type", "exit")
    end
  end

  @doc "An exit is proof of cleanup only for a known, completed worker path."
  @spec exit_result(map()) :: {:ok, map()} | {:error, term()}
  def exit_result(%{"exit" => code} = frame)
      when is_integer(code) and not is_map_key(frame, "error"),
      do: {:ok, %{exit: code, truncated?: false}}

  def exit_result(%{"error" => reason}) when is_map_key(@exits, reason),
    do: {:error, Map.fetch!(@exits, reason)}

  def exit_result(%{"error" => "output_limit"}), do: {:ok, %{exit: nil, truncated?: true}}

  def exit_result(%{"error" => "subscriber_stalled", "bytes" => n}) when is_integer(n) and n >= 0,
    do: {:error, {:subscriber_stalled, n}}

  def exit_result(%{"error" => "timeout", "timeout_ms" => n}) when is_integer(n) and n > 0,
    do: {:error, {:timeout, n}}

  def exit_result(%{"error" => "cleanup_unconfirmed"}),
    do: {:error, {:cleanup_unconfirmed, :process_group}}

  def exit_result(%{"error" => "session_lost"}),
    do: {:error, {:cleanup_unconfirmed, :session_lost}}

  def exit_result(_frame), do: {:error, {:cleanup_unconfirmed, :invalid_exit}}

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
