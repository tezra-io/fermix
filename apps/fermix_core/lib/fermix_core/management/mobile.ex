defmodule FermixCore.Management.Mobile do
  @moduledoc """
  The `mobile.*` methods: pairing a phone, the paired devices, and the phone
  channel's status (M51 management pairing). A paired device is a phone or,
  since M75, a desktop engine.

  A stateless adapter. The pairing state has one owner, the phone channel's
  pairing manager, and it lives in the channels app, which this app does not
  compile against. So every call goes by function name to the provider that
  app registers at `:mobile_management_provider`, and this module turns the
  atom-keyed facts it answers with into the string-keyed wire and owns every
  sentence on it.

  Pairing is a polled session, not a job: `mobile.pair.start` opens the window
  and answers at once, and the pane reads `mobile.pair.get` until the session
  is terminal. A refusal that has something to tell the operator is a `failed`
  session view carrying the daemon's sentence; only a window already open is
  the `busy` envelope. A provider that is missing, or a call that exits,
  answers `unavailable` for the `mobile` capability, with the reason in the
  daemon log and never on the wire.
  """

  alias FermixCore.Auth.Redaction

  require Logger

  @capability "mobile"
  @operation "mobile.pair"
  # The two bounds the adapter asserts rather than trusts, both published: the
  # device list's row count and the pairing link's length.
  @max_devices 64
  @max_uri_bytes 2_048
  @states ~w(awaiting_scan awaiting_decision approved denied expired cancelled failed)a
  @outcome_reasons ~w(denied timeout cancelled)a
  @build_roles ~w(release development)a
  @kinds ~w(phone desktop)a
  @listener_states ~w(ready down unavailable)a
  @remote_states [:off, :dormant, :helper_missing, :starting, :ready, :failed]
  @listener_reasons ~w(address_unavailable address_in_use permission_denied listen_failed)a
  @mdns_states ~w(advertising disabled down)a
  @credential_states ~w(ready missing)a
  @delivery_states ~w(ready degraded down)a
  @delivery_reasons ~w(connecting connect_failed connection_lost)a
  @refusal_classes ~w(memory_disabled identity attachment_manifest trust_store)a
  # What an enabled channel that is not running waits for, where a restart
  # alone would not start it.
  @holds ~w(setup)a
  # The channel is off, it could not start this boot, this boot held it for
  # setup that is still not finished, or it was turned on and has not started
  # yet. None is a defect of the call, so none is logged here.
  @channel_down ~w(mobile_disabled mobile_surface_refused mobile_waiting_for_setup mobile_not_started)a

  @off_sentence "The mobile channel is turned off."
  @surface_sentence "The mobile channel could not start this boot. See the daemon log."
  @not_started_sentence "The mobile channel has not started yet. Restart Fermix to apply the change."
  # A boot whose setup was not finished starts no channel, and a restart before
  # setup is finished holds it again, so the sentence names setup, not a restart.
  @setup_sentence "The phone channel starts once setup is finished."
  @identity_sentence "The gateway identity files are incomplete; nothing was regenerated."
  @listener_sentence "The phone listener could not start. See the daemon log."
  @device_store_sentence "The paired-device list could not be read. See the daemon log."
  @start_sentence "The pairing window could not be opened. See the daemon log."
  @disconnected_sentence "The phone disconnected before you decided. Start pairing again."
  # A phone reaches the owner only once its proof is verified (M51 D3, M19
  # section 6.5); a refused one ends the session naming the check that
  # refused it, one sentence per check of M51 section 6.2 and of M19 section
  # 6.5. An iPhone's proof says nothing of its boot, and before iOS 27 it
  # names no build: then the owner reads Apple's environment and no role,
  # since a build signed by a developer may be in the production one.
  @verified_attestation_sentence "Secure hardware, locked bootloader, official Fermix build."
  @app_attest_sentence "Genuine Apple device, official Fermix build."
  @app_attest_environment_sentences [
    production:
      "Genuine Apple device, official Fermix app, Apple's production environment. This iPhone does not say which build it runs.",
    development:
      "Genuine Apple device, official Fermix app, Apple's development environment. This iPhone does not say which build it runs."
  ]
  @refused_sentences [
    key:
      "The phone's secure-hardware proof was refused: the key it proved is not the key it connected with.",
    chain:
      "The phone's secure-hardware proof was refused: it is not signed by Google's attestation root.",
    key_properties:
      "The phone's secure-hardware proof was refused: its key was not made in the phone's secure hardware for this use.",
    challenge: "The phone's secure-hardware proof was refused: it was not made for this pairing.",
    root_of_trust:
      "The phone's secure-hardware proof was refused: the phone's bootloader is unlocked or its system is not verified.",
    application:
      "The phone's secure-hardware proof was refused: the app is not an official Fermix build.",
    revocation:
      "The phone's secure-hardware proof was refused: Google revoked one of its certificates, or one has expired.",
    platform:
      "The phone's proof was refused: it is the proof of another kind of phone than the one it named.",
    apple_object: "The iPhone's proof was refused: it is not one that Apple's App Attest makes.",
    apple_chain:
      "The iPhone's proof was refused: it is not signed by Apple's App Attest root, or its certificate is not valid now.",
    apple_nonce: "The iPhone's proof was refused: it was not made for this pairing.",
    apple_key:
      "The iPhone's proof was refused: the key it proves is not the key it named, or is paired already.",
    apple_application: "The iPhone's proof was refused: the app is not an official Fermix build.",
    apple_counter: "The iPhone's proof was refused: its key was used before this pairing."
  ]
  @unsupported_platform_sentence "This Fermix does not pair that kind of phone."
  @unavailable_attestation_sentence "Google's attestation service could not be reached."
  @no_request_sentence "No phone is waiting for a decision."
  @unknown_device_sentence "No paired phone has that id."
  # What follows the name of the one computer that keeps the backups (M97 §3.3).
  @only_backups_tail " keeps the only copies of your server's backups. Remove it anyway?"
  @owner_only_sentence "Only the owner can pair or forget a phone; run this from your own terminal."
  # What a settings write says when the channel did not follow its switch.
  @switch_not_started_sentence "The phone channel is on but could not start. See the daemon log."
  @switch_not_ready_sentence "The phone channel starts the next time Fermix starts."
  @switch_failed_sentence "The phone channel's switch could not be applied. See the daemon log."
  @reach_not_started_sentence "Reach from anywhere is on but could not start. See the daemon log."
  @reach_failed_sentence "Reach from anywhere could not be switched. See the daemon log."

  @type refusal ::
          {:busy, String.t()}
          | {:unavailable, String.t()}
          | {:unavailable, String.t(), String.t()}
          | {:confirm, String.t(), String.t()}
          | {:invalid_params, String.t(), String.t()}
          | {:unknown_pairing_session, String.t()}
  @type result :: {:ok, map()} | {:error, refusal()}

  @doc "Every operator-facing sentence this module can put on the wire."
  @spec sentences() :: [String.t()]
  def sentences do
    [
      @off_sentence,
      @surface_sentence,
      @not_started_sentence,
      @setup_sentence,
      @identity_sentence,
      @listener_sentence,
      @device_store_sentence,
      @start_sentence,
      @disconnected_sentence,
      @verified_attestation_sentence,
      @app_attest_sentence
    ] ++
      Keyword.values(@app_attest_environment_sentences) ++
      Keyword.values(@refused_sentences) ++
      [
        @unsupported_platform_sentence,
        @unavailable_attestation_sentence,
        @no_request_sentence,
        @unknown_device_sentence,
        @owner_only_sentence,
        @switch_not_started_sentence,
        @switch_not_ready_sentence,
        @switch_failed_sentence,
        @reach_not_started_sentence,
        @reach_failed_sentence
      ]
  end

  @doc """
  The sentence a start refused because the channel is off carries, so a client
  that can name the switch knows when to.
  """
  @spec off_sentence() :: String.t()
  def off_sentence, do: @off_sentence

  @doc """
  What removing the one computer that keeps the server's backup copies asks
  the owner first, a refusal marked `details.confirm`; the removal is sent
  again with `confirmed` once they agree.
  """
  @spec only_backups_sentence(String.t()) :: String.t()
  def only_backups_sentence(name) when is_binary(name), do: name <> @only_backups_tail

  @doc """
  The sentence the daemon socket's refusal of a pairing or forgetting decision
  carries when the caller is not the owner at a terminal of their own.
  """
  @spec owner_only_sentence() :: String.t()
  def owner_only_sentence, do: @owner_only_sentence

  @doc """
  Starts or stops the phone channel while the daemon runs, once settings have
  written its switch (M51 §5.5). `:ok` when the channel followed the switch;
  otherwise the sentence the settings write publishes as a side effect. A
  provider failure is logged here and answered with a fixed sentence, because
  its reason names the channels app's internals.
  """
  @spec apply_enabled(boolean(), keyword()) :: :ok | {:error, String.t()}
  def apply_enabled(enabled?, opts \\ []) when is_boolean(enabled?) and is_list(opts) do
    case call(opts, :apply_enabled, [enabled?]) do
      {:ok, {:ok, state}} when state in [:started, :stopped] -> :ok
      {:ok, {:ok, :not_started}} -> {:error, @switch_not_started_sentence}
      {:ok, {:error, :not_ready}} -> {:error, @switch_not_ready_sentence}
      {:ok, {:error, :waiting_for_setup}} -> {:error, @setup_sentence}
      other -> switch_failed(enabled?, other)
    end
  end

  @doc """
  Starts or stops the phone channel's reach from anywhere while the daemon
  runs, once settings have written `[fermix_channels.mobile] iroh` (M62 D4).
  Settings call it only while the phone channel is on; a channel that is not
  running has no reach to switch, and it reads the switch when it starts.
  """
  @spec apply_iroh(boolean(), keyword()) :: :ok | {:error, String.t()}
  def apply_iroh(on?, opts \\ []) when is_boolean(on?) and is_list(opts) do
    case call(opts, :apply_iroh, [on?]) do
      {:ok, {:ok, state}} when state in [:started, :stopped] -> :ok
      {:ok, {:error, :not_ready}} -> :ok
      {:ok, {:ok, :not_started}} -> {:error, @reach_not_started_sentence}
      other -> reach_failed(on?, other)
    end
  end

  defp reach_failed(on?, reply) do
    Logger.error("management mobile: apply_iroh(#{on?}) answered #{Redaction.format(reply)}")
    {:error, @reach_failed_sentence}
  end

  defp switch_failed(enabled?, reply) do
    Logger.error(
      "management mobile: apply_enabled(#{enabled?}) answered #{Redaction.format(reply)}"
    )

    {:error, @switch_failed_sentence}
  end

  @doc "The phone channel as it stands. Answers with the channel off, too."
  @spec status(keyword()) :: result()
  def status(opts \\ []) when is_list(opts) do
    with {:ok, reply} <- call(opts, :status, []), do: status_reply(reply)
  end

  @doc """
  Opens the pairing window and answers with the session plus the pairing link,
  once. A refusal with a sentence is a `failed` view with no session behind it.
  """
  @spec pair_start(keyword()) :: result()
  def pair_start(opts \\ []) when is_list(opts) do
    with {:ok, reply} <- call(opts, :pair_start, []), do: start_reply(reply)
  end

  @doc "One pairing session as it stands."
  @spec pair_get(String.t(), keyword()) :: result()
  def pair_get(session_id, opts \\ []) when is_binary(session_id) and is_list(opts) do
    with {:ok, reply} <- call(opts, :pair_get, [session_id]),
         do: session_reply(:pair_get, session_id, reply)
  end

  @doc "Approves or denies the phone waiting in one session."
  @spec pair_decide(String.t(), boolean(), keyword()) :: result()
  def pair_decide(session_id, approved, opts \\ [])
      when is_binary(session_id) and is_boolean(approved) and is_list(opts) do
    with {:ok, reply} <- call(opts, :pair_decide, [session_id, approved]),
         do: session_reply(:pair_decide, session_id, reply)
  end

  @doc "Closes one pairing session. A finished session answers as it is."
  @spec pair_cancel(String.t(), keyword()) :: result()
  def pair_cancel(session_id, opts \\ []) when is_binary(session_id) and is_list(opts) do
    with {:ok, reply} <- call(opts, :pair_cancel, [session_id]),
         do: session_reply(:pair_cancel, session_id, reply)
  end

  @doc "Every paired phone, oldest first."
  @spec devices_list(keyword()) :: result()
  def devices_list(opts \\ []) when is_list(opts) do
    with {:ok, reply} <- call(opts, :devices_list, []), do: devices_reply(reply)
  end

  @doc """
  Forgets one paired phone, or removes one computer (M97 §3.3), which can join
  again with a code. The one computer that keeps the server's backup copies
  is removed only with `opts[:confirmed]`; without it the owner is asked
  (`only_backups_sentence/1`).
  """
  @spec devices_revoke(String.t(), keyword()) :: result()
  def devices_revoke(device_id, opts \\ []) when is_binary(device_id) and is_list(opts) do
    with {:ok, reply} <- call(opts, :devices_revoke, [device_id]), do: revoke_reply(reply)
  end

  # One call to the provider, by name, with the remaining options as the
  # provider's own seams. A provider nobody registered, or one without the
  # function, is the capability being absent rather than a crash.
  defp call(opts, function, args) do
    {provider, provider_opts} = Keyword.pop(opts, :provider, registered_provider())
    args = args ++ [provider_opts]

    if callable?(provider, function, length(args)) do
      invoke(provider, function, args)
    else
      Logger.warning("management mobile: no provider serves #{function}/#{length(args)}")
      {:error, {:unavailable, @capability}}
    end
  end

  defp registered_provider, do: Application.get_env(:fermix_core, :mobile_management_provider)

  defp callable?(provider, function, arity) when is_atom(provider) and not is_nil(provider),
    do: Code.ensure_loaded?(provider) and function_exported?(provider, function, arity)

  defp callable?(_provider, _function, _arity), do: false

  # The pairing manager is a process in another app, so a call into it can
  # exit. The reason names that app's internals and stays in the log.
  defp invoke(provider, function, args) do
    {:ok, apply(provider, function, args)}
  catch
    :exit, reason ->
      Logger.error("management mobile: #{function} exited: #{Redaction.format(reason)}")
      {:error, {:unavailable, @capability}}
  end

  defp status_reply({:ok, status}) when is_map(status), do: {:ok, status_view(status)}
  defp status_reply(reply), do: unexpected(:status, reply)

  defp start_reply({:ok, %{session: session, uri: uri}})
       when is_map(session) and is_binary(uri) and byte_size(uri) <= @max_uri_bytes,
       do: {:ok, Map.put(session_view(session), "uri", uri)}

  defp start_reply({:error, :pairing_active}), do: {:error, {:busy, @operation}}
  defp start_reply({:error, :mobile_disabled}), do: failed_start("unavailable", @off_sentence)

  defp start_reply({:error, :mobile_surface_refused}),
    do: failed_start("unavailable", @surface_sentence)

  defp start_reply({:error, :mobile_not_started}),
    do: failed_start("unavailable", @not_started_sentence)

  defp start_reply({:error, :mobile_waiting_for_setup}),
    do: failed_start("unavailable", @setup_sentence)

  defp start_reply({:error, :identity_unavailable}),
    do: failed_start("refused", @identity_sentence)

  defp start_reply({:error, :listener_unavailable}),
    do: failed_start("internal_error", @listener_sentence)

  defp start_reply({:error, :device_store_unavailable}),
    do: failed_start("internal_error", @device_store_sentence)

  defp start_reply({:error, reason}) do
    Logger.error("management mobile: the pairing window refused: #{Redaction.format(reason)}")
    failed_start("internal_error", @start_sentence)
  end

  # A success reply carries the pairing link, which is never logged.
  defp start_reply(_reply) do
    Logger.error("management mobile: pair_start answered a shape this daemon does not publish")
    {:error, {:unavailable, @capability}}
  end

  defp session_reply(_function, _session_id, {:ok, session}) when is_map(session),
    do: {:ok, session_view(session)}

  defp session_reply(_function, session_id, {:error, :unknown_pairing_session}),
    do: {:error, {:unknown_pairing_session, session_id}}

  defp session_reply(_function, _session_id, {:error, :request_missing}),
    do: {:error, {:invalid_params, "session_id", @no_request_sentence}}

  defp session_reply(_function, _session_id, {:error, reason}) when reason in @channel_down,
    do: {:error, {:unavailable, @capability}}

  defp session_reply(function, _session_id, reply), do: unexpected(function, reply)

  defp devices_reply({:ok, devices}) when is_list(devices) and length(devices) <= @max_devices,
    do: {:ok, %{"devices" => Enum.map(devices, &device_view/1)}}

  defp devices_reply(reply), do: unexpected(:devices_list, reply)

  defp revoke_reply({:ok, %{device_id: device_id}}) when is_binary(device_id),
    do: {:ok, %{"device_id" => device_id, "revoked" => true}}

  defp revoke_reply({:error, :device_not_found}),
    do: {:error, {:invalid_params, "device_id", @unknown_device_sentence}}

  # A refusal that is a question: `confirmed` turns it into the act.
  defp revoke_reply({:error, {:only_backups, name}}) when is_binary(name),
    do: {:error, {:confirm, @capability, only_backups_sentence(name)}}

  defp revoke_reply({:error, reason}) when reason in @channel_down,
    do: {:error, {:unavailable, @capability}}

  defp revoke_reply(reply), do: unexpected(:devices_revoke, reply)

  # A refusal the contract does not name is a defect between the two apps. The
  # reason is logged; a reply that is not a refusal can carry a device name or
  # a code, so only the fact that it was unexpected is.
  defp unexpected(function, {:error, reason}) do
    Logger.error("management mobile: #{function} refused: #{Redaction.format(reason)}")
    {:error, {:unavailable, @capability}}
  end

  defp unexpected(function, _reply) do
    Logger.error("management mobile: #{function} answered a shape this daemon does not publish")
    {:error, {:unavailable, @capability}}
  end

  # Nothing was opened, so there is no session to poll and no link to show.
  defp failed_start(code, sentence) do
    {:ok,
     %{
       "session_id" => nil,
       "state" => "failed",
       "ttl_ms" => nil,
       "request" => nil,
       "outcome" => nil,
       "failure" => failure(code, sentence),
       "uri" => nil
     }}
  end

  defp session_view(session) do
    %{
      "session_id" => session.session_id,
      "state" => state_word(session.state),
      "ttl_ms" => session.ttl_ms,
      "request" => request_view(session.request),
      "outcome" => outcome_view(session.outcome),
      "failure" => failure_view(session.failure)
    }
  end

  defp state_word(state) when state in @states, do: Atom.to_string(state)

  defp request_view(nil), do: nil

  defp request_view(request) when is_map(request) do
    %{
      "device_name" => request.device_name,
      "model" => request.model,
      "platform" => optional_string(request.platform),
      "app_version" => request.app_version,
      "sas" => request.sas,
      "build_role" => build_role(request.build_role),
      "boot_state" => boot_state(request.boot_state),
      "attestation" => attestation(request.attestation)
    }
  end

  # Only a verified phone reaches the owner: any other attestation on a
  # request is a defect between the two apps, refused loudly.
  defp attestation(:verified), do: verified(@verified_attestation_sentence)
  defp attestation(:app_attest), do: verified(@app_attest_sentence)

  defp attestation({:app_attest, environment}),
    do: verified(Keyword.fetch!(@app_attest_environment_sentences, environment))

  defp verified(sentence), do: %{"status" => "verified", "sentence" => sentence}

  defp outcome_view(nil), do: nil

  defp outcome_view(%{device_id: device_id}) when is_binary(device_id),
    do: %{"device_id" => device_id, "reason" => nil}

  defp outcome_view(%{reason: reason}) when reason in @outcome_reasons,
    do: %{"device_id" => nil, "reason" => Atom.to_string(reason)}

  defp failure_view(nil), do: nil

  defp failure_view(%{reason: :device_disconnected}),
    do: failure("refused", @disconnected_sentence)

  defp failure_view(%{reason: :attestation_unavailable}),
    do: failure("unavailable", @unavailable_attestation_sentence)

  defp failure_view(%{reason: :platform_unsupported}),
    do: failure("refused", @unsupported_platform_sentence)

  defp failure_view(%{reason: :attestation, check: check}),
    do: failure("refused", Keyword.fetch!(@refused_sentences, check))

  defp failure(code, sentence), do: %{"code" => code, "sentence" => sentence}

  defp status_view(status) do
    %{
      "enabled" => status.enabled,
      "started" => status.started,
      "refused" => status.refused,
      "refusal" => refusal_word(status.refusal),
      "hold" => hold_word(status.hold),
      "listener" => listener_view(status.listener),
      "mdns" => mdns_word(status.mdns),
      "tailnet" => %{
        "detected" => status.tailnet.detected,
        "candidates" => status.tailnet.candidates
      },
      "identity" => %{
        "present" => status.identity.present,
        "fingerprint" => status.identity.fingerprint
      },
      "remote" => remote_view(status.remote),
      "apns" => apns_view(status.apns),
      "paired_devices" => status.paired_devices,
      "protocol_version" => status.protocol_version,
      "pairing" => pairing_view(status.pairing)
    }
  end

  defp listener_view(listener) do
    %{
      "status" => listener_word(listener.status),
      "reason" => listener_reason(listener.reason),
      "port" => listener.port,
      "bind" => listener.bind,
      "candidates" => listener.candidates
    }
  end

  # Reach from anywhere (M62), as the rail reports it: a state, and while it is
  # ready the endpoint id and the relay it uses, or while it is failed the
  # helper's own words, and the connections the helper refused by reason.
  defp remote_view(remote) do
    refused = Map.get(remote, :refused, %{busy: 0, alpn: 0, bridge_unreachable: 0})

    %{
      "state" => remote_word(remote.state),
      "endpoint_id" => Map.get(remote, :endpoint_id),
      "relay" => Map.get(remote, :relay),
      "connected" => Map.get(remote, :connected, false),
      "relay_error" => Map.get(remote, :relay_error),
      "failure" => Map.get(remote, :failure),
      "refused" => %{
        "busy" => refused.busy,
        "alpn" => refused.alpn,
        "bridge_unreachable" => refused.bridge_unreachable
      }
    }
  end

  defp remote_word(state) when state in @remote_states, do: Atom.to_string(state)

  defp apns_view(apns) do
    %{
      "enabled" => apns.enabled,
      "credentials" => credentials_word(apns.credentials),
      "delivery" => delivery_word(apns.delivery),
      "reason" => delivery_reason(apns.reason)
    }
  end

  defp listener_word(status) when status in @listener_states, do: Atom.to_string(status)
  defp delivery_word(delivery) when delivery in @delivery_states, do: Atom.to_string(delivery)
  defp refusal_word(nil), do: nil
  defp refusal_word(class) when class in @refusal_classes, do: Atom.to_string(class)
  defp hold_word(nil), do: nil
  defp hold_word(hold) when hold in @holds, do: Atom.to_string(hold)
  defp listener_reason(nil), do: nil
  defp listener_reason(reason) when reason in @listener_reasons, do: Atom.to_string(reason)
  defp delivery_reason(nil), do: nil
  defp delivery_reason(reason) when reason in @delivery_reasons, do: Atom.to_string(reason)
  defp mdns_word(mdns) when mdns in @mdns_states, do: Atom.to_string(mdns)

  defp credentials_word(credentials) when credentials in @credential_states,
    do: Atom.to_string(credentials)

  defp pairing_view(nil), do: nil

  defp pairing_view(%{session_id: session_id, state: state}) when is_binary(session_id),
    do: %{"session_id" => session_id, "state" => state_word(state)}

  defp device_view(device) do
    %{
      "device_id" => device.device_id,
      "name" => device.name,
      "model" => device.model,
      "kind" => kind_word(device.kind),
      "platform" => optional_string(device.platform),
      "signer_role" => build_role(device.signer_role),
      "boot_state" => boot_state(device.boot_state),
      "push_registered" => device.push_registered,
      "created_at" => device.created_at,
      "last_seen" => device.last_seen
    }
  end

  defp kind_word(kind) when kind in @kinds, do: Atom.to_string(kind)

  defp optional_string(nil), do: nil
  defp optional_string(value) when is_binary(value), do: value

  defp build_role(nil), do: nil
  defp build_role(role) when role in @build_roles, do: Atom.to_string(role)

  defp boot_state(nil), do: nil

  defp boot_state(%{verified: verified, locked: locked})
       when is_boolean(verified) and is_boolean(locked),
       do: %{"verified" => verified, "locked" => locked}
end
