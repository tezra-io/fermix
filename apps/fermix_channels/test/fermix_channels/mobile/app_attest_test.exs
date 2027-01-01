defmodule FermixChannels.Mobile.AppAttestTest do
  # M19 §6.5 and §14.2: an iPhone pairs only with an App Attest attestation
  # that chains to Apple's root, binds its key to this pairing window and to
  # the Noise key of this handshake, and names the official app in the
  # environment its entry allows, on a fresh key; and it is served only with
  # an assertion that key signed for this session, with a counter that grew.
  # Every refusal below is one check failing on otherwise genuine evidence.
  #
  # The recorded samples are what real iPhones made (see `SOURCE.md` beside
  # them). They are the proof for what a test that signs its own evidence
  # cannot prove: how Apple lays out its bytes, and what its signature covers.
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.AppAttest
  alias FermixChannels.Mobile.Attestation
  alias FermixChannels.Mobile.Cbor
  alias FermixChannels.Test.AppAttest, as: Attest
  alias FermixChannels.Test.AttestationChain, as: Chain

  @samples Path.expand("../../fixtures/mobile_attestation/appattest", __DIR__)

  setup do
    %{pairing: Attest.pairing(), now: DateTime.utc_now()}
  end

  defp verify(attestation, pairing, now, opts \\ []) do
    evidence = Attest.evidence(attestation, pairing, Keyword.get(opts, :evidence, %{}))
    trust = Attest.trust(attestation, Keyword.get(opts, :trust, %{}))
    AppAttest.verify_attestation(evidence, trust, now)
  end

  defp refused(check, detail),
    do: {:error, %{reason: :attestation, check: check, detail: detail}}

  describe "a genuine attestation" do
    test "verifies and yields the facts the owner is shown", ctx do
      attestation = Attest.attestation(ctx.pairing)

      assert {:ok, facts} = verify(attestation, ctx.pairing, ctx.now)

      assert facts == %{
               platform: "ios",
               signer_role: :development,
               environment: :development,
               app_id: Attest.app_id(),
               app_attest_pk: Attest.spki_der(attestation.key.point),
               validation_category: nil,
               bundle_version: nil
             }

      assert AppAttest.public_key?(facts.app_attest_pk)
    end

    test "a key made in the production environment is a release build", ctx do
      attestation = Attest.attestation(ctx.pairing, aaguid: Attest.production_aaguid())

      assert {:ok, %{signer_role: :release, environment: :production}} =
               verify(attestation, ctx.pairing, ctx.now)
    end

    test "either of Apple's two development values is the development environment", ctx do
      for aaguid <- ["appattestdevelop", "appattestsandbox"] do
        attestation = Attest.attestation(ctx.pairing, aaguid: aaguid)

        assert {:ok, %{signer_role: :development, environment: :development}} =
                 verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "the iOS 27 extensions are read, whatever the flags byte says", ctx do
      for flags <- [0x40, 0xC0, 0x00] do
        attestation =
          Attest.attestation(ctx.pairing,
            flags: flags,
            extensions: %{category: 3, bundle_version: "412"}
          )

        assert {:ok, %{validation_category: 3, bundle_version: "412"}} =
                 verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "an App Store or TestFlight build pairs as a release build", ctx do
      for category <- [2, 4] do
        attestation =
          Attest.attestation(ctx.pairing,
            aaguid: Attest.production_aaguid(),
            extensions: %{category: category, bundle_version: "412"}
          )

        assert {:ok, %{signer_role: :release, validation_category: ^category}} =
                 verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "an extension this verifier does not read is skipped", ctx do
      extensions =
        Attest.cbor(
          {:map,
           [
             {"apple_validation_category_01", {:bytes, <<3, 0, 0, 0>>}},
             {"apple_something_later_01", [1, 2, 3]}
           ]}
        )

      attestation = Attest.attestation(ctx.pairing, extensions: extensions)

      assert {:ok, %{validation_category: 3, bundle_version: nil}} =
               verify(attestation, ctx.pairing, ctx.now)
    end
  end

  # `Mobile.Attestation.verify/3` is the one front the pairing flow calls: the
  # kind of the proof picks the checker, and the platform the phone names must
  # be that kind's own.
  describe "through the shared front" do
    test "an iPhone's attestation is checked by this checker", ctx do
      attestation = Attest.attestation(ctx.pairing)
      evidence = Attest.evidence(attestation, ctx.pairing)

      assert {:ok, %{platform: "ios", signer_role: :development} = facts} =
               Attestation.verify(evidence, Attest.trust(attestation), ctx.now)

      assert {:ok, facts} ==
               AppAttest.verify_attestation(evidence, Attest.trust(attestation), ctx.now)
    end

    test "a refusal of this checker comes back as it is", ctx do
      attestation = Attest.attestation(ctx.pairing, counter: 1)

      assert refused(:apple_counter, :not_zero) ==
               Attestation.verify(
                 Attest.evidence(attestation, ctx.pairing),
                 Attest.trust(attestation),
                 ctx.now
               )
    end

    test "platform android with an Apple attestation is denied", ctx do
      attestation = Attest.attestation(ctx.pairing)
      evidence = Attest.evidence(attestation, ctx.pairing, %{platform: "android"})

      assert refused(:platform, :not_the_proofs_platform) ==
               Attestation.verify(evidence, Attest.trust(attestation), ctx.now)
    end

    test "platform ios with a KeyMint chain is denied", ctx do
      pairing = Chain.pairing()
      chain = Chain.chain(pairing)
      evidence = Chain.evidence(chain, pairing, %{platform: "ios"})

      assert refused(:platform, :not_the_proofs_platform) ==
               Attestation.verify(evidence, Chain.trust(chain), ctx.now)

      # The same chain pairs as the Android phone it is.
      assert {:ok, %{platform: "android"}} =
               Attestation.verify(Chain.evidence(chain, pairing), Chain.trust(chain), ctx.now)
    end

    test "a build that lists no iPhone app says the platform is unsupported", ctx do
      attestation = Attest.attestation(ctx.pairing)

      for platform <- ["ios", "android"] do
        evidence = Attest.evidence(attestation, ctx.pairing, %{platform: platform})

        assert {:error, %{reason: :platform_unsupported, check: :platform}} =
                 Attestation.verify(evidence, Attest.trust(attestation, %{app_ids: []}), ctx.now)
      end
    end

    test "this build pairs both phones" do
      assert Attestation.platforms() == ["android", "ios"]
    end
  end

  describe "the chain to Apple" do
    test "a chain to another root is refused", ctx do
      attestation = Attest.attestation(ctx.pairing)
      stranger = Attest.attestation(ctx.pairing, root: Attest.root(name: "Some Other Root"))

      assert refused(:apple_chain, :untrusted_root) ==
               AppAttest.verify_attestation(
                 Attest.evidence(attestation, ctx.pairing),
                 Attest.trust(stranger),
                 ctx.now
               )
    end

    test "a root of the pinned root's name and another key is refused", ctx do
      attestation = Attest.attestation(ctx.pairing)
      impostor = Attest.attestation(ctx.pairing, root: Attest.root())

      assert refused(:apple_chain, :invalid_signature) ==
               AppAttest.verify_attestation(
                 Attest.evidence(impostor, ctx.pairing),
                 Attest.trust(attestation),
                 ctx.now
               )
    end

    test "a credential certificate outside its validity at the daemon's clock", ctx do
      past = {DateTime.add(ctx.now, -3 * 86_400), DateTime.add(ctx.now, -86_400)}
      future = {DateTime.add(ctx.now, 86_400), DateTime.add(ctx.now, 3 * 86_400)}

      for validity <- [past, future] do
        attestation = Attest.attestation(ctx.pairing, leaf_validity: validity)

        assert refused(:apple_chain, :not_valid_now) ==
                 verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "the certificate is judged at the given time, not the host's", ctx do
      attestation = Attest.attestation(ctx.pairing)
      long_after = DateTime.add(ctx.now, 20 * 365 * 86_400)

      assert refused(:apple_chain, :not_valid_now) == verify(attestation, ctx.pairing, long_after)
    end

    test "an intermediate outside its validity is refused", ctx do
      past = {DateTime.add(ctx.now, -3 * 86_400), DateTime.add(ctx.now, -86_400)}
      attestation = Attest.attestation(ctx.pairing, intermediate_validity: past)

      assert refused(:apple_chain, :not_valid_now) == verify(attestation, ctx.pairing, ctx.now)
    end

    test "certificates out of order, alone or too many are refused", ctx do
      for {x5c, detail} <- [
            {&[&2, &1], :untrusted_root},
            {fn leaf, _intermediate -> [leaf] end, :malformed_chain},
            {fn leaf, intermediate -> [leaf, intermediate, intermediate] end, :malformed_chain},
            {fn leaf, intermediate -> [leaf | List.duplicate(intermediate, 4)] end,
             :malformed_chain}
          ] do
        attestation = Attest.attestation(ctx.pairing, x5c: x5c)
        assert refused(:apple_chain, detail) == verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "bytes that are no certificate are refused, never raised", ctx do
      attestation = Attest.attestation(ctx.pairing, x5c: fn _leaf, inter -> ["junk", inter] end)

      assert {:error, %{check: :apple_chain, detail: {:malformed_certificate, _failure}}} =
               verify(attestation, ctx.pairing, ctx.now)
    end

    # A critical extension says: refuse me if you do not know me.
    test "a credential certificate with a critical extension this verifier does not know", ctx do
      unknown = {{1, 2, 840, 113_635, 100, 8, 99}, true, <<5, 0>>}
      attestation = Attest.attestation(ctx.pairing, leaf_extensions: [unknown])

      assert refused(:apple_chain, :unknown_critical_extension) ==
               verify(attestation, ctx.pairing, ctx.now)

      harmless = {{1, 2, 840, 113_635, 100, 8, 99}, false, <<5, 0>>}
      attestation = Attest.attestation(ctx.pairing, leaf_extensions: [harmless])

      assert {:ok, _facts} = verify(attestation, ctx.pairing, ctx.now)
    end

    # The crypto library raises its own error for a key that is no point of
    # the curve; a certificate that names one is refused like any other.
    test "an intermediate whose key is no point of the curve is refused, never raised", ctx do
      attestation = Attest.attestation(ctx.pairing, intermediate_point: <<4, 7::512>>)

      assert refused(:apple_chain, {:malformed_certificate, ErlangError}) ==
               verify(attestation, ctx.pairing, ctx.now)
    end
  end

  describe "the binding to this pairing" do
    test "a nonce made from other client data is refused", ctx do
      attestation = Attest.attestation(ctx.pairing, client_data_hash: :crypto.hash(:sha256, "x"))
      assert refused(:apple_nonce, :other) == verify(attestation, ctx.pairing, ctx.now)
    end

    test "client data bound to another Noise static is refused", ctx do
      attestation = Attest.attestation(ctx.pairing)
      {other_static, _private} = :crypto.generate_key(:ecdh, :x25519)
      hash = AppAttest.pairing_client_data_hash(ctx.pairing.secret, other_static)

      assert refused(:apple_nonce, :other) ==
               verify(attestation, ctx.pairing, ctx.now, evidence: %{client_data_hash: hash})
    end

    test "another window's secret is refused", ctx do
      attestation = Attest.attestation(ctx.pairing)
      other_secret = :crypto.strong_rand_bytes(32)
      hash = AppAttest.pairing_client_data_hash(other_secret, ctx.pairing.noise_pk)

      assert refused(:apple_nonce, :other) ==
               verify(attestation, ctx.pairing, ctx.now, evidence: %{client_data_hash: hash})
    end

    test "the client data hash is the label, the secret and the static, in that order", ctx do
      %{secret: secret, noise_pk: noise_pk} = ctx.pairing

      assert AppAttest.pairing_client_data_hash(secret, noise_pk) ==
               :crypto.hash(:sha256, "fermix-mobile-attest-v2" <> secret <> noise_pk)
    end

    test "a certificate with no nonce, two, or one of another shape is refused", ctx do
      nonce = :crypto.strong_rand_bytes(32)

      for {values, detail} <- [
            {[], :no_nonce},
            {[<<0x04, 0x20>> <> nonce], :malformed_nonce},
            {[<<0x30, 0x24, 0xA1, 0x22, 0x04, 0x20>> <> nonce, <<0x04, 0x20>> <> nonce],
             :malformed_nonce}
          ] do
        attestation = Attest.attestation(ctx.pairing, nonce_extension: values)
        assert refused(:apple_nonce, detail) == verify(attestation, ctx.pairing, ctx.now)
      end
    end
  end

  describe "the key" do
    test "a key id that is not the X9.62 point's hash is refused", ctx do
      attestation = Attest.attestation(ctx.pairing)

      # The hash of the key's SubjectPublicKeyInfo is the one a reader might
      # take the key id for.
      for key_id <- [
            :crypto.hash(:sha256, Attest.spki_der(attestation.key.point)),
            :crypto.strong_rand_bytes(32)
          ] do
        assert refused(:apple_key, :not_key_id) ==
                 verify(attestation, ctx.pairing, ctx.now, evidence: %{key_id: key_id})
      end
    end

    test "a credential id that is not the key id is refused", ctx do
      attestation = Attest.attestation(ctx.pairing, credential_id: :crypto.strong_rand_bytes(32))

      assert refused(:apple_key, :credential_id_differs) ==
               verify(attestation, ctx.pairing, ctx.now)
    end

    test "a key on another curve is refused", ctx do
      other = Attest.ec_key(:secp384r1)
      attestation = Attest.attestation(ctx.pairing, leaf_spki: Attest.ec_spki(other))
      assert refused(:apple_key, :not_p256) == verify(attestation, ctx.pairing, ctx.now)
    end

    test "a counter that is not zero is refused", ctx do
      attestation = Attest.attestation(ctx.pairing, counter: 1)
      assert refused(:apple_counter, :not_zero) == verify(attestation, ctx.pairing, ctx.now)
    end
  end

  describe "the app" do
    test "an App ID that is not listed is refused", ctx do
      attestation = Attest.attestation(ctx.pairing, app_id: "T3STT34M1D.io.tezra.other")

      assert refused(:apple_application, :app_id_not_listed) ==
               verify(attestation, ctx.pairing, ctx.now)
    end

    test "a development key against a production entry, and the reverse", ctx do
      [release, development] = Attest.app_ids()

      for {aaguid, entries, environment} <- [
            {Attest.development_aaguid(), [release], :development},
            {Attest.production_aaguid(), [development], :production}
          ] do
        attestation = Attest.attestation(ctx.pairing, aaguid: aaguid)

        assert refused(:apple_application, {:environment_not_listed, environment}) ==
                 verify(attestation, ctx.pairing, ctx.now, trust: %{app_ids: entries})
      end
    end

    test "an environment Apple does not name is refused", ctx do
      attestation = Attest.attestation(ctx.pairing, aaguid: "appattestproduct")

      assert refused(:apple_application, :unknown_environment) ==
               verify(attestation, ctx.pairing, ctx.now)
    end

    test "a build signed for development is refused as a release build", ctx do
      attestation =
        Attest.attestation(ctx.pairing,
          aaguid: Attest.production_aaguid(),
          extensions: %{category: 3, bundle_version: "412"}
        )

      assert refused(:apple_application, {:category_not_allowed, 3}) ==
               verify(attestation, ctx.pairing, ctx.now)
    end

    test "a category its entry does not list is refused in either environment", ctx do
      for {aaguid, category} <- [
            {Attest.development_aaguid(), 4},
            {Attest.production_aaguid(), 5},
            {Attest.production_aaguid(), 0}
          ] do
        attestation =
          Attest.attestation(ctx.pairing,
            aaguid: aaguid,
            extensions: %{category: category, bundle_version: "412"}
          )

        assert refused(:apple_application, {:category_not_allowed, category}) ==
                 verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "no listed App ID at all refuses every attestation", ctx do
      attestation = Attest.attestation(ctx.pairing)

      assert refused(:apple_application, :app_id_not_listed) ==
               verify(attestation, ctx.pairing, ctx.now, trust: %{app_ids: []})
    end
  end

  describe "the object's shape" do
    test "bytes that are not the object are refused, never raised", ctx do
      attestation = Attest.attestation(ctx.pairing)
      cut = binary_part(attestation.object, 0, byte_size(attestation.object) - 1)

      for {object, detail} <- [
            {"", {:malformed_cbor, :truncated}},
            {cut, {:malformed_cbor, :truncated}},
            {attestation.object <> <<0>>, {:malformed_cbor, :trailing_bytes}},
            {Attest.cbor([1, 2, 3]), :not_an_attestation_object},
            {Attest.cbor({:map, [{"fmt", "apple-appattest"}]}), :not_an_attestation_object},
            {:binary.copy(<<0>>, 16 * 1_024 + 1), :too_large}
          ] do
        assert refused(:apple_object, detail) ==
                 verify(attestation, ctx.pairing, ctx.now, evidence: %{object: object})
      end
    end

    test "another format is refused", ctx do
      attestation = Attest.attestation(ctx.pairing, fmt: "packed")

      assert refused(:apple_object, :not_an_attestation_object) ==
               verify(attestation, ctx.pairing, ctx.now)
    end

    test "authenticator data of another shape is refused", ctx do
      key = Attest.key()
      genuine = Attest.attestation(ctx.pairing, key: key).auth_data
      <<head::binary-55, _id::binary-32, _rest::binary>> = genuine
      <<before_length::binary-53, _length::16>> = head

      for {auth_data, detail} <- [
            {binary_part(genuine, 0, 36), :malformed_authenticator_data},
            {before_length <> <<16::16>> <> :binary.copy(<<1>>, 80),
             :malformed_authenticator_data},
            {head <> key.key_id, {:malformed_credential_key, :truncated}},
            {head <> key.key_id <> Attest.cbor([1]), :malformed_credential_key},
            {genuine <> <<0>>, :malformed_extensions},
            {genuine <> Attest.cbor({:map, []}) <> <<0>>,
             {:malformed_extensions, :trailing_bytes}}
          ] do
        attestation = Attest.attestation(ctx.pairing, key: key, auth_data: auth_data)
        assert refused(:apple_object, detail) == verify(attestation, ctx.pairing, ctx.now)
      end
    end

    test "an extension of another type is refused", ctx do
      for {key, value, detail} <- [
            {"apple_validation_category_01", 3, :malformed_validation_category},
            {"apple_validation_category_01", {:bytes, <<3>>}, :malformed_validation_category},
            {"apple_bundle_version_01", {:bytes, "412"}, :malformed_bundle_version},
            {"apple_bundle_version_01", "", :malformed_bundle_version},
            {"apple_bundle_version_01", "4\e[2J", :malformed_bundle_version},
            {"apple_bundle_version_01", String.duplicate("4", 65), :malformed_bundle_version}
          ] do
        extensions = Attest.cbor({:map, [{key, value}]})
        attestation = Attest.attestation(ctx.pairing, extensions: extensions)
        assert refused(:apple_object, detail) == verify(attestation, ctx.pairing, ctx.now)
      end
    end
  end

  describe "a session's assertion" do
    setup ctx do
      key = Attest.key()
      hash = AppAttest.session_client_data_hash(:crypto.strong_rand_bytes(32))
      Map.merge(ctx, %{key: key, hash: hash, app_ids: Attest.app_ids()})
    end

    test "verifies and yields the counter to store", ctx do
      assertion = Attest.assertion(ctx.key, ctx.hash, counter: 7)

      assert {:ok, facts} =
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key, %{counter: 6}),
                 ctx.hash,
                 ctx.app_ids
               )

      assert facts == %{counter: 7, validation_category: nil, bundle_version: nil}
    end

    test "the session's client data hash is the label and the handshake hash" do
      handshake_hash = :crypto.strong_rand_bytes(32)

      assert AppAttest.session_client_data_hash(handshake_hash) ==
               :crypto.hash(:sha256, "fermix-mobile-session-v2" <> handshake_hash)
    end

    test "a replayed assertion is refused: a counter equal or lower", ctx do
      assertion = Attest.assertion(ctx.key, ctx.hash, counter: 7)

      for stored <- [7, 8, 4_294_967_295] do
        assert refused(:apple_counter, :not_greater) ==
                 AppAttest.verify_assertion(
                   assertion,
                   Attest.paired_key(ctx.key, %{counter: stored}),
                   ctx.hash,
                   ctx.app_ids
                 )
      end
    end

    test "an assertion bound to another handshake hash is refused", ctx do
      other = AppAttest.session_client_data_hash(:crypto.strong_rand_bytes(32))
      assertion = Attest.assertion(ctx.key, other)

      assert refused(:apple_key, :signature_does_not_verify) ==
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key),
                 ctx.hash,
                 ctx.app_ids
               )
    end

    test "an assertion signed by another key is refused", ctx do
      assertion = Attest.assertion(ctx.key, ctx.hash, signer: Attest.key())

      assert refused(:apple_key, :signature_does_not_verify) ==
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key),
                 ctx.hash,
                 ctx.app_ids
               )
    end

    test "only the form an iPhone signs is accepted: the nonce hashed again", ctx do
      for signing <- [:nonce_as_digest, :data_as_message] do
        assertion = Attest.assertion(ctx.key, ctx.hash, signing: signing)

        assert refused(:apple_key, :signature_does_not_verify) ==
                 AppAttest.verify_assertion(
                   assertion,
                   Attest.paired_key(ctx.key),
                   ctx.hash,
                   ctx.app_ids
                 )
      end
    end

    test "a signature that is no signature is refused, never raised", ctx do
      for signature <- ["", "junk", <<0x30, 0x02, 0x02, 0x00>>, :crypto.strong_rand_bytes(70)] do
        assertion = Attest.assertion(ctx.key, ctx.hash, signature: signature)

        assert {:error, %{reason: :attestation, check: :apple_key}} =
                 AppAttest.verify_assertion(
                   assertion,
                   Attest.paired_key(ctx.key),
                   ctx.hash,
                   ctx.app_ids
                 )
      end
    end

    # A device row edited by hand may hold a key of the right shape that is
    # no point of the curve: its sessions are refused, and none takes the
    # socket's process down.
    test "a paired key that is no point of the curve is refused, never raised", ctx do
      assertion = Attest.assertion(ctx.key, ctx.hash)
      off_curve = Attest.spki_der(<<4, 7::512>>)
      assert AppAttest.public_key?(off_curve)

      assert refused(:apple_key, {:malformed_signature, ErlangError}) ==
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key, %{public_key: off_curve}),
                 ctx.hash,
                 ctx.app_ids
               )
    end

    test "an assertion for another App ID is refused", ctx do
      assertion = Attest.assertion(ctx.key, ctx.hash, app_id: "T3STT34M1D.io.tezra.other")

      assert refused(:apple_application, :other_app_id) ==
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key),
                 ctx.hash,
                 ctx.app_ids
               )
    end

    test "a key whose App ID and role are no longer listed is refused", ctx do
      assertion = Attest.assertion(ctx.key, ctx.hash)
      [release, _development] = ctx.app_ids

      assert refused(:apple_application, :app_id_not_listed) ==
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key),
                 ctx.hash,
                 [release]
               )
    end

    test "the iOS 27 extensions are read, and a category its entry lists passes", ctx do
      for {role, category} <- [{:development, 3}, {:release, 2}, {:release, 4}] do
        assertion =
          Attest.assertion(ctx.key, ctx.hash,
            extensions: %{category: category, bundle_version: "413"}
          )

        assert {:ok, %{counter: 1, validation_category: ^category, bundle_version: "413"}} =
                 AppAttest.verify_assertion(
                   assertion,
                   Attest.paired_key(ctx.key, %{role: role}),
                   ctx.hash,
                   ctx.app_ids
                 )
      end
    end

    test "a category the paired role does not list is refused", ctx do
      assertion =
        Attest.assertion(ctx.key, ctx.hash, extensions: %{category: 3, bundle_version: "413"})

      assert refused(:apple_application, {:category_not_allowed, 3}) ==
               AppAttest.verify_assertion(
                 assertion,
                 Attest.paired_key(ctx.key, %{role: :release}),
                 ctx.hash,
                 ctx.app_ids
               )
    end

    test "bytes that are not an assertion are refused, never raised", ctx do
      genuine = Attest.assertion(ctx.key, ctx.hash)

      for {assertion, detail} <- [
            {"", {:malformed_cbor, :truncated}},
            {genuine <> <<0>>, {:malformed_cbor, :trailing_bytes}},
            {Attest.cbor({:map, [{"signature", {:bytes, "s"}}]}), :not_an_assertion},
            {Attest.cbor({:map, [{"signature", "s"}, {"authenticatorData", "a"}]}),
             :not_an_assertion},
            {:binary.copy(<<0>>, 385), :too_large}
          ] do
        assert refused(:apple_object, detail) ==
                 AppAttest.verify_assertion(
                   assertion,
                   Attest.paired_key(ctx.key),
                   ctx.hash,
                   ctx.app_ids
                 )
      end
    end

    test "authenticator data of another shape is refused", ctx do
      for {auth_data, detail} <- [
            {:binary.copy(<<1>>, 36), :malformed_authenticator_data},
            {:binary.copy(<<1>>, 37) <> <<0>>, :malformed_extensions}
          ] do
        assertion = Attest.assertion(ctx.key, ctx.hash, auth_data: auth_data)

        assert refused(:apple_object, detail) ==
                 AppAttest.verify_assertion(
                   assertion,
                   Attest.paired_key(ctx.key),
                   ctx.hash,
                   ctx.app_ids
                 )
      end
    end
  end

  describe "the embedded trust inputs" do
    test "Apple's root is pinned, and the app is listed once for each build" do
      assert [%{der: der}] = AppAttest.roots()

      assert Base.encode16(:crypto.hash(:sha256, der), case: :lower) ==
               "1cb9823ba28ba6ad2d33a006941de2ae4f513ef1d4e831b9f7e0fa7b6242c932"

      assert AppAttest.app_ids() == [
               %{
                 role: :release,
                 app_id: "54A57TH9BJ.io.tezra.fermix",
                 environment: :production,
                 categories: [2, 4]
               },
               %{
                 role: :development,
                 app_id: "54A57TH9BJ.io.tezra.fermix",
                 environment: :development,
                 categories: [3]
               }
             ]

      assert AppAttest.trust() == %{apple_roots: AppAttest.roots(), app_ids: AppAttest.app_ids()}
    end

    test "a public key is a P-256 SubjectPublicKeyInfo with an uncompressed point" do
      key = Attest.key()
      spki = Attest.spki_der(key.point)
      <<prefix::binary-26, 4, xy::binary-64>> = spki

      assert AppAttest.public_key?(spki)
      refute AppAttest.public_key?(key.point)
      refute AppAttest.public_key?(prefix <> <<2>> <> xy)
      refute AppAttest.public_key?(spki <> <<0>>)
      refute AppAttest.public_key?(nil)
    end
  end

  # What real iPhones made, against the pinned Apple root.
  describe "recorded from real iPhones" do
    test "an iPhone on iOS 14.4, development environment: its attestation pairs" do
      sample = vee_sample()

      assert {:ok, facts} =
               AppAttest.verify_attestation(sample.evidence, sample.trust, sample.recorded_at)

      assert %{
               platform: "ios",
               signer_role: :development,
               environment: :development,
               app_id: "6MURL8TA57.de.vincent-haupert.apple-appattest-poc",
               validation_category: nil,
               bundle_version: nil
             } = facts

      <<_prefix::binary-26, point::binary-65>> = facts.app_attest_pk
      assert :crypto.hash(:sha256, point) == sample.evidence.key_id
    end

    # The design said the signature covers the nonce "not hashed twice". This
    # assertion, which no code of ours signed, verifies only when the nonce is
    # the message ECDSA hashes again.
    test "its assertion verifies with the nonce as the message, and in no other form" do
      sample = vee_sample()

      {:ok, facts} =
        AppAttest.verify_attestation(sample.evidence, sample.trust, sample.recorded_at)

      key = %{
        public_key: facts.app_attest_pk,
        app_id: facts.app_id,
        role: facts.signer_role,
        counter: 0
      }

      assert {:ok, %{counter: 1, validation_category: nil, bundle_version: nil}} =
               AppAttest.verify_assertion(
                 sample.assertion,
                 key,
                 sample.assertion_hash,
                 sample.trust.app_ids
               )

      {:ok, %{"signature" => {:bytes, signature}, "authenticatorData" => {:bytes, auth_data}}} =
        Cbor.decode(sample.assertion)

      <<_prefix::binary-26, point::binary-65>> = facts.app_attest_pk
      public = {{:ECPoint, point}, {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}}}
      nonce = :crypto.hash(:sha256, auth_data <> sample.assertion_hash)

      assert :public_key.verify(nonce, :sha256, signature, public)
      refute :public_key.verify({:digest, nonce}, :sha256, signature, public)
      refute :public_key.verify(auth_data <> sample.assertion_hash, :sha256, signature, public)

      # An iPhone sets the attested-data bit on an assertion that carries none.
      assert <<_rp_id_hash::binary-32, 0x40, 1::32>> = auth_data
    end

    test "its assertion is refused once the counter is stored, and for another session" do
      sample = vee_sample()

      {:ok, facts} =
        AppAttest.verify_attestation(sample.evidence, sample.trust, sample.recorded_at)

      key = %{
        public_key: facts.app_attest_pk,
        app_id: facts.app_id,
        role: facts.signer_role,
        counter: 1
      }

      assert refused(:apple_counter, :not_greater) ==
               AppAttest.verify_assertion(
                 sample.assertion,
                 key,
                 sample.assertion_hash,
                 sample.trust.app_ids
               )

      assert refused(:apple_key, :signature_does_not_verify) ==
               AppAttest.verify_assertion(
                 sample.assertion,
                 %{key | counter: 0},
                 :crypto.hash(:sha256, "another session"),
                 sample.trust.app_ids
               )
    end

    test "the recorded attestation is refused for each failure planted on it" do
      sample = vee_sample()
      stranger = Attest.trust(%{root: Attest.root()}, %{app_ids: sample.trust.app_ids})
      [entry] = sample.trust.app_ids

      for {evidence, trust, now, check, detail} <- [
            {sample.evidence, stranger, sample.recorded_at, :apple_chain, :untrusted_root},
            {sample.evidence, sample.trust, ~U[2021-01-27 00:00:00Z], :apple_chain,
             :not_valid_now},
            {sample.evidence, sample.trust, ~U[2021-01-21 00:00:00Z], :apple_chain,
             :not_valid_now},
            {%{sample.evidence | client_data_hash: :crypto.hash(:sha256, "other")}, sample.trust,
             sample.recorded_at, :apple_nonce, :other},
            {%{sample.evidence | key_id: :crypto.hash(:sha256, "other")}, sample.trust,
             sample.recorded_at, :apple_key, :not_key_id},
            {sample.evidence, %{sample.trust | app_ids: Attest.app_ids()}, sample.recorded_at,
             :apple_application, :app_id_not_listed},
            {sample.evidence,
             %{sample.trust | app_ids: [%{entry | environment: :production, role: :release}]},
             sample.recorded_at, :apple_application, {:environment_not_listed, :development}}
          ] do
        assert refused(check, detail) == AppAttest.verify_attestation(evidence, trust, now)
      end
    end

    test "an iPhone in the production environment, before iOS 27: its attestation pairs" do
      sample = @samples |> Path.join("node-app-attest/attestation-production.json") |> read_json()
      app_id = "V8H6LQ9448.io.uebelacker.AppAttestExample"

      evidence = %{
        key_id: Base.decode64!(sample["keyId"]),
        object: Base.decode64!(sample["attestation"]),
        # The library this sample comes from hashes the challenge's bytes.
        client_data_hash: :crypto.hash(:sha256, Base.decode64!(sample["challenge"]))
      }

      trust = %{apple_roots: AppAttest.roots(), app_ids: Attest.app_ids(app_id)}

      assert {:ok,
              %{
                signer_role: :release,
                environment: :production,
                app_id: ^app_id,
                validation_category: nil,
                bundle_version: nil
              }} = AppAttest.verify_attestation(evidence, trust, ~U[2024-02-07 00:00:00Z])

      [release, development] = trust.app_ids

      assert refused(:apple_application, {:environment_not_listed, :production}) ==
               AppAttest.verify_attestation(
                 evidence,
                 %{trust | app_ids: [development]},
                 ~U[2024-02-07 00:00:00Z]
               )

      assert {:ok, _facts} =
               AppAttest.verify_attestation(
                 evidence,
                 %{trust | app_ids: [release]},
                 ~U[2024-02-07 00:00:00Z]
               )
    end

    # Apple's own sample, from its attestation object validation guide: the
    # one public attestation that carries the iOS 27 extensions. Apple passes
    # the challenge itself as the client data hash, and leaves the extensions
    # bit of the flags clear.
    test "Apple's sample with the iOS 27 extensions is read as Apple documents it" do
      sample = @samples |> Path.join("node-app-attest/attestation-extensions.json") |> read_json()
      app_id = sample["teamIdentifier"] <> "." <> sample["bundleIdentifier"]
      now = ~U[2026-04-21 00:00:00Z]

      evidence = %{
        key_id: Base.decode64!(sample["keyId"]),
        object: Base.decode64!(sample["attestation"]),
        client_data_hash: sample["challenge"]
      }

      entry = %{role: :release, app_id: app_id, environment: :production, categories: [1]}
      trust = %{apple_roots: AppAttest.roots(), app_ids: [entry]}

      assert sample["validationCategory"] == 1
      assert sample["bundleVersion"] == "1"

      assert {:ok,
              %{
                signer_role: :release,
                environment: :production,
                validation_category: 1,
                bundle_version: "1"
              }} = AppAttest.verify_attestation(evidence, trust, now)

      assert refused(:apple_application, {:category_not_allowed, 1}) ==
               AppAttest.verify_attestation(
                 evidence,
                 %{trust | app_ids: [%{entry | categories: [2, 4]}]},
                 now
               )

      assert refused(:apple_chain, :not_valid_now) ==
               AppAttest.verify_attestation(evidence, trust, ~U[2026-04-24 00:00:00Z])
    end

    # What the Fermix app itself made on an iPhone 16e (iOS 27.0.1), checked
    # against the trust this engine ships. The app computed its hashes from
    # its own code, so these also hold the two sides to one binding.
    test "the Fermix app's development build pairs with the engine's own trust" do
      sample = fermix_sample("ios-27.0.1-development.json")
      trust = AppAttest.trust()

      assert sample.evidence.client_data_hash == sample.recorded_client_data_hash

      assert {:ok, facts} =
               AppAttest.verify_attestation(sample.evidence, trust, sample.recorded_at)

      assert %{
               platform: "ios",
               signer_role: :development,
               environment: :development,
               app_id: "54A57TH9BJ.io.tezra.fermix",
               validation_category: 3,
               bundle_version: "1"
             } = facts

      evidence = Map.merge(sample.evidence, %{platform: "ios", kind: "apple_app_attest"})
      assert {:ok, ^facts} = Attestation.verify(evidence, trust, sample.recorded_at)

      # Apple's certificate for the key lives three days around the attestation.
      for days <- [-2, 4] do
        assert refused(:apple_chain, :not_valid_now) ==
                 AppAttest.verify_attestation(
                   sample.evidence,
                   trust,
                   DateTime.add(sample.recorded_at, days, :day)
                 )
      end
    end

    test "its sessions' assertions verify in the order it made them, each once" do
      sample = fermix_sample("ios-27.0.1-development.json")
      app_ids = AppAttest.app_ids()

      {:ok, facts} =
        AppAttest.verify_attestation(sample.evidence, AppAttest.trust(), sample.recorded_at)

      paired = %{
        public_key: facts.app_attest_pk,
        app_id: facts.app_id,
        role: facts.signer_role,
        counter: 0
      }

      served =
        Enum.reduce(sample.assertions, paired, fn assertion, key ->
          assert assertion.client_data_hash == assertion.recorded_client_data_hash

          assert {:ok, %{counter: counter, validation_category: 3, bundle_version: "1"}} =
                   AppAttest.verify_assertion(
                     assertion.bytes,
                     key,
                     assertion.client_data_hash,
                     app_ids
                   )

          assert counter == key.counter + 1

          assert refused(:apple_counter, :not_greater) ==
                   AppAttest.verify_assertion(
                     assertion.bytes,
                     %{key | counter: counter},
                     assertion.client_data_hash,
                     app_ids
                   )

          %{key | counter: counter}
        end)

      assert served.counter == 3
    end

    # On iOS 27 the flags of an assertion say both that attested credential
    # data follows and that extensions do. Only the extensions follow the
    # counter: a reader that believed the flags would refuse every session.
    test "an iOS 27 assertion is read by its layout, not by its flags" do
      sample = fermix_sample("ios-27.0.1-development.json")
      [first | _later] = sample.assertions

      {:ok, %{"signature" => {:bytes, signature}, "authenticatorData" => {:bytes, auth_data}}} =
        Cbor.decode(first.bytes)

      assert <<_rp_id_hash::binary-32, 0xC0, 1::32, extensions::binary>> = auth_data

      assert {:ok,
              %{
                "apple_validation_category_01" => {:bytes, <<3, 0, 0, 0>>},
                "apple_bundle_version_01" => "1"
              }} == Cbor.decode(extensions)

      {:ok, %{app_attest_pk: <<_prefix::binary-26, point::binary-65>>}} =
        AppAttest.verify_attestation(sample.evidence, AppAttest.trust(), sample.recorded_at)

      public = {{:ECPoint, point}, {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}}}
      nonce = :crypto.hash(:sha256, auth_data <> first.client_data_hash)

      assert :public_key.verify(nonce, :sha256, signature, public)
      refute :public_key.verify({:digest, nonce}, :sha256, signature, public)
    end

    # A build Xcode signed with the production entitlement: Apple's production
    # environment, and the category of a development-signed build. The
    # environment alone does not tell a release (M19 §14.2).
    test "a development-signed build in the production environment is no release" do
      sample = fermix_sample("ios-27.0.1-production-entitlement.json")
      trust = AppAttest.trust()

      assert refused(:apple_application, {:category_not_allowed, 3}) ==
               AppAttest.verify_attestation(sample.evidence, trust, sample.recorded_at)

      # Nor is it served on a row a release paired: the same refusal at a
      # session, shown by an engine that would have let this build pair.
      lenient = for entry <- trust.app_ids, do: %{entry | categories: [2, 3, 4]}

      assert {:ok, %{signer_role: :release, environment: :production} = facts} =
               AppAttest.verify_attestation(
                 sample.evidence,
                 %{trust | app_ids: lenient},
                 sample.recorded_at
               )

      key = %{public_key: facts.app_attest_pk, app_id: facts.app_id, role: :release, counter: 0}
      [first | _later] = sample.assertions

      assert {:ok, %{counter: 1, validation_category: 3}} =
               AppAttest.verify_assertion(first.bytes, key, first.client_data_hash, lenient)

      assert refused(:apple_application, {:category_not_allowed, 3}) ==
               AppAttest.verify_assertion(
                 first.bytes,
                 key,
                 first.client_data_hash,
                 trust.app_ids
               )
    end
  end

  defp fermix_sample(name) do
    sample = @samples |> Path.join("fermix-ios") |> Path.join(name) |> read_json()
    {:ok, recorded_at, 0} = DateTime.from_iso8601(sample["recorded_at"])

    client_data_hash =
      AppAttest.pairing_client_data_hash(
        Base.decode64!(sample["secret"]),
        Base.decode64!(sample["noise_public_key"])
      )

    %{
      evidence: %{
        key_id: Base.decode64!(sample["key_id"]),
        object: Base.decode64!(sample["attestation"]),
        client_data_hash: client_data_hash
      },
      recorded_client_data_hash: Base.decode64!(sample["client_data_hash"]),
      recorded_at: recorded_at,
      assertions: Enum.map(sample["assertions"], &fermix_assertion/1)
    }
  end

  defp fermix_assertion(assertion) do
    %{
      bytes: Base.decode64!(assertion["assertion"]),
      client_data_hash:
        AppAttest.session_client_data_hash(Base.decode64!(assertion["handshake_hash"])),
      recorded_client_data_hash: Base.decode64!(assertion["client_data_hash"])
    }
  end

  defp vee_sample do
    sample = @samples |> Path.join("devicecheck-appattest/ios-14.4.json") |> read_json()
    %{"attestation" => attestation, "assertion" => assertion} = sample
    app_id = attestation["teamIdentifier"] <> "." <> attestation["bundleIdentifier"]
    {:ok, recorded_at, 0} = DateTime.from_iso8601(attestation["timestamp"])

    %{
      evidence: %{
        key_id: Base.decode64!(attestation["keyIdBase64"]),
        object: Base.decode64!(attestation["attestationBase64"]),
        client_data_hash: Base.decode64!(attestation["clientDataHashSha256Base64"])
      },
      trust: %{
        apple_roots: AppAttest.roots(),
        app_ids: [
          %{role: :development, app_id: app_id, environment: :development, categories: [3]}
        ]
      },
      recorded_at: recorded_at,
      assertion: Base.decode64!(assertion["assertionBase64"]),
      assertion_hash: Base.decode64!(assertion["clientDataHashSha256Base64"])
    }
  end

  defp read_json(path), do: path |> File.read!() |> Jason.decode!()
end
