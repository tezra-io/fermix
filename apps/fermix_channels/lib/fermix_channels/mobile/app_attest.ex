defmodule FermixChannels.Mobile.AppAttest do
  @moduledoc """
  Verifies what an iPhone's App Attest proves (M19 section 6.5): the
  attestation in its `pair_request`, before the owner is asked, and the
  assertion in every `hello`, before the session is served. Both follow
  Apple's server procedure, "Validating apps that connect to your server".

  `verify_attestation/3` and `verify_assertion/4` are pure: each takes the
  phone's bytes and the trust inputs, and returns the facts it found or the
  one check that failed.

  At pairing the checks run in order: the object is App Attest's; its
  certificates chain to the pinned Apple root and are valid at the given time;
  the credential certificate's nonce is SHA-256 of the authenticator data and
  this pairing's client data hash; the key id is SHA-256 of the certificate's
  public key and is the credential id; the app is one `apple_app_ids.json`
  lists, in the environment and with the validation category its entry
  allows; the counter is zero. The client data hash
  (`pairing_client_data_hash/2`) binds the attested key to this window's
  secret and to the Noise key of this handshake.

  On every session the assertion's signature must verify with the paired key
  over this session's client data hash (`session_client_data_hash/1`), for
  the paired App ID, with a counter greater than the stored one. Apple signs
  the nonce, SHA-256 of the authenticator data and the client data hash, as a
  message: it is hashed again by ECDSA, and no other form is accepted.

  Authenticator data is read by its structure, not by its flags byte: an
  iPhone leaves the extensions bit clear on data that carries an extensions
  map, and sets the attested-data bit on an assertion that has none. After the
  fixed fields an attestation carries the credential, its key as one CBOR
  item, and then nothing or one CBOR map of extensions; an assertion carries
  nothing or that map. Anything else is refused.

  What App Attest does not say: it carries no verified-boot or jailbreak
  claim, so the facts here name the app and the environment and nothing about
  the phone's system.

  The trust inputs live in the export directory,
  `fermix_core/priv/mobile/attestation_roots.json` (its `apple_app_attest`
  roots) and `apple_app_ids.json`, and are embedded when this module compiles
  (`roots/0`, `app_ids/0`): a daemon never reads them, and a file that does
  not parse or a root that does not hash to its digest fails the build.
  """

  require Record

  alias FermixChannels.Mobile.Cbor

  @hrl "public_key/include/public_key.hrl"
  Record.defrecordp(:cert, :OTPCertificate, Record.extract(:OTPCertificate, from_lib: @hrl))
  Record.defrecordp(:tbs, :OTPTBSCertificate, Record.extract(:OTPTBSCertificate, from_lib: @hrl))

  Record.defrecordp(
    :spki,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: @hrl)
  )

  @pairing_label "fermix-mobile-attest-v2"
  @session_label "fermix-mobile-session-v2"
  @format "apple-appattest"
  @nonce_oid {1, 2, 840, 113_635, 100, 8, 2}
  @ec_public_key {1, 2, 840, 10_045, 2, 1}
  @p256 {1, 2, 840, 10_045, 3, 1, 7}
  # The DER every P-256 SubjectPublicKeyInfo starts with; the 65-byte
  # uncompressed point follows it.
  @spki_prefix <<0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
                 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00>>
  @production_aaguid "appattest" <> <<0::56>>
  # Apple's documents give two values for the development environment; either
  # is development, and neither is ever production.
  @development_aaguids ["appattestdevelop", "appattestsandbox"]
  @category_key "apple_validation_category_01"
  @bundle_version_key "apple_bundle_version_01"
  @max_bundle_version_bytes 64
  @control_chars ~r/[\x{0000}-\x{001F}\x{007F}-\x{009F}]/u
  @max_object_bytes 16 * 1_024
  @max_assertion_bytes 384
  @roles %{"development" => :development, "release" => :release}
  @environments %{"development" => :development, "production" => :production}

  # The trust files, read here at compile time only. A root's certificate must
  # hash to the digest written beside it, and every App ID entry names a known
  # role and environment once; anything else raises and fails the build.
  @trust_dir Path.expand("../../../../fermix_core/priv/mobile", __DIR__)
  @roots_path Path.join(@trust_dir, "attestation_roots.json")
  @app_ids_path Path.join(@trust_dir, "apple_app_ids.json")
  @external_resource @roots_path
  @external_resource @app_ids_path

  %{"apple_app_attest" => %{"roots" => [_first_root | _other_roots] = root_entries}} =
    @roots_path |> File.read!() |> Jason.decode!()

  @roots Enum.map(root_entries, fn %{"pem" => pem, "sha256" => digest} ->
           [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)

           if Base.encode16(:crypto.hash(:sha256, der), case: :lower) != digest,
             do: raise("attestation_roots.json: an Apple root does not hash to #{digest}")

           %{der: der, otp: :public_key.pkix_decode_cert(der, :otp)}
         end)

  %{"v" => 1, "entries" => app_id_entries} = @app_ids_path |> File.read!() |> Jason.decode!()

  @app_ids Enum.map(app_id_entries, fn %{
                                         "role" => role,
                                         "app_id" => <<_::binary>> = app_id,
                                         "environment" => environment,
                                         "categories" => categories
                                       } ->
             if not Regex.match?(~r/\A[A-Z0-9]{10}\.[A-Za-z0-9.-]+\z/, app_id),
               do: raise("apple_app_ids.json: #{app_id} is not a Team ID, a dot and a bundle ID")

             if not Enum.all?(categories, &(is_integer(&1) and &1 >= 0)),
               do: raise("apple_app_ids.json: #{app_id} lists a category that is not a number")

             %{
               role: Map.fetch!(@roles, role),
               app_id: app_id,
               environment: Map.fetch!(@environments, environment),
               categories: categories
             }
           end)

  if length(Enum.uniq_by(@app_ids, &{&1.app_id, &1.environment})) != length(@app_ids),
    do: raise("apple_app_ids.json: an App ID is listed twice for one environment")

  if length(Enum.uniq_by(@app_ids, &{&1.app_id, &1.role})) != length(@app_ids),
    do: raise("apple_app_ids.json: an App ID is listed twice for one role")

  # An iPhone pairs while the export lists its app.
  @platforms if(@app_ids == [], do: [], else: ["ios"])

  @checks ~w(apple_object apple_chain apple_nonce apple_key apple_application apple_counter)a

  @type role :: :development | :release
  @type environment :: :development | :production
  @type check ::
          :apple_object
          | :apple_chain
          | :apple_nonce
          | :apple_key
          | :apple_application
          | :apple_counter
  @typedoc "Why a check refused, for the log: a reason, never the phone's bytes."
  @type detail :: atom() | {atom(), term()}
  @type refusal :: %{reason: :attestation, check: check(), detail: detail()}
  @type root :: %{der: binary(), otp: tuple()}
  @typedoc "One build of the app Fermix pairs, as `apple_app_ids.json` lists it."
  @type app_id_entry :: %{
          role: role(),
          app_id: String.t(),
          environment: environment(),
          categories: [non_neg_integer()]
        }
  @type trust :: %{apple_roots: [root()], app_ids: [app_id_entry()]}

  @typedoc """
  What a `pair_request` gives this checker: the key id of its header, the
  attestation object of its tail, and the client data hash of this pairing.
  """
  @type evidence :: %{key_id: <<_::256>>, object: binary(), client_data_hash: binary()}

  @typedoc """
  What a verified attestation found. `app_attest_pk` is the attested key as a
  P-256 SubjectPublicKeyInfo (DER). The validation category and the bundle
  version are `nil` on an iPhone that names none (before iOS 27).
  """
  @type facts :: %{
          platform: String.t(),
          signer_role: role(),
          environment: environment(),
          app_id: String.t(),
          app_attest_pk: <<_::728>>,
          validation_category: non_neg_integer() | nil,
          bundle_version: String.t() | nil
        }

  @typedoc "The paired key an assertion is checked against, as its device row holds it."
  @type paired_key :: %{
          public_key: <<_::728>>,
          app_id: String.t(),
          role: role(),
          counter: non_neg_integer()
        }
  @type session_facts :: %{
          counter: pos_integer(),
          validation_category: non_neg_integer() | nil,
          bundle_version: String.t() | nil
        }

  @doc """
  The client data hash an iPhone attests its key with: SHA-256 of the label,
  the pairing window's secret and the Noise static key of the handshake.
  """
  @spec pairing_client_data_hash(<<_::256>>, <<_::256>>) :: <<_::256>>
  def pairing_client_data_hash(<<_::256>> = secret, <<_::256>> = noise_pk),
    do: :crypto.hash(:sha256, [@pairing_label, secret, noise_pk])

  @doc """
  The client data hash an iPhone signs each session's assertion over: SHA-256
  of the label and the Noise handshake hash of that session.
  """
  @spec session_client_data_hash(binary()) :: <<_::256>>
  def session_client_data_hash(handshake_hash)
      when is_binary(handshake_hash) and byte_size(handshake_hash) == 32,
      do: :crypto.hash(:sha256, [@session_label, handshake_hash])

  @doc "Apple's App Attest roots, embedded from `attestation_roots.json`."
  @spec roots() :: [root(), ...]
  def roots, do: @roots

  @doc "The builds of the app Fermix pairs, embedded from `apple_app_ids.json`."
  @spec app_ids() :: [app_id_entry()]
  def app_ids, do: @app_ids

  @doc """
  Every check an iPhone's proof can be refused by. Each has a sentence the
  owner reads when a pairing ends on it (`FermixCore.Management.Mobile`).
  """
  @spec checks() :: [check(), ...]
  def checks, do: @checks

  @doc "The platform this checker pairs, while `apple_app_ids.json` lists the app: `ios`, or none."
  @spec platforms() :: [String.t()]
  def platforms, do: @platforms

  @doc "The embedded trust inputs, as `verify_attestation/3` takes them."
  @spec trust() :: trust()
  def trust, do: %{apple_roots: @roots, app_ids: @app_ids}

  @doc "Whether `key` is a P-256 SubjectPublicKeyInfo with an uncompressed point."
  @spec public_key?(term()) :: boolean()
  def public_key?(<<@spki_prefix::binary, 4, _point::binary-64>>), do: true
  def public_key?(_key), do: false

  @doc """
  Verifies the attestation of `evidence` against `trust` at `now`. A refusal
  names the check that failed and a detail for the log: the reader's own
  reason, or what `:public_key` raised (the exception's module, `:if_clause`,
  or `:asn1_exit` for its ASN.1 runtime's exit).
  """
  @spec verify_attestation(evidence(), trust(), DateTime.t()) ::
          {:ok, facts()} | {:error, refusal()}
  def verify_attestation(
        %{key_id: <<_::256>> = key_id, object: object, client_data_hash: hash},
        %{apple_roots: roots, app_ids: app_ids},
        %DateTime{} = now
      )
      when is_binary(object) and is_binary(hash) and is_list(roots) and is_list(app_ids) do
    with {:ok, statement} <- read_object(object),
         {:ok, [{_der, credential} | _issuers] = certs} <- decode_chain(statement.x5c),
         :ok <- check_chain(certs, roots, now),
         :ok <- check_nonce(credential, statement.auth_data, hash),
         {:ok, point} <- check_key(credential, key_id),
         {:ok, attested} <- read_attested_data(statement.auth_data),
         :ok <- check_credential(attested, key_id),
         {:ok, entry} <- check_application(attested, app_ids),
         :ok <- check_fresh(attested) do
      {:ok, facts(entry, point, attested)}
    end
  end

  @doc """
  Verifies the assertion of a `hello` against the paired `key` and this
  session's `client_data_hash`. `app_ids` are the builds listed now: a key
  whose App ID and role are no longer listed is refused. The counter returned
  is greater than the key's, and is the caller's to store before the session
  is served.
  """
  @spec verify_assertion(binary(), paired_key(), <<_::256>>, [app_id_entry()]) ::
          {:ok, session_facts()} | {:error, refusal()}
  def verify_assertion(
        assertion,
        %{public_key: <<@spki_prefix::binary, point::binary-65>>, app_id: app_id} = key,
        <<_::256>> = client_data_hash,
        app_ids
      )
      when is_binary(assertion) and is_binary(app_id) and is_integer(key.counter) and
             key.counter >= 0 and is_atom(key.role) and is_list(app_ids) do
    with {:ok, signature, auth_data} <- read_assertion(assertion),
         :ok <- check_signature(signature, auth_data, client_data_hash, point),
         {:ok, asserted} <- read_asserted_data(auth_data),
         :ok <- check_paired_app(asserted, app_id),
         :ok <- check_later(asserted.counter, key.counter),
         {:ok, entry} <- paired_entry(app_ids, app_id, key.role),
         :ok <- check_category(entry, asserted.validation_category) do
      {:ok, Map.take(asserted, [:counter, :validation_category, :bundle_version])}
    end
  end

  # -- the attestation object -------------------------------------------------

  defp read_object(object) when byte_size(object) > @max_object_bytes,
    do: refuse(:apple_object, :too_large)

  defp read_object(object) do
    case Cbor.decode(object) do
      {:ok, %{"fmt" => @format, "attStmt" => %{"x5c" => x5c}, "authData" => {:bytes, auth_data}}}
      when is_list(x5c) ->
        {:ok, %{x5c: x5c, auth_data: auth_data}}

      {:ok, _other} ->
        refuse(:apple_object, :not_an_attestation_object)

      {:error, reason} ->
        refuse(:apple_object, {:malformed_cbor, reason})
    end
  end

  # Apple presents two certificates: the credential certificate and the one
  # intermediate that signed it. No longer chain is read, so nothing a phone
  # sends can stand as an issuer but a certificate the pinned root signed.
  defp decode_chain([{:bytes, credential}, {:bytes, intermediate}]),
    do: decode_certificates([credential, intermediate])

  defp decode_chain(_x5c), do: refuse(:apple_chain, :malformed_chain)

  defp decode_certificates(ders) do
    case map_all(ders, &decoded_pair/1) do
      {:ok, certs} -> {:ok, certs}
      {:error, failure} -> refuse(:apple_chain, {:malformed_certificate, failure})
    end
  end

  defp decoded_pair(der) do
    with {:ok, otp} <- public_key(fn -> :public_key.pkix_decode_cert(der, :otp) end),
         do: {:ok, {der, otp}}
  end

  # -- checks -----------------------------------------------------------------

  # The pinned root anchors the path and is trusted by its key, not its dates;
  # every presented certificate must be valid at `now`.
  defp check_chain(certs, roots, now) do
    with {:ok, anchor} <- anchor(certs, roots),
         :ok <- validate_path(anchor, certs) do
      check_validity(certs, now)
    end
  end

  defp anchor(certs, roots) do
    {_der, top} = List.last(certs)

    case public_key(fn -> Enum.find(roots, &:public_key.pkix_is_issuer(top, &1.otp)) end) do
      {:ok, nil} -> refuse(:apple_chain, :untrusted_root)
      {:ok, root} -> {:ok, root}
      {:error, failure} -> refuse(:apple_chain, {:malformed_certificate, failure})
    end
  end

  defp validate_path(anchor, certs) do
    path = certs |> Enum.reverse() |> Enum.map(fn {der, _otp} -> der end)
    options = [verify_fun: {&path_event/3, nil}]

    case public_key(fn -> :public_key.pkix_path_validation(anchor.der, path, options) end) do
      {:ok, {:ok, _result}} -> :ok
      {:ok, {:error, {:bad_cert, reason}}} when is_atom(reason) -> refuse(:apple_chain, reason)
      {:ok, {:error, {:bad_cert, _reason}}} -> refuse(:apple_chain, :invalid_path)
      {:error, failure} -> refuse(:apple_chain, {:malformed_certificate, failure})
    end
  end

  # :public_key judges dates by the host clock, so its expiry verdict is passed
  # over and check_validity/2 judges every certificate at `now` instead. These
  # clauses are the events it documents; they hold no logic of the verifier's.
  defp path_event(_cert, {:extension, _extension}, state), do: {:unknown, state}
  defp path_event(_cert, {:bad_cert, :cert_expired}, state), do: {:valid, state}
  defp path_event(_cert, {:bad_cert, reason}, _state), do: {:fail, reason}
  defp path_event(_cert, event, state) when event in [:valid, :valid_peer], do: {:valid, state}

  defp check_validity(certs, now) do
    case map_all(certs, fn {_der, otp} -> valid_at(otp, now) end) do
      {:ok, _valid} -> :ok
      {:error, reason} -> refuse(:apple_chain, reason)
    end
  end

  defp valid_at(cert(tbsCertificate: tbs(validity: {:Validity, from, to})), now) do
    with {:ok, not_before} <- certificate_time(from),
         {:ok, not_after} <- certificate_time(to) do
      if DateTime.compare(now, not_before) != :lt and DateTime.compare(now, not_after) != :gt,
        do: {:ok, :valid},
        else: {:error, :not_valid_now}
    end
  end

  # Apple writes the nonce as a DER sequence holding one tagged octet string.
  defp check_nonce(credential, auth_data, client_data_hash) do
    expected = :crypto.hash(:sha256, auth_data <> client_data_hash)

    case extension_values(credential, @nonce_oid) do
      [<<0x30, 0x24, 0xA1, 0x22, 0x04, 0x20, ^expected::binary-32>>] -> :ok
      [<<0x30, 0x24, 0xA1, 0x22, 0x04, 0x20, _other::binary-32>>] -> refuse(:apple_nonce, :other)
      [] -> refuse(:apple_nonce, :no_nonce)
      _values -> refuse(:apple_nonce, :malformed_nonce)
    end
  end

  # The key id is SHA-256 of the key's X9.62 uncompressed point, not of its
  # SubjectPublicKeyInfo.
  defp check_key(credential, key_id) do
    case public_key_info(credential) do
      spki(
        algorithm: {:PublicKeyAlgorithm, @ec_public_key, {:namedCurve, @p256}},
        subjectPublicKey: {:ECPoint, <<4, _xy::binary-64>> = point}
      ) ->
        if :crypto.hash(:sha256, point) == key_id,
          do: {:ok, point},
          else: refuse(:apple_key, :not_key_id)

      _other ->
        refuse(:apple_key, :not_p256)
    end
  end

  defp check_credential(%{credential_id: key_id}, key_id), do: :ok
  defp check_credential(_attested, _key_id), do: refuse(:apple_key, :credential_id_differs)

  defp check_application(attested, app_ids) do
    with {:ok, environment} <- environment(attested.aaguid),
         {:ok, listed} <- listed_app(attested.rp_id_hash, app_ids),
         {:ok, entry} <- environment_entry(listed, environment),
         :ok <- check_category(entry, attested.validation_category) do
      {:ok, entry}
    end
  end

  defp environment(@production_aaguid), do: {:ok, :production}
  defp environment(aaguid) when aaguid in @development_aaguids, do: {:ok, :development}
  defp environment(_aaguid), do: refuse(:apple_application, :unknown_environment)

  defp listed_app(rp_id_hash, app_ids) do
    case Enum.filter(app_ids, &(:crypto.hash(:sha256, &1.app_id) == rp_id_hash)) do
      [] -> refuse(:apple_application, :app_id_not_listed)
      listed -> {:ok, listed}
    end
  end

  defp environment_entry(listed, environment) do
    case Enum.find(listed, &(&1.environment == environment)) do
      nil -> refuse(:apple_application, {:environment_not_listed, environment})
      entry -> {:ok, entry}
    end
  end

  # An iPhone that names no category is judged by its environment alone.
  defp check_category(_entry, nil), do: :ok

  defp check_category(%{categories: categories}, category) do
    if category in categories,
      do: :ok,
      else: refuse(:apple_application, {:category_not_allowed, category})
  end

  defp check_fresh(%{counter: 0}), do: :ok
  defp check_fresh(_attested), do: refuse(:apple_counter, :not_zero)

  defp facts(entry, point, attested) do
    %{
      platform: "ios",
      signer_role: entry.role,
      environment: entry.environment,
      app_id: entry.app_id,
      app_attest_pk: @spki_prefix <> point,
      validation_category: attested.validation_category,
      bundle_version: attested.bundle_version
    }
  end

  # -- the assertion ----------------------------------------------------------

  defp read_assertion(assertion) when byte_size(assertion) > @max_assertion_bytes,
    do: refuse(:apple_object, :too_large)

  defp read_assertion(assertion) do
    case Cbor.decode(assertion) do
      {:ok, %{"signature" => {:bytes, signature}, "authenticatorData" => {:bytes, auth_data}}} ->
        {:ok, signature, auth_data}

      {:ok, _other} ->
        refuse(:apple_object, :not_an_assertion)

      {:error, reason} ->
        refuse(:apple_object, {:malformed_cbor, reason})
    end
  end

  # ECDSA with SHA-256 over the nonce as a message: the nonce is hashed again.
  # A signature by another key, or over another session's hash, fails here.
  defp check_signature(signature, auth_data, client_data_hash, point) do
    nonce = :crypto.hash(:sha256, auth_data <> client_data_hash)
    key = {{:ECPoint, point}, {:namedCurve, @p256}}

    case public_key(fn -> :public_key.verify(nonce, :sha256, signature, key) end) do
      {:ok, true} -> :ok
      {:ok, false} -> refuse(:apple_key, :signature_does_not_verify)
      {:error, failure} -> refuse(:apple_key, {:malformed_signature, failure})
    end
  end

  defp check_paired_app(%{rp_id_hash: rp_id_hash}, app_id) do
    if :crypto.hash(:sha256, app_id) == rp_id_hash,
      do: :ok,
      else: refuse(:apple_application, :other_app_id)
  end

  # A counter that stays or goes back is a replay, or a copy of the key.
  defp check_later(counter, stored) when counter > stored, do: :ok
  defp check_later(_counter, _stored), do: refuse(:apple_counter, :not_greater)

  defp paired_entry(app_ids, app_id, role) do
    case Enum.find(app_ids, &(&1.app_id == app_id and &1.role == role)) do
      nil -> refuse(:apple_application, :app_id_not_listed)
      entry -> {:ok, entry}
    end
  end

  # -- authenticator data -------------------------------------------------------

  # rpIdHash, flags, counter, aaguid, the credential id's length and the id,
  # the credential's key as one CBOR map, and then the extensions, if any.
  defp read_attested_data(
         <<rp_id_hash::binary-32, _flags::8, counter::32, aaguid::binary-16, 32::16,
           credential_id::binary-32, rest::binary>>
       ) do
    with {:ok, after_key} <- skip_credential_key(rest),
         {:ok, extensions} <- read_extensions(after_key) do
      {:ok,
       Map.merge(extensions, %{
         rp_id_hash: rp_id_hash,
         counter: counter,
         aaguid: aaguid,
         credential_id: credential_id
       })}
    end
  end

  defp read_attested_data(_auth_data), do: refuse(:apple_object, :malformed_authenticator_data)

  defp read_asserted_data(<<rp_id_hash::binary-32, _flags::8, counter::32, rest::binary>>) do
    with {:ok, extensions} <- read_extensions(rest) do
      {:ok, Map.merge(extensions, %{rp_id_hash: rp_id_hash, counter: counter})}
    end
  end

  defp read_asserted_data(_auth_data), do: refuse(:apple_object, :malformed_authenticator_data)

  # The key is the certificate's, which the chain proves; this copy of it is
  # stepped over.
  defp skip_credential_key(bytes) do
    case Cbor.decode_one(bytes) do
      {:ok, %{}, rest} -> {:ok, rest}
      {:ok, _other, _rest} -> refuse(:apple_object, :malformed_credential_key)
      {:error, reason} -> refuse(:apple_object, {:malformed_credential_key, reason})
    end
  end

  defp read_extensions(<<>>), do: {:ok, %{validation_category: nil, bundle_version: nil}}

  defp read_extensions(bytes) do
    case Cbor.decode(bytes) do
      {:ok, %{} = extensions} -> known_extensions(extensions)
      {:ok, _other} -> refuse(:apple_object, :malformed_extensions)
      {:error, reason} -> refuse(:apple_object, {:malformed_extensions, reason})
    end
  end

  # Only the two extensions this verifier reads are judged; another is skipped.
  defp known_extensions(extensions) do
    with {:ok, category} <- validation_category(extensions),
         {:ok, version} <- bundle_version(extensions) do
      {:ok, %{validation_category: category, bundle_version: version}}
    end
  end

  # Apple writes the category as a byte string of four bytes, a little-endian
  # number.
  defp validation_category(%{@category_key => {:bytes, <<category::little-32>>}}),
    do: {:ok, category}

  defp validation_category(extensions) when is_map_key(extensions, @category_key),
    do: refuse(:apple_object, :malformed_validation_category)

  defp validation_category(_extensions), do: {:ok, nil}

  defp bundle_version(%{@bundle_version_key => version}) do
    if is_binary(version) and byte_size(version) in 1..@max_bundle_version_bytes and
         not Regex.match?(@control_chars, version),
       do: {:ok, version},
       else: refuse(:apple_object, :malformed_bundle_version)
  end

  defp bundle_version(_extensions), do: {:ok, nil}

  # -- certificates -------------------------------------------------------------

  defp refuse(check, detail) when check in @checks,
    do: {:error, %{reason: :attestation, check: check, detail: detail}}

  # The one place :public_key reads a phone's bytes here. What it raises on
  # bytes that are not a certificate or a signature, or on a decoded
  # certificate it cannot handle, is named by the exception's module,
  # `:if_clause` or `:asn1_exit`, never by the bytes (see
  # `Mobile.Attestation`, whose mutated chains found these). `ErlangError` is
  # what `:crypto` raises for a key whose point is not on the curve, a
  # certificate's or a device row's.
  defp public_key(call) do
    {:ok, call.()}
  rescue
    error in [ArgumentError, CaseClauseError, ErlangError, FunctionClauseError, MatchError] ->
      {:error, error.__struct__}
  catch
    :error, :if_clause -> {:error, :if_clause}
    :exit, {:error, {:asn1, _reason}} -> {:error, :asn1_exit}
  end

  defp public_key_info(cert(tbsCertificate: tbs(subjectPublicKeyInfo: info))), do: info

  defp extension_values(cert(tbsCertificate: tbs(extensions: extensions)), oid) do
    for {:Extension, ^oid, _critical, value} <- List.wrap(extensions), do: value
  end

  defp certificate_time({:utcTime, chars}) when is_list(chars) do
    case List.to_string(chars) do
      <<year::binary-size(2), _rest::binary>> = text when year >= "50" ->
        generalized_time("19" <> text)

      text ->
        generalized_time("20" <> text)
    end
  end

  defp certificate_time({:generalTime, chars}) when is_list(chars),
    do: generalized_time(List.to_string(chars))

  defp generalized_time(
         <<year::binary-4, month::binary-2, day::binary-2, hour::binary-2, minute::binary-2,
           second::binary-2, "Z">>
       ) do
    case NaiveDateTime.from_iso8601("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}") do
      {:ok, naive} -> {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
      {:error, _reason} -> {:error, :malformed_validity}
    end
  end

  defp generalized_time(_text), do: {:error, :malformed_validity}

  defp map_all(items, fun) do
    result =
      Enum.reduce_while(items, {:ok, []}, fn item, {:ok, values} ->
        case fun.(item) do
          {:ok, value} -> {:cont, {:ok, [value | values]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, values} <- result, do: {:ok, Enum.reverse(values)}
  end
end
