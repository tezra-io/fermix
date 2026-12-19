defmodule FermixCore.Coding.Executor.Reference do
  @moduledoc """
  Executor-local encrypted references. Names are intentionally visible to
  the authorized reader. Paths, provider cursors and filesystem identities
  remain private. A handle is no substitute for the current folder grant.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore

  @spec context(map(), map()) :: {:ok, map()} | {:error, term()}
  def context(s, task) when is_map(s) and is_map(task) do
    with {:ok, key} <- catalog(s, :seal_key),
         {:ok, %{approved: true, revision: rev}} <- catalog(s, {:folder, s, task.folder_id}) do
      principal = Map.take(s, [:home, :owner, :actor, :executor_id, :binding_revision])
      subject = Map.take(task, [:task_id, :account_id, :folder_id, :generation])
      aad = Protocol.digest(%{scope: principal, subject: subject, grant: rev})
      {:ok, %{key: :crypto.hash(:sha256, ["fermix-code-file-v1", key]), aad: aad}}
    else
      {:ok, _} -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec issue(map(), map()) :: String.t()
  def issue(%{key: key, aad: aad}, data) when is_map(data) do
    nonce = :crypto.strong_rand_bytes(12)

    {bytes, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, Jason.encode!(data), aad, 16, true)

    Base.url_encode64(nonce <> tag <> bytes, padding: false)
  end

  @spec open(map(), String.t()) :: {:ok, map()} | {:error, :invalid_reference}
  def open(%{key: key, aad: aad}, id) when is_binary(id) do
    with true <- byte_size(id) <= 2048,
         {:ok, <<nonce::binary-size(12), tag::binary-size(16), encrypted::binary>>} <-
           Base.url_decode64(id, padding: false),
         data when is_binary(data) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, encrypted, aad, tag, false),
         {:ok, %{} = ref} <- Jason.decode(data) do
      {:ok, ref}
    else
      _ -> {:error, :invalid_reference}
    end
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)
end
