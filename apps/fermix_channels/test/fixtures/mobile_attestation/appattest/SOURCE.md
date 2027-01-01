# Real iPhones' App Attest attestations and assertions

Attestations and assertions that real iPhones made, carried here so
`FermixChannels.Mobile.AppAttestTest` proves the iPhone verifier against
bytes it did not make. Each attestation passes the chain check against the
pinned Apple root in `fermix_core/priv/mobile/attestation_roots.json`; a
credential certificate lives about three days, so every test gives the clock
it judges by. The keys are throwaway keys of sample apps: none pairs anything.

## devicecheck-appattest

- Source: https://github.com/veehaitch/devicecheck-appattest
- Commit: cb26211f63c1e2e7949deafe2efdf352daca27fa
- Path: `src/test/resources/ios-14.4.yaml`
- Licence: Apache License 2.0, copied beside the file as `LICENSE`
- Fetched: 2026-12-31

| File | What it is | SHA-256 |
|---|---|---|
| `devicecheck-appattest/ios-14.4.json` | an iPhone on iOS 14.4, development environment, no extensions: the attestation and the first assertion of the source's YAML, its values copied unchanged into JSON (the other documents of the YAML, and the fields no test reads, are left out). Credential certificate valid 2021-01-22 to 2021-01-25. Its assertion shows Apple hashing the nonce again when it signs | 90b080ab3943f7ac60674cb53d22cef39287ff20364192d7afd43a0249de0d41 |
| `devicecheck-appattest/LICENSE` | the repository's licence | c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4 |

## node-app-attest

- Source: https://github.com/uebelack/node-app-attest
- Commit: 493d029e2d6a7e6bc8b4e4d032b01fb204b85c39
- Paths: `test/fixtures/` + each file below, kept byte for byte
- Licence: MIT, copied beside the files as `LICENSE`
- Fetched: 2026-12-31

| File | What it is | SHA-256 |
|---|---|---|
| `node-app-attest/attestation-production.json` | an iPhone in the production environment, before iOS 27, no extensions. Credential certificate valid 2024-02-06 to 2024-12-21. Its client data hash is SHA-256 of the challenge, which the file holds as base64 text | ee3fc12282522ac8531ab234e7a9465a0d74f23c6d3ae83c2225cf9642dbab35 |
| `node-app-attest/attestation-extensions.json` | the sample of Apple's own page, "Attestation object validation guide", which the file names as its source: production environment, with the two iOS 27 extensions (validation category 1, bundle version `1`) and the extensions bit of the flags clear. Credential certificate valid 2026-04-20 to 2026-04-23. Apple's page uses the challenge itself as the client data hash | 9db81ad71e0d6eaa6faa02ae3437ad7cdc49acc7379ca259ff8829f31f40f724 |
| `node-app-attest/LICENSE` | the repository's licence | c29fbeb851045bf0b8cbb7e7c234b7329fbedbfcaa4a9c884317c836ce86075f |

## fermix-ios

Recorded on 2026-12-31 from the Fermix iPhone app on an iPhone 16e, iOS
27.0.1, by the app's own code: one throwaway key for each file, its
attestation, and three assertions made one after another. They hold the two
sides to one binding, since the app computed `client_data_hash` from the
`secret` and `noise_public_key` beside it, and each assertion's from its
`handshake_hash`, by its own code. The secrets, Noise keys and handshake
hashes are random values made for the recording and belong to no pairing.

Left out of each recording before it was carried here: the receipt
(`attStmt.receipt`, which no check reads and which holds a token Apple issued
to the key), the phone's model and the timings. The certificates and the
authenticator data are the recording's, byte for byte. What a credential
certificate says beyond its key and nonce: the App ID, the system's version
and build, and the key's properties.

| File | What it is | SHA-256 |
|---|---|---|
| `fermix-ios/ios-27.0.1-development.json` | a development build, development environment, validation category 3, bundle version `1`. Attestation flags `0xC0` with the extensions present; assertion flags `0xC0` with no attested data; counters 0, then 1, 2, 3. Credential certificate valid 2026-12-30 to 2027-01-02. Pairs under the engine's own trust as a development build | 02f679c656d86e55e8fd50a36130cf1a8fbf2f20349f7fb7e09fab090955ec51 |
| `fermix-ios/ios-27.0.1-production-entitlement.json` | the same build signed by Xcode with the production entitlement: production environment, validation category 3. Credential certificate valid 2026-12-30 to 2027-01-02. Refused under the engine's own trust, at pairing and at every session, since a release entry allows categories 2 and 4 alone | 5614615452c3ac678d30e7494596101cea3cede23ab0e49ab516a7a1caf55053 |
