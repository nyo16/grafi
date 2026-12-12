//! Acyclicity test and topological order of a directed graph.
//!
//! Contract (`nif_is_acyclic/1`, `nif_topological_sort/1`): Kahn's algorithm
//! with a FIFO queue, sources seeded in vertex-index order and successors
//! released in index order. That is the order of
//! `Grafi.Algo.Traversal.topological_sort/1` and of igraph. A self-loop is a
//! cycle. An undirected graph is never a DAG, even without edges
//! (`igraph_is_dag`).

use crate::csr::Graph;
use crate::fault::{At, Fault};

/// Whether the graph is a directed acyclic graph.
pub fn is_acyclic(g: &Graph) -> Result<bool, Fault> {
    if !g.is_directed() {
        return Ok(false);
    }
    Ok(kahn(g)?.len() == g.vertex_count())
}

/// The vertices in topological order, or `Fault::HAS_CYCLE`.
pub fn topological_sort(g: &Graph) -> Result<Vec<u32>, Fault> {
    if !g.is_directed() {
        return Err(Fault::HAS_CYCLE);
    }
    let order = kahn(g)?;
    if order.len() == g.vertex_count() {
        Ok(order)
    } else {
        Err(Fault::HAS_CYCLE)
    }
}

/// Every vertex that is not on or behind a cycle, in Kahn order.
///
/// In-degrees count arcs, and each arc decrements once. The Elixir engine
/// counts distinct neighbours and decrements once per distinct successor;
/// the order is the same because parallel arcs are adjacent in a row, so a
/// target reaches zero on the last of its parallel arcs, still before any
/// higher target of the same row is looked at.
fn kahn(g: &Graph) -> Result<Vec<u32>, Fault> {
    let adj = g.stored();
    let n = adj.vertex_count();

    let mut in_degree = vec![0usize; n];
    for v in 0..n {
        for &t in adj.neighbors(v) {
            *in_degree.at_mut(t as usize)? += 1;
        }
    }

    // The output doubles as the queue: `head` is the next vertex to expand.
    let mut order: Vec<u32> = Vec::with_capacity(n);
    order.extend(
        in_degree
            .iter()
            .enumerate()
            .filter(|&(_, &d)| d == 0)
            .map(|(v, _)| v as u32),
    );

    // A vertex is pushed when its in-degree reaches zero, which happens at
    // most once, so the queue never holds more than n vertices.
    let mut head = 0;
    while let Some(&v) = order.get(head) {
        head += 1;
        for &t in adj.neighbors(v as usize) {
            let d = in_degree.at_mut(t as usize)?;
            *d = d.checked_sub(1).ok_or(Fault::INTERNAL)?;
            if *d == 0 {
                order.push(t);
            }
        }
    }
    Ok(order)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};
    use petgraph::graph::{DiGraph, NodeIndex};
    use std::collections::{BTreeSet, VecDeque};

    /// `Traversal.topological_sort/1` followed literally: in-degree is the
    /// number of distinct in-neighbours, sources are queued in sorted order,
    /// and a dequeued vertex decrements each distinct successor once, in
    /// sorted order.
    fn elixir_rule(n: usize, edges: &[(u32, u32, f64)]) -> Option<Vec<u32>> {
        let mut successors = vec![BTreeSet::new(); n];
        let mut predecessors = vec![BTreeSet::new(); n];
        for &(u, v, _) in edges {
            successors[u as usize].insert(v);
            predecessors[v as usize].insert(u);
        }
        let mut in_degree: Vec<usize> = predecessors.iter().map(BTreeSet::len).collect();
        let mut queue: VecDeque<u32> = (0..n as u32)
            .filter(|&v| in_degree[v as usize] == 0)
            .collect();
        let mut order = Vec::new();
        while let Some(v) = queue.pop_front() {
            order.push(v);
            for &t in &successors[v as usize] {
                in_degree[t as usize] -= 1;
                if in_degree[t as usize] == 0 {
                    queue.push_back(t);
                }
            }
        }
        (order.len() == n).then_some(order)
    }

    fn is_cyclic(n: usize, edges: &[(u32, u32, f64)]) -> bool {
        let mut oracle = DiGraph::<(), ()>::new();
        for _ in 0..n {
            oracle.add_node(());
        }
        for &(u, v, _) in edges {
            oracle.add_edge(NodeIndex::new(u as usize), NodeIndex::new(v as usize), ());
        }
        petgraph::algo::is_cyclic_directed(&oracle)
    }

    fn assert_arcs_go_forward(order: &[u32], n: usize, edges: &[(u32, u32, f64)]) {
        let mut position = vec![usize::MAX; n];
        for (i, &v) in order.iter().enumerate() {
            assert_eq!(position[v as usize], usize::MAX, "vertex {v} listed twice");
            position[v as usize] = i;
        }
        assert_eq!(order.len(), n);
        for &(u, v, _) in edges {
            assert!(position[u as usize] < position[v as usize]);
        }
    }

    /// Random forward edges (parallel ones included) under a random
    /// relabelling of the vertices.
    fn random_dag(n: u32, m: usize, seed: u64) -> Vec<(u32, u32, f64)> {
        let mut label: Vec<u32> = (0..n).collect();
        let swaps = random_edges(n, n as usize, seed ^ 0xDA6);
        for (i, &(j, _, _)) in swaps.iter().enumerate() {
            label.swap(i, j as usize);
        }
        random_edges(n, m, seed)
            .into_iter()
            .filter(|&(u, v, _)| u != v)
            .map(|(u, v, w)| (label[u.min(v) as usize], label[u.max(v) as usize], w))
            .collect()
    }

    #[test]
    fn empty_and_edgeless_directed_graphs_sort_to_index_order() {
        assert_eq!(topological_sort(&graph(0, true, &[])), Ok(vec![]));
        assert_eq!(is_acyclic(&graph(0, true, &[])), Ok(true));
        assert_eq!(topological_sort(&graph(3, true, &[])), Ok(vec![0, 1, 2]));
        assert_eq!(is_acyclic(&graph(3, true, &[])), Ok(true));
    }

    #[test]
    fn diamond_with_a_parallel_arc() {
        let edges = [
            (0, 1, 1.0),
            (0, 2, 1.0),
            (1, 3, 1.0),
            (2, 3, 1.0),
            (2, 3, 1.0),
        ];
        let g = graph(4, true, &edges);
        assert_eq!(topological_sort(&g), Ok(vec![0, 1, 2, 3]));
        assert_eq!(is_acyclic(&g), Ok(true));
    }

    #[test]
    fn the_queue_is_fifo_not_smallest_first() {
        // The moduledoc example, c->d, a->d, b->c with a..d = 0..3.
        let g = graph(4, true, &[(2, 3, 1.0), (0, 3, 1.0), (1, 2, 1.0)]);
        assert_eq!(topological_sort(&g), Ok(vec![0, 1, 2, 3]));
        // 3 is released by source 1 before 0 is released by source 2; a
        // smallest-first queue would give [1, 2, 0, 3].
        let g = graph(4, true, &[(1, 3, 1.0), (2, 0, 1.0)]);
        assert_eq!(topological_sort(&g), Ok(vec![1, 2, 3, 0]));
    }

    #[test]
    fn parallel_arcs_release_their_target_before_higher_ones() {
        // 0 => 1 twice and 0 -> 2: 1 is released on its second arc, still
        // ahead of 2.
        let edges = [(0, 2, 1.0), (0, 1, 1.0), (0, 1, 1.0), (2, 3, 1.0)];
        let g = graph(4, true, &edges);
        assert_eq!(topological_sort(&g), Ok(vec![0, 1, 2, 3]));
    }

    #[test]
    fn cycles_and_self_loops_are_reported() {
        let cycle = graph(3, true, &[(0, 1, 1.0), (1, 2, 1.0), (2, 0, 1.0)]);
        assert_eq!(topological_sort(&cycle), Err(Fault::HAS_CYCLE));
        assert_eq!(is_acyclic(&cycle), Ok(false));

        let self_loop = graph(2, true, &[(0, 1, 1.0), (1, 1, 1.0)]);
        assert_eq!(topological_sort(&self_loop), Err(Fault::HAS_CYCLE));
        assert_eq!(is_acyclic(&self_loop), Ok(false));

        // A cycle behind an acyclic prefix.
        let tail = graph(
            4,
            true,
            &[(0, 1, 1.0), (1, 2, 1.0), (2, 3, 1.0), (3, 2, 1.0)],
        );
        assert_eq!(topological_sort(&tail), Err(Fault::HAS_CYCLE));
        assert_eq!(is_acyclic(&tail), Ok(false));
    }

    #[test]
    fn undirected_graphs_are_never_dags() {
        for g in [
            graph(0, false, &[]),
            graph(3, false, &[]),
            graph(2, false, &[(0, 1, 1.0)]),
        ] {
            assert_eq!(is_acyclic(&g), Ok(false));
            assert_eq!(topological_sort(&g), Err(Fault::HAS_CYCLE));
        }
    }

    #[test]
    fn random_dags_sort_in_the_elixir_order() {
        for seed in 0..400u64 {
            let n = 1 + (seed % 16) as u32;
            let m = (seed % 41) as usize;
            let edges = random_dag(n, m, seed);
            let g = graph(n as usize, true, &edges);

            let order = topological_sort(&g).unwrap();
            assert_arcs_go_forward(&order, n as usize, &edges);
            assert_eq!(
                Some(order),
                elixir_rule(n as usize, &edges),
                "seed {seed}: {edges:?}"
            );
            assert_eq!(is_acyclic(&g), Ok(true));
        }
    }

    #[test]
    fn random_directed_graphs_agree_with_petgraph_on_cycles() {
        let mut cyclic_seen = 0;
        let mut acyclic_seen = 0;
        for seed in 0..600u64 {
            let n = 2 + (seed % 9) as u32;
            let m = (seed % 8) as usize;
            let edges = random_edges(n, m, seed + 7000);
            let g = graph(n as usize, true, &edges);
            let cyclic = is_cyclic(n as usize, &edges);

            assert_eq!(is_acyclic(&g), Ok(!cyclic), "seed {seed}: {edges:?}");
            let expected = elixir_rule(n as usize, &edges).ok_or(Fault::HAS_CYCLE);
            assert_eq!(expected.is_err(), cyclic, "seed {seed}");
            assert_eq!(topological_sort(&g), expected, "seed {seed}: {edges:?}");
            if cyclic {
                cyclic_seen += 1;
            } else {
                acyclic_seen += 1;
            }
        }
        assert!(cyclic_seen > 50 && acyclic_seen > 50);
    }

    #[test]
    fn a_million_vertex_path_needs_no_deep_stack() {
        const N: usize = 1_000_000;
        let edges: Vec<(u32, u32, f64)> = (0..N as u32 - 1).map(|v| (v, v + 1, 1.0)).collect();
        let g = graph(N, true, &edges);

        // Recursion one frame per vertex would overflow this stack.
        let worker = std::thread::Builder::new()
            .stack_size(256 * 1024)
            .spawn(move || (is_acyclic(&g), topological_sort(&g)))
            .unwrap();
        let (acyclic, order) = worker.join().unwrap();

        assert_eq!(acyclic, Ok(true));
        let order = order.unwrap();
        assert_eq!(order.len(), N);
        assert!(order.iter().enumerate().all(|(i, &v)| v as usize == i));
    }
}
