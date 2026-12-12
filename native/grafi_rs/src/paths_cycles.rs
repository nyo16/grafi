//! Path and cycle enumeration:
//!
//! - [`simple_cycles`]: elementary cycles via iterative Johnson's algorithm
//!   (directed graphs) or canonical-orientation DFS (undirected graphs),
//!   optionally bounded by `max_length` and `max_results`.
//! - [`cycle_basis`]: fundamental cycle basis of an undirected graph via
//!   iterative Paton's algorithm.
//! - [`all_simple_paths`]: all simple paths between `source` and `target` up to
//!   `cutoff` edges and `max_results` paths.

use crate::csr::{Adjacency, Graph};
use crate::fault::{At, Fault};

/// Enumerates elementary cycles of `g`.
///
/// - `max_length == 0` means no length bound; otherwise only cycles with at most
///   `max_length` vertices are emitted.
/// - `max_results == 0` means no result count cap.
///
/// Each cycle is returned as a list of vertex indices `[v0, v1, ..., vk]`
/// without repeating `v0` at the end. For directed graphs, self-loops `[v]`
/// (length 1) and 2-cycles `[u, v]` (length 2) are included. For undirected
/// graphs, self-loops (length 1) are included and simple cycles of length >= 3
/// are emitted once each in canonical direction (`v0` minimum, `v1 < vk`).
pub fn simple_cycles(
    g: &Graph,
    max_length: usize,
    max_results: usize,
) -> Result<Vec<Vec<u32>>, Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }
    let directed = g.is_directed();
    let adj = g.outgoing()?.simple();
    let len_limit = if max_length == 0 {
        n
    } else {
        max_length.min(n)
    };
    let cap = if max_results == 0 {
        usize::MAX
    } else {
        max_results
    };

    let mut cycles: Vec<Vec<u32>> = Vec::new();

    // First emit any self-loops (length 1) if permitted.
    if len_limit >= 1 {
        for v in 0..n {
            if cycles.len() >= cap {
                return Ok(cycles);
            }
            if u32::try_from(v).is_ok_and(|vv| adj.neighbors(v).binary_search(&vv).is_ok()) {
                cycles.push(vec![v as u32]);
            }
        }
    }

    if directed {
        if len_limit < 2 || cycles.len() >= cap {
            return Ok(cycles);
        }
        johnson_directed(&adj, len_limit, cap, &mut cycles)?;
    } else {
        if len_limit < 3 || cycles.len() >= cap {
            return Ok(cycles);
        }
        undirected_simple_cycles(&adj, len_limit, cap, &mut cycles)?;
    }

    Ok(cycles)
}

/// Iterative Johnson's algorithm for directed elementary cycles on vertices >= s.
///
/// For each start vertex `s`, builds the induced subgraph on `{v >= s}` that
/// belongs to `s`'s strongly connected component (skipping vertices that cannot
/// both be reached from `s` and reach `s`), then runs an iterative DFS with
/// Johnson's `blocked` / `B` unblock map when `len_limit == n` (unbounded), or
/// bounded iterative DFS when `len_limit < n` (since Johnson's `blocked` pruning
/// can hide a shorter path to a vertex reached earlier at a deeper depth).
fn johnson_directed(
    adj: &Adjacency,
    len_limit: usize,
    cap: usize,
    cycles: &mut Vec<Vec<u32>>,
) -> Result<(), Fault> {
    let n = adj.vertex_count();
    let use_johnson_block = len_limit >= n;

    // Precompute transposed adjacency once for quick reverse reachability from `s`.
    let rev = adj.transposed()?;
    let mut in_scc = vec![false; n];
    let mut fwd_seen = vec![false; n];
    let mut queue = Vec::with_capacity(n);

    // Johnson state (reused across start vertices)
    let mut blocked = vec![false; n];
    let mut b_map: Vec<Vec<u32>> = vec![Vec::new(); n];
    let mut on_path = vec![false; n];
    let mut path: Vec<u32> = Vec::with_capacity(len_limit);

    // Stack frame for iterative DFS: (vertex, next_neighbor_pos, found_cycle_in_subtree)
    let mut stack: Vec<(usize, usize, bool)> = Vec::with_capacity(len_limit);
    let mut unblock_stack: Vec<usize> = Vec::with_capacity(n);

    for s in 0..n {
        if cycles.len() >= cap {
            break;
        }

        // Compute vertices v >= s reachable from s in induced subgraph {u >= s}.
        queue.clear();
        let mut fwd_touched = Vec::new();
        *fwd_seen.at_mut(s)? = true;
        fwd_touched.push(s);
        queue.push(s);
        let mut head = 0;
        while let Some(&u) = queue.get(head) {
            head += 1;
            for &w_u32 in adj.neighbors(u) {
                let w = w_u32 as usize;
                if w > s && !*fwd_seen.at(w)? {
                    *fwd_seen.at_mut(w)? = true;
                    fwd_touched.push(w);
                    queue.push(w);
                }
            }
        }

        // Backward BFS from s within fwd_touched to find exact SCC(s) in {u >= s}.
        queue.clear();
        let mut scc_nodes = Vec::new();
        *in_scc.at_mut(s)? = true;
        scc_nodes.push(s);
        queue.push(s);
        head = 0;
        while let Some(&u) = queue.get(head) {
            head += 1;
            for &w_u32 in rev.neighbors(u) {
                let w = w_u32 as usize;
                if w > s && *fwd_seen.at(w)? && !*in_scc.at(w)? {
                    *in_scc.at_mut(w)? = true;
                    scc_nodes.push(w);
                    queue.push(w);
                }
            }
        }

        // Clear fwd_seen right away.
        for &v in &fwd_touched {
            *fwd_seen.at_mut(v)? = false;
        }

        if scc_nodes.len() >= 2 {
            path.clear();
            stack.clear();

            path.push(s as u32);
            *on_path.at_mut(s)? = true;
            if use_johnson_block {
                *blocked.at_mut(s)? = true;
            }
            stack.push((s, 0, false));

            while let Some((v, next_idx, found_here)) = stack.last_mut() {
                if cycles.len() >= cap {
                    break;
                }
                let v_curr = *v;
                let nbrs = adj.neighbors(v_curr);

                if let Some(&w_u32) = nbrs.get(*next_idx) {
                    *next_idx += 1;
                    let w = w_u32 as usize;
                    if w == v_curr || w < s || !*in_scc.at(w)? {
                        continue;
                    }
                    if w == s {
                        if path.len() >= 2 && path.len() <= len_limit {
                            cycles.push(path.clone());
                            *found_here = true;
                        }
                    } else if path.len() < len_limit {
                        let skip = if use_johnson_block {
                            *blocked.at(w)?
                        } else {
                            *on_path.at(w)?
                        };
                        if !skip {
                            path.push(w as u32);
                            *on_path.at_mut(w)? = true;
                            if use_johnson_block {
                                *blocked.at_mut(w)? = true;
                            }
                            stack.push((w, 0, false));
                        }
                    }
                } else {
                    // Finished expanding `v_curr`.
                    let child_found = *found_here;
                    stack.pop();
                    path.pop();
                    *on_path.at_mut(v_curr)? = false;

                    if use_johnson_block {
                        if child_found {
                            unblock_iter(v_curr, &mut blocked, &mut b_map, &mut unblock_stack)?;
                        } else {
                            for &w_u32 in nbrs {
                                let w = w_u32 as usize;
                                if w != v_curr && w >= s && *in_scc.at(w)? {
                                    let list = b_map.at_mut(w)?;
                                    if !list.contains(&(v_curr as u32)) {
                                        list.push(v_curr as u32);
                                    }
                                }
                            }
                        }
                    }

                    if child_found {
                        if let Some(parent) = stack.last_mut() {
                            parent.2 = true;
                        }
                    }
                }
            }

            // Reset any remaining path/block state touched in this SCC.
            for &v in &scc_nodes {
                *on_path.at_mut(v)? = false;
                if use_johnson_block {
                    *blocked.at_mut(v)? = false;
                    b_map.at_mut(v)?.clear();
                }
            }
        }

        for &v in &scc_nodes {
            *in_scc.at_mut(v)? = false;
        }
    }

    Ok(())
}

fn unblock_iter(
    start: usize,
    blocked: &mut [bool],
    b_map: &mut [Vec<u32>],
    work: &mut Vec<usize>,
) -> Result<(), Fault> {
    work.clear();
    work.push(start);
    while let Some(u) = work.pop() {
        let blk = blocked.at_mut(u)?;
        if *blk {
            *blk = false;
            let deps = b_map.at_mut(u)?;
            while let Some(w) = deps.pop() {
                if *blocked.at(w as usize)? {
                    work.push(w as usize);
                }
            }
        }
    }
    Ok(())
}

/// Canonical iterative DFS for undirected simple cycles (length >= 3).
/// Each cycle starts at its minimum vertex `s` and enforces `path[1] < path.last()`
/// so each undirected cycle is emitted exactly once.
fn undirected_simple_cycles(
    adj: &Adjacency,
    len_limit: usize,
    cap: usize,
    cycles: &mut Vec<Vec<u32>>,
) -> Result<(), Fault> {
    let n = adj.vertex_count();
    let mut on_path = vec![false; n];
    let mut path: Vec<u32> = Vec::with_capacity(len_limit);
    let mut stack: Vec<(usize, usize)> = Vec::with_capacity(len_limit);

    for s in 0..n {
        if cycles.len() >= cap {
            break;
        }
        path.clear();
        stack.clear();
        path.push(s as u32);
        *on_path.at_mut(s)? = true;
        stack.push((s, 0));

        while let Some((v, next_idx)) = stack.last_mut() {
            if cycles.len() >= cap {
                break;
            }
            let v_curr = *v;
            let nbrs = adj.neighbors(v_curr);

            if let Some(&w_u32) = nbrs.get(*next_idx) {
                *next_idx += 1;
                let w = w_u32 as usize;
                if w == v_curr || w < s {
                    continue;
                }
                if w == s {
                    if path.len() >= 3 {
                        if let (Some(&second), Some(&last)) = (path.get(1), path.last()) {
                            if second < last {
                                cycles.push(path.clone());
                            }
                        }
                    }
                } else if path.len() < len_limit && !*on_path.at(w)? {
                    path.push(w as u32);
                    *on_path.at_mut(w)? = true;
                    stack.push((w, 0));
                }
            } else {
                stack.pop();
                path.pop();
                *on_path.at_mut(v_curr)? = false;
            }
        }
        *on_path.at_mut(s)? = false;
    }

    Ok(())
}

/// Fundamental cycle basis of an undirected graph via iterative Paton's algorithm.
///
/// Errors: `directed_unsupported` on a directed graph.
pub fn cycle_basis(g: &Graph) -> Result<Vec<Vec<u32>>, Fault> {
    if g.is_directed() {
        return Err(Fault::DIRECTED_UNSUPPORTED);
    }
    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }
    let adj = g.outgoing()?.simple();
    let mut cycles: Vec<Vec<u32>> = Vec::new();

    // Self-loops form length-1 basis cycles.
    for v in 0..n {
        if u32::try_from(v).is_ok_and(|vv| adj.neighbors(v).binary_search(&vv).is_ok()) {
            cycles.push(vec![v as u32]);
        }
    }

    // Paton's algorithm: maintain a spanning forest with parent pointers and
    // per-vertex `used` adjacency sets for already-processed vertices.
    const UNSEEN: u32 = u32::MAX;
    let mut visited = vec![false; n];
    let mut parent = vec![UNSEEN; n];
    let mut depth = vec![0usize; n];
    let mut used: Vec<Vec<u32>> = vec![Vec::new(); n];
    let mut stack: Vec<usize> = Vec::with_capacity(n);

    for root in 0..n {
        if *visited.at(root)? {
            continue;
        }
        *visited.at_mut(root)? = true;
        *parent.at_mut(root)? = root as u32;
        *depth.at_mut(root)? = 0;
        stack.push(root);

        while let Some(z) = stack.pop() {
            for &w_u32 in adj.neighbors(z) {
                let w = w_u32 as usize;
                if w == z {
                    continue;
                }
                if !*visited.at(w)? {
                    *visited.at_mut(w)? = true;
                    *parent.at_mut(w)? = z as u32;
                    *depth.at_mut(w)? = *depth.at(z)? + 1;
                    used.at_mut(w)?.push(z as u32);
                    stack.push(w);
                } else if !used.at(z)?.contains(&w_u32) {
                    // Fundamental cycle formed by non-tree edge (z, w) and
                    // tree paths from z and w up to their LCA.
                    let cycle = build_tree_cycle(z, w, &parent, &depth)?;
                    cycles.push(cycle);
                    used.at_mut(w)?.push(z as u32);
                }
            }
        }
    }

    Ok(cycles)
}

fn build_tree_cycle(
    u0: usize,
    v0: usize,
    parent: &[u32],
    depth: &[usize],
) -> Result<Vec<u32>, Fault> {
    let mut u = u0;
    let mut v = v0;
    let mut left = Vec::new();
    let mut right = Vec::new();

    while *depth.at(u)? > *depth.at(v)? {
        left.push(u as u32);
        u = *parent.at(u)? as usize;
    }
    while *depth.at(v)? > *depth.at(u)? {
        right.push(v as u32);
        v = *parent.at(v)? as usize;
    }
    while u != v {
        left.push(u as u32);
        right.push(v as u32);
        u = *parent.at(u)? as usize;
        v = *parent.at(v)? as usize;
    }
    left.push(u as u32);
    right.reverse();
    left.extend(right);
    Ok(left)
}

/// Enumerates all simple paths from `source` to `target` with at most `cutoff`
/// edges (`cutoff == 0` uses `n - 1`) and at most `max_results` paths
/// (`max_results == 0` means unbounded).
pub fn all_simple_paths(
    g: &Graph,
    source: usize,
    target: usize,
    cutoff: usize,
    max_results: usize,
) -> Result<Vec<Vec<u32>>, Fault> {
    let n = g.vertex_count();
    if source >= n || target >= n {
        return Err(Fault::OUT_OF_BOUNDS);
    }
    if source == target {
        return Ok(vec![vec![source as u32]]);
    }
    let max_edges = if cutoff == 0 {
        n.saturating_sub(1)
    } else {
        cutoff.min(n.saturating_sub(1))
    };
    let cap = if max_results == 0 {
        usize::MAX
    } else {
        max_results
    };

    let adj = g.outgoing()?.simple();
    let mut results: Vec<Vec<u32>> = Vec::new();
    let mut on_path = vec![false; n];
    let mut path: Vec<u32> = Vec::with_capacity(max_edges + 1);
    let mut stack: Vec<(usize, usize)> = Vec::with_capacity(max_edges + 1);

    path.push(source as u32);
    *on_path.at_mut(source)? = true;
    stack.push((source, 0));

    while let Some((v, next_idx)) = stack.last_mut() {
        if results.len() >= cap {
            break;
        }
        let v_curr = *v;
        let nbrs = adj.neighbors(v_curr);

        if let Some(&w_u32) = nbrs.get(*next_idx) {
            *next_idx += 1;
            let w = w_u32 as usize;
            if *on_path.at(w)? {
                continue;
            }
            if w == target {
                let mut found = path.clone();
                found.push(target as u32);
                results.push(found);
            } else if path.len() < max_edges {
                path.push(w as u32);
                *on_path.at_mut(w)? = true;
                stack.push((w, 0));
            }
        } else {
            stack.pop();
            path.pop();
            *on_path.at_mut(v_curr)? = false;
        }
    }

    Ok(results)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    fn dir_graph(n: usize, edges: &[(u32, u32)]) -> Graph {
        let e: Vec<(u32, u32, f64)> = edges.iter().map(|&(u, v)| (u, v, 1.0)).collect();
        graph(n, true, &e)
    }

    fn undir_graph(n: usize, edges: &[(u32, u32)]) -> Graph {
        let e: Vec<(u32, u32, f64)> = edges.iter().map(|&(u, v)| (u, v, 1.0)).collect();
        graph(n, false, &e)
    }

    #[test]
    fn directed_simple_cycles_exact() {
        let g = dir_graph(4, &[(0, 1), (1, 2), (2, 0), (2, 3), (3, 1), (3, 3)]);
        let all = simple_cycles(&g, 0, 0).unwrap();
        assert_eq!(all, vec![vec![3], vec![0, 1, 2], vec![1, 2, 3]]);

        let len2 = simple_cycles(&g, 2, 0).unwrap();
        assert_eq!(len2, vec![vec![3]]);

        let capped = simple_cycles(&g, 0, 2).unwrap();
        assert_eq!(capped.len(), 2);
    }

    #[test]
    fn undirected_cycle_basis_and_simple_cycles() {
        // K4 has E=6, V=4, C=1 => cycle basis size = E - V + C = 3
        let g = undir_graph(4, &[(0, 1), (0, 2), (0, 3), (1, 2), (1, 3), (2, 3)]);
        let basis = cycle_basis(&g).unwrap();
        assert_eq!(basis.len(), 3);

        // K4 has 4 triangles + 3 four-cycles = 7 simple cycles
        let sc = simple_cycles(&g, 0, 0).unwrap();
        assert_eq!(sc.len(), 7);
    }

    #[test]
    fn all_simple_paths_respects_cutoff_and_cap() {
        let g = dir_graph(4, &[(0, 1), (0, 2), (1, 2), (1, 3), (2, 3)]);
        let paths = all_simple_paths(&g, 0, 3, 0, 0).unwrap();
        assert_eq!(paths, vec![vec![0, 1, 2, 3], vec![0, 1, 3], vec![0, 2, 3]]);
        let short = all_simple_paths(&g, 0, 3, 2, 0).unwrap();
        assert_eq!(short, vec![vec![0, 1, 3], vec![0, 2, 3]]);
        let capped = all_simple_paths(&g, 0, 3, 0, 1).unwrap();
        assert_eq!(capped.len(), 1);
    }
}
