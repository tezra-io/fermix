defmodule FermixTestSupport.ClaudePluginCli do
  @moduledoc """
  A stand-in for the `claude plugin` commands. It keeps no plugins: it writes
  each command down in its home and answers what the test told it to.
  """

  @version "1.0.0-c0123"
  @id "fermix-approvals@fermix-approvals"

  # Each command is a line of `calls`. It answers as `<its verb>` in its home
  # says, whose first line is the exit code, and has no words of its own. A list
  # that waits as `list-after-<verb>` is the answer from that command on.
  @claude ~S"""
  #!/bin/sh
  set -eu
  printf '%s\n' "$*" >> "$HOME/calls"
  case "$2" in marketplace) verb="$2-$3" ;; *) verb=$2 ;; esac
  if [ -e "$HOME/hang" ]; then
    [ ! -s "$HOME/hang" ] || exec curl --silent --noproxy '*' "$(cat "$HOME/hang")"
    exec sleep 600
  fi
  echo 'invented words for a person at a terminal' >&2
  if [ -e "$HOME/list-after-$verb" ]; then mv "$HOME/list-after-$verb" "$HOME/list"; fi
  [ -e "$HOME/$verb" ] || { echo '{"outcome":"ok"}'; exit 0; }
  tail -n +2 "$HOME/$verb"
  exit "$(head -n 1 "$HOME/$verb")"
  """

  @doc "Puts it in `home`, which it must be started with as its own, and names it."
  @spec install!(Path.t()) :: Path.t()
  def install!(home) when is_binary(home) do
    path = Path.join(home, "claude")
    File.write!(path, @claude)
    File.chmod!(path, 0o700)
    path
  end

  @doc "Every command it was given, in order."
  @spec calls(Path.t()) :: [String.t()]
  def calls(home) when is_binary(home) do
    case File.read(Path.join(home, "calls")) do
      {:ok, lines} -> String.split(lines, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc "What it answers `verb` with (`list`, `marketplace-add`), as text or as JSON."
  @spec answers(Path.t(), String.t(), non_neg_integer(), term()) :: :ok
  def answers(home, verb, exit, answer) when is_binary(home) and is_binary(verb) do
    answer = if is_binary(answer), do: answer, else: Jason.encode!(answer)
    File.write!(Path.join(home, verb), "#{exit}\n#{answer}\n")
  end

  @doc "What it lists once it was told `verb`."
  @spec lists_after(Path.t(), String.t(), [map()]) :: :ok
  def lists_after(home, verb, rows) when is_binary(verb) and is_list(rows),
    do: answers(home, "list-after-" <> verb, 0, rows)

  @doc "Every command after this one never ends."
  @spec hang(Path.t()) :: :ok
  def hang(home) when is_binary(home), do: File.write!(Path.join(home, "hang"), "")

  @doc """
  As `hang/1`, and each such command stays connected to the socket this answers,
  of the caller's: it hangs once it is accepted there, and has ended once that
  connection is closed.
  """
  @spec hang_seen(Path.t()) :: :gen_tcp.socket()
  def hang_seen(home) when is_binary(home) do
    {:ok, seen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(seen)
    File.write!(Path.join(home, "hang"), "http://127.0.0.1:#{port}/")
    seen
  end

  @doc "Commands answer again."
  @spec hang_no_more(Path.t()) :: :ok
  def hang_no_more(home) when is_binary(home),
    do: File.rename!(Path.join(home, "hang"), Path.join(home, "hung"))

  @doc "The version `row/1` lists."
  @spec version() :: String.t()
  def version, do: @version

  @doc "A line of its list, as Claude Code lists this plugin."
  @spec row(map()) :: map()
  def row(changed) when is_map(changed),
    do: Map.merge(%{id: @id, scope: "user", enabled: true, version: @version}, changed)
end
