//! Single-pair shortest path (Dijkstra), and the single-source search that
//! closeness and weighted betweenness run once per vertex.
//!
//! Contract (`nif_dijkstra/3`): edge weights are path lengths and must not be
//! negative; an undirected graph is walked both ways; of parallel edges the
//! lightest counts; a vertex is at distance 0 from itself.

use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::cmp::Ordering;
use std::collections::BinaryHeap;

/// The lightest path from `source` to `target` as (vertex indices, total
/// weight), or `None` when unreachable.
///
/// An index outside the graph is `out_of_bounds`; that is reported before a
/// negative weight (`negative_weight`), as in the igraph NIF. A total past
/// `f64::MAX` is reported as `f64::MAX` (see [`extend`]).
pub fn shortest_path(
    g: &Graph,
    source: usize,
    target: usize,
) -> Result<Option<(Vec<u32>, f64)>, Fault> {
    let n = g.vertex_count();
    if source >= n || target >= n {
        return Err(Fault::OUT_OF_BOUNDS);
    }
    g.require_non_negative_weights()?;
    if source == target {
        return Ok(Some((vec![source as u32], 0.0)));
    }

    let adj = g.outgoing()?;
    let mut search = SingleSource::new(n);
    // The vertex each reached vertex was last relaxed from. An unreached
    // vertex keeps an index no graph has, so following it is a fault.
    let mut previous = vec![u32::MAX; n];

    search.start(source)?;
    while let Some((v, distance)) = search.settle_next()? {
        if v == target {
            return Ok(Some((walk_back(&previous, source, target)?, distance)));
        }
        for (w, weight) in adj.arcs(v) {
            if search.relax(w, extend(distance, weight))? {
                *previous.at_mut(w)? = v as u32;
            }
        }
    }
    Ok(None)
}

/// The path that `previous` records from `source` to `target`.
fn walk_back(previous: &[u32], source: usize, target: usize) -> Result<Vec<u32>, Fault> {
    let mut path = vec![target as u32];
    let mut v = target;
    // A shortest path visits no vertex twice, so it is found within one
    // round per vertex; more would mean `previous` holds a cycle.
    for _ in 0..previous.len() {
        if v == source {
            path.reverse();
            return Ok(path);
        }
        let before = *previous.at(v)?;
        path.push(before);
        v = before as usize;
    }
    Err(Fault::INTERNAL)
}

/// The length of a path of length `distance` extended by an edge of
/// `weight`. A sum past `f64::MAX` saturates there: path lengths stay finite,
/// which leaves infinity free to mark an unreached vertex and keeps every
/// result encodable.
pub(crate) fn extend(distance: f64, weight: f64) -> f64 {
    (distance + weight).min(f64::MAX)
}

/// A heap entry: `vertex` can be reached over a path of length `distance`.
#[derive(Debug, Clone, Copy)]
struct Candidate {
    distance: f64,
    vertex: u32,
}

impl Ord for Candidate {
    /// Reversed, because `BinaryHeap` pops its greatest entry and the search
    /// wants the nearest candidate.
    fn cmp(&self, other: &Self) -> Ordering {
        other.distance.total_cmp(&self.distance)
    }
}

impl PartialOrd for Candidate {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Candidate {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for Candidate {}

/// What a search knows about one vertex.
#[derive(Debug, Clone, Copy)]
struct Reach {
    /// Length of the shortest path found so far: infinite while the vertex
    /// is unreached, final once it is settled.
    distance: f64,
    settled: bool,
}

const UNREACHED: Reach = Reach {
    distance: f64::INFINITY,
    settled: false,
};

/// The state of a Dijkstra search from one source, reusable across sources:
/// [`SingleSource::start`] resets only what the previous search reached, and
/// every buffer keeps its capacity.
///
/// The caller drives the search: it takes the nearest unsettled vertex with
/// [`SingleSource::settle_next`] and offers that vertex's neighbours to
/// [`SingleSource::relax`]. A vertex settles at most once and a settled
/// vertex is never relaxed, so a search ends after at most one `relax` per
/// arc whatever the weights are.
pub(crate) struct SingleSource {
    reach: Vec<Reach>,
    heap: BinaryHeap<Candidate>,
    /// Every vertex whose `reach` entry is not [`UNREACHED`].
    reached: Vec<u32>,
}

impl SingleSource {
    pub(crate) fn new(vertex_count: usize) -> Self {
        Self {
            reach: vec![UNREACHED; vertex_count],
            heap: BinaryHeap::new(),
            reached: Vec::with_capacity(vertex_count),
        }
    }

    /// Forgets the previous search and makes `source` the only candidate.
    pub(crate) fn start(&mut self, source: usize) -> Result<(), Fault> {
        for &v in &self.reached {
            *self.reach.at_mut(v as usize)? = UNREACHED;
        }
        self.reached.clear();
        self.heap.clear();
        self.relax(source, 0.0).map(|_| ())
    }

    /// Settles the nearest unsettled reached vertex and returns it with its
    /// distance, or `None` once every reached vertex is settled.
    pub(crate) fn settle_next(&mut self) -> Result<Option<(usize, f64)>, Fault> {
        // Every round removes one heap entry.
        while let Some(candidate) = self.heap.pop() {
            let v = candidate.vertex as usize;
            let reach = self.reach.at_mut(v)?;
            // An entry that a shorter path superseded pops after that
            // path's entry, so its vertex is settled by now.
            if !reach.settled {
                reach.settled = true;
                return Ok(Some((v, candidate.distance)));
            }
        }
        Ok(None)
    }

    /// Records a path of `length` to `v` if `v` is unsettled and the path is
    /// strictly shorter than the best known one. Returns whether it was.
    /// `length` must be finite (see [`extend`]).
    pub(crate) fn relax(&mut self, v: usize, length: f64) -> Result<bool, Fault> {
        let reach = self.reach.at_mut(v)?;
        let shorter = length < reach.distance && !reach.settled;
        if shorter {
            if reach.distance.is_infinite() {
                self.reached.push(v as u32);
            }
            reach.distance = length;
            self.heap.push(Candidate {
                distance: length,
                vertex: v as u32,
            });
        }
        Ok(shorter)
    }

    /// The length of the shortest path found so far to an unsettled `v`,
    /// infinite if none was found; `None` once `v` is settled.
    pub(crate) fn tentative(&self, v: usize) -> Result<Option<f64>, Fault> {
        let reach = self.reach.at(v)?;
        Ok((!reach.settled).then_some(reach.distance))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};
    use petgraph::algo::astar;
    use petgraph::graph::{Graph as Oracle, NodeIndex};
    use petgraph::{Directed, EdgeType, Undirected};

    type Edges = [(u32, u32, f64)];

    fn path(
        n: usize,
        directed: bool,
        edges: &Edges,
        s: usize,
        t: usize,
    ) -> Option<(Vec<u32>, f64)> {
        shortest_path(&graph(n, directed, edges), s, t).unwrap()
    }

    #[test]
    fn the_lightest_parallel_edge_wins() {
        let edges = [(0, 1, 5.0), (0, 1, 1.0)];
        assert_eq!(path(2, true, &edges, 0, 1), Some((vec![0, 1], 1.0)));
        assert_eq!(path(2, false, &edges, 1, 0), Some((vec![1, 0], 1.0)));
    }

    #[test]
    fn a_detour_beats_a_heavy_direct_edge() {
        let edges = [(0, 3, 10.0), (0, 1, 1.0), (1, 2, 2.0), (2, 3, 3.0)];
        assert_eq!(path(4, true, &edges, 0, 3), Some((vec![0, 1, 2, 3], 6.0)));
    }

    #[test]
    fn an_unreachable_target_has_no_path() {
        let edges = [(0, 1, 1.0), (2, 1, 1.0)];
        assert_eq!(path(3, true, &edges, 0, 2), None);
        // Direction matters: 1 -> 0 does not exist.
        assert_eq!(path(3, true, &edges, 1, 0), None);
        assert_eq!(path(4, false, &edges, 0, 3), None);
    }

    #[test]
    fn a_vertex_reaches_itself_at_no_cost() {
        let edges = [(0, 1, 1.0), (1, 0, 1.0), (1, 1, 3.0)];
        assert_eq!(path(2, true, &edges, 1, 1), Some((vec![1], 0.0)));
        assert_eq!(path(1, false, &[], 0, 0), Some((vec![0], 0.0)));
    }

    #[test]
    fn undirected_edges_are_walked_both_ways() {
        // Stored in the rows of 0 and 1; the walk goes against both.
        let edges = [(0, 1, 2.0), (1, 2, 3.0)];
        assert_eq!(path(3, false, &edges, 2, 0), Some((vec![2, 1, 0], 5.0)));
        assert_eq!(path(3, true, &edges, 2, 0), None);
    }

    #[test]
    fn zero_weights_are_legal() {
        let edges = [(0, 1, 0.0), (1, 2, 0.0), (0, 2, 1.0)];
        assert_eq!(path(3, true, &edges, 0, 2), Some((vec![0, 1, 2], 0.0)));
    }

    #[test]
    fn out_of_bounds_is_reported_before_a_negative_weight() {
        let g = graph(3, true, &[(0, 1, -1.0), (1, 2, 1.0)]);
        assert_eq!(shortest_path(&g, 3, 0), Err(Fault::OUT_OF_BOUNDS));
        assert_eq!(shortest_path(&g, 0, 3), Err(Fault::OUT_OF_BOUNDS));
        assert_eq!(shortest_path(&g, 0, 2), Err(Fault::NEGATIVE_WEIGHT));
        // Even where the answer would not need the edge.
        assert_eq!(shortest_path(&g, 2, 2), Err(Fault::NEGATIVE_WEIGHT));
        assert_eq!(
            shortest_path(&graph(0, true, &[]), 0, 0),
            Err(Fault::OUT_OF_BOUNDS)
        );
    }

    #[test]
    fn a_total_past_the_largest_float_saturates() {
        let edges = [(0, 1, 1.0e308), (1, 2, 1.0e308), (2, 3, 1.0e308)];
        assert_eq!(
            path(4, true, &edges, 0, 3),
            Some((vec![0, 1, 2, 3], f64::MAX))
        );
    }

    /// The lightest edge from `u` to `v`, if there is one.
    fn step(directed: bool, edges: &Edges, u: u32, v: u32) -> Option<f64> {
        edges
            .iter()
            .filter(|&&(a, b, _)| (a, b) == (u, v) || (!directed && (a, b) == (v, u)))
            .map(|e| e.2)
            .min_by(f64::total_cmp)
    }

    /// Every pair of a random multigraph against petgraph's A* with a zero
    /// heuristic. Weights are small integers, so costs compare exactly.
    fn agrees_with_astar<Ty: EdgeType>(directed: bool, n: u32, m: usize, seed: u64, shift: f64) {
        let edges: Vec<_> = random_edges(n, m, seed)
            .into_iter()
            .map(|(u, v, w)| (u, v, w - shift))
            .collect();
        let g = graph(n as usize, directed, &edges);
        let mut oracle = Oracle::<(), f64, Ty>::with_capacity(n as usize, m);
        for _ in 0..n {
            oracle.add_node(());
        }
        for &(u, v, w) in &edges {
            oracle.add_edge(NodeIndex::new(u as usize), NodeIndex::new(v as usize), w);
        }

        for s in 0..n {
            for t in 0..n {
                let expected = astar(
                    &oracle,
                    NodeIndex::new(s as usize),
                    |v| v == NodeIndex::new(t as usize),
                    |e| *e.weight(),
                    |_| 0.0,
                )
                .map(|(cost, _)| cost);
                let found = shortest_path(&g, s as usize, t as usize).unwrap();
                let context = format!("directed {directed}, n {n}, m {m}, seed {seed}, {s} -> {t}");

                assert_eq!(found.as_ref().map(|p| p.1), expected, "{context}");
                if let Some((path, cost)) = found {
                    assert_eq!(path.first(), Some(&s), "{context}");
                    assert_eq!(path.last(), Some(&t), "{context}");
                    let walked: f64 = path
                        .windows(2)
                        .map(|hop| {
                            step(directed, &edges, hop[0], hop[1])
                                .unwrap_or_else(|| panic!("{context}: {hop:?} is not an edge"))
                        })
                        .sum();
                    assert_eq!(walked, cost, "{context}");
                }
            }
        }
    }

    #[test]
    fn random_multigraphs_agree_with_astar() {
        for seed in 0..120 {
            // Sparse graphs leave pairs unreachable; a shift of 1 turns the
            // weights 1..=5 into 0..=4.
            for (n, m) in [(6, 5), (9, 14), (12, 40)] {
                let shift = (seed % 2) as f64;
                agrees_with_astar::<Directed>(true, n, m, seed, shift);
                agrees_with_astar::<Undirected>(false, n, m, seed, shift);
            }
        }
    }

    #[test]
    fn a_million_vertex_path_is_walked_end_to_end() {
        let n = 1_000_000u32;
        let edges: Vec<_> = (1..n).map(|v| (v - 1, v, 1.0)).collect();
        let g = graph(n as usize, false, &edges);

        // From the far end, against the direction the edges are stored in.
        let (path, cost) = shortest_path(&g, n as usize - 1, 0).unwrap().unwrap();

        assert_eq!(cost, f64::from(n - 1));
        assert!(path.iter().copied().eq((0..n).rev()));
    }

    #[test]
    fn a_search_is_reusable_after_an_abandoned_one() {
        let g = graph(
            4,
            true,
            &[(0, 1, 1.0), (1, 2, 1.0), (0, 2, 5.0), (3, 0, 2.0)],
        );
        let adj = g.outgoing().unwrap();
        let mut search = SingleSource::new(4);
        let distances = |search: &mut SingleSource, source: usize, stop_after: usize| {
            search.start(source).unwrap();
            let mut settled = Vec::new();
            while settled.len() < stop_after {
                let Some((v, d)) = search.settle_next().unwrap() else {
                    break;
                };
                settled.push((v, d));
                for (w, weight) in adj.arcs(v) {
                    search.relax(w, extend(d, weight)).unwrap();
                }
            }
            settled
        };

        // Abandoned with 1 and 2 reached but unsettled.
        assert_eq!(distances(&mut search, 0, 1), vec![(0, 0.0)]);
        assert_eq!(
            distances(&mut search, 3, 4),
            vec![(3, 0.0), (0, 2.0), (1, 3.0), (2, 4.0)]
        );
        // Nothing of the search from 3 is left: 3 and 0 are unreachable from 1.
        assert_eq!(distances(&mut search, 1, 4), vec![(1, 0.0), (2, 1.0)]);
        assert_eq!(search.tentative(0), Ok(Some(f64::INFINITY)));
        assert_eq!(search.tentative(3), Ok(Some(f64::INFINITY)));
        assert_eq!(search.tentative(2), Ok(None));
    }
}
