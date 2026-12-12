# Releasing Grafi

Grafi ships as a Hex package plus precompiled NIF artefacts for two native
engines attached to the matching GitHub release; a `v*` tag publishes both
from CI:

- **Rust NIF** (`libgrafi_rs-v*-nif-2.17-*.so.tar.gz`, 6 targets including
  musl, permissive licences): downloaded by default and verified against
  `checksum-Elixir.Grafi.NIF.Rust.exs` in the package. Opt out with
  `config :grafi, rust_nif: false`.
- **igraph NIF** (`grafi-nif-2.17-*.tar.gz`, 4 targets, GPL-3.0-or-later,
  static igraph): downloaded only after opting in with
  `config :grafi, precompiled_nif: true`, verified against `checksum.exs`.
  Without the opt-in, `make` compiles against a local igraph >= 1.0 or skips
  the igraph NIF.

Between releases `@version` in `mix.exs` ends in `-dev`. Both `elixir_make`
and `Grafi.NIF.Rust` always build a `-dev` version from source (or skip when
the toolchain is missing), so development copies never pick up published
artefacts.

## One-time setup (before the first release)

1. **Enable artefact uploads.** The optional igraph artefacts statically link
   igraph and are distributed under GPL-3.0-or-later (see `NOTICE`; Apache-2.0
   code combined with GPL code is GPL-3.0-compatible only), and consumers get
   them only by opting in. Because the `upload` job publishes both engines
   together, set the repository variable `RELEASE_LICENSE_APPROVED` to `true`
   when you are ready to publish (Settings → Secrets and variables → Actions
   → Variables). Until then the `upload` job does nothing.
2. **Release environment.** Create the environment `release` (Settings →
   Environments) with yourself as required reviewer and deployments limited
   to `v*` tags. The upload job runs in it, so the GitHub release needs an
   explicit approval.
3. **Hex environment.** Create the environment `hex` the same way and add
   the secret `HEX_API_KEY` to it (a key from `mix hex.user key generate`
   or hex.pm → Keys with permission to publish), not to the repository
   secrets. Only the `publish` job runs in it, so no other job can read the
   key, and Hex publishing needs a second approval.
4. **Immutable releases.** Enable immutable releases for the repository
   (Settings → General → Releases), so published assets cannot be replaced.
   The workflow never uses `--clobber`; a bad artefact means a new patch
   version, never a re-upload under the same tag.

## Per release

1. **Prepare.** Set `@version` in `mix.exs` to `X.Y.Z` (drop `-dev`), move the
   CHANGELOG `[Unreleased]` entries under the new version, and merge to the
   default branch. The Release workflow's PR dry run builds, checks and
   smoke-tests all 10 targets (4 igraph + 6 Rust).
2. **Tag.** `git tag vX.Y.Z && git push origin vX.Y.Z`. The Release workflow:
   - fails if `@version` still ends in `-dev` or the tag doesn't equal
     `v` + `@version`;
   - builds the igraph NIF (4 targets: manylinux_2_28 glibc 2.28 x86_64/aarch64
     and macOS 11.0 arm64 / 10.15 x86_64, OTP 28 / NIF 2.17) and the Rust NIF
     (6 targets: the same 4 plus x86_64/aarch64 musl in Alpine, NIF 2.17);
   - checks that `nif_init` is the only export (plus Rustler's
     `grafi_rs_nif_init` alias for Rust), that the platform floor (GLIBC <=
     2.28, minimum macOS) holds, and that igraph archives carry NOTICE, the
     GPL-3.0 and Apache-2.0 texts and igraph's licence files;
   - smoke-tests every artefact in a consumer app (default config, offline,
     checksum mismatch, garbage library with `mix release` boot, and opt-out
     for Rust; Alpine container for musl; opt-in for igraph);
   - after approval in the `release` environment: verifies all 10 artefacts
     (4 igraph + 6 Rust, exact expected names), writes `checksum.exs` and
     `checksum-Elixir.Grafi.NIF.Rust.exs` from the built bytes, records build
     provenance attestations for all 10, creates the release with
     everything attached in one step (draft, upload, publish): the 10
     artefacts, their `.sha256` files, both checksum files, `NOTICE`,
     `LICENSES/RUST-THIRD-PARTY.md`, and the igraph source tarball, and pushes
     both checksum files to a `checksums/vX.Y.Z` branch for a follow-up PR. An
     existing release is never reused;
   - downloads the published artefacts from the release URL as a Hex consumer
     would, on all 6 Rust targets (including musl in Alpine, and OTP 26 & 29
     on Linux) and all 4 igraph targets;
   - finally, after approval in the `hex` environment: re-checks every
     published artefact against both checksum files (4 igraph + 6 Rust
     entries) and runs `mix hex.publish --yes` (package and docs) from the
     tag with both checksum files in the package. Hex stages the package and
     docs instead of publishing them: the job ends green with
     `Package staged for approval at https://hex.pm/dashboard/staged-releases/...`
     in its log.

   `publish` runs only when every earlier job succeeded, so a failure stops
   Hex publishing on its own. With immutable releases a published `vX.Y.Z`
   can't be repaired: fix the problem and release `X.Y.(Z+1)` instead. (If
   the release was never created, deleting and re-pushing the tag is fine.)
3. **Before approving `hex`,** check the provenance of what is about to ship:

   ```bash
   gh release download vX.Y.Z \
     --pattern 'grafi-nif-*.tar.gz' \
     --pattern 'libgrafi_rs-*.so.tar.gz' \
     --pattern checksum.exs \
     --pattern checksum-Elixir.Grafi.NIF.Rust.exs \
     --dir /tmp/rel
   for f in /tmp/rel/*.tar.gz; do
     gh attestation verify "$f" --repo nyo16/grafi \
       --signer-workflow nyo16/grafi/.github/workflows/release.yml --source-ref refs/tags/vX.Y.Z
   done
   cat /tmp/rel/checksum.exs                      # 4 entries (igraph)
   cat /tmp/rel/checksum-Elixir.Grafi.NIF.Rust.exs # 6 entries (Rust)
   ```

4. **Approve the staged release on hex.pm.** Open the link from the
   `publish` job log (hex.pm → Dashboard → Staged releases) and approve it.
   Until then `grafi X.Y.Z` is not on Hex; a staged release expires after
   7 days.
5. **Back to development.** Open a PR from the auto-pushed `checksums/vX.Y.Z`
   branch (link printed in the `upload` job log) and bump `@version` in
   `mix.exs` to the next `X.Y.(Z+1)-dev`, so `master` carries a record of both
   shipped checksum files and returns to source builds.

## Supported targets and runtimes

| Target | Engine(s) | Built on | Runs on |
|---|---|---|---|
| `x86_64-unknown-linux-gnu` / `x86_64-linux-gnu` | Rust, igraph | `ubuntu-24.04` + manylinux_2_28 | glibc >= 2.28 |
| `aarch64-unknown-linux-gnu` / `aarch64-linux-gnu` | Rust, igraph | `ubuntu-24.04-arm` + manylinux_2_28 | glibc >= 2.28 |
| `x86_64-unknown-linux-musl` | Rust | `ubuntu-24.04` + Alpine | musl (Alpine) |
| `aarch64-unknown-linux-musl` | Rust | `ubuntu-24.04-arm` + Alpine | musl (Alpine) |
| `aarch64-apple-darwin` | Rust, igraph | `macos-15` | macOS >= 11.0 |
| `x86_64-apple-darwin` | Rust, igraph | `macos-15-intel` (support until Aug 2027) | macOS >= 10.15 |

Artefacts are tagged NIF 2.17 (OTP 26–28); OTP 29 (NIF 2.18) loads 2.17
artefacts via same-major fallback. When raising the minimum OTP, update
`make_precompiler_nif_versions` in `mix.exs`, `nif_versions` in
`lib/grafi/nif/rust.ex`, the default feature in `native/grafi_rs/Cargo.toml`,
and `OTP_VERSION` in `release.yml` together. The igraph version and SHA-256
live in `.github/igraph.env`; Rust toolchain and tool digests live in
`native/grafi_rs/rust-toolchain.toml` and `.github/rust-tools.env`.
