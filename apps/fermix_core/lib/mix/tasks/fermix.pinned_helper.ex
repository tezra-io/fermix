defmodule Mix.Tasks.Fermix.PinnedHelper do
  @moduledoc false
  # The one body of `mix fermix.iroh_helper` and `mix fermix.sip_helper`, not
  # a task itself: this host's target, that helper placed into the source
  # checkout by `Release.PinnedHelper.place/4`, and what the task says.

  alias FermixCore.Release.PinnedHelper

  @doc false
  # `opts` stand in for the host and the tree in tests: `:os_type`,
  # `:system_architecture`, `:priv_dir`, and `place/4`'s `:pin_path` and
  # `:fetch`.
  @spec execute(PinnedHelper.helper(), String.t(), [String.t()], keyword()) :: :ok
  def execute(%{name: _, dir: _} = helper, task, args, opts)
      when is_binary(task) and is_list(args) and is_list(opts) do
    if args != [], do: Mix.raise("usage: mix #{task}")

    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)

    architecture =
      Keyword.get_lazy(opts, :system_architecture, fn ->
        :erlang.system_info(:system_architecture)
      end)

    target = host_target!(helper, os_type, architecture)
    priv_dir = Keyword.get(opts, :priv_dir, PinnedHelper.source_priv_dir())

    helper
    |> PinnedHelper.place(target, priv_dir, Keyword.take(opts, [:pin_path, :fetch]))
    |> say(helper, target)
  end

  @doc false
  # The Burrito target alias a pin names for one host.
  @spec host_target({atom(), atom()}, charlist()) :: {:ok, String.t()} | :unsupported
  def host_target(os_type, architecture) when is_tuple(os_type) and is_list(architecture) do
    with {:ok, os} <- host_os(os_type),
         {:ok, cpu} <- host_cpu(to_string(architecture)) do
      {:ok, "#{os}_#{cpu}"}
    end
  end

  defp host_os({:unix, :darwin}), do: {:ok, "macos"}
  defp host_os({:unix, :linux}), do: {:ok, "linux"}
  defp host_os(_other), do: :unsupported

  defp host_cpu("aarch64" <> _rest), do: {:ok, "aarch64"}
  defp host_cpu("arm64" <> _rest), do: {:ok, "aarch64"}
  defp host_cpu("x86_64" <> _rest), do: {:ok, "x86_64"}
  defp host_cpu(_other), do: :unsupported

  defp host_target!(helper, os_type, architecture) do
    case host_target(os_type, architecture) do
      {:ok, target} ->
        target

      :unsupported ->
        Mix.raise(
          "#{helper.name} is built for macOS and Linux on aarch64 and x86_64, and this host is " <>
            "#{inspect(os_type)} #{architecture}"
        )
    end
  end

  defp say(%{action: :placed, path: path, version: version} = outcome, helper, target) do
    Mix.shell().info("Placed #{helper.name} #{version} for #{target} at #{path}.")
    say_notices(outcome.notices)
  end

  defp say(%{action: :kept, path: path, version: version} = outcome, helper, target) do
    Mix.shell().info("#{helper.name} #{version} for #{target} is already at #{path}; kept it.")
    say_notices(outcome.notices)
  end

  defp say_notices(%{action: :placed, path: path}) do
    Mix.shell().info("Placed its third-party notices at #{path}.")
  end

  defp say_notices(%{action: :kept, path: path}) do
    Mix.shell().info("Its third-party notices are already at #{path}; kept them.")
  end
end
