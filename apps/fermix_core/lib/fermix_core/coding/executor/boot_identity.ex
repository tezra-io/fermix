defmodule FermixCore.Coding.Executor.BootIdentity do
  @moduledoc """
  Which boot of this computer the engine runs in: the identity
  `Harness.MachineStore` records beside each process group it persists
  (coding.db migration 18), so a group recorded under an earlier boot is
  known gone without asking about its number. A restart of the computer ends
  every process, and the number may since name another.

  macOS says it through `sysctl -n kern.bootsessionuuid`, run when the store
  starts through the command runner's one-shot path (the supervised command
  host starts later), bounded by a timeout; Linux through
  `/proc/sys/kernel/random/boot_id`. Elsewhere, or when either cannot be
  read, it is an error with its reason, and `Coding.Store.Recovery` holds a group
  recorded under a boot, logged as unverified, and reads the boot again on
  each pass until it can be read.
  """

  alias FermixCore.CommandRunner

  @sysctl "/usr/sbin/sysctl"
  @sysctl_timeout_ms 5_000
  @linux_boot_id "/proc/sys/kernel/random/boot_id"
  @max_bytes 128

  @type t :: {:ok, String.t()} | {:error, term()}
  @type run :: (String.t(), [String.t()], CommandRunner.opts() ->
                  {:ok, CommandRunner.result()} | {:error, term()})

  @doc "This boot's identity, read from this system's own source."
  @spec read() :: t()
  def read, do: read(:os.type(), &CommandRunner.run/3, &File.read/1)

  @doc "As `read/0`, on the system `os`, with its command runner and file reader."
  @spec read({atom(), atom()}, run(), (Path.t() -> {:ok, binary()} | {:error, term()})) :: t()
  def read({:unix, :darwin}, run, _read_file) when is_function(run, 3) do
    opts = [timeout_ms: @sysctl_timeout_ms, supervised: false, stderr: :discard]

    case run.(@sysctl, ["-n", "kern.bootsessionuuid"], opts) do
      {:ok, %{exit: 0, stdout: out}} -> identity(out)
      {:ok, %{exit: code}} -> {:error, {:boot_identity_exit, code}}
      {:error, reason} -> {:error, reason}
    end
  end

  def read({:unix, :linux}, _run, read_file) when is_function(read_file, 1) do
    case read_file.(@linux_boot_id) do
      {:ok, text} -> identity(text)
      {:error, reason} -> {:error, reason}
    end
  end

  def read({_family, _name} = os, _run, _read_file), do: {:error, {:unsupported_platform, os}}

  defp identity(text) do
    case String.trim(text) do
      "" -> {:error, :empty_boot_identity}
      id when byte_size(id) > @max_bytes -> {:error, :invalid_boot_identity}
      id -> {:ok, id}
    end
  end
end
