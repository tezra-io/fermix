defmodule FermixCore.Transcription.Local.Sidecar do
  @moduledoc """
  Port owner and codec for the `fermix-stt` sidecar.

  The wire is **NDJSON in both directions** — one JSON object per line, UTF-8,
  `\\n`-terminated — with audio riding base64 inside frames. At 16 kHz mono
  s16le that is ~43 KB/s over a local pipe, so the bandwidth a binary framing
  would save is not worth running two framing disciplines on one file
  descriptor.

  Frames the sidecar sends carry `"event"`; frames fermix sends carry `"op"`.
  The vocabulary and the sidecar's obligations are `priv/stt/PROTOCOL.md`, the
  export of this module and `FermixCore.Transcription.Local.StreamSession`; the
  fixtures beside it pin the exact bytes, and the fermix-stt repo vendors both.

  `hello` is refused on any `protocol_version` other than the one this build
  speaks — the compiled-in codec and a separately installed binary must never
  silently drift, and the version is never negotiated.

  ## What the sidecar may reach

  One process holds one language pack: it is started as
  `fermix-stt --pack <dir>` with an **empty environment**, so it holds no key,
  token or home of the daemon's. A recording reaches it over stdin like live
  sound, so it opens no file but its pack. On macOS it starts through the
  `disclaim` exec shim, so it holds none of Fermix's privacy grants, under a
  Seatbelt profile (`profile/0`) that denies everything but running its own
  binary and reading its pack and the system's libraries: no network, no other
  file, no other program. On Linux the sidecar locks itself the same way
  (Landlock and seccomp) before its hello. Both paths are symlink-resolved
  first, since the kernel matches the resolved path and a rule for another
  spelling would match nothing.

  There is no process here on purpose: the caller owns the port, so port
  messages land in the caller's mailbox. `batch/2` is a one-shot call frame
  (spawn → hello → transcribe → recording → result → shutdown); a stream is
  owned by `FermixCore.Transcription.Local.StreamSession`. Both close the port
  on every exit path.
  """

  alias FermixCore.ProcessGroup
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Timeouts
  alias FermixCore.Transcription.Local.SidecarInstaller

  @protocol_version 2

  # The port's line-reassembly window. Lines are routinely longer than this (a
  # 64 KB PCM chunk is ~87 KB of base64, a transcript can reach ~1 MB), so
  # `{:noeol, _}` fragments are the normal case, not an error case.
  @line_bytes 65_536
  # The bound on that reassembly: a line past this is a protocol error, never
  # more buffering.
  @max_line_bytes 8_388_608
  # Raw bytes per `audio` or `recording` frame, before base64.
  @audio_chunk_bytes 65_536
  # The largest recording the protocol takes.
  @max_recording_bytes 104_857_600

  @sandbox_exec "/usr/bin/sandbox-exec"
  @shim_missing_message "macOS disclaim shim is not built — rebuild fermix (mix compile) or reinstall"

  # Apple's dyld-support profile is what lets a program start under
  # `deny default` at all: without it dyld is refused the shared cache and
  # aborts. Paths travel only as the BINARY and PACK parameters.
  @profile """
  (version 1)
  (deny default)
  (import "dyld-support.sb")
  (allow process-exec (literal (param "BINARY")))
  (allow file-read* (literal (param "BINARY")) (subpath (param "PACK")))
  (allow file-read* file-map-executable (subpath "/usr/lib") (subpath "/System/Library"))
  (allow sysctl-read)
  """

  @typedoc """
  An open sidecar: its port, the child's OS pid (its own process-group id — the
  kill target for a wedged teardown), the partial line being reassembled, the
  correlation id, and how long `close/1` waits for the sidecar to exit.
  """
  @type state :: %{
          port: port() | nil,
          os_pid: pos_integer(),
          acc: binary(),
          session_id: String.t() | nil,
          shutdown_grace_ms: pos_integer()
        }

  @typedoc "What starts the sidecar: the executable and its arguments."
  @type plan :: {Path.t(), [String.t()]}

  # How long close/1 waits for the sidecar to honor the `shutdown` op before
  # SIGKILLing its process group. A healthy exit lands in milliseconds and pays
  # nothing; only a sidecar wedged in recognition burns the grace.
  @shutdown_grace_ms 500

  # How long a synchronous send waits before it offers a frame to a full pipe
  # again, within its deadline.
  @busy_retry_ms 10

  @typedoc "One decoded NDJSON frame from the sidecar."
  @type frame :: map()

  @doc "The wire protocol version this build speaks. Never negotiated."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version

  @doc "Raw PCM bytes carried per `audio` frame."
  @spec audio_chunk_bytes() :: pos_integer()
  def audio_chunk_bytes, do: @audio_chunk_bytes

  @doc "The Seatbelt profile the sidecar runs under on macOS: parameters, never a path."
  @spec profile() :: String.t()
  def profile, do: @profile

  @doc "Encodes one op map as an NDJSON line."
  @spec encode(map()) :: iodata()
  def encode(op) when is_map(op), do: [Jason.encode_to_iodata!(op), "\n"]

  @doc "Decodes one NDJSON line (the port strips the terminator) into a frame map."
  @spec decode_line(binary()) :: {:ok, frame()} | {:error, {:malformed, String.t()}}
  def decode_line(line) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, %{} = frame} -> {:ok, frame}
      {:ok, _other} -> {:error, {:malformed, preview(line)}}
      {:error, _reason} -> {:error, {:malformed, preview(line)}}
    end
  end

  @doc """
  Splits PCM into frames of at most `audio_chunk_bytes/0`. Sample alignment is
  preserved because the cap is even and callers push whole s16le samples.
  """
  @spec chunk_pcm(binary()) :: [binary()]
  def chunk_pcm(pcm) when is_binary(pcm) and byte_size(pcm) <= @audio_chunk_bytes, do: [pcm]

  def chunk_pcm(pcm) when is_binary(pcm) do
    <<head::binary-size(@audio_chunk_bytes), rest::binary>> = pcm
    [head | chunk_pcm(rest)]
  end

  @doc """
  What starts the sidecar on `os` for `pack`: through the disclaim shim and
  Seatbelt on macOS, directly elsewhere. Both paths must already be resolved.
  """
  @spec spawn_plan(Path.t(), Path.t(), {atom(), atom()}, Path.t() | nil) ::
          {:ok, plan()} | {:error, {:disclaim_shim_missing, String.t()}}
  def spawn_plan(binary, pack, os, shim) when is_binary(binary) and is_binary(pack),
    do: confine(binary, ["--pack", pack], pack, os, shim)

  @doc """
  What runs `binary args` held to `binary` and `pack`, as `spawn_plan/4` does
  for the sidecar. Public so a test can see each refusal with a system binary.
  """
  @spec confine(Path.t(), [String.t()], Path.t(), {atom(), atom()}, Path.t() | nil) ::
          {:ok, plan()} | {:error, {:disclaim_shim_missing, String.t()}}
  def confine(_binary, _args, _pack, {:unix, :darwin}, nil),
    do: {:error, {:disclaim_shim_missing, @shim_missing_message}}

  def confine(binary, args, pack, {:unix, :darwin}, shim) when is_binary(shim) do
    parameters = ["-D", "BINARY=" <> binary, "-D", "PACK=" <> pack]
    {:ok, {shim, [@sandbox_exec, "-p", @profile | parameters] ++ [binary | args]}}
  end

  def confine(binary, args, _pack, _os, _shim) when is_binary(binary) and is_list(args),
    do: {:ok, {binary, args}}

  @doc """
  Spawns the sidecar for `opts[:pack]` and completes the `hello` handshake,
  returning an open state ready for ops.

  `opts` carries the DI seams `binary_path:`, `os:` (the platform),
  `hello_timeout_ms:` and `shutdown_grace_ms:`; production callers pass only
  `pack:` and `session_id:`.
  """
  @spec open(keyword()) :: {:ok, state()} | {:error, term()}
  def open(opts) when is_list(opts) do
    pack = Keyword.fetch!(opts, :pack)

    with {:ok, binary} <- binary_path(opts),
         :ok <- ensure_binary(binary),
         {:ok, binary} <- resolve(binary),
         {:ok, pack} <- resolve(pack),
         {:ok, plan} <- spawn_plan(binary, pack, Keyword.get(opts, :os, :os.type()), shim()),
         {:ok, state} <- spawn(plan, opts) do
      handshake(state, hello_timeout(opts))
    end
  end

  @doc """
  Starts `plan` as a port with an empty environment: every variable the daemon
  has is unset for the child. `opts` gives `session_id:` and `shutdown_grace_ms:`.
  """
  @spec spawn(plan(), keyword()) :: {:ok, state()} | {:error, {:spawn_failed, Path.t()}}
  def spawn({executable, args}, opts) when is_binary(executable) and is_list(opts) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        {:line, @line_bytes},
        :use_stdio,
        :exit_status,
        :hide,
        {:args, args},
        {:env, empty_environment()}
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    {:ok,
     %{
       port: port,
       os_pid: os_pid,
       acc: "",
       session_id: Keyword.get(opts, :session_id),
       shutdown_grace_ms: Keyword.get(opts, :shutdown_grace_ms, @shutdown_grace_ms)
     }}
  rescue
    # A present but non-executable file: Port.open refuses with ArgumentError.
    ArgumentError -> {:error, {:spawn_failed, executable}}
  end

  @doc "The hello/stream-start deadline, honoring the `hello_timeout_ms:` test seam."
  @spec hello_timeout(keyword()) :: pos_integer()
  def hello_timeout(opts) when is_list(opts),
    do: Keyword.get(opts, :hello_timeout_ms, Timeouts.stt_sidecar_hello())

  @doc "The `stream_end` → `stream_done` flush deadline, honoring the `flush_timeout_ms:` test seam."
  @spec flush_timeout(keyword()) :: pos_integer()
  def flush_timeout(opts) when is_list(opts),
    do: Keyword.get(opts, :flush_timeout_ms, Timeouts.stt_sidecar_flush())

  @doc """
  Offers one op frame and never waits: `:busy` when the sidecar's input is full
  and the frame was not taken, `{:error, :closed}` once the sidecar is gone. A
  sidecar that stops reading can therefore never suspend its owner, whose own
  bounds decide what a full input means.
  """
  @spec send_op(state(), map()) :: :ok | :busy | {:error, :closed}
  def send_op(%{port: nil}, _op), do: {:error, :closed}

  def send_op(%{port: port}, op) when is_map(op) do
    if Port.command(port, encode(op), [:nosuspend]), do: :ok, else: :busy
  rescue
    # Port.command raises once the port is closed — the sidecar is gone.
    ArgumentError -> {:error, :closed}
  end

  @doc """
  Sends one op frame, offering it again while the sidecar's input is full, until
  `deadline` (monotonic milliseconds): `{:error, :busy}` if it is full still.
  """
  @spec send_by(state(), map(), integer()) :: :ok | {:error, :busy | :closed}
  def send_by(state, op, deadline) when is_map(op) and is_integer(deadline) do
    case send_op(state, op) do
      :ok -> :ok
      :busy -> send_again_by(state, op, deadline)
      {:error, :closed} -> {:error, :closed}
    end
  end

  defp send_again_by(state, op, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :busy}
    else
      Process.sleep(@busy_retry_ms)
      send_by(state, op, deadline)
    end
  end

  @doc """
  The port ended with no exit status, which an owner that traps exits hears as
  its EXIT: a write met a closed pipe (`:epipe`). The sidecar closed its input
  but may still run, so its group is killed. Returns the reason to report.
  """
  @spec exited(state(), term()) :: {:sidecar_exit, term()}
  def exited(%{os_pid: os_pid}, reason) do
    ProcessGroup.signal(os_pid, :sigkill)
    {:sidecar_exit, reason}
  end

  @doc """
  Why a port that a send found closed ended. A write that meets a closed pipe is
  taken, and the port's end reaches the owner later, so a send after it finds
  the port gone first. What the port left in the mailbox says why: its exit
  status, the sidecar gone; or its EXIT for an owner that traps exits, or
  nothing, and the group is killed (`exited/2`). Returns the reason and the
  state with no port.
  """
  @spec closed(state()) :: {{:sidecar_exit, term()}, state()}
  def closed(%{port: port} = state) do
    reason =
      receive do
        {^port, {:exit_status, status}} -> {:sidecar_exit, status}
        {:EXIT, ^port, why} -> exited(state, why)
      after
        0 -> exited(state, :closed)
      end

    {reason, %{state | port: nil}}
  end

  @doc """
  Folds one `{:data, _}` payload from the port into the state, reassembling
  `{:noeol, _}` fragments until a whole line is available.
  """
  @spec handle_data(state(), {:eol | :noeol, binary()}) ::
          {:line, frame(), state()} | {:partial, state()} | {:error, term(), state()}
  def handle_data(state, {:eol, chunk}) when is_binary(chunk) do
    case accumulate(state.acc, chunk) do
      {:ok, line} -> decode_into(state, line)
      {:error, reason} -> {:error, reason, %{state | acc: ""}}
    end
  end

  def handle_data(state, {:noeol, chunk}) when is_binary(chunk) do
    case accumulate(state.acc, chunk) do
      {:ok, acc} -> {:partial, %{state | acc: acc}}
      {:error, reason} -> {:error, reason, %{state | acc: ""}}
    end
  end

  @doc """
  Blocks until the next whole frame arrives, the sidecar exits, or `timeout_ms`
  elapses. Used on the synchronous paths (handshake, batch, stream start); a
  running stream reads its port messages through `handle_data/2` instead.
  """
  @spec await(state(), pos_integer(), atom()) ::
          {:ok, frame(), state()} | {:error, term(), state()}
  def await(state, timeout_ms, name)
      when is_integer(timeout_ms) and timeout_ms > 0 and is_atom(name) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    receive_line(state, deadline, name, timeout_ms)
  end

  @doc "The terminal reason carried by an `error` event."
  @spec error_reason(frame()) :: {:sidecar_error, String.t(), String.t()}
  def error_reason(frame) when is_map(frame) do
    {:sidecar_error, string(Map.get(frame, "code"), "internal"),
     string(Map.get(frame, "message"), "")}
  end

  @doc """
  Asks the sidecar to exit and proves it gone. Idempotent.

  A healthy sidecar honors the `shutdown` op within milliseconds and its
  `exit_status` is observed while the port is still attached. One that is
  wedged in recognition reads neither the op nor the port's EOF, so after
  `@shutdown_grace_ms` its process group is SIGKILLed — Port.close alone only
  closes the pipe and would orphan the child with the pack resident (rule 4:
  own resources on every path). `:esrch` on an already-gone group is silent
  success.
  """
  @spec close(state()) :: :ok
  def close(%{port: nil}), do: :ok

  # `Port.info/1` is nil once the port is closed, so a second close (terminal
  # then terminate) neither waits the grace again nor signals a pid that died
  # long enough ago to have been recycled.
  def close(%{port: port} = state) do
    if Port.info(port), do: shut_down(state), else: :ok
  end

  # A full input takes no `shutdown`: the grace runs out and the group is killed.
  defp shut_down(%{port: port, os_pid: os_pid} = state) do
    _ = send_op(state, %{"op" => "shutdown"})
    graceful? = await_exit(port, state.shutdown_grace_ms)
    port_close(port)
    unless graceful?, do: ProcessGroup.signal(os_pid, :sigkill)
    flush(port)
    :ok
  end

  # A `shutdown` written to a sidecar whose input is closed fails with EPIPE,
  # and the port exits with that reason and no exit status. To an owner that
  # traps exits, that EXIT ends the wait too, as not graceful: a closed input
  # does not prove the sidecar gone, so its group is still killed.
  defp await_exit(port, grace_ms) do
    receive do
      {^port, {:exit_status, _status}} -> true
      {:EXIT, ^port, _reason} -> false
    after
      grace_ms -> false
    end
  end

  @doc """
  One whole recording in `opts[:language]`: spawn, handshake, send its bytes,
  await the transcript, shut down. The recording is checked before anything
  starts, and the port is closed on every exit path, a timeout or a sidecar
  crash included.

  The port belongs to a process of its own that traps exits, and the caller
  waits for its answer: a sidecar that dies while the recording is still being
  written ends its port with `:epipe`, which is then an error tuple here and
  never an exit of a caller that traps nothing. That process ends within the
  batch deadline and the shutdown grace, so the wait does too.
  """
  @spec batch(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def batch(path, opts) when is_binary(path) and is_list(opts) do
    language = Keyword.fetch!(opts, :language)

    with {:ok, bytes} <- recording_size(path) do
      owned(fn -> open_and_run(path, bytes, language, opts) end)
    end
  end

  defp open_and_run(path, bytes, language, opts) do
    with {:ok, state} <- open(opts), do: run_batch(state, path, bytes, language, opts)
  end

  defp owned(work) do
    caller = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:sensitive, true)
        Process.flag(:trap_exit, true)
        send(caller, {self(), work.()})
      end)

    receive do
      {^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, {:batch_crashed, reason}}
    end
  end

  defp recording_size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: 0}} -> {:error, :empty_recording}
      {:ok, %File.Stat{type: :regular, size: size}} -> sized(size)
      {:ok, %File.Stat{type: type}} -> {:error, {:recording_unreadable, type}}
      {:error, reason} -> {:error, {:recording_unreadable, reason}}
    end
  end

  defp sized(size) when size > @max_recording_bytes,
    do: {:error, {:recording_too_large, size, @max_recording_bytes}}

  defp sized(size), do: {:ok, size}

  # One deadline covers the whole recording: sending it, which a sidecar that
  # stops reading would otherwise hold forever, and waiting for its words.
  defp run_batch(state, path, bytes, language, opts) do
    budget = batch_timeout(opts)
    deadline = System.monotonic_time(:millisecond) + budget
    op = %{"op" => "transcribe", "id" => "b1", "language" => language, "bytes" => bytes}

    with :ok <- send_by(state, op, deadline),
         :ok <- send_recording(state, path, deadline) do
      await_result(state, deadline, budget)
    else
      {:error, :closed} -> closed_batch(state)
      {:error, :busy} -> finish_batch(state, {:error, batch_expired(state, budget)})
      {:error, reason} -> finish_batch(state, {:error, reason})
    end
  end

  # Read in the caller, a frame at a time, so a long recording is never whole
  # in memory twice; the file is closed on every path.
  defp send_recording(state, path, deadline) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          send_frames(state, file, deadline)
        after
          File.close(file)
        end

      {:error, reason} ->
        {:error, {:recording_unreadable, reason}}
    end
  end

  defp send_frames(state, file, deadline) do
    case :file.read(file, @audio_chunk_bytes) do
      {:ok, data} -> send_frame(state, file, data, deadline)
      :eof -> :ok
      {:error, reason} -> {:error, {:recording_unreadable, reason}}
    end
  end

  defp send_frame(state, file, data, deadline) do
    op = %{"op" => "recording", "id" => "b1", "data" => Base.encode64(data)}

    case send_by(state, op, deadline) do
      :ok -> send_frames(state, file, deadline)
      {:error, reason} -> {:error, reason}
    end
  end

  defp batch_expired(state, budget), do: timeout_reason(state, :stt_sidecar_batch, budget)

  defp await_result(state, deadline, budget) do
    case receive_line(state, deadline, :stt_sidecar_batch, budget) do
      {:ok, %{"event" => "result", "text" => text}, state} when is_binary(text) ->
        finish_batch(state, {:ok, text})

      {:ok, %{"event" => "error"} = frame, state} ->
        finish_batch(state, {:error, error_reason(frame)})

      {:ok, frame, state} ->
        finish_batch(state, {:error, {:protocol_error, {:unexpected_event, event_name(frame)}}})

      {:error, reason, state} ->
        finish_batch(state, {:error, reason})
    end
  end

  defp closed_batch(state) do
    {reason, state} = closed(state)
    finish_batch(state, {:error, reason})
  end

  defp finish_batch(state, result) do
    close(state)
    result
  end

  defp handshake(state, timeout_ms) do
    case await(state, timeout_ms, :stt_sidecar_hello) do
      {:ok, %{"event" => "hello", "protocol_version" => @protocol_version}, state} ->
        {:ok, state}

      {:ok, %{"event" => "hello", "protocol_version" => theirs}, state} ->
        refuse(state, {:protocol_mismatch, %{fermix: @protocol_version, sidecar: theirs}})

      {:ok, frame, state} ->
        refuse(state, {:protocol_error, {:hello_expected, event_name(frame)}})

      {:error, reason, state} ->
        refuse(state, reason)
    end
  end

  defp refuse(state, reason) do
    close(state)
    {:error, reason}
  end

  defp receive_line(state, deadline, name, budget_ms) do
    remaining = deadline - System.monotonic_time(:millisecond)

    case remaining > 0 do
      true -> receive_data(state, deadline, name, budget_ms, remaining)
      false -> {:error, timeout_reason(state, name, budget_ms), state}
    end
  end

  defp receive_data(%{port: port} = state, deadline, name, budget_ms, remaining) do
    receive do
      {^port, {:data, data}} ->
        continue(handle_data(state, data), deadline, name, budget_ms)

      {^port, {:exit_status, status}} ->
        {:error, {:sidecar_exit, status}, %{state | port: nil}}

      {:EXIT, ^port, reason} ->
        {:error, exited(state, reason), %{state | port: nil}}
    after
      remaining -> {:error, timeout_reason(state, name, budget_ms), state}
    end
  end

  defp continue({:line, frame, state}, _deadline, _name, _budget_ms), do: {:ok, frame, state}

  defp continue({:error, reason, state}, _deadline, _name, _budget_ms),
    do: {:error, reason, state}

  defp continue({:partial, state}, deadline, name, budget_ms),
    do: receive_line(state, deadline, name, budget_ms)

  defp timeout_reason(state, name, ms) do
    {:error, reason} = Timeouts.expired(name, ms, %{session_id: state.session_id})
    reason
  end

  defp accumulate(acc, chunk) do
    next = acc <> chunk

    case byte_size(next) > @max_line_bytes do
      true -> {:error, {:protocol_error, {:line_too_long, byte_size(next)}}}
      false -> {:ok, next}
    end
  end

  defp decode_into(state, line) do
    case decode_line(line) do
      {:ok, frame} ->
        {:line, frame, %{state | acc: ""}}

      {:error, {:malformed, detail}} ->
        {:error, {:protocol_error, {:malformed, detail}}, %{state | acc: ""}}
    end
  end

  # The port's env option adds to the daemon's environment; naming every
  # variable the daemon has, unset, leaves the child none.
  defp empty_environment do
    Enum.map(System.get_env(), fn {name, _value} -> {String.to_charlist(name), false} end)
  end

  defp ensure_binary(path) do
    if File.regular?(path), do: :ok, else: {:error, {:sidecar_missing, path}}
  end

  defp resolve(path) do
    case PathPolicy.resolve_links(path) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, reason} -> {:error, {:unresolvable_path, path, reason}}
    end
  end

  defp binary_path(opts) do
    case Keyword.fetch(opts, :binary_path) do
      {:ok, path} -> {:ok, path}
      :error -> SidecarInstaller.binary_path()
    end
  end

  defp shim do
    path = Application.app_dir(:fermix_nif, "priv/disclaim")
    if File.regular?(path), do: path, else: nil
  end

  defp batch_timeout(opts), do: Keyword.get(opts, :batch_timeout_ms, Timeouts.stt_sidecar_batch())

  defp port_close(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp flush(port) do
    receive do
      {^port, _anything} -> flush(port)
    after
      0 -> :ok
    end
  end

  defp event_name(frame), do: Map.get(frame, "event")

  defp string(value, _default) when is_binary(value), do: value
  defp string(_value, default), do: default

  defp preview(line), do: binary_part(line, 0, min(byte_size(line), 120))
end
