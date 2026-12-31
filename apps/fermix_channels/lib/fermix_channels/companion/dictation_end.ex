defmodule FermixChannels.Companion.DictationEnd do
  @moduledoc """
  The `dictation_ended` of a live dictation (companion protocol version 9): why
  it is over, as one of the protocol's reasons, and the sentence a person reads
  for it.

  A sentence names a provider as Voice settings does, and one that asks for
  another names the section it is chosen in, Dictation, since Voice notes has a
  choice of its own. When the chosen one cannot dictate and another has a key,
  the sentence offers that one; nothing is switched. Pure: no process, no
  settings read.
  """

  alias FermixCore.Companion.Protocol

  @typedoc "A provider by the name Voice settings shows."
  @type provider :: String.t()

  @typedoc """
  Why a dictation is over. Where a why carries `other`, it is a provider that
  could dictate as this home is set up. `:not_installed` is speech on the
  computer the engine runs on, chosen and still to be installed there, and
  `:no_build` that speech on a machine with no build of it. `:no_credit` and `:no_access` are an account
  that cannot pay, or may not use the model. `:unreachable` never had a
  connection, `:lost` had one, and `:proxied` may not have one, since the stream
  cannot go through the network proxy that is set; `:silent` is no sound for too
  long; `:sound` and `:text` are the two limits.
  """
  @type why ::
          :done
          | {:no_provider, other :: provider() | nil}
          | {:not_configured, provider(), other :: provider() | nil}
          | :not_installed
          | {:no_build, other :: provider() | nil}
          | {:not_live, other :: provider() | nil}
          | {:refused | :no_credit | :no_access, provider()}
          | {:unreachable | :proxied | :lost | :failed, provider()}
          | {:limit, :sound | :text}
          | :busy
          | :silent
          | :crashed
          | {:device_role, String.t()}

  @doc "The wire event that ends dictation `id`."
  @spec event(String.t(), why()) :: map()
  def event(id, :done) when is_binary(id), do: ended(id, "done")

  def event(id, why) when is_binary(id) do
    {reason, message} = said(why)
    id |> ended(reason) |> Map.put("message", message) |> put_action(reason)
  end

  defp ended(id, reason),
    do: %{"t" => "dictation_ended", "dictation_id" => id, "reason" => reason}

  defp put_action(event, reason) do
    if reason in Protocol.dictation_settings_reasons(),
      do: Map.put(event, "action", "voice_settings"),
      else: event
  end

  defp said({:no_provider, other}),
    do: {"not_configured", "Dictation has no provider yet. " <> choose(other, "one")}

  defp said({:not_configured, provider, nil}),
    do:
      {"not_configured",
       "Dictation uses #{provider}, and it has no key yet. Add one in Voice settings."}

  defp said({:not_configured, provider, other}),
    do:
      {"not_configured",
       "Dictation uses #{provider}, and it has no key yet. Add one in Voice settings, " <>
         "or choose #{other} there under Dictation, which has a key."}

  defp said(:not_installed),
    do:
      {"not_configured",
       "Dictation's speech is still being installed. Try again once Voice settings shows " <>
         "it is ready."}

  defp said({:no_build, other}),
    do:
      {"not_configured",
       "Dictation's speech has no build for the computer Fermix runs on. " <>
         choose(other, "another provider")}

  defp said({:not_live, other}),
    do:
      {"not_live",
       "The provider voice notes use cannot dictate live. " <> choose(other, "another provider")}

  defp said({:refused, provider}),
    do:
      {"provider_refused", "#{provider} did not accept the API key. Check it in Voice settings."}

  defp said({:no_credit, provider}),
    do:
      {"provider_refused",
       "#{provider} says this account is out of credit or at its spending limit. " <>
         "Check it with #{provider}, or choose another provider under Dictation in Voice settings."}

  defp said({:no_access, provider}),
    do:
      {"provider_refused",
       "This #{provider} key cannot use the model dictation needs. " <>
         "Check it with #{provider}, or choose another provider under Dictation in Voice settings."}

  defp said({:unreachable, provider}),
    do:
      {"provider_unreachable",
       "Fermix could not reach #{provider}. Check the internet connection and try again."}

  defp said({:proxied, provider}),
    do:
      {"provider_unreachable",
       "Dictation cannot go through the network proxy, so Fermix did not reach #{provider}."}

  defp said({:lost, provider}),
    do:
      {"provider_unreachable",
       "Fermix lost the connection to #{provider}. The last words may be missing."}

  defp said({:failed, provider}),
    do: {"failed", "Dictation stopped because #{provider} ended it. Try again."}

  defp said({:limit, :sound}),
    do: {"limit", "Dictation stops after 10 minutes. What you said is in the message."}

  defp said({:limit, :text}),
    do: {"limit", "Dictation stopped because the message is as long as it can be."}

  defp said(:busy), do: {"busy", "Dictation is already on. Stop it before starting again."}

  defp said(:silent),
    do: {"interrupted", "Dictation stopped because no sound was reaching Fermix."}

  defp said(:crashed), do: {"failed", "Dictation stopped unexpectedly. Try again."}
  defp said({:device_role, sentence}), do: {"failed", sentence}

  defp choose(nil, what), do: "Choose #{what} under Dictation in Voice settings."

  defp choose(other, _what),
    do: "Choose #{other}, which has a key, under Dictation in Voice settings."
end
