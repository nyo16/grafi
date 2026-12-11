//! Yen's K-shortest loopless paths on the CSR.
//!
//! Matches `Grafi.Algo.KShortestPath.yen/5`: returns up to `k` simple
//! (loopless) paths from `source` to `target` ordered by total weight
//! ascending. Supports directed and undirected graphs (parallel edges collapse
//! to the lightest weight).

use crate::csr::{Adjacency, Graph};
use crate::dijkstra::extend;
use crate::fault::{At, Fault};
use std::cmp::Ordering;
use std::collections::{BinaryHeap, HashSet};

/// A candidate simple path in Yen's priority queue.
#[derive(Debug, Clone)]
struct CandidatePath {
    cost: f64,
    path: Vec<u32>,
}

impl PartialEq for CandidatePath {
    fn eq(&self, other: &Self) -> bool {
        self.cost.to_bits() == other.cost.to_bits() && self.path == other.path
    }
}

impl Eq for CandidatePath {}

impl PartialOrd for CandidatePath {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for CandidatePath {
    /// Reversed so `BinaryHeap` pops the cheapest path first.
    fn cmp(&self, other: &Self) -> Ordering {
        other
            .cost
            .total_cmp(&self.cost)
            .then_with(|| other.path.cmp(&self.path))
    }
}

#[derive(Debug, Clone, Copy)]
struct HeapEntry {
    dist: f64,
    vertex: u32,
}

impl PartialEq for HeapEntry {
    fn eq(&self, other: &Self) -> bool {
        self.dist.to_bits() == other.dist.to_bits() && self.vertex == other.vertex
    }
}

impl Eq for HeapEntry {}

impl PartialOrd for HeapEntry {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for HeapEntry {
    fn cmp(&self, other: &Self) -> Ordering {
        other
            .dist
            .total_cmp(&self.dist)
            .then_with(|| other.vertex.cmp(&self.vertex))
    }
}

/// Reusable single-pair Dijkstra supporting O(1) forbidden vertices and O(1)
/// forbidden outgoing edges from the spur vertex.
struct SpurSearch {
    dist: Vec<f64>,
    parent: Vec<u32>,
    seen_stamp: Vec<u32>,
    settled_stamp: Vec<u32>,
    stamp: u32,
    heap: BinaryHeap<HeapEntry>,
}

impl SpurSearch {
    fn new(n: usize) -> Self {
        Self {
            dist: vec![f64::INFINITY; n],
            parent: vec![u32::MAX; n],
            seen_stamp: vec![0; n],
            settled_stamp: vec![0; n],
            stamp: 0,
            heap: BinaryHeap::new(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn shortest_path(
        &mut self,
        adj: &Adjacency,
        source: usize,
        target: usize,
        forbid_v: &[u32],
        forbid_v_stamp: u32,
        forbid_spur_nbr: &[u32],
        forbid_edge_stamp: u32,
    ) -> Result<Option<(Vec<u32>, f64)>, Fault> {
        self.stamp = self.stamp.wrapping_add(1);
        if self.stamp == 0 {
            self.seen_stamp.fill(0);
            self.settled_stamp.fill(0);
            self.stamp = 1;
        }
        let stamp = self.stamp;
        self.heap.clear();

        *self.seen_stamp.at_mut(source)? = stamp;
        *self.dist.at_mut(source)? = 0.0;
        *self.parent.at_mut(source)? = u32::MAX;
        self.heap.push(HeapEntry {
            dist: 0.0,
            vertex: source as u32,
        });

        while let Some(HeapEntry { dist: d, vertex }) = self.heap.pop() {
            let u = vertex as usize;
            if *self.settled_stamp.at(u)? == stamp {
                continue;
            }
            *self.settled_stamp.at_mut(u)? = stamp;

            if u == target {
                let mut path = vec![target as u32];
                let mut cur = target;
                for _ in 0..self.parent.len() {
                    if cur == source {
                        path.reverse();
                        return Ok(Some((path, d)));
                    }
                    let p = *self.parent.at(cur)?;
                    if p == u32::MAX {
                        return Err(Fault::INTERNAL);
                    }
                    path.push(p);
                    cur = p as usize;
                }
                return Err(Fault::INTERNAL);
            }

            let is_spur = u == source;
            for (v, w) in adj.arcs(u) {
                if *forbid_v.at(v)? == forbid_v_stamp {
                    continue;
                }
                if is_spur && *forbid_spur_nbr.at(v)? == forbid_edge_stamp {
                    continue;
                }
                if *self.settled_stamp.at(v)? == stamp {
                    continue;
                }
                let alt = extend(d, w);
                let seen = *self.seen_stamp.at(v)? == stamp;
                if !seen || alt < *self.dist.at(v)? {
                    *self.seen_stamp.at_mut(v)? = stamp;
                    *self.dist.at_mut(v)? = alt;
                    *self.parent.at_mut(v)? = u as u32;
                    self.heap.push(HeapEntry {
                        dist: alt,
                        vertex: v as u32,
                    });
                }
            }
        }

        Ok(None)
    }
}

/// Looks up the weight of edge `(u, v)` in sorted simple adjacency `adj`.
fn edge_weight(adj: &Adjacency, u: usize, v: u32) -> Result<f64, Fault> {
    let idx = adj
        .neighbors(u)
        .binary_search(&v)
        .map_err(|_| Fault::INTERNAL)?;
    adj.weights(u).at(idx).copied()
}

/// A shortest path represented as `(vertex_indices, total_weight)`.
pub type WeightedPath = (Vec<u32>, f64);

/// Computes up to `k` shortest loopless paths from `source` to `target`.
///
/// Returns `Ok(None)` if no path exists, or `Ok(Some(paths))` where each item
/// is `(vertex_indices, total_weight)`.
pub fn yen(
    g: &Graph,
    source: usize,
    target: usize,
    k: usize,
) -> Result<Option<Vec<WeightedPath>>, Fault> {
    let n = g.vertex_count();
    if source >= n || target >= n {
        return Err(Fault::OUT_OF_BOUNDS);
    }
    g.require_non_negative_weights()?;

    if source == target {
        return Ok(Some(vec![(vec![source as u32], 0.0)]));
    }

    let outgoing = g.outgoing()?;
    // Parallel edges collapse to the lightest weight, matching Elixir `min_weight`.
    let adj = outgoing.simple();

    let mut search = SpurSearch::new(n);
    let mut forbid_v = vec![0u32; n];
    let mut forbid_edge = vec![0u32; n];
    let mut v_stamp = 0u32;
    let mut e_stamp = 0u32;

    let Some(first) = search.shortest_path(&adj, source, target, &forbid_v, 1, &forbid_edge, 1)?
    else {
        return Ok(None);
    };

    let mut results: Vec<(Vec<u32>, f64)> = Vec::with_capacity(k.min(1024));
    let mut seen: HashSet<Vec<u32>> = HashSet::new();
    seen.insert(first.0.clone());
    results.push(first);

    if k == 1 {
        return Ok(Some(results));
    }

    let mut candidates: BinaryHeap<CandidatePath> = BinaryHeap::new();

    while results.len() < k {
        let prev_path = match results.last() {
            Some((p, _)) => p.clone(),
            None => break,
        };

        v_stamp = v_stamp.wrapping_add(1);
        if v_stamp == 0 {
            forbid_v.fill(0);
            v_stamp = 1;
        }

        let mut root_weight = 0.0;
        let last_spur = prev_path.len().saturating_sub(1);

        for i in 0..last_spur {
            let spur_u32 = *prev_path.at(i)?;
            let spur = spur_u32 as usize;
            let root = prev_path.get(0..=i).ok_or(Fault::INTERNAL)?;

            // Forbid outgoing edges from `spur` used by any already-accepted
            // path that shares this exact `root` prefix.
            e_stamp = e_stamp.wrapping_add(1);
            if e_stamp == 0 {
                forbid_edge.fill(0);
                e_stamp = 1;
            }
            for (res_path, _) in &results {
                if res_path.len() > i + 1 && res_path.get(0..=i) == Some(root) {
                    let next_v = *res_path.at(i + 1)? as usize;
                    *forbid_edge.at_mut(next_v)? = e_stamp;
                }
            }

            if let Some((spur_path, spur_weight)) = search.shortest_path(
                &adj,
                spur,
                target,
                &forbid_v,
                v_stamp,
                &forbid_edge,
                e_stamp,
            )? {
                let mut full_path = Vec::with_capacity(i + spur_path.len());
                full_path.extend_from_slice(prev_path.get(0..i).ok_or(Fault::INTERNAL)?);
                full_path.extend_from_slice(&spur_path);

                if !seen.contains(&full_path) {
                    candidates.push(CandidatePath {
                        cost: extend(root_weight, spur_weight),
                        path: full_path,
                    });
                }
            }

            // Advance root: `spur` is now off-limits for later spur searches.
            *forbid_v.at_mut(spur)? = v_stamp;
            let next_u32 = *prev_path.at(i + 1)?;
            root_weight = extend(root_weight, edge_weight(&adj, spur, next_u32)?);
        }

        let mut picked = None;
        while let Some(cand) = candidates.pop() {
            if seen.insert(cand.path.clone()) {
                picked = Some((cand.path, cand.cost));
                break;
            }
        }
        match picked {
            Some(next) => results.push(next),
            None => break,
        }
    }

    Ok(Some(results))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn diamond_returns_both_paths_in_order() {
        let g = graph(
            4,
            true,
            &[(0, 1, 1.0), (1, 3, 1.0), (0, 2, 2.0), (2, 3, 2.0)],
        );
        let paths = yen(&g, 0, 3, 5).unwrap().unwrap();
        assert_eq!(paths, vec![(vec![0, 1, 3], 2.0), (vec![0, 2, 3], 4.0)]);
    }

    #[test]
    fn undirected_and_unreachable_and_self_target() {
        let g = graph(4, false, &[(0, 1, 1.0), (1, 2, 1.0), (0, 2, 5.0)]);
        let paths = yen(&g, 0, 2, 3).unwrap().unwrap();
        assert_eq!(paths, vec![(vec![0, 1, 2], 2.0), (vec![0, 2], 5.0)]);
        assert_eq!(yen(&g, 0, 3, 2), Ok(None));
        assert_eq!(yen(&g, 0, 0, 3), Ok(Some(vec![(vec![0], 0.0)])));
    }
}
