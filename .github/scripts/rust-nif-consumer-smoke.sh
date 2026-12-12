#!/usr/bin/env bash
# Consumer smoke tests for the Rust NIF's loader (Grafi.NIF.Rust): each way a
# consumer's build can get the library, or fail to get it. Nothing here may
# break a build or a boot; the only acceptable difference is which engines
# are available.
#
#   rust-nif-consumer-smoke.sh WORK_DIR CASE...
#
# Environment:
#   ARTEFACT  a libgrafi_rs-*.so.tar.gz for this machine's target (from
#             build-release-rust-nif.sh). Needed by `precompiled`; without it
#             that case builds the library with cargo and packs it itself.
#
# Cases (each compiles grafi as a path dependency of a scratch application,
# from a package-like copy of this checkout: no .git, no build output):
#   offline      a release version whose download fails (no such release, and
#                a proxy that refuses connections): exit 0, a warning with
#                the recompile hint, no Rust engine. Runs first when
#                `precompiled` or `garbage` need the artefact's name.
#   precompiled  the artefact sits in rustler_precompiled's cache and matches
#                checksum-Elixir.Grafi.NIF.Rust.exs: the engine loads, runs an
#                algorithm, and a `mix release` boots with it.
#   mismatch     the checksum file names another digest: exit 0, no engine.
#   garbage      the "library" is a text file with a matching checksum: the
#                build passes, loading warns once, the module still loads,
#                and a `mix release` boots (the case a stock
#                `use RustlerPrecompiled` crashes on).
#   opt-out      `config :grafi, rust_nif: false`: nothing is downloaded.
#   source       a -dev version with :rustler in the consumer and cargo in
#                PATH builds the crate and loads it.
#   no-cargo     the same without cargo (PATH from NOCARGO_PATH): exit 0, a
#                notice, no Rust engine; with GRAFI_REQUIRE_RUST_NIF=1 the
#                build fails instead.
set -euo pipefail

work=${1:?usage: rust-nif-consumer-smoke.sh WORK_DIR CASE...}
shift
[ "$#" -gt 0 ] || { echo "no case given" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
rm -rf "$work"
mkdir -p "$work/cache"
work=$(cd "$work" && pwd)

export MIX_ENV=dev
# The igraph NIF is not under test; an unusable IGRAPH_DIR skips its build.
export IGRAPH_DIR=/nonexistent
# Each case sets what it needs; the caller's job-wide switches must not leak in.
unset GRAFI_REQUIRE_NIF GRAFI_REQUIRE_RUST_NIF GRAFI_RUST_BUILD
export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$work/cache"

release_version=9.9.9
sum_file="$work/pkg/checksum-Elixir.Grafi.NIF.Rust.exs"
artefact_name=""

fail() {
  echo "FAIL  $*" >&2
  [ -z "${log:-}" ] || tail -30 "$log" | sed 's/^/      | /' >&2
  exit 1
}

sha256() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }

# A copy of the checkout as the Hex package would unpack, at version $2.
package() {
  mkdir -p "$1"
  tar -C "$root" --exclude ./.git --exclude ./_build --exclude ./deps --exclude ./priv \
    --exclude ./native/grafi_rs/target --exclude ./doc --exclude ./cover -cf - . | tar -C "$1" -xf -
  sed -i.bak "s/^  @version \".*\"$/  @version \"$2\"/" "$1/mix.exs"
  rm "$1/mix.exs.bak"
  rm -f "$1"/checksum-Elixir.Grafi.NIF.Rust.exs
}

# A scratch application depending on the package at $2; $3: extra deps.
consumer() {
  mkdir -p "$1/lib" "$1/config"
  cat > "$1/mix.exs" <<EOF
defmodule Consumer.MixProject do
  use Mix.Project
  def project, do: [app: :consumer, version: "0.1.0", deps: [{:grafi, path: "$2"}$3]]
  def application, do: [extra_applications: [:logger], mod: {Consumer.App, []}]
end
EOF
  cat > "$1/lib/app.ex" <<'EOF'
defmodule Consumer.App do
  use Application

  def start(_type, _args) do
    rust = Grafi.NIF.available?(:rust)
    IO.puts("BOOT rust=#{rust} module=#{inspect(Code.ensure_loaded(Grafi.NIF.Rust))}")

    if rust do
      g = Grafi.Generators.erdos_renyi(600, 0.01, seed: 1)
      sum = g |> Grafi.Algo.Centrality.pagerank(engine: :rust) |> Map.values() |> Enum.sum()
      if abs(sum - 1.0) > 1.0e-9, do: raise("pagerank on the Rust engine sums to #{sum}")
      IO.puts("RUST pagerank sum #{sum}")
    end

    if System.get_env("CONSUMER_HALT") == "1" do
      spawn(fn ->
        Process.sleep(200)
        System.halt(0)
      end)
    end

    Supervisor.start_link([], strategy: :one_for_one)
  end
end
EOF
  # Compile grafi's dependencies once (without downloading a Rust artefact);
  # each case then recompiles only grafi with its own config/env.
  printf 'import Config\nconfig :grafi, rust_nif: false\n' > "$1/config/config.exs"
  (cd "$1" && mix deps.get > "$work/deps.log" 2>&1 && mix deps.compile >> "$work/deps.log" 2>&1) ||
    { log="$work/deps.log"; fail "dependencies of $1"; }
  echo 'import Config' > "$1/config/config.exs"
}

# compile NAME DIR EXPECTED_EXIT [ENV=VALUE...]: recompile grafi in DIR.
compile() {
  local name=$1 dir=$2 want=$3 got=0
  shift 3
  log="$work/$name.log"
  (cd "$dir" && env "$@" mix deps.compile grafi --force > "$log" 2>&1) || got=$?
  if [ "$want" = 0 ]; then
    [ "$got" = 0 ] || fail "$name: the build failed (exit $got)"
  else
    [ "$got" != 0 ] || fail "$name: the build passed, expected a failure"
  fi
}

# boot NAME DIR EXPECTED_RUST [ENV=VALUE...]: start the application.
boot() {
  local name=$1 dir=$2 want=$3
  shift 3
  (cd "$dir" && env "$@" mix run -e '' >> "$log" 2>&1) || fail "$name: the application did not start"
  grep -q "^BOOT rust=$want module={:module, Grafi.NIF.Rust}" "$log" ||
    fail "$name: expected rust=$want with the module loaded"
}

logged() { grep -q -- "$2" "$log" || fail "$1: no '$2' in the output"; }

# release NAME DIR EXPECTED_RUST: build a release and start it.
release() {
  local name=$1 dir=$2 want=$3 out
  log="$work/$name.log"
  (cd "$dir" && MIX_ENV=prod mix deps.compile > "$log" 2>&1 &&
    MIX_ENV=prod mix deps.compile grafi --force >> "$log" 2>&1 &&
    MIX_ENV=prod mix release --overwrite >> "$log" 2>&1) || fail "$name: mix release"
  out=$(cd "$dir" && CONSUMER_HALT=1 _build/prod/rel/consumer/bin/consumer start 2>&1) ||
    { echo "$out" >> "$log"; fail "$name: the release did not boot"; }
  echo "$out" >> "$log"
  echo "$out" | grep -q "^BOOT rust=$want module={:module, Grafi.NIF.Rust}" ||
    fail "$name: expected rust=$want with the module loaded"
}

write_checksum() { echo "%{\"$1\" => \"sha256:$2\"}" > "$sum_file"; }

need_release_consumer() {
  [ -d "$work/pkg" ] && return
  package "$work/pkg" "$release_version"
  consumer "$work/app" "$work/pkg" ""
}

need_dev_consumer() {
  [ -d "$work/pkgdev" ] && return
  package "$work/pkgdev" "$release_version-dev"
  consumer "$work/appdev" "$work/pkgdev" ', {:rustler, "~> 0.38", runtime: false}'
}

# The artefact's name for this machine, as Grafi.NIF.Rust asks for it at
# $release_version; taken from the URL the failed download reports.
need_artefact_name() {
  [ -n "$artefact_name" ] && return
  [ -f "$work/offline.log" ] || case_offline
  # sed, not `head -1`: it reads to the end, so grep is never cut off by a
  # closed pipe (which pipefail would turn into a failure).
  artefact_name=$(grep -o "libgrafi_rs-v${release_version}-nif-[0-9.]*-[a-z0-9_-]*\.so\.tar\.gz" \
    "$work/offline.log" | sed -n 1p)
  [ -n "$artefact_name" ] || { log="$work/offline.log"; fail "could not read the artefact name"; }
}

# A real artefact under the name the package asks for, in $work/real.
need_artefact() {
  [ -f "$work/real/$artefact_name" ] && return
  need_artefact_name
  local lib="$work/real/${artefact_name%.tar.gz}" built
  mkdir -p "$work/real" "$work/unpacked"
  if [ -n "${ARTEFACT:-}" ]; then
    tar -xzf "$ARTEFACT" -C "$work/unpacked"
    cp "$work/unpacked"/libgrafi_rs-*.so "$lib"
  else
    log="$work/cargo.log"
    (cd "$work/pkg/native/grafi_rs" && cargo build --release --locked > "$log" 2>&1) ||
      fail "cargo build"
    for built in "$work/pkg/native/grafi_rs/target/release/"libgrafi_rs.{so,dylib}; do
      [ ! -f "$built" ] || cp "$built" "$lib"
    done
    [ -f "$lib" ] || fail "cargo built no library"
  fi
  COPYFILE_DISABLE=1 tar -C "$work/real" -czf "$work/real/$artefact_name" "${artefact_name%.tar.gz}"
}

case_offline() {
  need_release_consumer
  rm -f "$sum_file" "$work/cache"/*.tar.gz
  compile offline "$work/app" 0 HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9
  logged offline "couldn't fetch NIF"
  logged offline "mix deps.compile grafi --force"
  boot offline "$work/app" false
}

case_precompiled() {
  need_release_consumer
  need_artefact
  cp "$work/real/$artefact_name" "$work/cache/$artefact_name"
  write_checksum "$artefact_name" "$(sha256 "$work/real/$artefact_name")"
  compile precompiled "$work/app" 0
  boot precompiled "$work/app" true
  logged precompiled "^RUST pagerank sum"
  release precompiled-release "$work/app" true
}

case_mismatch() {
  need_release_consumer
  need_artefact
  cp "$work/real/$artefact_name" "$work/cache/$artefact_name"
  write_checksum "$artefact_name" "$(printf '%064d' 0)"
  compile mismatch "$work/app" 0
  logged mismatch "integrity check failed"
  boot mismatch "$work/app" false
}

case_garbage() {
  need_release_consumer
  need_artefact_name
  mkdir -p "$work/garbage"
  echo "this is not a shared library" > "$work/garbage/${artefact_name%.tar.gz}"
  COPYFILE_DISABLE=1 tar -C "$work/garbage" -czf "$work/cache/$artefact_name" "${artefact_name%.tar.gz}"
  write_checksum "$artefact_name" "$(sha256 "$work/cache/$artefact_name")"
  compile garbage "$work/app" 0
  boot garbage "$work/app" false
  logged garbage "Grafi Rust NIF not loaded"
  release garbage-release "$work/app" false
}

case_opt_out() {
  need_release_consumer
  rm -f "$sum_file" "$work/cache"/*.tar.gz
  printf 'import Config\nconfig :grafi, rust_nif: false\n' > "$work/app/config/config.exs"
  compile opt-out "$work/app" 0
  ! grep -q "couldn't fetch NIF\|Rust NIF not available" "$log" || fail "opt-out: the NIF was still resolved"
  boot opt-out "$work/app" false
  echo 'import Config' > "$work/app/config/config.exs"
}

case_source() {
  need_dev_consumer
  compile source "$work/appdev" 0
  logged source "Compiling crate grafi_rs"
  boot source "$work/appdev" true
  logged source "^RUST pagerank sum"
}

case_no_cargo() {
  : "${NOCARGO_PATH:?set NOCARGO_PATH to a PATH with mix and erl but without cargo}"
  need_dev_consumer
  compile no-cargo "$work/appdev" 0 PATH="$NOCARGO_PATH"
  logged no-cargo "cargo is not in PATH"
  boot no-cargo "$work/appdev" false PATH="$NOCARGO_PATH"
  compile no-cargo-required "$work/appdev" 1 PATH="$NOCARGO_PATH" GRAFI_REQUIRE_RUST_NIF=1
  logged no-cargo-required "GRAFI_REQUIRE_RUST_NIF is set"
}

for name in "$@"; do
  case "$name" in
    offline) case_offline ;;
    precompiled) case_precompiled ;;
    mismatch) case_mismatch ;;
    garbage) case_garbage ;;
    opt-out) case_opt_out ;;
    source) case_source ;;
    no-cargo) case_no_cargo ;;
    *) echo "unknown case '$name'" >&2; exit 2 ;;
  esac
  echo "PASS  $name"
done
