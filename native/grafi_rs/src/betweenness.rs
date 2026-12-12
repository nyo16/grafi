//! Betweenness centrality: for every vertex, the share of the shortest paths
//! between the other vertex pairs that pass through it (Brandes' algorithm).
//!
//! Contract (`nif_betweenness/3`, `betweenness_elixir` in
//! `lib/grafi/algo/centrality.ex`):
//!
//! - A multigraph is read as its simple projection: each neighbour counts
//!   once, at the weight of the lightest parallel edge. igraph counts
//!   parallel edges as distinct shortest paths; the Elixir engine does not,
//!   and this engine follows it.
//! - Unweighted, every edge has length 1 and the weights are not looked at.
//!   Weighted, the weights are path lengths and must be positive, and two
//!   lengths are the same under igraph's relative epsilon ([`same_length`]),
//!   so float rounding does not split equal-length paths.
//! - An undirected graph counts each unordered pair once. Normalised scores
//!   are divided by the number of pairs that exclude the vertex; graphs of
//!   fewer than three vertices are not normalised.

use crate::csr::{Adjacency, Graph};
use crate::dijkstra::{extend, SingleSource};
use crate::fault::{At, Fault};

/// The BFS level of a vertex the search has not reached. No vertex is that
/// deep: levels stay below the vertex count, which fits `u32`.
const UNSEEN: u32 = u32::MAX;

/// Betweenness per vertex index.
///
/// With `weighted`, a zero or negative weight is `non_positive_weight`.
/// `path_count_overflow` when two vertices are joined by more shortest paths
/// than an `f64` can count.
pub fn betweenness(g: &Graph, weighted: bool, normalized: bool) -> Result<Vec<f64>, Fault> {
    if weighted {
        g.require_positive_weights()?;
    }
    let n = g.vertex_count();
    let adj = g.outgoing()?.simple();
    let mut scores = vec![0.0; n];
    if weighted {
        add_weighted_dependencies(&adj, &mut scores)?;
    } else {
        add_unweighted_dependencies(&adj, &mut scores)?;
    }

    let scale = scale(n, g.is_directed(), normalized);
    for score in &mut scores {
        *score *= scale;
    }
    Ok(scores)
}

/// Edge betweenness centrality per simple loopless edge `(u, v)`.
///
/// For undirected graphs each edge is reported once with `u < v`.
/// With `weighted`, non-positive weights return `non_positive_weight`.
pub fn edge_betweenness(
    g: &Graph,
    weighted: bool,
    normalized: bool,
) -> Result<Vec<(u32, u32, f64)>, Fault> {
    if weighted {
        g.require_positive_weights()?;
    }
    let n = g.vertex_count();
    let directed = g.is_directed();
    let adj = g.outgoing()?.simple();

    let mut edge_index: std::collections::HashMap<(u32, u32), usize> =
        std::collections::HashMap::new();
    let mut edges: Vec<(u32, u32)> = Vec::new();
    for u in 0..n {
        for &w in adj.neighbors(u) {
            let v = w as usize;
            if u == v || (!directed && u >= v) {
                continue;
            }
            let key = (u as u32, w);
            let idx = edges.len();
            edge_index.insert(key, idx);
            edges.push(key);
        }
    }

    if edges.is_empty() {
        return Ok(Vec::new());
    }

    let mut scores = vec![0.0f64; edges.len()];
    if weighted {
        add_weighted_edge_dependencies(&adj, directed, &edge_index, &mut scores)?;
    } else {
        add_unweighted_edge_dependencies(&adj, directed, &edge_index, &mut scores)?;
    }

    let s = edge_scale(n, directed, normalized);
    let mut out = Vec::with_capacity(edges.len());
    for ((u, v), raw) in edges.into_iter().zip(scores) {
        out.push((u, v, raw * s));
    }
    Ok(out)
}

fn edge_scale(n: usize, directed: bool, normalized: bool) -> f64 {
    let pair_factor = if directed { 1.0 } else { 0.5 };
    if !normalized || n <= 1 {
        return pair_factor;
    }
    let pairs = (n as u128 * (n - 1) as u128) as f64;
    1.0 / pairs
}

/// What the raw dependency sums are multiplied by. An undirected search
/// reaches every unordered pair from both ends, so its sums are halved.
/// Normalising then divides by the pairs that exclude the vertex:
/// `(n-1)(n-2)` ordered ones, half as many unordered.
fn scale(n: usize, directed: bool, normalized: bool) -> f64 {
    let pair_factor = if directed { 1.0 } else { 0.5 };
    if !normalized || n <= 2 {
        return pair_factor;
    }
    // In integers, as the Elixir engine computes it; two `usize` factors
    // cannot overflow `u128`.
    let pairs = ((n - 1) as u128 * (n - 2) as u128) as f64;
    if directed {
        1.0 / pairs
    } else {
        2.0 / pairs * pair_factor
    }
}

/// igraph's `igraph_cmp_epsilon` at `IGRAPH_SHORTEST_PATH_EPSILON`: whether
/// two path lengths count as equal.
fn same_length(a: f64, b: f64) -> bool {
    a == b || (a - b).abs() < 1.0e-10 * a.abs() + 1.0e-10 * b.abs()
}

/// Adds to `scores` the dependency of every source on every other vertex,
/// all edges having length 1: a BFS per source, then the backward pass.
/// A self-loop stays on one level, so it is never a shortest-path arc.
fn add_unweighted_dependencies(adj: &Adjacency, scores: &mut [f64]) -> Result<(), Fault> {
    let mut paths = ShortestPaths::new(adj);
    let mut level = vec![UNSEEN; adj.vertex_count()];

    for source in 0..adj.vertex_count() {
        paths.begin(source)?;
        *level.at_mut(source)? = 0;
        paths.order.push(source as u32);

        let mut next = 0;
        // `order` is the queue. A vertex joins it when its level is first
        // set, so once.
        while let Some(&v) = paths.order.get(next) {
            next += 1;
            let count = paths.expand(v as usize)?;
            let deeper = *level.at(v as usize)? + 1;
            for &w in adj.neighbors(v as usize) {
                let seen = level.at_mut(w as usize)?;
                if *seen == UNSEEN {
                    *seen = deeper;
                    paths.found(w, count)?;
                    paths.order.push(w);
                } else if *seen == deeper {
                    paths.tied(w, count)?;
                }
            }
        }

        paths.accumulate(scores)?;
        for &v in &paths.order {
            *level.at_mut(v as usize)? = UNSEEN;
        }
    }
    Ok(())
}

/// Adds to `scores` the dependency of every source on every other vertex,
/// the weights being lengths: a Dijkstra per source, then the backward pass.
///
/// The relax rule is the Elixir engine's (`sssp_dijkstra/relax`): a settled
/// neighbour is skipped, a path of the [`same_length`] as the known ones
/// joins them, a strictly shorter one replaces them. A vertex is settled
/// before its arcs are relaxed, so a self-loop is skipped: with positive
/// weights it lies on no shortest path.
fn add_weighted_dependencies(adj: &Adjacency, scores: &mut [f64]) -> Result<(), Fault> {
    let mut paths = ShortestPaths::new(adj);
    let mut search = SingleSource::new(adj.vertex_count());

    for source in 0..adj.vertex_count() {
        paths.begin(source)?;
        search.start(source)?;
        while let Some((v, distance)) = search.settle_next()? {
            paths.order.push(v as u32);
            let count = paths.expand(v)?;
            for (&w, &weight) in adj.neighbors(v).iter().zip(adj.weights(v)) {
                let Some(known) = search.tentative(w as usize)? else {
                    continue;
                };
                let length = extend(distance, weight);
                // An unreached vertex is infinitely far, which no length is
                // the same as: it falls through to `relax`.
                if same_length(length, known) {
                    paths.tied(w, count)?;
                } else if search.relax(w as usize, length)? {
                    paths.found(w, count)?;
                }
            }
        }
        paths.accumulate(scores)?;
    }
    Ok(())
}

/// What a search knows about a vertex it reached.
#[derive(Debug, Clone, Copy)]
struct Reached {
    /// Number of shortest paths from the source.
    sigma: f64,
    /// `(1 + dependency of the source on the vertex) / sigma`: what the
    /// vertex hands back to a predecessor for each shortest path that the
    /// predecessor carries. Set by the backward pass.
    share: f64,
    /// Position in `ShortestPaths::heads` of the arc that first reached the
    /// vertex over paths of the shortest length. The arcs recorded for it
    /// before that one belong to longer paths.
    since: usize,
}

/// The shortest paths from one source, as the arcs they are made of, in
/// buffers that serve every source in turn. Predecessor lists would be
/// written out of order; an arc is recorded at its tail instead, so both
/// passes walk `heads` front to back or back to front.
struct ShortestPaths {
    /// Indexed by vertex. A search overwrites the entries of the vertices it
    /// reaches and reads no others.
    vertices: Vec<Reached>,
    /// The reached vertices by non-decreasing distance: the order in which
    /// they are expanded. The source comes first.
    order: Vec<u32>,
    /// `starts[i]` is the length of `heads` when `order[i]` was expanded:
    /// its arcs are `heads[starts[i]..starts[i + 1]]`.
    starts: Vec<usize>,
    /// The heads of the arcs that continued a shortest path when they were
    /// relaxed, grouped by tail.
    heads: Vec<u32>,
}

impl ShortestPaths {
    fn new(adj: &Adjacency) -> Self {
        let n = adj.vertex_count();
        let unreached = Reached {
            sigma: 0.0,
            share: 0.0,
            since: 0,
        };
        Self {
            vertices: vec![unreached; n],
            order: Vec::with_capacity(n),
            starts: Vec::with_capacity(n),
            // A search relaxes an arc at most once, when its tail is
            // expanded, so `heads` never outgrows this.
            heads: Vec::with_capacity(adj.arc_count()),
        }
    }

    fn begin(&mut self, source: usize) -> Result<(), Fault> {
        self.order.clear();
        self.starts.clear();
        self.heads.clear();
        self.vertices.at_mut(source)?.sigma = 1.0;
        Ok(())
    }

    /// Opens the arcs of `v`, which must be the first vertex of `order` not
    /// yet expanded. Returns the number of shortest paths to `v`.
    fn expand(&mut self, v: usize) -> Result<f64, Fault> {
        self.starts.push(self.heads.len());
        Ok(self.vertices.at(v)?.sigma)
    }

    /// The vertex being expanded reaches `w` for the first time, or over
    /// strictly shorter paths than before: `count` of them.
    fn found(&mut self, w: u32, count: f64) -> Result<(), Fault> {
        let reached = self.vertices.at_mut(w as usize)?;
        reached.sigma = count;
        reached.since = self.heads.len();
        self.heads.push(w);
        Ok(())
    }

    /// The vertex being expanded reaches `w` over `count` more paths, as
    /// short as the known ones.
    fn tied(&mut self, w: u32, count: f64) -> Result<(), Fault> {
        self.vertices.at_mut(w as usize)?.sigma += count;
        self.heads.push(w);
        Ok(())
    }

    /// Adds the dependency of the source on every other vertex to `scores`.
    ///
    /// Farthest vertex first, so the share of every head of an arc is final
    /// before the arc's tail collects it. The source is first in `order`
    /// and has no score to gain.
    fn accumulate(&mut self, scores: &mut [f64]) -> Result<(), Fault> {
        let mut end = self.heads.len();
        for (&v, &start) in self.order.iter().zip(&self.starts).skip(1).rev() {
            let heads = self.heads.get(start..end).ok_or(Fault::INTERNAL)?;
            let mut handed_back = 0.0;
            for (position, &w) in (start..end).zip(heads) {
                let head = self.vertices.at(w as usize)?;
                if position >= head.since {
                    handed_back += head.share;
                }
            }
            end = start;

            let tail = self.vertices.at_mut(v as usize)?;
            if !tail.sigma.is_finite() {
                return Err(Fault::PATH_COUNT_OVERFLOW);
            }
            let dependency = tail.sigma * handed_back;
            tail.share = (1.0 + dependency) / tail.sigma;
            *scores.at_mut(v as usize)? += dependency;
        }
        Ok(())
    }

    /// Adds the dependency of the source on every shortest-path edge to `edge_scores`.
    /// Unlike vertex betweenness, edges incident to the source ARE included.
    fn accumulate_edges(
        &mut self,
        directed: bool,
        edge_index: &std::collections::HashMap<(u32, u32), usize>,
        edge_scores: &mut [f64],
    ) -> Result<(), Fault> {
        let mut end = self.heads.len();
        for (&v, &start) in self.order.iter().zip(&self.starts).rev() {
            let tail_sigma = self.vertices.at(v as usize)?.sigma;
            if !tail_sigma.is_finite() {
                return Err(Fault::PATH_COUNT_OVERFLOW);
            }
            let heads = self.heads.get(start..end).ok_or(Fault::INTERNAL)?;
            let mut handed_back = 0.0;
            for (position, &w) in (start..end).zip(heads) {
                let head = self.vertices.at(w as usize)?;
                if position >= head.since {
                    let c = tail_sigma * head.share;
                    handed_back += head.share;
                    let key = if directed || v < w { (v, w) } else { (w, v) };
                    if let Some(&eid) = edge_index.get(&key) {
                        *edge_scores.at_mut(eid)? += c;
                    }
                }
            }
            end = start;

            let dependency = tail_sigma * handed_back;
            self.vertices.at_mut(v as usize)?.share = (1.0 + dependency) / tail_sigma;
        }
        Ok(())
    }
}

fn add_unweighted_edge_dependencies(
    adj: &Adjacency,
    directed: bool,
    edge_index: &std::collections::HashMap<(u32, u32), usize>,
    edge_scores: &mut [f64],
) -> Result<(), Fault> {
    let mut paths = ShortestPaths::new(adj);
    let mut level = vec![UNSEEN; adj.vertex_count()];

    for source in 0..adj.vertex_count() {
        paths.begin(source)?;
        *level.at_mut(source)? = 0;
        paths.order.push(source as u32);

        let mut next = 0;
        while let Some(&v) = paths.order.get(next) {
            next += 1;
            let count = paths.expand(v as usize)?;
            let deeper = *level.at(v as usize)? + 1;
            for &w in adj.neighbors(v as usize) {
                let seen = level.at_mut(w as usize)?;
                if *seen == UNSEEN {
                    *seen = deeper;
                    paths.found(w, count)?;
                    paths.order.push(w);
                } else if *seen == deeper {
                    paths.tied(w, count)?;
                }
            }
        }

        paths.accumulate_edges(directed, edge_index, edge_scores)?;
        for &v in &paths.order {
            *level.at_mut(v as usize)? = UNSEEN;
        }
    }
    Ok(())
}

fn add_weighted_edge_dependencies(
    adj: &Adjacency,
    directed: bool,
    edge_index: &std::collections::HashMap<(u32, u32), usize>,
    edge_scores: &mut [f64],
) -> Result<(), Fault> {
    let mut paths = ShortestPaths::new(adj);
    let mut search = SingleSource::new(adj.vertex_count());

    for source in 0..adj.vertex_count() {
        paths.begin(source)?;
        search.start(source)?;
        while let Some((v, distance)) = search.settle_next()? {
            paths.order.push(v as u32);
            let count = paths.expand(v)?;
            for (&w, &weight) in adj.neighbors(v).iter().zip(adj.weights(v)) {
                let Some(known) = search.tentative(w as usize)? else {
                    continue;
                };
                let length = extend(distance, weight);
                if same_length(length, known) {
                    paths.tied(w, count)?;
                } else if search.relax(w as usize, length)? {
                    paths.found(w, count)?;
                }
            }
        }
        paths.accumulate_edges(directed, edge_index, edge_scores)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};
    use rustworkx_core::centrality::betweenness_centrality;
    use rustworkx_core::petgraph::graph::{Graph as Oracle, NodeIndex};
    use rustworkx_core::petgraph::{Directed, EdgeType, Undirected};
    use std::collections::BTreeSet;

    type Edges = [(u32, u32, f64)];

    fn unit(pairs: &[(u32, u32)]) -> Vec<(u32, u32, f64)> {
        pairs.iter().map(|&(u, v)| (u, v, 1.0)).collect()
    }

    fn assert_close(found: &[f64], expected: &[f64], context: &str) {
        assert_eq!(found.len(), expected.len(), "{context}");
        for (v, (a, b)) in found.iter().zip(expected).enumerate() {
            assert!(
                (a - b).abs() <= 1e-9 * b.abs().max(1.0),
                "{context}, vertex {v}: {a} vs {b}"
            );
        }
    }

    // ── Fixtures ────────────────────────────────────────────────────────

    #[test]
    fn the_middle_of_an_undirected_path() {
        let g = graph(3, false, &unit(&[(0, 1), (1, 2)]));
        assert_eq!(betweenness(&g, false, true), Ok(vec![0.0, 1.0, 0.0]));
        // One unordered pair, counted once.
        assert_eq!(betweenness(&g, false, false), Ok(vec![0.0, 1.0, 0.0]));
    }

    #[test]
    fn the_centre_of_a_star() {
        let g = graph(5, false, &unit(&[(0, 1), (0, 2), (0, 3), (0, 4)]));
        assert_eq!(
            betweenness(&g, false, true),
            Ok(vec![1.0, 0.0, 0.0, 0.0, 0.0])
        );
        assert_eq!(
            betweenness(&g, false, false),
            Ok(vec![6.0, 0.0, 0.0, 0.0, 0.0])
        );
    }

    #[test]
    fn a_complete_graph_has_no_go_between() {
        let g = graph(
            4,
            false,
            &unit(&[(0, 1), (0, 2), (0, 3), (1, 2), (1, 3), (2, 3)]),
        );
        assert_eq!(betweenness(&g, false, true), Ok(vec![0.0; 4]));
        assert_eq!(betweenness(&g, true, false), Ok(vec![0.0; 4]));
    }

    #[test]
    fn the_middle_of_a_directed_path() {
        let g = graph(3, true, &unit(&[(0, 1), (1, 2)]));
        assert_eq!(betweenness(&g, false, true), Ok(vec![0.0, 0.5, 0.0]));
        assert_eq!(betweenness(&g, false, false), Ok(vec![0.0, 1.0, 0.0]));
    }

    #[test]
    fn a_heavy_direct_edge_is_bypassed_only_when_weighted() {
        let g = graph(3, false, &[(0, 2, 10.0), (0, 1, 1.0), (1, 2, 1.0)]);
        assert_eq!(betweenness(&g, true, true), Ok(vec![0.0, 1.0, 0.0]));
        assert_eq!(betweenness(&g, false, true), Ok(vec![0.0; 3]));
    }

    #[test]
    fn equal_length_weighted_routes_split_the_dependency() {
        // 0-1-3 and 0-2-3 both weigh 3, and so do 1-0-2 and 1-3-2.
        let g = graph(
            4,
            false,
            &[(0, 1, 1.0), (1, 3, 2.0), (0, 2, 2.0), (2, 3, 1.0)],
        );
        assert_eq!(betweenness(&g, true, true), Ok(vec![1.0 / 6.0; 4]));
        assert_eq!(betweenness(&g, true, false), Ok(vec![0.5; 4]));
    }

    #[test]
    fn lengths_that_differ_by_rounding_are_the_same_length() {
        // 0.1 + 0.2 is 0.30000000000000004, not 0.3.
        let edges = [(0, 1, 0.1), (1, 2, 0.2), (0, 2, 0.3)];
        assert_eq!(
            betweenness(&graph(3, false, &edges), true, false),
            Ok(vec![0.0, 0.5, 0.0])
        );
        assert_eq!(
            betweenness(&graph(3, true, &edges), true, false),
            Ok(vec![0.0, 0.5, 0.0])
        );
        // A real difference is not a tie.
        let edges = [(0, 1, 0.1), (1, 2, 0.2), (0, 2, 0.3001)];
        assert_eq!(
            betweenness(&graph(3, false, &edges), true, false),
            Ok(vec![0.0, 1.0, 0.0])
        );
    }

    #[test]
    fn parallel_edges_are_one_route() {
        // A 4-cycle whose 0-1 side is doubled: 1 and 3 still share the
        // 0..2 paths evenly (igraph would give 1 two thirds).
        let g = graph(
            4,
            false,
            &[
                (0, 1, 1.0),
                (0, 1, 1.0),
                (1, 2, 1.0),
                (2, 3, 1.0),
                (3, 0, 1.0),
            ],
        );
        assert_eq!(betweenness(&g, false, false), Ok(vec![0.5; 4]));
        assert_eq!(betweenness(&g, true, false), Ok(vec![0.5; 4]));
    }

    #[test]
    fn the_lightest_parallel_edge_sets_the_length() {
        // 0-1 is 1 over its lighter edge, so 0-1-2 (2) beats 0-2 (3).
        let g = graph(
            3,
            false,
            &[(0, 1, 9.0), (0, 1, 1.0), (1, 2, 1.0), (0, 2, 3.0)],
        );
        assert_eq!(betweenness(&g, true, false), Ok(vec![0.0, 1.0, 0.0]));
    }

    #[test]
    fn a_self_loop_changes_nothing() {
        // The loop on 1 is far lighter than 1's distance from 0, so its
        // length is the "same" under the epsilon; it is still no path.
        let edges = [(0, 1, 1.0e10), (1, 1, 1.0), (1, 2, 1.0), (2, 3, 1.0)];
        for directed in [true, false] {
            let g = graph(4, directed, &edges);
            assert_eq!(betweenness(&g, true, false), Ok(vec![0.0, 2.0, 2.0, 0.0]));
            assert_eq!(betweenness(&g, false, false), Ok(vec![0.0, 2.0, 2.0, 0.0]));
        }
    }

    #[test]
    fn a_shorter_route_found_later_replaces_the_tied_ones() {
        // From 0, vertex 4 is reached over 10 through 1, over 10 again
        // through 2, and at last over 5 through 3: only that route counts.
        let g = graph(
            6,
            true,
            &[
                (0, 1, 1.0),
                (0, 2, 2.0),
                (0, 3, 3.0),
                (1, 4, 9.0),
                (2, 4, 8.0),
                (3, 4, 2.0),
                (4, 5, 1.0),
            ],
        );
        assert_eq!(
            betweenness(&g, true, false),
            Ok(vec![0.0, 0.0, 0.0, 2.0, 4.0, 0.0])
        );
    }

    #[test]
    fn unweighted_ignores_the_weights() {
        let g = graph(3, true, &[(0, 1, -1.0), (1, 2, 2.0)]);
        assert_eq!(betweenness(&g, false, true), Ok(vec![0.0, 0.5, 0.0]));
        let g = graph(3, true, &[(0, 1, 0.0), (1, 2, 0.0), (0, 2, -5.0)]);
        assert_eq!(betweenness(&g, false, true), Ok(vec![0.0; 3]));
    }

    #[test]
    fn weighted_needs_positive_weights() {
        let zero = graph(3, true, &[(0, 1, 0.0), (1, 2, 2.0)]);
        let negative = graph(3, false, &[(0, 1, -1.0), (1, 2, 2.0)]);
        assert_eq!(
            betweenness(&zero, true, true),
            Err(Fault::NON_POSITIVE_WEIGHT)
        );
        assert_eq!(
            betweenness(&negative, true, false),
            Err(Fault::NON_POSITIVE_WEIGHT)
        );
    }

    #[test]
    fn graphs_too_small_to_have_a_go_between() {
        for weighted in [true, false] {
            for normalized in [true, false] {
                assert_eq!(
                    betweenness(&graph(0, false, &[]), weighted, normalized),
                    Ok(vec![])
                );
                assert_eq!(
                    betweenness(&graph(1, true, &[(0, 0, 1.0)]), weighted, normalized),
                    Ok(vec![0.0])
                );
                assert_eq!(
                    betweenness(&graph(2, false, &[(0, 1, 1.0)]), weighted, normalized),
                    Ok(vec![0.0, 0.0])
                );
            }
        }
    }

    /// A directed chain of `layers` diamonds: vertex `3i` forks to `3i + 1`
    /// and `3i + 2`, which both lead to `3i + 3`. There are `2^i` shortest
    /// paths from vertex 0 to vertex `3i`.
    fn diamonds(layers: u32) -> Graph {
        let edges: Vec<_> = (0..layers)
            .flat_map(|i| {
                let a = 3 * i;
                [(a, a + 1), (a, a + 2), (a + 1, a + 3), (a + 2, a + 3)]
            })
            .collect();
        graph(3 * layers as usize + 1, true, &unit(&edges))
    }

    #[test]
    fn huge_path_counts_are_exact_until_they_overflow() {
        // 2^1000 paths end to end. Joint 3j lies on every path from the 3j
        // vertices before it to the 3(layers - j) after it.
        let layers = 1000;
        let scores = betweenness(&diamonds(layers), false, false).unwrap();
        for j in [1, 400, 999] {
            assert_eq!(
                scores[3 * j as usize],
                f64::from(9 * j * (layers - j)),
                "joint {j}"
            );
        }
        // A fork vertex carries half of what passes its diamond.
        assert_eq!(scores[1], f64::from(3 * (layers - 1) + 1) / 2.0);

        for weighted in [true, false] {
            assert_eq!(
                betweenness(&diamonds(1100), weighted, true),
                Err(Fault::PATH_COUNT_OVERFLOW)
            );
        }
    }

    // ── rustworkx oracle: simple loop-free graphs, unweighted ───────────

    fn rustworkx<Ty: EdgeType + Sync>(n: usize, edges: &Edges, normalized: bool) -> Vec<f64> {
        let mut oracle = Oracle::<(), (), Ty>::with_capacity(n, edges.len());
        for _ in 0..n {
            oracle.add_node(());
        }
        for &(u, v, _) in edges {
            oracle.add_edge(NodeIndex::new(u as usize), NodeIndex::new(v as usize), ());
        }
        // A threshold no graph reaches keeps rustworkx on its sequential path.
        betweenness_centrality(&oracle, false, normalized, usize::MAX)
            .into_iter()
            .map(Option::unwrap)
            .collect()
    }

    #[test]
    fn rustworkx_scales_as_we_do() {
        let path = unit(&[(0, 1), (1, 2)]);
        assert_eq!(rustworkx::<Undirected>(3, &path, true), [0.0, 1.0, 0.0]);
        assert_eq!(rustworkx::<Undirected>(3, &path, false), [0.0, 1.0, 0.0]);
        assert_eq!(rustworkx::<Directed>(3, &path, true), [0.0, 0.5, 0.0]);
        assert_eq!(rustworkx::<Directed>(3, &path, false), [0.0, 1.0, 0.0]);
        let star = unit(&[(0, 1), (0, 2), (0, 3), (0, 4)]);
        assert_eq!(rustworkx::<Undirected>(5, &star, true)[0], 1.0);
        assert_eq!(rustworkx::<Undirected>(5, &star, false)[0], 6.0);
    }

    /// `random_edges` without self-loops and repeated pairs.
    fn simple_edges(n: u32, m: usize, seed: u64, directed: bool) -> Vec<(u32, u32, f64)> {
        let mut seen = BTreeSet::new();
        random_edges(n, m, seed)
            .into_iter()
            .filter(|&(u, v, _)| {
                u != v && seen.insert(if directed || u < v { (u, v) } else { (v, u) })
            })
            .collect()
    }

    #[test]
    fn random_simple_graphs_agree_with_rustworkx() {
        for seed in 0..100 {
            for (n, m) in [(3, 3), (8, 10), (20, 45), (40, 70)] {
                for normalized in [true, false] {
                    let edges = simple_edges(n, m, seed, true);
                    assert_close(
                        &betweenness(&graph(n as usize, true, &edges), false, normalized).unwrap(),
                        &rustworkx::<Directed>(n as usize, &edges, normalized),
                        &format!("directed, n {n}, m {m}, seed {seed}, normalized {normalized}"),
                    );
                    let edges = simple_edges(n, m, seed, false);
                    assert_close(
                        &betweenness(&graph(n as usize, false, &edges), false, normalized).unwrap(),
                        &rustworkx::<Undirected>(n as usize, &edges, normalized),
                        &format!("undirected, n {n}, m {m}, seed {seed}, normalized {normalized}"),
                    );
                }
            }
        }
    }

    // ── Brute force: multigraphs with self-loops, weighted or not ───────

    /// Betweenness from its definition: all-pairs distances and shortest-path
    /// counts on the simple projection, then the sum over the pairs `(s, t)`
    /// of the share of their shortest paths through each vertex.
    fn brute_force(
        n: usize,
        directed: bool,
        edges: &Edges,
        weighted: bool,
        normalized: bool,
    ) -> Vec<f64> {
        let mut edge = vec![vec![f64::INFINITY; n]; n];
        for &(u, v, w) in edges {
            let (u, v) = (u as usize, v as usize);
            let length = if weighted { w } else { 1.0 };
            if u != v {
                edge[u][v] = edge[u][v].min(length);
                if !directed {
                    edge[v][u] = edge[v][u].min(length);
                }
            }
        }

        let mut dist = edge.clone();
        for (v, row) in dist.iter_mut().enumerate() {
            row[v] = 0.0;
        }
        for k in 0..n {
            for i in 0..n {
                for j in 0..n {
                    let through = dist[i][k] + dist[k][j];
                    if through < dist[i][j] {
                        dist[i][j] = through;
                    }
                }
            }
        }

        // count[s][t]: the shortest paths from s to t, summed over the last
        // hop u -> t. Lengths are positive, so u is strictly nearer than t
        // and its count is final when t is visited in distance order.
        let mut count = vec![vec![0.0; n]; n];
        for s in 0..n {
            let mut nearest_first: Vec<usize> =
                (0..n).filter(|&t| dist[s][t].is_finite()).collect();
            nearest_first.sort_by(|&a, &b| dist[s][a].total_cmp(&dist[s][b]));
            count[s][s] = 1.0;
            for &t in &nearest_first {
                for u in 0..n {
                    if t != s && dist[s][u] + edge[u][t] == dist[s][t] {
                        count[s][t] += count[s][u];
                    }
                }
            }
        }

        let mut scores = vec![0.0; n];
        for (v, score) in scores.iter_mut().enumerate() {
            for s in (0..n).filter(|&s| s != v) {
                for t in (0..n).filter(|&t| t != v && t != s) {
                    if dist[s][t].is_finite() && dist[s][v] + dist[v][t] == dist[s][t] {
                        *score += count[s][v] * count[v][t] / count[s][t];
                    }
                }
            }
            if !directed {
                *score /= 2.0;
            }
            if normalized && n > 2 {
                let ordered_pairs = ((n - 1) * (n - 2)) as f64;
                *score /= if directed {
                    ordered_pairs
                } else {
                    ordered_pairs / 2.0
                };
            }
        }
        scores
    }

    #[test]
    fn random_multigraphs_agree_with_brute_force() {
        for seed in 0..100 {
            for (n, m) in [(4, 6), (8, 12), (14, 40)] {
                // Weights 1.0 to 5.0: sums are exact, ties are frequent.
                let edges = random_edges(n, m, seed);
                for directed in [true, false] {
                    let g = graph(n as usize, directed, &edges);
                    for weighted in [true, false] {
                        for normalized in [true, false] {
                            assert_close(
                                &betweenness(&g, weighted, normalized).unwrap(),
                                &brute_force(n as usize, directed, &edges, weighted, normalized),
                                &format!(
                                    "directed {directed}, weighted {weighted}, normalized \
                                     {normalized}, n {n}, m {m}, seed {seed}"
                                ),
                            );
                        }
                    }
                }
            }
        }
    }

    // ── Scale ───────────────────────────────────────────────────────────

    /// What the raw scores of a graph must add up to. A shortest path of `h`
    /// hops has `h - 1` inner vertices, so the pair `(s, t)` adds the mean
    /// hop count of its shortest paths, less one, to the scores in total.
    ///
    /// Per source: distances on the simple projection, then the path counts
    /// and the summed hop counts of those paths, pushed forward along the
    /// shortest-path arcs in order of distance.
    fn inner_vertex_total(n: usize, directed: bool, edges: &Edges, weighted: bool) -> f64 {
        let mut arcs: Vec<(usize, usize, usize)> = edges
            .iter()
            .filter(|e| e.0 != e.1)
            .flat_map(|&(u, v, w)| {
                let length = if weighted { w as usize } else { 1 };
                let there = (u as usize, v as usize, length);
                let back = (v as usize, u as usize, length);
                [there].into_iter().chain((!directed).then_some(back))
            })
            .collect();
        // Sorted, the lightest of a run of parallel arcs comes first.
        arcs.sort();
        arcs.dedup_by_key(|&mut (u, v, _)| (u, v));
        let mut adj = vec![Vec::new(); n];
        for (u, v, length) in arcs {
            adj[u].push((v, length));
        }

        let mut total = 0.0;
        for s in 0..n {
            // Lengths are small positive integers, so the vertices settle by
            // scanning one bucket per distance; a vertex that was reached
            // again over a shorter path is stale in its old bucket.
            let mut dist = vec![usize::MAX; n];
            let mut buckets = vec![vec![s]];
            let mut order = Vec::new();
            dist[s] = 0;
            let mut d = 0;
            while d < buckets.len() {
                for v in std::mem::take(&mut buckets[d]) {
                    if dist[v] != d {
                        continue;
                    }
                    order.push(v);
                    for &(w, length) in &adj[v] {
                        if d + length < dist[w] {
                            dist[w] = d + length;
                            if buckets.len() <= dist[w] {
                                buckets.resize(dist[w] + 1, Vec::new());
                            }
                            buckets[dist[w]].push(w);
                        }
                    }
                }
                d += 1;
            }

            let mut paths = vec![0.0; n];
            let mut hops = vec![0.0; n];
            paths[s] = 1.0;
            for &v in &order {
                if v != s {
                    total += hops[v] / paths[v] - 1.0;
                }
                for &(w, length) in &adj[v] {
                    if dist[v] + length == dist[w] {
                        paths[w] += paths[v];
                        hops[w] += hops[v] + paths[v];
                    }
                }
            }
        }
        if directed {
            total
        } else {
            total / 2.0
        }
    }

    fn two_thousand_vertices(directed: bool, weighted: bool) {
        let (n, m) = (2_000u32, 10_000usize);
        let edges = random_edges(n, m, 7);
        let g = graph(n as usize, directed, &edges);

        let start = std::time::Instant::now();
        let scores = betweenness(&g, weighted, false).unwrap();
        println!(
            "betweenness, directed {directed}, weighted {weighted}, n {n}, m {m}: {:?}",
            start.elapsed()
        );

        let found: f64 = scores.iter().sum();
        let expected = inner_vertex_total(n as usize, directed, &edges, weighted);
        assert!(expected > 1.0e6, "{expected}");
        assert!(
            (found - expected).abs() <= 1e-9 * expected,
            "{found} vs {expected}"
        );
    }

    #[test]
    fn two_thousand_vertices_unweighted() {
        two_thousand_vertices(false, false);
    }

    #[test]
    fn two_thousand_vertices_weighted() {
        two_thousand_vertices(true, true);
    }

    #[test]
    fn large_unequal_path_lengths_do_not_tie_via_sum_overflow() {
        let g = graph(
            3,
            true,
            &[(0, 1, 1.0e307), (1, 2, 9.0e307), (0, 2, 1.7e308)],
        );
        let scores = betweenness(&g, true, false).unwrap();
        assert!((scores[1] - 1.0).abs() < 1e-12, "scores: {scores:?}");
    }
}
