defmodule Grafi.NIFEngineTest do
  # `Grafi.NIF.engine/3`: which engine one call runs on. The tests change the
  # `:grafi` application env, so they must not run concurrently with tests
  # that dispatch.
  use ExUnit.Case, async: false

  alias Grafi.{Graph, NIF}

  @keys [:native_preference, :nif_threshold, :nif_enabled]

  setup do
    previous = Map.new(@keys, &{&1, Application.fetch_env(:grafi, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:grafi, key, value)
          :error -> Application.delete_env(:grafi, key)
        end
      end
    end)

    Application.put_env(:grafi, :nif_threshold, 2)
    small = Graph.new() |> Graph.add_edge(:a, :b)
    large = Graph.new() |> Graph.add_edges([{:a, :b}, {:b, :c}])
    %{small: small, large: large}
  end

  defp engine(g, engine, overrides \\ []),
    do: NIF.engine(g, [engine: engine], overrides)

  test "engine: :elixir never goes native", %{large: g} do
    assert engine(g, :elixir) == :elixir
    assert engine(g, :elixir, prefer: :nif) == :elixir
  end

  test "an :engine outside the five values raises", %{large: g} do
    assert_raise ArgumentError, ~r/:auto, :nif, :rust, :igraph or :elixir/, fn ->
      engine(g, :gpu)
    end
  end

  test "disabling NIF dispatch makes every native engine unavailable", %{large: g} do
    Application.put_env(:grafi, :nif_enabled, false)

    refute NIF.available?()
    refute NIF.available?(:rust)
    refute NIF.available?(:igraph)
    assert engine(g, :auto) == :elixir

    for pinned <- [:nif, :rust, :igraph] do
      assert engine(g, pinned) == {:error, :nif_not_available}
    end
  end

  test "a native_preference entry that is not an engine raises eagerly", %{large: g} do
    Application.put_env(:grafi, :native_preference, [:rust, :gpu])

    assert_raise ArgumentError, ~r/native_preference.*:gpu/, fn -> engine(g, :nif) end
    assert_raise ArgumentError, ~r/native_preference.*:gpu/, fn -> engine(g, :auto) end
    assert_raise ArgumentError, ~r/native_preference.*:gpu/, fn -> NIF.available?() end
  end

  test "a non-list native_preference raises ArgumentError", %{large: g} do
    Application.put_env(:grafi, :native_preference, :rust)

    assert_raise ArgumentError, ~r/native_preference/, fn -> engine(g, :nif) end
    assert_raise ArgumentError, ~r/native_preference/, fn -> NIF.available?() end
  end

  describe "with the igraph engine" do
    @describetag :igraph_nif

    test "engine: :igraph pins it, whatever the preference", %{small: g} do
      Application.put_env(:grafi, :native_preference, [:rust])
      assert engine(g, :igraph) == {:native, NIF}
    end

    test ":auto goes native only above nif_threshold, unless the call site overrides it",
         %{small: small, large: large} do
      Application.put_env(:grafi, :native_preference, [:igraph])

      assert engine(small, :auto) == :elixir
      assert engine(large, :auto) == {:native, NIF}
      assert engine(small, :auto, prefer: :nif) == {:native, NIF}
      assert engine(large, :auto, prefer: :elixir) == :elixir
    end

    test "an empty preference leaves :auto on Elixir, :nif unavailable, and available?/0 false",
         %{large: g} do
      Application.put_env(:grafi, :native_preference, [])

      refute NIF.available?()
      assert engine(g, :auto) == :elixir
      assert engine(g, :nif) == {:error, :nif_not_available}
      assert engine(g, :igraph) == {:native, NIF}
    end
  end

  describe "with the Rust engine" do
    @describetag :rust_nif

    test "engine: :rust pins it, whatever the preference", %{small: g} do
      Application.put_env(:grafi, :native_preference, [:igraph])
      assert engine(g, :rust) == {:native, NIF.Rust}
    end

    test ":auto goes native only above nif_threshold, unless the call site overrides it",
         %{small: small, large: large} do
      Application.put_env(:grafi, :native_preference, [:rust])

      assert engine(small, :auto) == :elixir
      assert engine(large, :auto) == {:native, NIF.Rust}
      assert engine(small, :auto, prefer: :nif) == {:native, NIF.Rust}
      assert engine(large, :auto, prefer: :elixir) == :elixir
    end

    test "an empty preference leaves :auto on Elixir, :nif unavailable, and available?/0 false",
         %{large: g} do
      Application.put_env(:grafi, :native_preference, [])

      refute NIF.available?()
      assert engine(g, :auto) == :elixir
      assert engine(g, :nif) == {:error, :nif_not_available}
      assert engine(g, :rust) == {:native, NIF.Rust}
    end

    @tag :igraph_nif
    test "native_preference order picks the first loaded engine", %{large: g} do
      Application.put_env(:grafi, :native_preference, [:rust, :igraph])
      assert engine(g, :auto) == {:native, NIF.Rust}
      assert engine(g, :nif) == {:native, NIF.Rust}

      Application.put_env(:grafi, :native_preference, [:igraph, :rust])
      assert engine(g, :auto) == {:native, NIF}
      assert engine(g, :nif) == {:native, NIF}
    end

    test "engines: [:rust] routes :auto and :nif to Rust and rejects :igraph", %{large: g} do
      Application.put_env(:grafi, :native_preference, [:igraph, :rust])

      assert engine(g, :auto, engines: [:rust]) == {:native, NIF.Rust}
      assert engine(g, :nif, engines: [:rust]) == {:native, NIF.Rust}
      assert engine(g, :rust, engines: [:rust]) == {:native, NIF.Rust}
      assert engine(g, :elixir, engines: [:rust]) == :elixir
      assert engine(g, :igraph, engines: [:rust]) == {:error, :nif_not_available}
    end

    test "engines: [] stays on Elixir for :auto and rejects native pins", %{large: g} do
      assert engine(g, :auto, engines: []) == :elixir
      assert engine(g, :elixir, engines: []) == :elixir
      assert engine(g, :nif, engines: []) == {:error, :nif_not_available}
      assert engine(g, :rust, engines: []) == {:error, :nif_not_available}
      assert engine(g, :igraph, engines: []) == {:error, :nif_not_available}
    end
  end
end
