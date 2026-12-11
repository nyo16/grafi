#!/usr/bin/env bash
# Consume a published release the way a Hex user does and check what loads.
#
#   verify-published-consumer.sh SRC WORK_DIR [igraph]
#
# SRC is a package-like copy of the tagged checkout (no .git) holding the
# release's checksum.exs and checksum-Elixir.Grafi.NIF.Rust.exs. A scratch
# application in WORK_DIR depends on it.
#
# 1. With the default config, the Rust NIF must be downloaded from the
#    release, verified and loaded, and the igraph NIF must not be there.
# 2. With `igraph` as third argument (targets that have an igraph artefact):
#    after `config :grafi, precompiled_nif: true` the igraph NIF must be
#    downloaded and loaded as well, next to the Rust one.
#
# No igraph and no Rust toolchain are needed on the machine.
set -euo pipefail

src=${1:?usage: verify-published-consumer.sh SRC WORK_DIR [igraph]}
work=${2:?usage: verify-published-consumer.sh SRC WORK_DIR [igraph]}
with_igraph=${3:-}

for f in checksum.exs checksum-Elixir.Grafi.NIF.Rust.exs; do
  [ -s "$src/$f" ] || { echo "missing $src/$f" >&2; exit 1; }
done

rm -rf "$work"
mkdir -p "$work/config"
cd "$work"
cat > mix.exs <<EOF
defmodule Consumer.MixProject do
  use Mix.Project
  def project, do: [app: :consumer, version: "0.1.0", deps: [{:grafi, path: "$src"}]]
  def application, do: [extra_applications: [:logger]]
end
EOF
echo 'import Config' > config/config.exs

pagerank_on() {
  cat <<EOF
    g = Grafi.Generators.erdos_renyi(600, 0.01, seed: 1)
    sum = g |> Grafi.Algo.Centrality.pagerank(engine: :$1) |> Map.values() |> Enum.sum()
    if abs(sum - 1.0) > 1.0e-9, do: Mix.raise("pagerank on $1 sums to #{sum}")
    IO.puts("$1 engine OK, pagerank sum #{sum}")
EOF
}

mix deps.get
mix compile 2>&1 | tee default.log
mix run -e "
  unless Grafi.NIF.available?(:rust),
    do: Mix.raise(\"the published Rust NIF did not load with the default config\")
  if Grafi.NIF.available?(:igraph), do: Mix.raise(\"an igraph NIF loaded without opting in\")
$(pagerank_on rust)
"

if [ "$with_igraph" = igraph ]; then
  printf 'import Config\nconfig :grafi, precompiled_nif: true\n' > config/config.exs
  mix deps.compile grafi --force 2>&1 | tee optin.log
  grep -q "Downloading precompiled NIF" optin.log ||
    { echo "did not download the igraph artefact" >&2; exit 1; }
  mix run -e "
    unless Grafi.NIF.available?(:igraph), do: Mix.raise(\"the published igraph NIF did not load\")
    unless Grafi.NIF.available?(:rust), do: Mix.raise(\"opting in to igraph lost the Rust NIF\")
$(pagerank_on igraph)
  "
fi
