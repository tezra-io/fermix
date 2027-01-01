defmodule FermixCore.Coding.Executor.ClaudeTerminalPlugin do
  @moduledoc """
  The Claude Code plugin by which a session the owner runs in a terminal asks
  Fermix for an approval too. It has one hook, on `PermissionRequest`, that runs
  one script, `ask`: the script sends what Claude Code says to the terminal door
  (`TerminalDoor`) and prints what the door answers.

  Printing nothing leaves the terminal's own question as it was, so the script
  prints nothing and succeeds whenever it cannot ask: the session is one Fermix
  started (`Harness.Env.mark/0`), the door is shut, or the call fails.

  Each Fermix home of the account has a script of its own there, and Claude Code
  may take an answer only once every one it started has ended. So the script that
  is given a decision prints it and then ends the `curl` of every other that asks
  the same, whose script then says nothing. They know each other by what Claude
  Code says, which is the same text for all: its checksum is in a header of the
  call, and so in the list of processes. Of two calls with the same words Claude
  Code asks for the second once the first is decided, so none of its scripts is
  there yet.

  The script, the plugin and the marketplace Claude Code takes it from are files
  under `device/`, which stays on this computer. Claude Code reads a plugin of a
  marketplace that is a folder where it lies, so `plugin/hooks/hooks.json` and
  `ask` in this home are what every session of the account runs: an edit of the
  hook from a session's next start, one of the script from its next question.
  Claude Code also copies the plugin as it installs it and records its version.
  That copy is not what runs, and the record says only which plugin was there at
  the last install (`version/1`).

  The plugin and the marketplace are named by profile, as keychain items are
  (`SecretWriter.scoped_prefix/1`), so a second profile on one account has a
  plugin of its own. Two homes on one profile share the name, and `status/1`
  tells them apart.

  Installing, removing and asking after it is Claude Code's own command, run as
  every other `claude` the engine runs. No file of Claude Code's is written here.
  """

  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Coding.Executor.TerminalDoorRouter
  alias FermixCore.CommandRunner
  alias FermixCore.Harness.Env
  alias FermixCore.Harness.Vendors
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.SocketPath
  alias Jason.OrderedObject

  # How long an approval may wait for a person: the hook's limit, which Claude
  # Code ends the script at, and the call's.
  @answer_s 12 * 60 * 60
  # One command of Claude Code's own about its plugins.
  @command_ms 30_000
  # The list names every plugin of the account.
  @output_bytes 1_048_576
  # What `curl` prints is the decision, so the script calls the system's own by
  # its path: one looked up could be a program of the same name put before it.
  @curl "/usr/bin/curl"
  @curl_ms 10_000
  @plugin_dir "plugin"
  @says "Ask Fermix for an approval too, beside the question in the terminal."
  @plain_profile ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/

  @type reason ::
          :cli_unavailable
          | {:curl_unavailable, Path.t()}
          | {:curl_failed, Path.t(), term()}
          | {:curl_without_unix_sockets, Path.t()}
          | {:unquotable_path, Path.t()}
          | SocketPath.refusal()
          | {:file, Path.t(), File.posix()}
          | {:command_failed,
             %{command: String.t(), code: String.t() | nil, words: String.t() | nil}}
          | {:timed_out, String.t()}
          | {:unreadable_answer, String.t()}
          | term()

  @typedoc """
  What Claude Code says of the plugin for every session of the account.

  `standing`:

    * `:elsewhere`: it reads a plugin of this name from another folder than this
      home's, so another Fermix home's, whatever else is true of it.
    * `:unloadable`: it has the plugin and cannot load it, which its own list
      still calls enabled. `words` are its reasons: a folder that is gone, or a
      manifest or a hook it cannot read.
    * `:enabled`, `:disabled`: as its list says. It loads none that is off, so it
      finds nothing wrong with one. Nor does it say that `hooks.json` or `ask` is
      gone: the plugin stays enabled without either.
    * `:absent`: it has none.

  `version` is the one recorded at the last install. `folder` is where the plugin
  is read from, named even when only that folder is gone. Once the marketplace's
  is gone none is named, so whose plugin it was is not known.
  """
  @type status :: %{
          standing: :enabled | :disabled | :unloadable | :elsewhere | :absent,
          version: String.t() | nil,
          folder: Path.t() | nil,
          words: String.t() | nil
        }

  @doc """
  The one name of the plugin and of its marketplace: `fermix-approvals`, or
  `fermix-<profile>-approvals` for a named profile. Claude Code takes lowercase
  words joined by `-`, so a profile written otherwise is spelled that way with
  a mark of its own spelling, which keeps two such profiles apart.
  """
  @spec name(keyword()) :: String.t()
  def name(opts \\ []) when is_list(opts) do
    case SecretWriter.scoped_prefix(opts) do
      "fermix" -> "fermix-approvals"
      "fermix:" <> profile -> "fermix-#{slug(profile)}-approvals"
    end
  end

  defp slug(profile) do
    if profile =~ @plain_profile, do: profile, else: spelled(profile)
  end

  defp spelled(profile) do
    mark = :sha256 |> :crypto.hash(profile) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    words = Regex.scan(~r/[a-z0-9]+/, String.downcase(profile))
    Enum.join(List.flatten(words) ++ [mark], "-")
  end

  @doc "How long a request may wait for a person, in seconds, before Claude Code ends it."
  @spec answer_s() :: pos_integer()
  def answer_s, do: @answer_s

  @doc "The folder of the marketplace, under the Fermix home (`:fermix_home`, else this engine's)."
  @spec dir(keyword()) :: Path.t()
  def dir(opts \\ []) when is_list(opts),
    do: Path.expand(Path.join([fermix_home(opts), "device", "claude_terminal_plugin"]))

  defp fermix_home(opts), do: Keyword.get_lazy(opts, :fermix_home, &ConfigStore.fermix_home/0)

  @doc """
  The version `write/1` gives the plugin of this home: another one whenever its
  manifest or its hook changes. A record of any other version is an install of
  something else than what is written now, and `install/1` brings it up to date.
  """
  @spec version(keyword()) :: String.t()
  def version(opts \\ []) when is_list(opts) do
    contents = [json(object(manifest(name(opts)))), json(hooks(ask_path(opts)))]
    mark = :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    # The letter keeps a mark of digits alone, with a zero before them, a version.
    "1.0.0-c" <> mark
  end

  defp ask_path(opts), do: Path.join(dir(opts), "ask")

  @doc """
  Writes the script, the plugin and the marketplace, each whole or not at all,
  over what is there, for a home whose door can listen (`SocketPath`). The script
  calls the system's own `curl` (`:curl` names another), which must be one that
  can call a socket file.

  One writer at a time: a file is written as `part`, beside the plugin and not in
  it, and moved to its place. A write that is killed leaves that one file at most,
  which the next write replaces.
  """
  @spec write(keyword()) :: {:ok, Path.t()} | {:error, reason()}
  def write(opts \\ []) when is_list(opts) do
    root = dir(opts)
    socket = TerminalDoor.socket_path(fermix_home(opts))
    curl = Keyword.get(opts, :curl, @curl)

    with :ok <- quotable([curl, socket, ask_path(opts)]),
         :ok <- SocketPath.check(socket),
         :ok <- calls_sockets(curl, opts),
         :ok <- write_all(root, files(opts, script(curl, socket))) do
      {:ok, root}
    end
  end

  # Each path is held between single quotes, in the script or in the hook, so one
  # of its own would change what runs. A line break or another control character
  # is refused with it, and so is `${`, which Claude Code replaces in a hook's
  # command before any shell reads the quotes.
  defp quotable(paths) do
    case Enum.find(paths, &(not String.valid?(&1) or &1 =~ ~r/[[:cntrl:]']|\$\{/)) do
      nil -> :ok
      path -> {:error, {:unquotable_path, path}}
    end
  end

  defp calls_sockets(curl, opts) do
    supervised = Keyword.get(opts, :supervised, true)
    run = [supervised: supervised, stderr: :discard, timeout_ms: @curl_ms]

    case CommandRunner.run(curl, ["--disable", "--version"], run) do
      {:ok, %{exit: 0, stdout: stdout}} -> socket_feature(curl, stdout)
      {:ok, %{exit: code}} -> {:error, {:curl_failed, curl, {:exit, code}}}
      {:error, {:executable_not_found, _path}} -> {:error, {:curl_unavailable, curl}}
      {:error, reason} -> {:error, {:curl_failed, curl, reason}}
    end
  end

  defp socket_feature(curl, stdout) do
    if stdout =~ ~r/^Features:.* UnixSockets\b/m,
      do: :ok,
      else: {:error, {:curl_without_unix_sockets, curl}}
  end

  # The marketplace names the plugin, whose hook names the script, so they are
  # written the other way round. The script's folder is the one `part` is in.
  defp write_all(root, files) do
    Enum.reduce_while(files, :ok, fn {path, contents, mode}, :ok ->
      case write_file(Path.join(root, path), Path.join(root, "part"), contents, mode) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp write_file(path, part, contents, mode) do
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- File.write(part, contents),
         :ok <- File.chmod(part, mode),
         :ok <- File.rename(part, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(part)
        {:error, {:file, path, reason}}
    end
  end

  defp files(opts, script) do
    name = name(opts)
    plugin = object(manifest(name) ++ [version: version(opts)])
    listed = object(name: name, source: "./" <> @plugin_dir, description: @says)
    owner = object(name: "Fermix")
    marketplace = object(name: name, owner: owner, description: @says, plugins: [listed])

    [
      {"ask", script, 0o700},
      {Path.join(@plugin_dir, "hooks/hooks.json"), json(hooks(ask_path(opts))), 0o600},
      {Path.join(@plugin_dir, ".claude-plugin/plugin.json"), json(plugin), 0o600},
      {".claude-plugin/marketplace.json", json(marketplace), 0o600}
    ]
  end

  defp manifest(name), do: [name: name, description: @says, author: object(name: "Fermix")]

  # Claude Code runs the command in a shell.
  defp hooks(ask_path) do
    ask = object(type: "command", command: "'#{ask_path}'", timeout: @answer_s)
    object(hooks: object(PermissionRequest: [object(matcher: "*", hooks: [ask])]))
  end

  # A map's keys come in another order in another run of the engine, and the
  # version is made from this text.
  defp object(pairs), do: OrderedObject.new(pairs)

  defp json(value), do: Jason.encode!(value, pretty: true) <> "\n"

  # `--disable`, which curl hears only as its first option, leaves the owner's
  # own curl settings out. `--fail` makes a refusal a failure, but not an answer
  # that sends elsewhere, so the status is read too: what is printed is a
  # decision, and only a 200 is the door's. `{}` is its word for no decision, and
  # ends no other home's script: a folder may be allowed in that home alone.
  defp script(curl, socket) do
    """
    #!/bin/sh
    # Written by Fermix. Asks it for the approval Claude Code is asking for here.
    # No output leaves the question to this terminal.
    [ -z "${#{Env.mark_name()}:-}" ] || exit 0
    # A shell may say of a call that was ended that it was.
    exec 2>/dev/null
    request=$(cat)
    mark="Fermix-Request: $(printf '%s' "$request" | /usr/bin/cksum)" || exit 0
    answer=$(printf '%s' "$request" | '#{curl}' --disable --header "$mark" \\
      --unix-socket '#{socket}' --fail --silent --max-time #{@answer_s} \\
      --header 'Content-Type: application/json' --write-out '%{http_code}' --data-binary @- \\
      http://localhost#{TerminalDoorRouter.path()}) || exit 0
    case "$answer" in
      '{}200') printf '{}' ;;
      *200)
        printf '%s' "${answer%200}"
        # Ends the other Fermix scripts that ask this: Claude Code may wait for them all.
        /usr/bin/pkill -f "$mark"
        ;;
    esac
    exit 0
    """
  end

  @doc """
  Writes the files, then has Claude Code take the marketplace, install the
  plugin for every session of the account, and bring one it already had to this
  version, which an install alone leaves at the old one. Doing it again is safe,
  and turns on a plugin the owner turned off. It takes the plugin over from
  another home that has it (`status/1`). When a later command fails the
  marketplace stays known to Claude Code, which `remove/1` undoes.
  """
  @spec install(keyword()) :: {:ok, :installed} | {:error, reason()}
  def install(opts \\ []) when is_list(opts) do
    id = id(opts)

    with {:ok, exe} <- Vendors.binary("claude", opts),
         {:ok, root} <- write(opts),
         {:ok, _} <- plugin(exe, ["marketplace", "add", root], opts),
         {:ok, _} <- plugin(exe, ["install", id, "--scope", "user"], opts),
         {:ok, _} <- plugin(exe, ["update", id, "--scope", "user"], opts) do
      {:ok, :installed}
    end
  end

  @doc """
  Has Claude Code forget the marketplace, which uninstalls the plugin.
  `:absent` when it knew of none. The files stay: a session that is open keeps
  the hook it started with, and a script that is gone is an error it shows. The
  marketplace goes by its name alone, so where `status/1` says `:elsewhere` this
  removes another home's.
  """
  @spec remove(keyword()) :: {:ok, :removed | :absent} | {:error, reason()}
  def remove(opts \\ []) when is_list(opts) do
    with {:ok, exe} <- Vendors.binary("claude", opts) do
      case plugin(exe, ["marketplace", "remove", name(opts)], opts) do
        {:ok, _} -> {:ok, :removed}
        {:error, {:command_failed, %{code: "not_configured"}}} -> {:ok, :absent}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Whether Claude Code has the plugin, whether it is on, and which one it is."
  @spec status(keyword()) :: {:ok, status()} | {:error, reason()}
  def status(opts \\ []) when is_list(opts) do
    with {:ok, exe} <- Vendors.binary("claude", opts),
         {:ok, stdout} <- plugin(exe, ["list"], opts) do
      case Jason.decode(stdout) do
        {:ok, rows} when is_list(rows) -> {:ok, installed(rows, opts)}
        _other -> {:error, {:unreadable_answer, "claude plugin list"}}
      end
    end
  end

  defp installed(rows, opts) do
    id = id(opts)

    case Enum.find(rows, &match?(%{"id" => ^id, "scope" => "user"}, &1)) do
      nil ->
        %{standing: :absent, version: nil, folder: nil, words: nil}

      row ->
        errors = List.wrap(row["errors"])

        %{
          standing: standing(row, errors, opts),
          version: row["version"],
          folder: row["readFromFolder"],
          words: errors |> Enum.filter(&is_binary/1) |> Enum.join("; ") |> Wire.vendor_message()
        }
    end
  end

  defp standing(%{"readFromFolder" => folder} = row, errors, opts) when is_binary(folder) do
    if ours?(folder, opts), do: loaded(row, errors), else: :elsewhere
  end

  defp standing(row, errors, _opts), do: loaded(row, errors)

  defp loaded(_row, [_ | _]), do: :unloadable
  defp loaded(%{"enabled" => true}, []), do: :enabled
  defp loaded(_row, []), do: :disabled

  # Claude Code keeps a folder as it was given, which may be through a link.
  defp ours?(folder, opts) do
    own = Path.join(dir(opts), @plugin_dir)
    PathPolicy.canonical_path(folder) == PathPolicy.canonical_path(own)
  end

  defp id(opts), do: "#{name(opts)}@#{name(opts)}"

  # Claude Code says why a command failed on its standard error, which a launch
  # of this kind does not keep. With `--json` it says it in its answer.
  defp plugin(exe, args, opts) do
    command = "claude plugin " <> verb(args)
    limits = Keyword.put_new(opts, :timeout_ms, @command_ms)

    with {:ok, spec} <- Native.setup("claude", exe, ["plugin" | args] ++ ["--json"], limits) do
      answered(Native.run(%{spec | max_output_bytes: @output_bytes}, opts), command)
    end
  end

  defp verb(["marketplace", action | _]), do: "marketplace " <> action
  defp verb([action | _]), do: action

  defp answered({:ok, %{exit: 0, stdout: stdout}}, _command), do: {:ok, stdout}
  defp answered({:ok, %{truncated?: true}}, command), do: {:error, {:unreadable_answer, command}}
  defp answered({:ok, %{stdout: stdout}}, command), do: {:error, failure(stdout, command)}
  defp answered({:error, {:timeout, _ms}}, command), do: {:error, {:timed_out, command}}
  defp answered({:error, :transport_timeout}, command), do: {:error, {:timed_out, command}}
  defp answered({:error, reason}, _command), do: {:error, reason}

  defp failure(stdout, command) do
    said =
      case Jason.decode(stdout) do
        {:ok, %{} = answer} -> answer
        _none -> %{}
      end

    words = Wire.vendor_message(said["message"])
    {:command_failed, %{command: command, code: said["failureCode"], words: words}}
  end
end
