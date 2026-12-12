//! The graph as `Grafi.Graph.to_csr/1` sends it, and the adjacency views the
//! algorithms run on.
//!
//! The CSR lists every edge exactly once. For an undirected graph that is
//! one row per edge (the lower-index endpoint's, for `to_csr/1`), so
//! traversals need [`Graph::symmetric`], which lists each edge at both
//! endpoints and each self-loop twice (igraph's degree convention, which the
//! Elixir engine shares).

use crate::fault::{At, Fault};
use std::borrow::Cow;

/// Adjacency lists in CSR form. Every row is sorted by neighbour index;
/// parallel edges are adjacent entries.
#[derive(Debug, Clone, PartialEq)]
pub struct Adjacency {
    /// `vertex_count + 1` offsets into `targets` and `weights`.
    offsets: Vec<usize>,
    targets: Vec<u32>,
    weights: Vec<f64>,
}

impl Adjacency {
    pub fn vertex_count(&self) -> usize {
        self.offsets.len().saturating_sub(1)
    }

    /// Number of entries: edges for a directed graph, twice the edges for a
    /// symmetric view.
    pub fn arc_count(&self) -> usize {
        self.targets.len()
    }

    fn row(&self, v: usize) -> std::ops::Range<usize> {
        match (self.offsets.get(v), self.offsets.get(v + 1)) {
            (Some(&start), Some(&end)) => start..end,
            _ => 0..0,
        }
    }

    /// Neighbours of `v` in ascending order. Empty for an unknown vertex.
    pub fn neighbors(&self, v: usize) -> &[u32] {
        self.targets.get(self.row(v)).unwrap_or(&[])
    }

    /// Weights parallel to [`Adjacency::neighbors`].
    pub fn weights(&self, v: usize) -> &[f64] {
        self.weights.get(self.row(v)).unwrap_or(&[])
    }

    /// `(neighbour, weight)` pairs of `v`.
    pub fn arcs(&self, v: usize) -> impl Iterator<Item = (usize, f64)> + '_ {
        self.neighbors(v)
            .iter()
            .zip(self.weights(v))
            .map(|(&t, &w)| (t as usize, w))
    }

    /// Whether `u` lists `v`. O(log degree).
    #[cfg(test)]
    pub fn has_arc(&self, u: usize, v: usize) -> bool {
        u32::try_from(v).is_ok_and(|v| self.neighbors(u).binary_search(&v).is_ok())
    }

    /// The reversed adjacency: row `v` lists every `u` that lists `v`.
    pub fn transposed(&self) -> Result<Adjacency, Fault> {
        let n = self.vertex_count();
        let mut offsets = vec![0usize; n + 1];
        for &t in &self.targets {
            *offsets.at_mut(t as usize + 1)? += 1;
        }
        let mut total = 0;
        for offset in &mut offsets {
            total += *offset;
            *offset = total;
        }

        // Sources are visited in ascending order, so each row comes out sorted.
        let mut cursor = offsets.clone();
        let mut targets = vec![0u32; self.arc_count()];
        let mut weights = vec![0.0; self.arc_count()];
        for u in 0..n {
            for (t, w) in self.arcs(u) {
                let slot = cursor.at_mut(t)?;
                let i = *slot;
                *slot += 1;
                *targets.at_mut(i)? = u as u32;
                *weights.at_mut(i)? = w;
            }
        }

        Ok(Adjacency {
            offsets,
            targets,
            weights,
        })
    }

    /// Row-wise sorted merge with `other`, keeping every entry of both.
    pub fn merged(&self, other: &Adjacency) -> Adjacency {
        let n = self.vertex_count();
        let total = self.arc_count() + other.arc_count();
        let mut offsets = Vec::with_capacity(n + 1);
        let mut targets = Vec::with_capacity(total);
        let mut weights = Vec::with_capacity(total);
        offsets.push(0);

        for v in 0..n {
            let mut a = self.neighbors(v).iter().zip(self.weights(v)).peekable();
            let mut b = other.neighbors(v).iter().zip(other.weights(v)).peekable();
            loop {
                let from_a = match (a.peek(), b.peek()) {
                    (Some(x), Some(y)) => x.0 <= y.0,
                    (Some(_), None) => true,
                    (None, Some(_)) => false,
                    (None, None) => break,
                };
                if let Some((&t, &w)) = if from_a { a.next() } else { b.next() } {
                    targets.push(t);
                    weights.push(w);
                }
            }
            offsets.push(targets.len());
        }

        Adjacency {
            offsets,
            targets,
            weights,
        }
    }

    /// Each neighbour once, with the lightest of its parallel edges: the
    /// Elixir engine's reading of a multigraph in betweenness and VF2.
    pub fn simple(&self) -> Adjacency {
        let n = self.vertex_count();
        let mut offsets = Vec::with_capacity(n + 1);
        let mut targets: Vec<u32> = Vec::with_capacity(self.arc_count());
        let mut weights: Vec<f64> = Vec::with_capacity(self.arc_count());
        offsets.push(0);

        for v in 0..n {
            let row_start = targets.len();
            for (&t, &w) in self.neighbors(v).iter().zip(self.weights(v)) {
                if targets.len() > row_start && targets.last() == Some(&t) {
                    if let Some(lightest) = weights.last_mut() {
                        if w < *lightest {
                            *lightest = w;
                        }
                    }
                } else {
                    targets.push(t);
                    weights.push(w);
                }
            }
            offsets.push(targets.len());
        }

        Adjacency {
            offsets,
            targets,
            weights,
        }
    }

    /// Restores the sorted-row invariant for a hand-built CSR. `to_csr/1`
    /// rows are already sorted, so this is normally one comparison per edge.
    fn sort_rows(&mut self) -> Result<(), Fault> {
        let mut scratch: Vec<(u32, f64)> = Vec::new();
        for v in 0..self.vertex_count() {
            let row = self.row(v);
            let targets = self.targets.get_mut(row.clone()).ok_or(Fault::INTERNAL)?;
            if targets.is_sorted() {
                continue;
            }
            let weights = self.weights.get_mut(row).ok_or(Fault::INTERNAL)?;
            scratch.clear();
            scratch.extend(targets.iter().copied().zip(weights.iter().copied()));
            // Stable: parallel edges keep their order.
            scratch.sort_by_key(|&(t, _)| t);
            for ((t, w), &(st, sw)) in targets.iter_mut().zip(weights.iter_mut()).zip(&scratch) {
                *t = st;
                *w = sw;
            }
        }
        Ok(())
    }
}

/// A validated CSR graph.
#[derive(Debug, Clone, PartialEq)]
pub struct Graph {
    directed: bool,
    stored: Adjacency,
}

impl Graph {
    /// Builds the graph from the CSR map's fields; each array is the 8-byte
    /// native-endian elements of one binary.
    ///
    /// The arrays are copied into typed vectors: a binary's bytes need not be
    /// 8-byte aligned, and reinterpreting them in place would need `unsafe`.
    /// Vertex indices are narrowed to `u32` on the way.
    ///
    /// A structural violation is `invalid_csr`, as in the igraph NIF: wrong
    /// lengths, offsets not starting at 0 or decreasing, an index outside
    /// `[0, n_vertices)`, a NaN or infinite weight. So is a graph of more
    /// than `u32::MAX` vertices.
    pub fn from_parts(
        n_vertices: i64,
        directed: bool,
        row_offsets: &[[u8; 8]],
        col_indices: &[[u8; 8]],
        weights: &[[u8; 8]],
    ) -> Result<Graph, Fault> {
        let n = u32::try_from(n_vertices).map_err(|_| Fault::INVALID_CSR)? as usize;
        let m = col_indices.len();
        if row_offsets.len() != n + 1 || weights.len() != m {
            return Err(Fault::INVALID_CSR);
        }

        let mut offsets = Vec::with_capacity(n + 1);
        let mut previous = 0usize;
        for (i, &word) in row_offsets.iter().enumerate() {
            let offset =
                usize::try_from(i64::from_ne_bytes(word)).map_err(|_| Fault::INVALID_CSR)?;
            if offset < previous || (i == 0 && offset != 0) {
                return Err(Fault::INVALID_CSR);
            }
            previous = offset;
            offsets.push(offset);
        }
        if previous != m {
            return Err(Fault::INVALID_CSR);
        }

        let mut targets = Vec::with_capacity(m);
        for &word in col_indices {
            match u32::try_from(i64::from_ne_bytes(word)) {
                Ok(t) if (t as usize) < n => targets.push(t),
                _ => return Err(Fault::INVALID_CSR),
            }
        }

        let mut edge_weights = Vec::with_capacity(m);
        for &word in weights {
            let w = f64::from_ne_bytes(word);
            if !w.is_finite() {
                return Err(Fault::INVALID_CSR);
            }
            edge_weights.push(w);
        }

        let mut stored = Adjacency {
            offsets,
            targets,
            weights: edge_weights,
        };
        stored.sort_rows()?;
        Ok(Graph { directed, stored })
    }

    pub fn vertex_count(&self) -> usize {
        self.stored.vertex_count()
    }

    #[cfg(test)]
    pub fn edge_count(&self) -> usize {
        self.stored.arc_count()
    }

    pub fn is_directed(&self) -> bool {
        self.directed
    }

    /// The edges exactly as sent: each one once.
    pub fn stored(&self) -> &Adjacency {
        &self.stored
    }

    /// What a walk from `v` can follow: the stored rows when directed, both
    /// endpoints' view when undirected.
    pub fn outgoing(&self) -> Result<Cow<'_, Adjacency>, Fault> {
        if self.directed {
            Ok(Cow::Borrowed(&self.stored))
        } else {
            self.symmetric().map(Cow::Owned)
        }
    }

    /// What can reach `v` in one step: the transpose when directed, the
    /// symmetric view when undirected.
    pub fn incoming(&self) -> Result<Adjacency, Fault> {
        if self.directed {
            self.stored.transposed()
        } else {
            self.symmetric()
        }
    }

    /// Every edge listed at both endpoints, ignoring direction. A self-loop
    /// is listed twice at its vertex.
    pub fn symmetric(&self) -> Result<Adjacency, Fault> {
        Ok(self.stored.merged(&self.stored.transposed()?))
    }

    pub fn require_undirected(&self) -> Result<(), Fault> {
        if self.directed {
            Err(Fault::DIRECTED_UNSUPPORTED)
        } else {
            Ok(())
        }
    }

    pub fn require_non_negative_weights(&self) -> Result<(), Fault> {
        if self.stored.weights.iter().any(|&w| w < 0.0) {
            Err(Fault::NEGATIVE_WEIGHT)
        } else {
            Ok(())
        }
    }

    pub fn require_positive_weights(&self) -> Result<(), Fault> {
        if self.stored.weights.iter().any(|&w| w <= 0.0) {
            Err(Fault::NON_POSITIVE_WEIGHT)
        } else {
            Ok(())
        }
    }
}

#[cfg(test)]
pub mod testing {
    use super::Graph;

    type Words = Vec<[u8; 8]>;

    /// The three CSR binaries for `edges`, laid out as `Grafi.Graph.to_csr/1`
    /// does: rows sorted by target, undirected edges in the row of their
    /// lower endpoint.
    pub fn csr_bytes(n: usize, directed: bool, edges: &[(u32, u32, f64)]) -> (Words, Words, Words) {
        let mut edges: Vec<(u32, u32, f64)> = edges
            .iter()
            .map(|&(u, v, w)| {
                if directed || u <= v {
                    (u, v, w)
                } else {
                    (v, u, w)
                }
            })
            .collect();
        edges.sort_by_key(|&(u, v, _)| (u, v));

        let mut offsets = vec![0i64; n + 1];
        for &(u, _, _) in &edges {
            offsets[u as usize + 1] += 1;
        }
        for i in 0..n {
            offsets[i + 1] += offsets[i];
        }
        let cols: Vec<i64> = edges.iter().map(|e| i64::from(e.1)).collect();
        let weights: Vec<f64> = edges.iter().map(|e| e.2).collect();

        (
            offsets.iter().map(|x| x.to_ne_bytes()).collect(),
            cols.iter().map(|x| x.to_ne_bytes()).collect(),
            weights.iter().map(|x| x.to_ne_bytes()).collect(),
        )
    }

    /// A graph from an edge list, through the same path as a NIF call.
    pub fn graph(n: usize, directed: bool, edges: &[(u32, u32, f64)]) -> Graph {
        let (offsets, cols, weights) = csr_bytes(n, directed, edges);
        Graph::from_parts(n as i64, directed, &offsets, &cols, &weights).unwrap()
    }

    /// Deterministic pseudo-random edges for tests (SplitMix64).
    pub fn random_edges(n: u32, m: usize, seed: u64) -> Vec<(u32, u32, f64)> {
        let mut state = seed;
        let mut next = move || {
            state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = state;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ (z >> 31)
        };
        (0..m)
            .map(|_| {
                let u = (next() % u64::from(n)) as u32;
                let v = (next() % u64::from(n)) as u32;
                (u, v, 1.0 + (next() % 5) as f64)
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::testing::{csr_bytes, graph, random_edges};
    use super::*;

    fn rows(adj: &Adjacency) -> Vec<Vec<(usize, f64)>> {
        (0..adj.vertex_count())
            .map(|v| adj.arcs(v).collect())
            .collect()
    }

    #[test]
    fn undirected_edges_are_listed_at_both_endpoints_and_loops_twice() {
        // The C001 fixture: parallel a-b edges and two loops of different
        // weights on b.
        let g = graph(
            4,
            false,
            &[
                (0, 1, 1.0),
                (0, 1, 5.0),
                (1, 1, 2.0),
                (1, 1, 4.0),
                (1, 2, 3.0),
                (2, 3, 1.0),
                (3, 0, 2.0),
            ],
        );

        assert_eq!(g.edge_count(), 7);
        assert_eq!(
            rows(&g.symmetric().unwrap()),
            vec![
                vec![(1, 1.0), (1, 5.0), (3, 2.0)],
                vec![
                    (0, 1.0),
                    (0, 5.0),
                    // Each loop once from the stored row, once from its transpose.
                    (1, 2.0),
                    (1, 4.0),
                    (1, 2.0),
                    (1, 4.0),
                    (2, 3.0)
                ],
                vec![(1, 3.0), (3, 1.0)],
                vec![(0, 2.0), (2, 1.0)],
            ]
        );
        assert_eq!(
            rows(&g.symmetric().unwrap().simple()),
            vec![
                vec![(1, 1.0), (3, 2.0)],
                vec![(0, 1.0), (1, 2.0), (2, 3.0)],
                vec![(1, 3.0), (3, 1.0)],
                vec![(0, 2.0), (2, 1.0)],
            ]
        );
    }

    #[test]
    fn directed_views() {
        let g = graph(
            3,
            true,
            &[(0, 1, 1.0), (0, 2, 2.0), (2, 1, 3.0), (1, 1, 4.0)],
        );

        assert_eq!(
            rows(&g.outgoing().unwrap()),
            vec![vec![(1, 1.0), (2, 2.0)], vec![(1, 4.0)], vec![(1, 3.0)]]
        );
        assert_eq!(
            rows(&g.incoming().unwrap()),
            vec![vec![], vec![(0, 1.0), (1, 4.0), (2, 3.0)], vec![(0, 2.0)]]
        );
        assert!(g.stored().has_arc(0, 2));
        assert!(!g.stored().has_arc(2, 0));
    }

    #[test]
    fn transposing_twice_is_the_identity() {
        let g = graph(50, true, &random_edges(50, 400, 7));
        let back = g.stored().transposed().unwrap().transposed().unwrap();
        // Parallel edges may swap places, so compare as sorted rows.
        let sorted = |adj: &Adjacency| {
            rows(adj)
                .into_iter()
                .map(|mut row| {
                    row.sort_by(|a, b| a.partial_cmp(b).unwrap());
                    row
                })
                .collect::<Vec<_>>()
        };
        assert_eq!(sorted(&back), sorted(g.stored()));
    }

    #[test]
    fn unsorted_rows_are_sorted_keeping_their_weights() {
        let i64s = |xs: &[i64]| xs.iter().map(|x| x.to_ne_bytes()).collect::<Vec<_>>();
        let f64s = |xs: &[f64]| xs.iter().map(|x| x.to_ne_bytes()).collect::<Vec<_>>();
        let g = Graph::from_parts(
            3,
            true,
            &i64s(&[0, 3, 3, 3]),
            &i64s(&[2, 0, 1]),
            &f64s(&[20.0, 0.5, 10.0]),
        )
        .unwrap();

        assert_eq!(
            g.stored().arcs(0).collect::<Vec<_>>(),
            vec![(0, 0.5), (1, 10.0), (2, 20.0)]
        );
    }

    #[test]
    fn structural_violations_are_invalid_csr() {
        let (offsets, cols, weights) = csr_bytes(3, true, &[(0, 1, 1.0), (1, 2, 1.0)]);
        let i64s = |xs: &[i64]| xs.iter().map(|x| x.to_ne_bytes()).collect::<Vec<_>>();
        let f64s = |xs: &[f64]| xs.iter().map(|x| x.to_ne_bytes()).collect::<Vec<_>>();
        let invalid = |n, o: &[[u8; 8]], c: &[[u8; 8]], w: &[[u8; 8]]| {
            assert_eq!(Graph::from_parts(n, true, o, c, w), Err(Fault::INVALID_CSR));
        };

        assert!(Graph::from_parts(3, true, &offsets, &cols, &weights).is_ok());
        invalid(-1, &offsets, &cols, &weights);
        invalid(2, &offsets, &cols, &weights);
        invalid(i64::from(u32::MAX) + 1, &offsets, &cols, &weights);
        // Offsets: not starting at 0, decreasing, not ending at the edge count.
        invalid(3, &i64s(&[1, 1, 2, 2]), &cols, &weights);
        invalid(3, &i64s(&[0, 2, 1, 2]), &cols, &weights);
        invalid(3, &i64s(&[0, 1, 1, 1]), &cols, &weights);
        invalid(3, &i64s(&[0, 1, 2, -1]), &cols, &weights);
        // Targets out of range, on either side.
        invalid(3, &offsets, &i64s(&[1, 3]), &weights);
        invalid(3, &offsets, &i64s(&[1, -1]), &weights);
        // One weight short, and non-finite weights.
        invalid(3, &offsets, &cols, &f64s(&[1.0]));
        invalid(3, &offsets, &cols, &f64s(&[1.0, f64::NAN]));
        invalid(3, &offsets, &cols, &f64s(&[f64::INFINITY, 1.0]));
    }

    #[test]
    fn weight_sign_guards() {
        let zero = graph(2, false, &[(0, 1, 0.0)]);
        let negative = graph(2, false, &[(0, 1, -1.0)]);

        assert_eq!(zero.require_non_negative_weights(), Ok(()));
        assert_eq!(
            zero.require_positive_weights(),
            Err(Fault::NON_POSITIVE_WEIGHT)
        );
        assert_eq!(
            negative.require_non_negative_weights(),
            Err(Fault::NEGATIVE_WEIGHT)
        );
        assert_eq!(zero.require_undirected(), Ok(()));
        assert_eq!(
            graph(1, true, &[]).require_undirected(),
            Err(Fault::DIRECTED_UNSUPPORTED)
        );
    }

    /// R0.4: is the decode copy a visible share of a PageRank run? Prints the
    /// decode time and the time of one pass over the edges at 1M edges. Run
    /// with `cargo test --release -- --ignored --nocapture decode_cost`.
    #[test]
    #[ignore = "measurement, not a check"]
    fn decode_cost() {
        let (n, m) = (200_000u32, 1_000_000usize);
        let (offsets, cols, weights) = csr_bytes(n as usize, true, &random_edges(n, m, 1));
        let best = |f: &mut dyn FnMut()| {
            (0..7)
                .map(|_| {
                    let start = std::time::Instant::now();
                    f();
                    start.elapsed()
                })
                .min()
                .unwrap()
        };

        let decode = best(&mut || {
            std::hint::black_box(
                Graph::from_parts(i64::from(n), true, &offsets, &cols, &weights).unwrap(),
            );
        });
        let g = Graph::from_parts(i64::from(n), true, &offsets, &cols, &weights).unwrap();
        let transpose = best(&mut || {
            std::hint::black_box(g.incoming().unwrap());
        });
        let incoming = g.incoming().unwrap();
        let rank = vec![1.0 / f64::from(n); n as usize];
        let pass = best(&mut || {
            let next: Vec<f64> = (0..n as usize)
                .map(|v| incoming.arcs(v).map(|(u, w)| rank[u] * w).sum())
                .collect();
            std::hint::black_box(next);
        });

        println!("decode+validate {decode:?}, transpose {transpose:?}, one edge pass {pass:?}");
    }
}
