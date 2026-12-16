defmodule FermixCore.Coding.WorkerBoot do
  @moduledoc """
  Starts the worker with this build's ERTS. Development uses the same
  minimal application paths as the packaged coding.boot. No shell, PATH
  lookup, release CLI, personal config provider or distribution handshake.
  """
  alias FermixCoding.Wire
  alias FermixCore.BuildInfo

  @apps ~w(elixir logger jason fermix_coding fermix_nif)a
  @source_build Mix.env() in [:dev, :test]

  @spec open() :: {:ok, port()} | {:error, atom()}
  def open do
    root = to_string(:code.root_dir())

    with {:ok, [[dir]]} <- :init.get_argument(:bindir),
         {:ok, boot} <- arguments(root) do
      spawn_erts(root, to_string(dir), boot)
    else
      _ -> {:error, :worker_unavailable}
    end
  rescue
    e in [ArgumentError, ErlangError] -> {:error, unavailable(e)}
  end

  @spec verify(map(), String.t() | nil) :: :ok | {:error, :worker_mismatch}
  def verify(message, expected) when is_map(message) do
    identity = BuildInfo.identity()

    if message["type"] == "hello" and message["version"] == identity.product_version and
         message["build"] == expected and message["source"] == identity.source_commit and
         is_binary(message["pid"]) and is_list(message["applications"]) do
      :ok
    else
      {:error, :worker_mismatch}
    end
  end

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
        "-noshell",
        "-noinput",
        "-no_dot_erlang",
        "-kernel",
        "logger_level",
        "none"
      ] ++ boot ++ ["-s", "Elixir.FermixCoding.Boot", "main"]

    {binary, argv} = Wire.command(Path.join(dir, "erlexec"), args)

    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      packet: 4,
      args: argv,
      env: Wire.environment(env)
    ]

    {:ok, Port.open({:spawn_executable, binary}, opts)}
  end

  defp arguments(root) do
    if @source_build do
      dirs = Enum.map(@apps, &Application.app_dir(&1, "ebin"))
      {:ok, ["-boot", "start_clean", "-pa" | dirs]}
    else
      base = Path.join([root, "releases", BuildInfo.identity().product_version, "coding"])
      packaged(root, base)
    end
  end

  defp packaged(root, base) do
    if File.regular?(base <> ".boot"),
      do:
        {:ok,
         ["-boot", base, "-boot_var", "RELEASE_LIB", Path.join(root, "lib"), "-mode", "embedded"]},
      else: {:error, :worker_unavailable}
  end

  defp unavailable(_reason), do: :worker_unavailable
end
