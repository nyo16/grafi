defmodule Grafi.Test.Engines do
  @moduledoc false
  # Which native engines a test can exercise.
  #
  # Two kinds of test use this:
  #
  #   * parity tests call `native/0` at run time and compare each available
  #     native engine with the Elixir engine;
  #   * raw-NIF tests call `raw/0` at compile time to generate one test per
  #     NIF module, tagged so test_helper.exs can exclude an engine that is
  #     not loaded.

  alias Grafi.NIF

  @engines [rust: {NIF.Rust, :rust_nif}, igraph: {NIF, :igraph_nif}]

  @doc "The exclusion tag of every native engine: `[rust: :rust_nif, igraph: :igraph_nif]`."
  @spec tags() :: [{NIF.native(), atom()}]
  def tags, do: for({engine, {_module, tag}} <- @engines, do: {engine, tag})

  @doc "The native engines that are loaded now, in preference order."
  @spec native() :: [NIF.native()]
  def native, do: for({engine, _} <- @engines, NIF.available?(engine), do: engine)

  @doc "`{nif_module, tag}` for every native engine."
  @spec raw() :: [{module(), atom()}]
  def raw, do: for({_engine, entry} <- @engines, do: entry)
end
