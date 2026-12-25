defmodule FermixCore.StoreTemplate do
  @moduledoc """
  Tests only: no release copies a store. A suite opens thousands of stores,
  `memory.db` through `Memory.Repo` and `device/coding.db` through
  `Harness.MachineStore`. Migrating each from nothing cost more CPU than the
  tests themselves, and it held every other store up: SQLite takes one lock for
  the whole VM around each piece of memory it uses, and building a schema uses
  many.

  So a store on a new path starts as a copy of one the suite migrated once,
  through the same open (`FermixTestSupport.StoreTemplates`), and its
  migrations find every version recorded. What is a store's own, such as its
  identity, its opener renews in a copy.
  """

  # Gated on the compile-time env, so no setting turns it on in a release.
  @compiled_env Mix.env()

  @type key :: :repo_template | :machine_store_template

  @doc """
  Copies the suite's template to `path` unless a store is there, and says
  whether it did. Runs in the caller, with `:raw`: `File.exists?/1` and
  `File.cp/2` run in the VM's one file server, so each store a test opened
  held every other test's file calls behind its copy.
  """
  @spec copy(key(), Path.t()) :: {:ok, copied? :: boolean()} | {:error, term()}
  def copy(key, path)
      when key in [:repo_template, :machine_store_template] and is_binary(path) do
    template = if @compiled_env == :test, do: Application.get_env(:fermix_core, key)

    if is_nil(template) or path == ":memory:" or File.exists?(path, [:raw]),
      do: {:ok, false},
      else: write(template, path)
  end

  defp write(template, path) do
    with {:ok, bytes} <- :file.read_file(template, [:raw]),
         :ok <- :file.write_file(path, bytes, [:raw]),
         do: {:ok, true}
  end
end
