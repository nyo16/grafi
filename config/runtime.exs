import Config

# Dev/test/CI convenience for working on grafi itself. Config files only
# apply to the top-level project, so this file has no effect when grafi is a
# dependency; the defaults then come from the `:grafi` application env in
# mix.exs (`nif_threshold: 500`, `nif_enabled: true`,
# `native_preference: [:rust, :igraph]`).
#
#   GRAFI_NIF_THRESHOLD     - vertex count above which `engine: :auto` goes native
#   GRAFI_NIF_ENABLED       - set to "false" to disable both native engines
#   GRAFI_NATIVE_PREFERENCE - the native engines `:auto` and `:nif` may use, in
#                             order: "rust,igraph" (default), "igraph,rust",
#                             "rust" or "igraph"

native_engines = %{"rust" => :rust, "igraph" => :igraph}

config :grafi,
  nif_threshold: System.get_env("GRAFI_NIF_THRESHOLD", "500") |> String.to_integer(),
  nif_enabled: System.get_env("GRAFI_NIF_ENABLED", "true") == "true",
  native_preference:
    System.get_env("GRAFI_NATIVE_PREFERENCE", "rust,igraph")
    |> String.split(",", trim: true)
    |> Enum.map(&Map.fetch!(native_engines, &1))
