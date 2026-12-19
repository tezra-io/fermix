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
                    invalid_launch start_failed unsupported_platform)a,
           &{Atom.to_string(&1), &1}
         )

  # What ends a turn as the worker reports it: the provider's own failure,
  # or a provider frame or engine control the worker cannot take.
  @failures ~w(signed_out authentication_required external_writer forbidden rate_limited
               quota context_full sandbox_unavailable model_unavailable provider_busy
               incompatible permission_denied unsupported_decision input_failed native_error)

  # The word `reason/1` gives a turn or a run the worker ended without the
  # provider's own outcome, from the worker's exit.
  @reasons ~w(output_limit incomplete_result subscriber_stalled timeout cleanup_unconfirmed) ++
             Map.keys(@exits)

  # The vendor's own words for a failure travel as one line of at most this
  # many bytes: the type is Fermix's, the words are the vendor's.
  @vendor_bytes 500
  @dropped ~r/\p{Cf}/u
  @breaks ~r/[\s\p{Cc}\x{2028}\x{2029}]+/u

  # A control the provider no longer takes, and the word for why. The turn
  # runs on: an answer to a request already resolved or withdrawn, a steer
  # or an interrupt while no native turn runs that would take it.
  @rejections %{
    "answer" => "already_resolved",
    "steer" => "not_steerable",
    "interrupt" => "not_running"
  }

  # How the worker opens a CLI: an interactive Code session, a one-shot
  # run, or one of the two setup reads, a version probe and an account check.
  @modes ~w(interactive one_shot probe account)
  @setup_modes ~w(probe account)

  @doc "Every mode a launch can name."
  @spec modes() :: [String.t(), ...]
  def modes, do: @modes

  @doc "The setup reads: launch modes with no Code turn and no reservation behind them."
  @spec setup_modes() :: [String.t(), ...]
  def setup_modes, do: @setup_modes

  @spec max_frame() :: pos_integer()
  def max_frame, do: @max

  @doc "Every failure the worker reports as the end of a turn (`failure/2`)."
  @spec failures() :: [String.t(), ...]
  def failures, do: @failures

  @doc """
  Every word `reason/1` gives for the worker's own exit. The engine's own
  word for a worker it lost passes through `reason/1` as it came.
  """
  @spec reasons() :: [String.t(), ...]
  def reasons, do: @reasons

  @doc """
  The event that ends a turn for `code`, with the provider's own `words`
  for it when it gave any (`vendor_message/1`). A code the worker does not
  name is `native_error`.
  """
  @spec failure(atom(), term()) :: map()
  def failure(code, words \\ nil) when is_atom(code) do
    name = Atom.to_string(code)
    event = %{"type" => "error", "code" => if(name in @failures, do: name, else: "native_error")}

    case vendor_message(words) do
      nil -> event
      line -> Map.put(event, "vendor_message", line)
    end
  end

  @doc "The code of an event that ends a turn, as the engine reads it."
  @spec failure_code(map()) :: {:ok, String.t()} | :error
  def failure_code(%{"type" => "error", "code" => code}) when code in @failures, do: {:ok, code}
  def failure_code(_event), do: :error

  @doc "The provider's words on an event that ends a turn, as the engine reads them, or nil."
  @spec failure_words(map()) :: String.t() | nil
  def failure_words(%{"type" => "error"} = event), do: vendor_message(event["vendor_message"])
  def failure_words(_event), do: nil

  @doc """
  A provider's own words for a failure as one line: format characters
  dropped, each run of whitespace or control characters one space, at most
  #{@vendor_bytes} bytes cut on a character boundary. Nil for no words.
  """
  @spec vendor_message(term()) :: String.t() | nil
  def vendor_message(text) when is_binary(text) do
    line = if String.valid?(text), do: one_line(text), else: ""
    if line == "", do: nil, else: line
  end

  def vendor_message(_text), do: nil

  defp one_line(text) do
    text
    |> String.replace(@dropped, "")
    |> String.replace(@breaks, " ")
    |> String.trim()
    |> cut()
  end

  defp cut(text) when byte_size(text) <= @vendor_bytes, do: text

  # A cut inside a character drops that character's first bytes, at most three.
  defp cut(text) do
    Enum.find_value(0..3, fn drop ->
      head = binary_part(text, 0, @vendor_bytes - drop)
      if String.valid?(head), do: String.trim_trailing(head)
    end)
  end

  @doc "The event saying the provider no longer takes `control`; the turn runs on."
  @spec rejection(String.t()) :: map()
  def rejection(control) when is_map_key(@rejections, control),
    do: %{"type" => "rejected", "control" => control, "reason" => @rejections[control]}

  @doc """
  The event saying the provider took `control`. Only a steer waits for it:
  until then the owner's words are not the agent's to read.
  """
  @spec acceptance(String.t()) :: map()
  def acceptance("steer"), do: %{"type" => "accepted", "control" => "steer"}

  @doc "The control of an acceptance, as the engine reads it."
  @spec accepted(map()) :: {:ok, String.t()} | :error
  def accepted(%{"type" => "accepted", "control" => "steer"}), do: {:ok, "steer"}
  def accepted(_event), do: :error

  @doc "The control and reason of a rejection, as the engine reads it."
  @spec rejected(map()) :: {:ok, String.t(), String.t()} | :error
  def rejected(%{"type" => "rejected", "control" => control, "reason" => reason})
      when is_map_key(@rejections, control) do
    if @rejections[control] == reason, do: {:ok, control, reason}, else: :error
  end

  def rejected(_event), do: :error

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
      do: {:ok, Map.merge(%{exit: code, truncated?: false}, last_words(frame))}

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

  # The tail of an interactive CLI's stderr, for the engine's local log only:
  # at most 4 KiB as read, each invalid byte replaced by three.
  defp last_words(%{"stderr" => text}) when is_binary(text) and byte_size(text) <= 12_288,
    do: %{stderr: text}

  defp last_words(%{"stderr_error" => posix}) when is_binary(posix) and byte_size(posix) <= 64,
    do: %{stderr_error: posix}

  defp last_words(_frame), do: %{}

  @doc """
  The word a turn or a run records when its operation ended without the
  provider's own outcome: a CLI that closed without a result, a stall, a
  limit, an unconfirmed cleanup, or the engine's word for a worker it lost.
  """
  @spec reason({:ok, map()} | {:error, atom() | {atom(), term()}}) :: String.t()
  def reason({:ok, %{truncated?: true}}), do: "output_limit"
  def reason({:ok, %{exit: _}}), do: "incomplete_result"

  def reason({:error, {kind, _}})
      when kind in [:subscriber_stalled, :timeout, :cleanup_unconfirmed],
      do: Atom.to_string(kind)

  def reason({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)

  @doc "Port options remove the parent's environment including provider secrets."
  @spec environment(map()) :: [{charlist(), charlist() | false}]
  def environment(env) when is_map(env) do
    remove =
      for key <- Map.keys(System.get_env()),
          not Map.has_key?(env, key),
          do: {String.to_charlist(key), false}

    Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end) ++ remove
  end

  @spec command(String.t(), [String.t()], {atom(), atom()}) ::
          {:ok, String.t(), [String.t()]} | {:error, :unsupported_platform}
  def command(program, args, os \\ :os.type()) when is_binary(program) and is_list(args) do
    case os do
      {:unix, :darwin} ->
        {:ok, Application.app_dir(:fermix_nif, "priv/disclaim"), [program | args]}

      {:unix, :linux} ->
        {:ok, program, args}

      _other ->
        {:error, :unsupported_platform}
    end
  end
end
