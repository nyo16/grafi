//! Components: strongly connected for a directed graph, connected for an
//! undirected one.
//!
//! Contract (`nif_scc/1`): one component id per vertex and the number of
//! components. Ids are `0..k-1`, numbered by first occurrence in vertex-index
//! order, so vertex 0 is always in component 0.

use crate::csr::{Adjacency, Graph};
use crate::fault::{At, Fault};

/// "Not numbered yet". Never a real number: a graph has at most `u32::MAX`
/// vertices, so visit numbers and component ids stay below it.
const NONE: u32 = u32::MAX;

/// Component id per vertex and the number of components.
pub fn components(g: &Graph) -> Result<(Vec<u32>, usize), Fault> {
    if g.is_directed() {
        strongly_connected(g.stored())
    } else {
        connected(g.stored())
    }
}

/// Connected components by union-find over the stored edges: each edge is
/// read once, with one `n`-sized array and no symmetric view.
///
/// The lower root always wins a union, so `parent[v] <= v` throughout and a
/// component's root is its lowest vertex. That makes the numbering a single
/// ascending pass, done in place.
fn connected(edges: &Adjacency) -> Result<(Vec<u32>, usize), Fault> {
    let n = edges.vertex_count();
    let mut parent: Vec<u32> = (0..n as u32).collect();

    for u in 0..n {
        let targets = edges.neighbors(u);
        if targets.is_empty() {
            continue;
        }
        let mut a = find(&mut parent, u as u32)?;
        for &v in targets {
            let b = find(&mut parent, v)?;
            if a < b {
                *parent.at_mut(b as usize)? = a;
            } else if b < a {
                *parent.at_mut(a as usize)? = b;
                a = b;
            }
        }
    }

    // Entries below `v` already hold labels; `v`'s own still holds its
    // parent, which is a lower vertex unless `v` is a root.
    let mut count = 0usize;
    for v in 0..n {
        let p = *parent.at(v)? as usize;
        let label = if p == v {
            count += 1;
            (count - 1) as u32
        } else {
            *parent.at(p)?
        };
        *parent.at_mut(v)? = label;
    }
    Ok((parent, count))
}

/// The root of `x`, halving the path on the way. Terminates because every
/// step moves to a strictly lower vertex until it reaches a root.
fn find(parent: &mut [u32], mut x: u32) -> Result<u32, Fault> {
    loop {
        let p = *parent.at(x as usize)?;
        if p >= x {
            return Ok(x);
        }
        let grandparent = *parent.at(p as usize)?;
        *parent.at_mut(x as usize)? = grandparent;
        x = grandparent;
    }
}

/// Tarjan's algorithm with an explicit call stack, then a renumbering pass
/// (Tarjan closes components in reverse topological order).
fn strongly_connected(adj: &Adjacency) -> Result<(Vec<u32>, usize), Fault> {
    let n = adj.vertex_count();
    let mut number = vec![NONE; n];
    let mut low = vec![NONE; n];
    let mut component = vec![NONE; n];
    // Visited vertices whose component is still open.
    let mut open: Vec<u32> = Vec::new();
    // The DFS path: a vertex and how much of its row has been walked.
    let mut calls: Vec<(u32, usize)> = Vec::new();
    let mut visited = 0u32;
    let mut count = 0u32;

    for root in 0..n {
        if *number.at(root)? != NONE {
            continue;
        }
        *number.at_mut(root)? = visited;
        *low.at_mut(root)? = visited;
        visited += 1;
        open.push(root as u32);
        calls.push((root as u32, 0));

        // Each step numbers a vertex, walks one arc or pops a frame: at most
        // 2n + m steps over the whole run.
        while let Some(frame) = calls.last_mut() {
            let v = frame.0 as usize;
            if let Some(&w) = adj.neighbors(v).get(frame.1) {
                frame.1 += 1;
                let seen = *number.at(w as usize)?;
                if seen == NONE {
                    *number.at_mut(w as usize)? = visited;
                    *low.at_mut(w as usize)? = visited;
                    visited += 1;
                    open.push(w);
                    calls.push((w, 0));
                } else if *component.at(w as usize)? == NONE {
                    let low_v = low.at_mut(v)?;
                    *low_v = (*low_v).min(seen);
                }
                continue;
            }

            calls.pop();
            let low_v = *low.at(v)?;
            if low_v == *number.at(v)? {
                while let Some(w) = open.pop() {
                    *component.at_mut(w as usize)? = count;
                    if w as usize == v {
                        break;
                    }
                }
                count += 1;
            }
            if let Some(&(caller, _)) = calls.last() {
                let low_caller = low.at_mut(caller as usize)?;
                *low_caller = (*low_caller).min(low_v);
            }
        }
    }

    // `low` is done with: reuse it as the old-id -> new-id table.
    let relabel = low.get_mut(..count as usize).ok_or(Fault::INTERNAL)?;
    relabel.fill(NONE);
    let mut next = 0u32;
    for id in &mut component {
        let slot = relabel.at_mut(*id as usize)?;
        if *slot == NONE {
            *slot = next;
            next += 1;
        }
        *id = *slot;
    }
    Ok((component, count as usize))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};
    use petgraph::graph::{DiGraph, NodeIndex, UnGraph};
    use std::collections::BTreeSet;

    fn groups(membership: &[u32]) -> BTreeSet<BTreeSet<usize>> {
        let k = membership
            .iter()
            .map(|&c| c as usize + 1)
            .max()
            .unwrap_or(0);
        let mut sets = vec![BTreeSet::new(); k];
        for (v, &c) in membership.iter().enumerate() {
            sets[c as usize].insert(v);
        }
        sets.into_iter().collect()
    }

    fn assert_first_occurrence_numbering(membership: &[u32], count: usize) {
        let mut next = 0u32;
        for &c in membership {
            assert!(c <= next, "id {c} appears before id {next}");
            if c == next {
                next += 1;
            }
        }
        assert_eq!(next as usize, count);
    }

    /// Flood fill over an adjacency matrix, labelling in index order.
    fn reference_labels(n: usize, edges: &[(u32, u32, f64)]) -> Vec<u32> {
        let mut linked = vec![vec![false; n]; n];
        for &(u, v, _) in edges {
            linked[u as usize][v as usize] = true;
            linked[v as usize][u as usize] = true;
        }
        let mut labels = vec![NONE; n];
        let mut next = 0;
        for start in 0..n {
            if labels[start] != NONE {
                continue;
            }
            labels[start] = next;
            let mut pending = vec![start];
            while let Some(u) = pending.pop() {
                for v in 0..n {
                    if linked[u][v] && labels[v] == NONE {
                        labels[v] = next;
                        pending.push(v);
                    }
                }
            }
            next += 1;
        }
        labels
    }

    #[test]
    fn empty_graph_has_no_components() {
        assert_eq!(components(&graph(0, true, &[])), Ok((vec![], 0)));
        assert_eq!(components(&graph(0, false, &[])), Ok((vec![], 0)));
    }

    #[test]
    fn a_directed_arc_does_not_join_its_endpoints() {
        let g = graph(2, true, &[(0, 1, 1.0)]);
        assert_eq!(components(&g), Ok((vec![0, 1], 2)));
        let g = graph(2, true, &[(1, 0, 1.0)]);
        assert_eq!(components(&g), Ok((vec![0, 1], 2)));
        let g = graph(2, false, &[(0, 1, 1.0)]);
        assert_eq!(components(&g), Ok((vec![0, 0], 1)));
    }

    #[test]
    fn two_cycles_joined_by_one_arc_stay_apart() {
        let edges = [
            (0, 1, 1.0),
            (1, 0, 1.0),
            (2, 3, 1.0),
            (3, 2, 1.0),
            (1, 2, 1.0),
        ];
        assert_eq!(
            components(&graph(4, true, &edges)),
            Ok((vec![0, 0, 1, 1], 2))
        );
        // The same with the arc pointing at the lower cycle: Tarjan closes
        // the components in the other order, the numbering does not change.
        let edges = [
            (0, 1, 1.0),
            (1, 0, 1.0),
            (2, 3, 1.0),
            (3, 2, 1.0),
            (2, 1, 1.0),
        ];
        assert_eq!(
            components(&graph(4, true, &edges)),
            Ok((vec![0, 0, 1, 1], 2))
        );
    }

    #[test]
    fn a_cycle_through_interleaved_indices_is_numbered_by_first_vertex() {
        // {0, 2, 4} is a cycle, 1 and 3 hang off it in opposite directions.
        let edges = [
            (0, 2, 1.0),
            (2, 4, 1.0),
            (4, 0, 1.0),
            (1, 0, 1.0),
            (4, 3, 1.0),
        ];
        assert_eq!(
            components(&graph(5, true, &edges)),
            Ok((vec![0, 1, 0, 2, 0], 3))
        );
    }

    #[test]
    fn undirected_multigraph_with_loops_and_a_doubled_bridge_is_one_component() {
        let edges = [
            (0, 1, 1.0),
            (1, 2, 1.0),
            (2, 0, 1.0),
            (2, 3, 1.0),
            (3, 2, 2.0),
            (3, 4, 1.0),
            (4, 4, 1.0),
            (0, 0, 1.0),
        ];
        assert_eq!(
            components(&graph(5, false, &edges)),
            Ok((vec![0, 0, 0, 0, 0], 1))
        );
    }

    #[test]
    fn isolated_vertices_are_their_own_components() {
        assert_eq!(components(&graph(3, true, &[])), Ok((vec![0, 1, 2], 3)));
        assert_eq!(components(&graph(3, false, &[])), Ok((vec![0, 1, 2], 3)));
        // Self-loops join nothing.
        let loops = [(1, 1, 1.0), (1, 1, 1.0)];
        assert_eq!(components(&graph(3, true, &loops)), Ok((vec![0, 1, 2], 3)));
        assert_eq!(components(&graph(3, false, &loops)), Ok((vec![0, 1, 2], 3)));
        // An edge between the outer two leaves the middle one alone.
        let g = graph(4, false, &[(3, 0, 1.0)]);
        assert_eq!(components(&g), Ok((vec![0, 1, 2, 0], 3)));
    }

    #[test]
    fn random_directed_graphs_match_kosaraju() {
        for seed in 0..400u64 {
            let n = 1 + (seed % 14) as u32;
            let m = (seed % 31) as usize;
            let edges = random_edges(n, m, seed);
            let (membership, count) = components(&graph(n as usize, true, &edges)).unwrap();

            let mut oracle = DiGraph::<(), ()>::new();
            for _ in 0..n {
                oracle.add_node(());
            }
            for &(u, v, _) in &edges {
                oracle.add_edge(NodeIndex::new(u as usize), NodeIndex::new(v as usize), ());
            }
            let expected: BTreeSet<BTreeSet<usize>> = petgraph::algo::kosaraju_scc(&oracle)
                .into_iter()
                .map(|scc| scc.into_iter().map(NodeIndex::index).collect())
                .collect();

            assert_eq!(membership.len(), n as usize);
            assert_eq!(groups(&membership), expected, "seed {seed}");
            assert_eq!(count, expected.len(), "seed {seed}");
            assert_first_occurrence_numbering(&membership, count);
        }
    }

    #[test]
    fn random_undirected_graphs_match_a_flood_fill() {
        for seed in 0..400u64 {
            let n = 1 + (seed % 17) as u32;
            let m = (seed % 13) as usize;
            let edges = random_edges(n, m, seed + 1000);
            let (membership, count) = components(&graph(n as usize, false, &edges)).unwrap();

            let mut oracle = UnGraph::<(), ()>::new_undirected();
            for _ in 0..n {
                oracle.add_node(());
            }
            for &(u, v, _) in &edges {
                oracle.add_edge(NodeIndex::new(u as usize), NodeIndex::new(v as usize), ());
            }

            assert_eq!(
                count,
                petgraph::algo::connected_components(&oracle),
                "seed {seed}"
            );
            assert_eq!(
                membership,
                reference_labels(n as usize, &edges),
                "seed {seed}"
            );
        }
    }

    #[test]
    fn a_million_vertex_path_needs_no_deep_stack() {
        const N: usize = 1_000_000;
        let edges: Vec<(u32, u32, f64)> = (0..N as u32 - 1).map(|v| (v, v + 1, 1.0)).collect();
        let directed = graph(N, true, &edges);
        let undirected = graph(N, false, &edges);

        // Recursion one frame per vertex would overflow this stack.
        let worker = std::thread::Builder::new()
            .stack_size(256 * 1024)
            .spawn(move || (components(&directed), components(&undirected)))
            .unwrap();
        let (strong, weak) = worker.join().unwrap();

        let (membership, count) = strong.unwrap();
        assert_eq!(count, N);
        assert!(membership.iter().enumerate().all(|(v, &c)| c as usize == v));

        let (membership, count) = weak.unwrap();
        assert_eq!(count, 1);
        assert_eq!(membership.len(), N);
        assert!(membership.iter().all(|&c| c == 0));
    }
}
