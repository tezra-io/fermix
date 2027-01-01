defmodule FermixChannels.Test.AppAttest do
  @moduledoc """
  Synthesized App Attest evidence for the pairing verifier's tests: a test
  root, an intermediate and a credential certificate carrying a P-256 key and
  the nonce extension (OID 1.2.840.113635.100.8.2), the authenticator data
  and the CBOR attestation object around them, and assertions signed with the
  attested key. Every field the verifier reads can be overridden, so each
  test builds exactly the evidence it refuses. The test's root goes to the
  verifier as its trust input; Apple's root is never involved.

  An assertion is signed the way an iPhone signs one, which the recorded
  assertion under `test/fixtures/mobile_attestation/appattest` proves:
  ECDSA with SHA-256 over the nonce as a message.
  """

  require Record

  alias FermixChannels.Mobile.AppAttest

  @hrl "public_key/include/public_key.hrl"
  Record.defrecordp(
    :tbs,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: @hrl)
  )

  Record.defrecordp(
    :spki,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: @hrl)
  )

  Record.defrecordp(:ext, :Extension, Record.extract(:Extension, from_lib: @hrl))

  @nonce_oid {1, 2, 840, 113_635, 100, 8, 2}
  @ecdsa_sha256 {1, 2, 840, 10_045, 4, 3, 2}
  @app_id "T3STT34M1D.io.tezra.fermix.test"
  @production_aaguid "appattest" <> <<0::56>>
  @development_aaguid "appattestdevelop"

  @doc "The App ID these tests pair: a Team ID that is no one's."
  def app_id, do: @app_id

  def production_aaguid, do: @production_aaguid
  def development_aaguid, do: @development_aaguid

  @doc "A pairing secret, a handshake static key and the client data hash that binds them."
  def pairing do
    secret = :crypto.strong_rand_bytes(32)
    {noise_pk, _private} = :crypto.generate_key(:ecdh, :x25519)

    %{
      secret: secret,
      noise_pk: noise_pk,
      client_data_hash: AppAttest.pairing_client_data_hash(secret, noise_pk)
    }
  end

  @doc "A self-signed CA: its key, certificate DER and subject name."
  def root(opts \\ []) do
    key = ec_key()
    name = Keyword.get(opts, :name, "Fermix Test App Attestation Root")
    der = sign(name, name, ec_spki(key), key, 1, default_validity(), ca_extensions())
    %{key: key, der: der, name: name}
  end

  @doc "An App Attest key: its private half, its X9.62 point and its key id."
  def key do
    {:ECPrivateKey, _version, _private, _params, point, _attributes} = private = ec_key()
    %{private: private, point: point, key_id: :crypto.hash(:sha256, point)}
  end

  @doc """
  An attestation as an iPhone makes one for `pairing`: the object, its key
  and the root it chains to. Options override the root (`:root`), the key
  (`:key`), what the authenticator data says (`:app_id`, `:aaguid`,
  `:counter`, `:flags`, `:credential_id`, `:extensions` as a map or raw
  bytes, `:credential_key` as raw bytes), the whole authenticator data
  (`:auth_data`), the client data hash the nonce is made from
  (`:client_data_hash`), the nonce extension's value (`:nonce_extension`, a
  list of values), the certificates' validity (`:leaf_validity`,
  `:intermediate_validity`), the leaf's key (`:leaf_spki`), further
  extensions of the leaf (`:leaf_extensions`, each `{oid, critical?, value}`),
  the point the intermediate names as its key (`:intermediate_point`), the
  certificates presented (`:x5c`, a function of leaf and intermediate) and
  the object's format (`:fmt`).
  """
  def attestation(pairing, opts \\ []) do
    root = Keyword.get_lazy(opts, :root, fn -> root() end)
    key = Keyword.get_lazy(opts, :key, fn -> key() end)
    auth_data = Keyword.get_lazy(opts, :auth_data, fn -> attested_data(key, opts) end)
    hash = Keyword.get(opts, :client_data_hash, pairing.client_data_hash)
    nonce = :crypto.hash(:sha256, auth_data <> hash)
    {leaf, intermediate} = certificates(root, key, nonce, opts)
    x5c = Keyword.get(opts, :x5c, &[&1, &2]).(leaf, intermediate)

    object =
      cbor(
        {:map,
         [
           {"fmt", Keyword.get(opts, :fmt, "apple-appattest")},
           {"attStmt",
            {:map, [{"x5c", Enum.map(x5c, &{:bytes, &1})}, {"receipt", {:bytes, "a receipt"}}]}},
           {"authData", {:bytes, auth_data}}
         ]}
      )

    %{root: root, key: key, object: object, auth_data: auth_data}
  end

  @doc "The evidence a socket hands the verifier for `attestation` and `pairing`."
  def evidence(attestation, pairing, overrides \\ %{}) do
    Map.merge(
      %{
        platform: "ios",
        kind: "apple_app_attest",
        key_id: attestation.key.key_id,
        object: attestation.object,
        client_data_hash: pairing.client_data_hash
      },
      overrides
    )
  end

  @doc """
  Trust inputs naming the attestation's root and the test App ID, listed as
  production lists the real one: a release build in the production
  environment, a development build in the development one.
  """
  def trust(attestation, overrides \\ %{}) do
    root = attestation.root
    pinned = %{der: root.der, otp: :public_key.pkix_decode_cert(root.der, :otp)}
    Map.merge(%{apple_roots: [pinned], app_ids: app_ids()}, overrides)
  end

  def app_ids(app_id \\ @app_id) do
    [
      %{role: :release, app_id: app_id, environment: :production, categories: [2, 4]},
      %{role: :development, app_id: app_id, environment: :development, categories: [3]}
    ]
  end

  @doc "The row facts of a key paired at counter zero, as `verify_assertion/4` takes them."
  def paired_key(key, overrides \\ %{}) do
    Map.merge(
      %{
        public_key: spki_der(key.point),
        app_id: @app_id,
        role: :development,
        counter: 0
      },
      overrides
    )
  end

  @doc "A P-256 SubjectPublicKeyInfo (DER) for an uncompressed point."
  def spki_der(<<4, _xy::binary-64>> = point) do
    <<0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08,
      0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00>> <> point
  end

  @doc """
  An assertion `key` signs over `client_data_hash`, as CBOR. Options override
  the counter (`:counter`, 1), the App ID (`:app_id`), the extensions
  (`:extensions`, a map or raw bytes), the flags byte (`:flags`), the whole
  authenticator data (`:auth_data`), the key that signs (`:signer`), how it
  signs (`:signing`: `:nonce_as_message` as an iPhone does, `:nonce_as_digest`
  or `:data_as_message` for the forms a verifier must refuse) and the
  signature's bytes (`:signature`).
  """
  def assertion(key, client_data_hash, opts \\ []) do
    auth_data = Keyword.get_lazy(opts, :auth_data, fn -> asserted_data(opts) end)
    signer = Keyword.get(opts, :signer, key)
    signing = Keyword.get(opts, :signing, :nonce_as_message)

    signature =
      Keyword.get_lazy(opts, :signature, fn ->
        sign_assertion(signing, auth_data, client_data_hash, signer.private)
      end)

    cbor({:map, [{"signature", {:bytes, signature}}, {"authenticatorData", {:bytes, auth_data}}]})
  end

  @doc "The extensions map an iPhone on iOS 27 writes, as the bytes after the key."
  def extensions(category, bundle_version) do
    cbor(
      {:map,
       [
         {"apple_validation_category_01", {:bytes, <<category::little-32>>}},
         {"apple_bundle_version_01", bundle_version}
       ]}
    )
  end

  @doc """
  Encodes a term as CBOR with definite lengths: an integer, `{:bytes, binary}`
  a byte string, a binary a text string, a list an array, `{:map, pairs}` a map
  in the order given (so a test can repeat a key), and `{:raw, bytes}` as it is.
  """
  def cbor(value) when is_integer(value) and value >= 0, do: head(0, value)
  def cbor(value) when is_integer(value), do: head(1, -1 - value)
  def cbor({:bytes, bytes}), do: head(2, byte_size(bytes)) <> bytes
  def cbor({:raw, bytes}), do: bytes
  def cbor(text) when is_binary(text), do: head(3, byte_size(text)) <> text
  def cbor(items) when is_list(items), do: head(4, length(items)) <> join(items, &cbor/1)

  def cbor({:map, pairs}),
    do: head(5, length(pairs)) <> join(pairs, fn {key, value} -> cbor(key) <> cbor(value) end)

  defp join(items, encode), do: items |> Enum.map(encode) |> IO.iodata_to_binary()

  defp head(major, argument) when argument < 24, do: <<major::3, argument::5>>
  defp head(major, argument) when argument < 0x100, do: <<major::3, 24::5, argument::8>>
  defp head(major, argument) when argument < 0x10000, do: <<major::3, 25::5, argument::16>>
  defp head(major, argument), do: <<major::3, 26::5, argument::32>>

  # rpIdHash, flags, counter, aaguid, the credential id and its key, then the
  # extensions. An iPhone's flags do not say what follows them: Apple's sample
  # has 0x40 with extensions, and iOS 27.0.1 writes 0xC0 with them and on an
  # assertion, which has no attested data. The verifier reads by layout, so
  # 0x40 stands here and `:flags` plants any other.
  defp attested_data(key, opts) do
    app_id = Keyword.get(opts, :app_id, @app_id)
    <<4, x::binary-32, y::binary-32>> = key.point

    credential_key =
      Keyword.get_lazy(opts, :credential_key, fn ->
        cbor({:map, [{1, 2}, {3, -7}, {-1, 1}, {-2, {:bytes, x}}, {-3, {:bytes, y}}]})
      end)

    IO.iodata_to_binary([
      :crypto.hash(:sha256, app_id),
      Keyword.get(opts, :flags, 0x40),
      <<Keyword.get(opts, :counter, 0)::32>>,
      Keyword.get(opts, :aaguid, @development_aaguid),
      <<32::16>>,
      Keyword.get(opts, :credential_id, key.key_id),
      credential_key,
      extension_bytes(Keyword.get(opts, :extensions))
    ])
  end

  defp asserted_data(opts) do
    app_id = Keyword.get(opts, :app_id, @app_id)

    IO.iodata_to_binary([
      :crypto.hash(:sha256, app_id),
      Keyword.get(opts, :flags, 0x40),
      <<Keyword.get(opts, :counter, 1)::32>>,
      extension_bytes(Keyword.get(opts, :extensions))
    ])
  end

  defp extension_bytes(nil), do: <<>>
  defp extension_bytes(bytes) when is_binary(bytes), do: bytes

  defp extension_bytes(%{category: category, bundle_version: version}),
    do: extensions(category, version)

  defp sign_assertion(:nonce_as_message, auth_data, hash, private),
    do: :public_key.sign(:crypto.hash(:sha256, auth_data <> hash), :sha256, private)

  defp sign_assertion(:nonce_as_digest, auth_data, hash, private),
    do: :public_key.sign({:digest, :crypto.hash(:sha256, auth_data <> hash)}, :sha256, private)

  defp sign_assertion(:data_as_message, auth_data, hash, private),
    do: :public_key.sign(auth_data <> hash, :sha256, private)

  defp certificates(root, key, nonce, opts) do
    inter_key = ec_key()
    inter_name = "Fermix Test App Attestation CA 1"

    intermediate =
      sign(
        inter_name,
        root.name,
        intermediate_spki(inter_key, Keyword.get(opts, :intermediate_point)),
        root.key,
        2,
        Keyword.get(opts, :intermediate_validity, default_validity()),
        ca_extensions()
      )

    nonces =
      Keyword.get(opts, :nonce_extension, [<<0x30, 0x24, 0xA1, 0x22, 0x04, 0x20>> <> nonce])

    extensions =
      [ext(extnID: {2, 5, 29, 15}, critical: true, extnValue: [:digitalSignature])] ++
        Enum.map(nonces, &ext(extnID: @nonce_oid, critical: false, extnValue: &1)) ++
        for {oid, critical?, value} <- Keyword.get(opts, :leaf_extensions, []) do
          ext(extnID: oid, critical: critical?, extnValue: value)
        end

    leaf =
      sign(
        "a test credential",
        inter_name,
        Keyword.get_lazy(opts, :leaf_spki, fn -> ec_spki(key.private) end),
        inter_key,
        3,
        Keyword.get(opts, :leaf_validity, default_validity()),
        extensions
      )

    {leaf, intermediate}
  end

  defp sign(subject, issuer, subject_key_info, issuer_key, serial, {not_before, not_after}, exts) do
    tbs(
      version: :v3,
      serialNumber: serial,
      signature: {:SignatureAlgorithm, @ecdsa_sha256, :asn1_NOVALUE},
      issuer: name(issuer),
      validity: {:Validity, time(not_before), time(not_after)},
      subject: name(subject),
      subjectPublicKeyInfo: subject_key_info,
      extensions: exts
    )
    |> :public_key.pkix_sign(issuer_key)
  end

  # The intermediate's own key, or the same key under another point: a
  # certificate the root really signed, naming a key that is none.
  defp intermediate_spki(key, nil), do: ec_spki(key)

  defp intermediate_spki({:ECPrivateKey, _version, _private, params, _public, _attrs}, point) do
    spki(
      algorithm: {:PublicKeyAlgorithm, {1, 2, 840, 10_045, 2, 1}, params},
      subjectPublicKey: {:ECPoint, point}
    )
  end

  @doc "An EC key on `curve`, P-256 unless named."
  def ec_key(curve \\ :secp256r1), do: :public_key.generate_key({:namedCurve, curve})

  @doc "The SubjectPublicKeyInfo of an EC key."
  def ec_spki({:ECPrivateKey, _version, _private, params, public, _attributes}) do
    spki(
      algorithm: {:PublicKeyAlgorithm, {1, 2, 840, 10_045, 2, 1}, params},
      subjectPublicKey: {:ECPoint, public}
    )
  end

  defp ca_extensions do
    [
      ext(
        extnID: {2, 5, 29, 19},
        critical: true,
        extnValue: {:BasicConstraints, true, :asn1_NOVALUE}
      ),
      ext(extnID: {2, 5, 29, 15}, critical: true, extnValue: [:keyCertSign])
    ]
  end

  defp default_validity do
    now = DateTime.utc_now()
    {DateTime.add(now, -365 * 86_400), DateTime.add(now, 5 * 365 * 86_400)}
  end

  defp name(common_name),
    do: {:rdnSequence, [[{:AttributeTypeAndValue, {2, 5, 4, 3}, {:utf8String, common_name}}]]}

  defp time(%DateTime{} = value),
    do: {:generalTime, value |> Calendar.strftime("%Y%m%d%H%M%SZ") |> String.to_charlist()}
end
