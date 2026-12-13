#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Pin the `fermix-iroh` helper release the engine's release trees carry (M62 stage 5 §2).

`apps/fermix_core/priv/iroh_helper/PIN.json` is DERIVED state: this script is
the only thing that writes it, never a hand edit. Every value in it is proven
before it is written:

1. `SHA256SUMS`, and for each bare binary and the one third-party notices
   file the asset, `.sha256`, `.sig` and `.pem`, are downloaded from the
   release, and the asset's own digest, its sidecar and its `SHA256SUMS` line
   must agree; a release whose `SHA256SUMS` lists no notices is refused, since
   every tree carries them beside the helper;
2. `cosign verify-blob` checks each asset against the tag's release workflow
   identity and the GitHub OIDC issuer (no cosign on PATH is a refusal);
3. each binary's header must be the shape the trees depend on: Linux is a
   64-bit ELF for the target's machine with no `PT_INTERP` (static), macOS is a
   thin 64-bit Mach-O for exactly the target's CPU; the notices must be
   non-empty UTF-8 text;
4. the host's own target binary runs with stdin closed and an empty
   environment, and its `hello` line gives `helper_version` (must equal the
   tag), `protocol_version` and `iroh_version`; run again with `--version`, it
   must print exactly `fermix-iroh <version> (iroh <iroh_version>)` and a
   newline, the line every release verifier holds a tree's helper to;
5. the pin is written and the digests printed.

`--check` repeats steps 1 to 3 against the checked-in pin, changes nothing, and
exits non-zero naming every difference. The release preflight runs it, so no
tag ships a pin whose bytes its signatures do not cover.

Usage:
  pin_iroh_helper.py --tag vX.Y.Z [--pin PATH]
  pin_iroh_helper.py --check [--pin PATH]

Every download goes through `fetch` and every subprocess through `runner`, so
the whole flow is reachable from a test with no network and no cosign.
"""

import sys
from pathlib import Path

import pinned_helper

HELPER = pinned_helper.Helper(
    name="fermix-iroh",
    script="pin_iroh_helper.py",
    repository="tezra-io/fermix-iroh",
    pin_path=Path(__file__).resolve().parents[2] / "apps/fermix_core/priv/iroh_helper/PIN.json",
    hello_fields=("iroh_version",),
    version_line="fermix-iroh {version} (iroh {iroh_version})\n",
)


def main(argv=None, **effects) -> int:
    """The command line above; `effects` are `pinned_helper.main`'s `fetch`, `runner`, `which` and `host`."""

    return pinned_helper.main(HELPER, __doc__, argv, **effects)


if __name__ == "__main__":
    sys.exit(main())
