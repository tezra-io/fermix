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
  # or a provider frame or engine control the worker cannot take, a refused
  # frame on the word for the check it failed (`FermixCoding.Driver.refused/2`).
  @failures ~w(signed_out authentication_required external_writer held_elsewhere forbidden rate_limited
               quota context_full sandbox_unavailable model_unavailable provider_busy
               incompatible binding_mismatch unexpected_turn unsupported_decision
               resume_unconfirmed input_failed invalid_event timeout not_compacted
               not_rewound files_not_restored files_partly_restored folders_unconfirmed native_error)

  # The word `reason/1` gives a turn or a run the worker ended without the
  # provider's own outcome, from the worker's exit.
  @reasons ~w(output_limit incomplete_result subscriber_stalled timeout cleanup_unconfirmed) ++
             Map.keys(@exits)

  # The vendor's own words for a failure travel as one line of at most this
  # many bytes: the type is Fermix's, the words are the vendor's.
  @vendor_bytes 500
  # Which check a driver failed travels as one line of at most this many
  # bytes, in Fermix's own words, for the engine's log alone.
  @detail_bytes 200
  # The end of what a program itself wrote, as read, each invalid byte replaced by
  # three. It is more than an app is sent, since the engine hides the keys in it
  # before it cuts, and a key cut in two is none it would know (`last_words/2`).
  @tail_bytes 4_096
  @tail_max 3 * @tail_bytes
  @dropped ~r/\p{Cf}/u
  @breaks ~r/[\s\p{Cc}\x{2028}\x{2029}]+/u

  # A control the provider no longer takes, and the word for why. The turn
  # runs on: an answer to a request already resolved or withdrawn, a steer
  # or an interrupt while no native turn runs that would take it, the name a
  # new session sent its CLI, which the CLI refused, the title it asked its
  # CLI for, which the CLI did not make, the stop of one step's task, which
  # the CLI did not stop, a change of the session's goal, which the CLI did
  # not make, or the pause of that goal which goes with a Stop.
  @rejections %{
    "answer" => "already_resolved",
    "steer" => "not_steerable",
    "interrupt" => "not_running",
    "rename" => "rename_refused",
    "title" => "title_refused",
    "stop_step" => "not_stopped",
    "goal" => "goal_unchanged",
    "goal_stop" => "goal_not_paused"
  }

  # Several of these can be on their way at once, so what is said of one names
  # it by the `ref` the engine gave it.
  @named ~w(steer stop_step goal)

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
  for it when it gave any (`vendor_message/1`), and the driver's `detail`
  when it refused a frame: which check failed and what arrived in which
  stage, never the provider's words (`failure_detail/1`). A code the worker
  does not name is `native_error`.
  """
  @spec failure(atom(), term(), term()) :: map()
  def failure(code, words \\ nil, detail \\ nil) when is_atom(code) do
    name = Atom.to_string(code)

    %{"type" => "error", "code" => if(name in @failures, do: name, else: "native_error")}
    |> put_line("vendor_message", vendor_message(words))
    |> put_line("detail", line(detail, @detail_bytes))
  end

  defp put_line(event, _key, nil), do: event
  defp put_line(event, key, line), do: Map.put(event, key, line)

  @doc "The code of an event that ends a turn, as the engine reads it."
  @spec failure_code(map()) :: {:ok, String.t()} | :error
  def failure_code(%{"type" => "error", "code" => code}) when code in @failures, do: {:ok, code}
  def failure_code(_event), do: :error

  @doc "The provider's words on an event that ends a turn, as the engine reads them, or nil."
  @spec failure_words(map()) :: String.t() | nil
  def failure_words(%{"type" => "error"} = event), do: vendor_message(event["vendor_message"])
  def failure_words(_event), do: nil

  @doc """
  Which check the worker's driver failed, on an event that ends a turn, as
  the engine reads it, or nil. Only the engine's log takes it: it is never
  an app's or the store's.
  """
  @spec failure_detail(map()) :: String.t() | nil
  def failure_detail(%{"type" => "error"} = event), do: line(event["detail"], @detail_bytes)
  def failure_detail(_event), do: nil

  # Longer than any number a person means. `Float.parse/1` raises on one no float can hold.
  @number_bytes 64

  @doc """
  What a program offers to choose from in the session it opened, on the event that binds it, as
  the engine reads it. Each thing has its `kind`, the program's own `name` for it, the `value` it
  has and the `choices` it can have, each a value and its name. Nil where the driver says nothing
  of it, as one does whose program is asked at another time, and `:error` for any other form.
  """
  @spec offer(map()) :: {:ok, [map()] | nil} | :error
  def offer(%{"type" => "bound", "offer" => offer}) when is_list(offer),
    do: if(Enum.all?(offer, &offered?/1), do: {:ok, offer}, else: :error)

  def offer(%{"type" => "bound"} = event) when not is_map_key(event, "offer"), do: {:ok, nil}
  def offer(_event), do: :error

  defp offered?(%{"kind" => kind, "name" => name, "value" => value, "choices" => choices})
       when is_binary(kind) and is_binary(name) and is_binary(value) and is_list(choices),
       do: Enum.all?(choices, &choice?/1)

  defp offered?(_entry), do: false

  defp choice?(%{"value" => value, "name" => name}), do: is_binary(value) and is_binary(name)
  defp choice?(_choice), do: false

  @doc """
  The commands and skills a program listed unasked, on the event that says they changed, as the
  engine reads it: the `name` and the `description` of each. Nil where the driver passes none
  on, as one does whose program is asked for them, and `:error` for any other form.
  """
  @spec listed(map()) :: {:ok, [map()] | nil} | :error
  def listed(%{"type" => "commands_changed", "listed" => listed}) when is_list(listed),
    do: if(Enum.all?(listed, &listed?/1), do: {:ok, listed}, else: :error)

  def listed(%{"type" => "commands_changed"} = event) when not is_map_key(event, "listed"),
    do: {:ok, nil}

  def listed(_event), do: :error

  defp listed?(%{"name" => name, "description" => text}), do: is_binary(name) and is_binary(text)
  defp listed?(_entry), do: false

  @doc """
  The number the owner typed for a field of a card that `takes` one, `:error` for a text that
  is none. The engine asks before it sends the answer, since a card is answered once, and the
  driver as it writes it.
  """
  @spec number(String.t(), String.t()) :: {:ok, number()} | :error
  def number(_takes, text) when is_binary(text) and byte_size(text) > @number_bytes, do: :error

  def number("whole_number", text) when is_binary(text),
    do: whole(text |> String.trim() |> Integer.parse())

  def number("number", text) when is_binary(text) do
    with :error <- number("whole_number", text), do: whole(text |> String.trim() |> Float.parse())
  end

  defp whole({number, ""}), do: {:ok, number}
  defp whole(_part_or_none), do: :error

  @doc """
  The event that ends a turn for a `line` of its program's output that is no
  JSON object, with the end of that line. The program wrote it for a person to
  read, so the engine shows it to one (`last_words/2`).
  """
  @spec unreadable(binary()) :: map()
  def unreadable(line) when is_binary(line) do
    size = min(byte_size(line), @tail_bytes)
    tail = binary_part(line, byte_size(line) - size, size)
    Map.put(failure(:invalid_event), "line", String.replace_invalid(tail))
  end

  @doc "The line of an event that ends a turn for it (`unreadable/1`), as the engine reads it, or nil."
  @spec failure_line(map()) :: String.t() | nil
  def failure_line(%{"type" => "error", "line" => line})
      when is_binary(line) and byte_size(line) <= @tail_max,
      do: line

  def failure_line(_event), do: nil

  @doc """
  A provider's own words for a failure as one line: format characters
  dropped, each run of whitespace or control characters one space, at most
  #{@vendor_bytes} bytes cut on a character boundary. Nil for no words.
  """
  @spec vendor_message(term()) :: String.t() | nil
  def vendor_message(text), do: line(text, @vendor_bytes)

  @doc """
  What a program wrote last before it ended without a result, as the line
  `vendor_message/1` makes of a provider's words, but for the end it keeps of
  more than fits: a program says last why it stops. `hide` takes the secrets out
  of the line while it is whole, so no cut leaves a part of one. Nil for no words.
  """
  @spec last_words(term(), (String.t() -> String.t())) :: String.t() | nil
  def last_words(text, hide) when is_function(hide, 1) do
    with line when is_binary(line) <- one_line(text),
         do: line |> hide.() |> keep_end(@vendor_bytes)
  end

  @doc "Any text of a program's as `vendor_message/1` makes one, at most `bytes` of it."
  @spec line(term(), pos_integer()) :: String.t() | nil
  def line(text, bytes) when is_integer(bytes) and bytes > 0 do
    with line when is_binary(line) <- one_line(text), do: cut(line, bytes)
  end

  defp one_line(text) when is_binary(text) do
    line = if String.valid?(text), do: folded(text), else: ""
    if line == "", do: nil, else: line
  end

  defp one_line(_text), do: nil

  defp folded(text) do
    text
    |> String.replace(@dropped, "")
    |> String.replace(@breaks, " ")
    |> String.trim()
  end

  defp cut(text, bytes) when byte_size(text) <= bytes, do: text

  # A cut inside a character drops that character's first bytes, at most three.
  defp cut(text, bytes) do
    Enum.find_value(0..3, fn drop ->
      head = binary_part(text, 0, bytes - drop)
      if String.valid?(head), do: String.trim_trailing(head)
    end)
  end

  defp keep_end(text, bytes) when byte_size(text) <= bytes, do: text

  # Here it drops that character's last bytes.
  defp keep_end(text, bytes) do
    Enum.find_value(0..3, fn drop ->
      tail = binary_part(text, byte_size(text), drop - bytes)
      if String.valid?(tail), do: String.trim_leading(tail)
    end)
  end

  @doc """
  The event saying the provider no longer takes `control`; the turn runs on.
  What is said of a steer, of the stop of one step or of a change of the goal
  names which one it is (`rejection/3`).
  """
  @spec rejection(String.t()) :: map()
  def rejection(control) when is_map_key(@rejections, control) and control not in @named,
    do: %{"type" => "rejected", "control" => control, "reason" => @rejections[control]}

  @doc """
  The event saying the provider does not take the control `ref` of its kind, with
  the provider's own `words` for it when it gave any; the turn runs on.
  """
  @spec rejection(String.t(), String.t(), term()) :: map()
  def rejection(control, ref, words \\ nil) when control in @named and is_binary(ref) do
    %{
      "type" => "rejected",
      "control" => control,
      "reason" => @rejections[control],
      "ref" => ref
    }
    |> put_line("vendor_message", vendor_message(words))
  end

  @doc "The provider's words on a rejection, as the engine reads them, or nil."
  @spec rejection_words(map()) :: String.t() | nil
  def rejection_words(%{"type" => "rejected"} = event),
    do: vendor_message(event["vendor_message"])

  @doc """
  The event saying the provider took the control `ref` of its kind. A steer
  waits for it, as until then its words are not the agent's to read, and so do
  the stop of one step and a change of the goal, which only the provider can
  say it made.
  """
  @spec acceptance(String.t(), String.t()) :: map()
  def acceptance(control, ref) when control in @named and is_binary(ref),
    do: %{"type" => "accepted", "control" => control, "ref" => ref}

  @doc """
  The event saying the provider holds steer `ref` and the agent has not read
  it. Claude Code says it at once and reads the steer after the step it is on,
  which can be minutes. Its acceptance or its rejection still follows, or its
  turn's end, which leaves it unread.
  """
  @spec queued(String.t(), String.t()) :: map()
  def queued("steer", ref) when is_binary(ref),
    do: %{"type" => "queued", "control" => "steer", "ref" => ref}

  @doc "The control a provider holds and which one it is, as the engine reads it."
  @spec queued_control(map()) :: {:ok, String.t(), String.t()} | :error
  def queued_control(%{"type" => "queued", "control" => "steer", "ref" => ref})
      when is_binary(ref),
      do: {:ok, "steer", ref}

  def queued_control(_event), do: :error

  @doc "The control of an acceptance and which one it is, as the engine reads it."
  @spec accepted(map()) :: {:ok, String.t(), String.t()} | :error
  def accepted(%{"type" => "accepted", "control" => control, "ref" => ref})
      when control in @named and is_binary(ref),
      do: {:ok, control, ref}

  def accepted(_event), do: :error

  @doc "The control and reason of a rejection, as the engine reads it, and which one it is of."
  @spec rejected(map()) :: {:ok, String.t(), String.t(), String.t() | nil} | :error
  def rejected(%{"type" => "rejected", "control" => control, "reason" => reason} = event)
      when is_map_key(@rejections, control) do
    named? = if control in @named, do: is_binary(event["ref"]), else: is_nil(event["ref"])

    if @rejections[control] == reason and named?,
      do: {:ok, control, reason, event["ref"]},
      else: :error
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
      do: {:ok, Map.merge(%{exit: code, truncated?: false}, stderr_tail(frame))}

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

  # The end of a CLI's stderr, for the engine's log of a turn and, with its keys
  # hidden, for an app (`last_words/2`).
  defp stderr_tail(%{"stderr" => text}) when is_binary(text) and byte_size(text) <= @tail_max,
    do: %{stderr: text}

  defp stderr_tail(%{"stderr_error" => posix}) when is_binary(posix) and byte_size(posix) <= 64,
    do: %{stderr_error: posix}

  defp stderr_tail(_frame), do: %{}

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
