defmodule FermixCore.Coding.Executor.WorkerBoot do
  @moduledoc """
  Starts the worker with this build's ERTS. Development uses the same
  minimal application paths as the packaged coding.boot. No shell, PATH
  lookup, release CLI, personal config provider or distribution handshake.
  """
  require Logger

  alias FermixCoding.Wire
  alias FermixCore.BuildInfo

  @started FermixCoding.Boot.applications() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
  @source_build Mix.env() in [:dev, :test]

  @spec open() :: {:ok, port()} | {:error, atom()}
  def open do
    root = to_string(:code.root_dir())

    with {:ok, [[dir]]} <- :init.get_argument(:bindir),
         {:ok, boot} <- arguments(root) do
      spawn_erts(root, to_string(dir), boot)
    else
      failure -> unavailable(failure)
    end
  rescue
    e in [ArgumentError, ErlangError] -> unavailable(e)
  end

  @spec verify(map(), String.t() | nil) :: :ok | {:error, :worker_mismatch}
  def verify(message, expected) when is_map(message) do
    identity = BuildInfo.identity()

    if message["type"] == "hello" and message["version"] == identity.product_version and
         message["build"] == expected and message["source"] == identity.source_commit and
         worker_pid?(message["pid"]) and is_list(message["applications"]) and
         Enum.sort(message["applications"]) == @started do
      :ok
    else
      {:error, :worker_mismatch}
    end
  end

  defp worker_pid?(pid) when is_binary(pid),
    do: pid != System.pid() and Regex.match?(~r/\A[1-9][0-9]{0,10}\z/, pid)

  defp worker_pid?(_), do: false

  defp spawn_erts(root, dir, boot) do
    env = %{
      "BINDIR" => dir,
      "ROOTDIR" => root,
      "EMU" => "beam",
      "PROGNAME" => "erl",
      "ERL_CRASH_DUMP" => "/dev/null",
      "LANG" => "en_US.UTF-8"
    }

    args =
      [
        "+S",
        "2:2",
        "+A",
        "2",
        "+SDcpu",
        "1",
        "+SDio",
        "1",
        "+fnu",
        "-noshell",
        "-noinput",
        "-no_dot_erlang",
        "-kernel",
        "logger_level",
        "none"
      ] ++ boot ++ ["-s", "Elixir.FermixCoding.Boot", "main"]

    case Wire.command(Path.join(dir, "erlexec"), args) do
      {:ok, binary, argv} -> open_port(binary, argv, env)
      {:error, :unsupported_platform} = refused -> refused
    end
  end

  defp open_port(binary, argv, env) do
    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      packet: 4,
      busy_limits_port: {Wire.max_frame(), 2 * Wire.max_frame()},
      args: argv,
      env: Wire.environment(env)
    ]

    {:ok, Port.open({:spawn_executable, binary}, opts)}
  end

  if @source_build do
    defp arguments(_root) do
      apps = FermixCoding.Boot.applications() -- [:kernel, :stdlib, :compiler, :crypto]
      dirs = Enum.map(apps, &Application.app_dir(&1, "ebin"))
      {:ok, ["-boot", "start_clean", "-pa" | dirs]}
    end
  else
    defp arguments(root) do
      base = Path.join([root, "releases", BuildInfo.identity().product_version, "coding"])

      if File.regular?(base <> ".boot"),
        do:
          {:ok,
           [
             "-boot",
             base,
             "-boot_var",
             "RELEASE_LIB",
             Path.join(root, "lib"),
             "-mode",
             "embedded"
           ]},
        else: {:error, :missing_coding_boot}
    end
  end

  # Its caller reads only that the worker is unavailable: the log says why.
  defp unavailable(failure) do
    Logger.warning("Coding worker could not start: #{inspect(failure)}")
    {:error, :worker_unavailable}
  end
end
