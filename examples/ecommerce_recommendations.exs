# ecommerce_recommendations.exs — "Frequently Bought Together" & cart recommendations.
#
# Demonstrates a practical e-commerce recommender combining:
#   1. Weighted user-product purchase graph (edge weight = purchase frequency / spend)
#   2. Multi-item cart Personalized PageRank (`%{item1 => 0.6, item2 => 0.4}`)
#   3. Nearest substitute/companion products by weighted cosine distance (`top_k_nearest/4`)
#   4. Pairwise cosine distance matrix (`cosine_distance/3`) & Adamic-Adar cross-sell links
#
# Run with: mix run examples/ecommerce_recommendations.exs

purchases = [
  # Espresso enthusiasts
  {{:cust, "c1"}, {:sku, "Espresso Machine"}, weight: 5.0},
  {{:cust, "c1"}, {:sku, "Burr Grinder"}, weight: 4.5},
  {{:cust, "c1"}, {:sku, "Whole Bean Espresso"}, weight: 5.0},
  {{:cust, "c1"}, {:sku, "Milk Frothing Pitcher"}, weight: 3.5},
  {{:cust, "c2"}, {:sku, "Espresso Machine"}, weight: 5.0},
  {{:cust, "c2"}, {:sku, "Burr Grinder"}, weight: 5.0},
  {{:cust, "c2"}, {:sku, "Whole Bean Espresso"}, weight: 4.5},
  {{:cust, "c2"}, {:sku, "Descaling Solution"}, weight: 4.0},
  {{:cust, "c3"}, {:sku, "Burr Grinder"}, weight: 4.0},
  {{:cust, "c3"}, {:sku, "Whole Bean Espresso"}, weight: 5.0},
  {{:cust, "c3"}, {:sku, "Tamper Mat"}, weight: 4.0},
  {{:cust, "c3"}, {:sku, "Descaling Solution"}, weight: 3.5},
  # Pour-over coffee fans (overlapping on Burr Grinder)
  {{:cust, "c4"}, {:sku, "Burr Grinder"}, weight: 4.5},
  {{:cust, "c4"}, {:sku, "Pour-Over Dripper"}, weight: 5.0},
  {{:cust, "c4"}, {:sku, "Paper Filters"}, weight: 5.0},
  {{:cust, "c4"}, {:sku, "Gooseneck Kettle"}, weight: 4.5},
  {{:cust, "c5"}, {:sku, "Pour-Over Dripper"}, weight: 5.0},
  {{:cust, "c5"}, {:sku, "Paper Filters"}, weight: 5.0},
  {{:cust, "c5"}, {:sku, "Gooseneck Kettle"}, weight: 5.0},
  {{:cust, "c5"}, {:sku, "Coffee Scale"}, weight: 4.5},
  # Tea drinkers (separate aisle)
  {{:cust, "c6"}, {:sku, "Gooseneck Kettle"}, weight: 4.0},
  {{:cust, "c6"}, {:sku, "Matcha Whisk"}, weight: 5.0},
  {{:cust, "c6"}, {:sku, "Ceremonial Matcha"}, weight: 5.0},
  {{:cust, "c7"}, {:sku, "Matcha Whisk"}, weight: 4.5},
  {{:cust, "c7"}, {:sku, "Ceremonial Matcha"}, weight: 5.0},
  {{:cust, "c7"}, {:sku, "Ceramic Tea Bowl"}, weight: 4.5}
]

g = Grafi.new(type: :undirected) |> Grafi.add_edges(purchases)

IO.puts("Store graph: #{Grafi.num_vertices(g)} nodes, #{Grafi.num_edges(g)} purchase edges\n")

# 1. Cart-aware Personalized PageRank: shopper has Espresso Machine (0.6) + Burr Grinder (0.4)
cart = %{
  {:sku, "Espresso Machine"} => 0.6,
  {:sku, "Burr Grinder"} => 0.4
}

cart_recs =
  g
  |> Grafi.personalized_pagerank(cart, damping: 0.85)
  |> Enum.filter(fn {v, _score} -> match?({:sku, _}, v) and not Map.has_key?(cart, v) end)
  |> Enum.sort_by(fn {v, score} -> {-score, v} end)
  |> Enum.take(5)

IO.puts("1. Cart recommendations (Personalized PageRank for [Espresso Machine, Burr Grinder]):")

for {{:sku, name}, score} <- cart_recs do
  IO.puts("   #{String.pad_trailing(name, 26)} ppr=#{:io_lib.format("~.4f", [score])}")
end

# 2. Item-to-item nearest neighbors by weighted cosine distance
item = {:sku, "Pour-Over Dripper"}
IO.puts("\n2. Closest items to \"Pour-Over Dripper\" by weighted cosine distance:")

for {{:sku, name}, dist} <- Grafi.top_k_nearest(g, item, 4, weighted: true) do
  IO.puts("   #{String.pad_trailing(name, 26)} cos_dist=#{:io_lib.format("~.4f", [dist])}")
end

# 3. Direct cosine distance comparison between related vs unrelated SKUs
pairs = [
  {{:sku, "Espresso Machine"}, {:sku, "Whole Bean Espresso"}},
  {{:sku, "Espresso Machine"}, {:sku, "Pour-Over Dripper"}},
  {{:sku, "Espresso Machine"}, {:sku, "Ceremonial Matcha"}}
]

dists = Grafi.cosine_distance(g, pairs, weighted: true)
IO.puts("\n3. Pairwise cosine distances (0.0 = identical buyers, 1.0 = disjoint):")

for {{:sku, a}, {:sku, b}} = pair <- pairs do
  IO.puts("   #{a} <-> #{b}: #{:io_lib.format("~.4f", [dists[pair]])}")
end

# 4. Top cross-sell item pairs via Adamic-Adar on the projected product co-purchase graph
skus = for {:sku, _} = s <- Grafi.vertices(g), do: s
sku_graph = Grafi.bipartite_projection(g, skus)
top_cross_sell = sku_graph |> Grafi.adamic_adar() |> Grafi.top_k_links(3)

IO.puts("\n4. Untapped cross-sell product pairs (Adamic-Adar on co-purchase projection):")

for {{{:sku, a}, {:sku, b}}, score} <- top_cross_sell do
  IO.puts("   #{a} + #{b}  (score=#{:io_lib.format("~.4f", [score])})")
end
