defmodule FermixCore.PhoneCalls.CallHold do
  @moduledoc """
  What a phone call in progress holds (M94 §12), each by the test that fails
  safe for it.

    * **Its credentials** (`check_credentials/2`). Before a credential is
      cleared or rotated, every active consumer is found, and the change is
      blocked rather than allowed to break one. A call holds the two registry
      secrets its own profile reads (`keys/1`, the row's `carrier_profile`,
      never the setting of the moment): its provider's API key (for
      GPT-Live the OpenAI Platform key, `:openai_api_key`, which the OpenAI
      provider and Talk to Fermix share; for Grok the SpaceXAI key,
      `:xai_api_key`, the xAI provider's) and the Telnyx connection's
      password (`:phone_calls_sip_password`). The call reads both at its
      dispatch, and its request to end reads the key. The other engine's key,
      and every other secret, is not held by it. Enforced where every
      console's change of a registry secret is written, before anything is
      stored: `Setup.Wizard.put_secret/3` (`secret.set`),
      `Setup.Wizard.clear_secret/2` (`secret.clear`) and
      `Setup.Wizard.save_answers/3` (the setup page's forms). Fail-closed: "in
      progress" is a ledger row not yet ended (`call_in_progress/1`); a row
      whose profile this engine does not know holds every secret a call can
      read, and a ledger that cannot be read holds the change, since a call
      may be reading the credential.
    * **The owner's restart** (`check_restart/1`): `lifecycle.prepare_restart`,
      which `fermix restart` and an app's own restart take (the Mac app's
      Restart, from the release that carries it), and the setup page's
      Restart. An app that still asks with `lifecycle.prepare`, as the Linux
      app does, is not asked here.
      The engine's stop would end the call and read no
      outcome. Refused only when a call is positively in progress: its worker
      runs (`live_call?/1`, the subtree's call registry,
      `PhoneCalls.CallControls.registry_name/0`). A row left not ended with no
      worker, or a ledger that cannot be read, are what a restart clears, so
      neither refuses it: the engine's stop hangs up any live call first. A
      stop that is
      not the owner's restart (an update, a move, a disable, the service
      manager) is not asked here and drains as before.

  A call that has ended holds nothing, and neither does one only unresolved
  (ended here, its end unconfirmed): nothing of Fermix reads its credentials
  again, and holding them would stop the owner replacing a leaked password.

  The calls are the running engine's ledger (`opts[:repo]`, for a test). With
  durable memory off no call can run, so nothing is held. A process whose
  ledger does not run at all (a tree-less `fermix setup`) runs no call either,
  so it holds nothing: the daemon's own calls are not visible from there. Any
  other ledger error holds, because whether a call is in progress cannot be
  told.
  """

  alias FermixCore.Auth.Redaction
  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.Setup.SecretPaths

  require Logger

  @password :phone_calls_sip_password
  # Each certified profile's secrets: the registry secret stored at its
  # provider's key path (the one `Config.api_key/1` reads), and the
  # connection's password, which every profile shares.
  @profile_keys Map.new(CarrierProfile.all(), fn profile ->
                  path = [:fermix_core, :providers, profile.api_key_provider, :api_key]
                  %{key: key} = Enum.find(SecretPaths.all(), &(&1.path == path))
                  {profile.id, [key, @password]}
                end)
  @keys @profile_keys |> Map.values() |> List.flatten() |> Enum.uniq()

  # How the owner stops a call, from every console: the apps and the setup
  # page have a Stop, and every chat can ask.
  @how_to_stop "Ask Fermix to stop the call, or let it end"
  @key_in_use "A phone call is in progress and uses this key. #{@how_to_stop}, then change " <>
                "the key."
  @in_use_sentences %{
    openai_api_key: @key_in_use,
    xai_api_key: @key_in_use,
    phone_calls_sip_password:
      "A phone call is in progress and uses this password. #{@how_to_stop}, then change " <>
        "the password."
  }
  @restart_sentence "A phone call is in progress, and restarting Fermix now would hang it up " <>
                      "without its outcome. #{@how_to_stop}, then restart."
  @unreadable_sentence "Fermix could not tell whether a phone call is in progress, so nothing " <>
                         "was changed. See the daemon log."

  for key <- @keys, not Map.has_key?(@in_use_sentences, key) do
    raise CompileError, description: "CallHold: the held secret #{key} has no in-use sentence"
  end

  @type refusal :: {:credential_held, atom(), String.t()} | {:restart_held, String.t()}

  @doc "Every secret a call in progress can hold, on any certified profile."
  @spec keys() :: [atom(), ...]
  def keys, do: @keys

  @doc "The secrets a call of `profile` holds while it is in progress."
  @spec keys(CarrierProfile.t()) :: [atom(), ...]
  def keys(%CarrierProfile{id: id}), do: Map.fetch!(@profile_keys, id)

  @doc """
  Whether a change of every secret in `keys` may be stored now: `:ok`, or the
  first one a call in progress holds, refused with its sentence.
  """
  @spec check_credentials([atom()], keyword()) ::
          :ok | {:error, {:credential_held, atom(), String.t()}}
  def check_credentials(keys, opts \\ []) when is_list(keys) and is_list(opts) do
    case Enum.filter(keys, &(&1 in @keys)) do
      [] -> :ok
      asked -> held(held_keys(opts), asked)
    end
  end

  @doc """
  Whether the owner's restart may run now: `:ok`, or the refusal with its
  sentence while a call is positively in progress (`live_call?/1`).
  """
  @spec check_restart(keyword()) :: :ok | {:error, {:restart_held, String.t()}}
  def check_restart(opts \\ []) when is_list(opts) do
    if live_call?(opts), do: {:error, {:restart_held, @restart_sentence}}, else: :ok
  end

  @doc """
  Whether a call's worker runs: a call positively in progress. Read from the
  subtree's call registry (`opts[:registry]`, for a test); where none runs,
  no call does.
  """
  @spec live_call?(keyword()) :: boolean()
  def live_call?(opts \\ []) when is_list(opts) do
    registry = Keyword.get(opts, :registry, CallControls.registry_name())
    not is_nil(Process.whereis(registry)) and Registry.count(registry) > 0
  end

  @doc """
  The credentials' test of "a phone call is in progress", the one that fails
  closed: a ledger row not yet ended. `{:error, reason}` when the ledger
  cannot be read.
  """
  @spec call_in_progress(keyword()) :: {:ok, boolean()} | {:error, term()}
  def call_in_progress(opts \\ []) when is_list(opts) do
    with {:ok, rows} <- unsettled(opts), do: {:ok, rows != []}
  end

  defp unsettled(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    if is_nil(GenServer.whereis(repo)),
      do: {:ok, []},
      else: unsettled_rows(repo)
  end

  defp unsettled_rows(repo) do
    case Ledger.unsettled(server: repo, on_timeout: :error) do
      {:ok, rows} -> {:ok, rows}
      {:error, :disabled} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  # The secrets the calls in progress hold, each by its row's own profile.
  defp held_keys(opts) do
    with {:ok, rows} <- unsettled(opts), do: {:ok, Enum.flat_map(rows, &row_keys/1)}
  end

  # A row whose profile this engine does not know may read any of them.
  defp row_keys(%{carrier_profile: id}) do
    case CarrierProfile.fetch(id) do
      {:ok, profile} -> keys(profile)
      :error -> @keys
    end
  end

  defp held({:ok, held}, asked) do
    case Enum.find(asked, &(&1 in held)) do
      nil -> :ok
      key -> {:error, {:credential_held, key, Map.fetch!(@in_use_sentences, key)}}
    end
  end

  defp held({:error, reason}, [key | _rest]) do
    Logger.error(
      "phone call hold: the call records could not be read, so #{key} is held: " <>
        Redaction.format(reason)
    )

    {:error, {:credential_held, key, @unreadable_sentence}}
  end

  @doc "Every sentence a refusal carries, for the copy gate."
  @spec sentences() :: [String.t(), ...]
  def sentences,
    do: Enum.uniq(Map.values(@in_use_sentences)) ++ [@restart_sentence, @unreadable_sentence]
end
