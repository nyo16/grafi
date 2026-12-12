# Tests tagged :nif force `engine: :nif`; they run when any native engine is
# loaded and NIF dispatch is enabled, on whichever engine
# `config :grafi, native_preference` puts first (CI runs the suite once per
# order, see GRAFI_NATIVE_PREFERENCE in config/runtime.exs).
# Tests tagged :rust_nif or :igraph_nif need that one engine: they pin
# `engine: :rust` / `engine: :igraph` or call its raw NIF functions.
# Tests tagged :no_nif check the fallback errors and run only when no native
# engine is available (e.g. GRAFI_NIF_ENABLED=false).
# Tests tagged :graphviz need a real Graphviz `dot` in PATH.
# Tests tagged :slow are scaling-ratio checks (4x input < 8x time, best of 3),
# not wall-clock budgets; they are excluded by default
# (parallel load makes them flaky) and CI runs them alone with
# `mix test --only slow --max-cases 1`.
missing = for {engine, tag} <- Grafi.Test.Engines.tags(), not Grafi.NIF.available?(engine), do: tag
exclude = if Grafi.NIF.available?(), do: [:no_nif | missing], else: [:nif | missing]
exclude = exclude ++ [:slow, graphviz: not Grafi.Viz.graphviz_available?()]

ExUnit.start(exclude: exclude)
