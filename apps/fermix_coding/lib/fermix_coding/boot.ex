defmodule FermixCoding.Boot do
  @moduledoc "Minimal entry point invoked by the engine's own erlexec."
  @version Keyword.fetch!(Mix.Project.config(), :version)
  @build System.get_env("FERMIX_BUILD_ID")
  @source System.get_env("FERMIX_BUILD_SOURCE_COMMIT")

  @doc "Applications in the isolated worker release and its authenticated startup report."
  @spec applications() :: [atom()]
  def applications,
    do: ~w(kernel stdlib compiler elixir logger crypto jason fermix_nif fermix_coding)a

  @spec __mix_recompile__?() :: boolean()
  def __mix_recompile__? do
    System.get_env("FERMIX_BUILD_ID") != @build or
      System.get_env("FERMIX_BUILD_SOURCE_COMMIT") != @source
  end

  @spec main() :: :ok
  def main do
    {:ok, _} = Application.ensure_all_started(:fermix_coding)
    # stdout belongs exclusively to the fd port. Drop default logger output
    # in this VM. Only the engine emits sanitized operational diagnostics.
    :ok = :logger.set_primary_config(:level, :none)
    false = Node.alive?()

    children = [
      {Registry, keys: :unique, name: FermixCoding.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: FermixCoding.Sessions},
      FermixCoding.Bridge
    ]

    {:ok, pid} = Supervisor.start_link(children, strategy: :one_for_one, max_restarts: 0)
    Process.unlink(pid)
    # Unexpected tree loss must also close the engine's pipe. An orphaned
    # VM with no bridge can neither take work nor tell the parent it died.
    spawn(__MODULE__, :monitor_tree, [pid])
    :ok
  end

  @doc false
  @spec monitor_tree(pid()) :: no_return()
  def monitor_tree(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> System.halt(1)
    end
  end

  @spec hello() :: map()
  def hello do
    %{
      "type" => "hello",
      "generation" => Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false),
      "version" => @version,
      "build" => @build,
      "source" => @source,
      "pid" => System.pid(),
      "applications" =>
        Enum.map(Application.started_applications(), fn {app, _, _} -> Atom.to_string(app) end)
    }
  end
end
