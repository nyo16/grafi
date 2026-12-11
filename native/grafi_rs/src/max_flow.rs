//! Maximum s-t flow and minimum s-t cut via iterative Dinic's algorithm.
//!
//! Contract (`nif_dinic/4`):
//! - Edge weights are non-negative capacities (`negative_weight` on any `< 0`).
//! - Parallel edges sum capacities; self-loops are ignored.
//! - Directed graphs give capacity in the declared direction only; undirected
//!   graphs give each edge its full capacity in both directions independently.
//! - Uses iterative BFS + explicit-stack DFS with current-arc pointers so deep
//!   graphs never risk exhausting the 320 KB dirty-scheduler stack.

use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::collections::VecDeque;

/// Result of a Dinic max-flow (and optional min-cut) run.
pub struct DinicResult {
    pub flow: f64,
    /// `(u, v, net_flow)` for original edges carrying strictly positive net flow.
    pub flows: Vec<(u32, u32, f64)>,
    /// Vertices reachable from `source` in the final residual graph (populated when `want_cut`).
    pub source_side: Vec<u32>,
    /// Original positive-capacity edges crossing from `source_side` to `sink_side`.
    pub cut_edges: Vec<(u32, u32)>,
}

#[derive(Debug, Clone, Copy)]
struct ResidualEdge {
    to: u32,
    rev: u32,
    cap: f64,
    orig: f64,
}

/// Computes maximum s-t flow (and optionally min-cut) using iterative Dinic.
pub fn dinic(g: &Graph, source: usize, sink: usize, want_cut: bool) -> Result<DinicResult, Fault> {
    let n = g.vertex_count();
    if source >= n || sink >= n {
        return Err(Fault::OUT_OF_BOUNDS);
    }
    g.require_non_negative_weights()?;

    if source == sink {
        return Ok(DinicResult {
            flow: 0.0,
            flows: Vec::new(),
            source_side: if want_cut {
                vec![source as u32]
            } else {
                Vec::new()
            },
            cut_edges: Vec::new(),
        });
    }

    let mut adj = build_residual(g)?;
    let mut level = vec![u32::MAX; n];
    let mut iter = vec![0usize; n];
    let mut queue = VecDeque::with_capacity(n);
    let mut path_v: Vec<usize> = Vec::with_capacity(n);
    let mut path_e: Vec<usize> = Vec::with_capacity(n);
    let mut total_flow = 0.0_f64;

    // Each blocking-flow phase strictly increases level[sink] (1..n-1), so at
    // most `n` phases can ever execute.
    for _ in 0..n {
        if !bfs_levels(&adj, source, sink, &mut level, &mut queue)? {
            break;
        }
        iter.fill(0);
        let pushed = blocking_flow(
            &mut adj,
            source,
            sink,
            &mut level,
            &mut iter,
            &mut path_v,
            &mut path_e,
        )?;
        if pushed <= 0.0 {
            break;
        }
        total_flow = (total_flow + pushed).min(f64::MAX);
    }

    let mut flows = Vec::new();
    let mut source_side = Vec::new();
    let mut cut_edges = Vec::new();

    if want_cut {
        let mut visited = vec![false; n];
        queue.clear();
        *visited.at_mut(source)? = true;
        queue.push_back(source);
        while let Some(u) = queue.pop_front() {
            source_side.push(u as u32);
            for e in adj.at(u)? {
                if e.cap > 0.0 {
                    let v = e.to as usize;
                    let seen = visited.at_mut(v)?;
                    if !*seen {
                        *seen = true;
                        queue.push_back(v);
                    }
                }
            }
        }

        for &u_u32 in &source_side {
            let u = u_u32 as usize;
            for e in adj.at(u)? {
                if e.orig > 0.0 && !*visited.at(e.to as usize)? {
                    cut_edges.push((u_u32, e.to));
                }
            }
        }
    } else {
        for (u, edges) in adj.iter().enumerate() {
            for e in edges {
                if e.orig > 0.0 {
                    let net = e.orig - e.cap;
                    if net > 0.0 {
                        flows.push((u as u32, e.to, net));
                    }
                }
            }
        }
    }

    Ok(DinicResult {
        flow: total_flow,
        flows,
        source_side,
        cut_edges,
    })
}

/// Builds the paired residual adjacency list from `g`.
///
/// Parallel edges between `(u, v)` are summed; self-loops and zero-capacity
/// edges are dropped. If both `(u, v)` and `(v, u)` exist, they share a single
/// paired residual edge so net flow equals `orig - cap`.
fn build_residual(g: &Graph) -> Result<Vec<Vec<ResidualEdge>>, Fault> {
    let n = g.vertex_count();
    let outgoing = g.outgoing()?;

    // Sum parallel edges and drop self-loops / zero capacities. Rows remain sorted.
    let mut summed: Vec<Vec<(u32, f64)>> = Vec::with_capacity(n);
    for u in 0..n {
        let mut row: Vec<(u32, f64)> = Vec::new();
        for (v, w) in outgoing.arcs(u) {
            if v == u || w <= 0.0 {
                continue;
            }
            let v_u32 = v as u32;
            if let Some(last) = row.last_mut() {
                if last.0 == v_u32 {
                    last.1 = (last.1 + w).min(f64::MAX);
                    continue;
                }
            }
            row.push((v_u32, w));
        }
        summed.push(row);
    }

    let mut adj: Vec<Vec<ResidualEdge>> = vec![Vec::new(); n];
    for u in 0..n {
        let u_u32 = u as u32;
        let row = summed.at(u)?;
        for &(v_u32, c_uv) in row {
            let v = v_u32 as usize;
            if u < v {
                let rev_row = summed.at(v)?;
                let c_vu = match rev_row.binary_search_by_key(&u_u32, |&(t, _)| t) {
                    Ok(pos) => rev_row.at(pos)?.1,
                    Err(_) => 0.0,
                };
                add_pair(&mut adj, u, v, c_uv, c_vu)?;
            } else {
                // Only add if (v, u) wasn't already paired when visiting v < u.
                let rev_row = summed.at(v)?;
                if rev_row.binary_search_by_key(&u_u32, |&(t, _)| t).is_err() {
                    add_pair(&mut adj, u, v, c_uv, 0.0)?;
                }
            }
        }
    }

    Ok(adj)
}

fn add_pair(
    adj: &mut [Vec<ResidualEdge>],
    u: usize,
    v: usize,
    c_uv: f64,
    c_vu: f64,
) -> Result<(), Fault> {
    let fwd_idx = adj.at(u)?.len();
    let rev_idx = adj.at(v)?.len();
    let fwd_u32 = u32::try_from(fwd_idx).map_err(|_| Fault::INTERNAL)?;
    let rev_u32 = u32::try_from(rev_idx).map_err(|_| Fault::INTERNAL)?;

    adj.at_mut(u)?.push(ResidualEdge {
        to: v as u32,
        rev: rev_u32,
        cap: c_uv,
        orig: c_uv,
    });
    adj.at_mut(v)?.push(ResidualEdge {
        to: u as u32,
        rev: fwd_u32,
        cap: c_vu,
        orig: c_vu,
    });
    Ok(())
}

/// Builds the BFS level graph from `source`. Returns `true` if `sink` is reachable.
fn bfs_levels(
    adj: &[Vec<ResidualEdge>],
    source: usize,
    sink: usize,
    level: &mut [u32],
    queue: &mut VecDeque<usize>,
) -> Result<bool, Fault> {
    level.fill(u32::MAX);
    queue.clear();
    *level.at_mut(source)? = 0;
    queue.push_back(source);

    while let Some(u) = queue.pop_front() {
        let u_level = *level.at(u)?;
        let sink_level = *level.at(sink)?;
        if sink_level != u32::MAX && u_level >= sink_level {
            break;
        }
        let next_level = u_level.saturating_add(1);
        for e in adj.at(u)? {
            if e.cap > 0.0 {
                let v = e.to as usize;
                let lv = level.at_mut(v)?;
                if *lv == u32::MAX {
                    *lv = next_level;
                    queue.push_back(v);
                }
            }
        }
    }

    Ok(*level.at(sink)? != u32::MAX)
}

/// Iterative Even–Itai / Dinic blocking-flow search with current-arc pointers.
fn blocking_flow(
    adj: &mut [Vec<ResidualEdge>],
    source: usize,
    sink: usize,
    level: &mut [u32],
    iter: &mut [usize],
    path_v: &mut Vec<usize>,
    path_e: &mut Vec<usize>,
) -> Result<f64, Fault> {
    path_v.clear();
    path_e.clear();
    path_v.push(source);
    let mut pushed = 0.0_f64;

    while let Some(&u) = path_v.last() {
        if u == sink {
            // Find minimum residual capacity along the current path.
            let mut bottleneck = f64::INFINITY;
            for (&v, &ei) in path_v.iter().zip(path_e.iter()) {
                let cap = adj.at(v)?.at(ei)?.cap;
                if cap < bottleneck {
                    bottleneck = cap;
                }
            }
            if bottleneck <= 0.0 || !bottleneck.is_finite() {
                break;
            }

            // Augment along the path and locate the earliest saturated edge.
            let mut retreat_to = path_e.len();
            for (pos, (&v, &ei)) in path_v.iter().zip(path_e.iter()).enumerate() {
                let (to, rev) = {
                    let e = adj.at_mut(v)?.at_mut(ei)?;
                    e.cap -= bottleneck;
                    if e.cap <= 0.0 {
                        e.cap = 0.0;
                        if retreat_to == path_e.len() {
                            retreat_to = pos;
                        }
                    }
                    (e.to as usize, e.rev as usize)
                };
                let rev_e = adj.at_mut(to)?.at_mut(rev)?;
                rev_e.cap = (rev_e.cap + bottleneck).min(f64::MAX);
            }
            pushed = (pushed + bottleneck).min(f64::MAX);

            // Backtrack directly to the tail of the earliest saturated edge.
            if retreat_to < path_e.len() {
                path_v.truncate(retreat_to + 1);
                path_e.truncate(retreat_to);
                let tail = *path_v.at(retreat_to)?;
                *iter.at_mut(tail)? += 1;
            } else {
                // Defensive: if float rounding didn't zero any edge, advance the last edge.
                path_v.pop();
                path_e.pop();
                if let Some(&prev) = path_v.last() {
                    *iter.at_mut(prev)? += 1;
                }
            }
        } else {
            let u_level = *level.at(u)?;
            let next_level = u_level.saturating_add(1);
            let edges = adj.at(u)?;
            let cur = iter.at_mut(u)?;
            let mut found = None;
            while *cur < edges.len() {
                let e = edges.at(*cur)?;
                if e.cap > 0.0 && *level.at(e.to as usize)? == next_level {
                    found = Some((*cur, e.to as usize));
                    break;
                }
                *cur += 1;
            }

            if let Some((ei, next_v)) = found {
                path_e.push(ei);
                path_v.push(next_v);
            } else {
                // Dead end in this level graph: poison u and retreat.
                *level.at_mut(u)? = u32::MAX;
                path_v.pop();
                if path_e.pop().is_some() {
                    if let Some(&parent) = path_v.last() {
                        *iter.at_mut(parent)? += 1;
                    }
                }
            }
        }
    }

    Ok(pushed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn classic_and_clrs_networks() {
        // Classic 5-vertex network: max flow = 5.
        let g = graph(
            5,
            true,
            &[
                (0, 1, 3.0),
                (0, 2, 2.0),
                (1, 2, 2.0),
                (1, 4, 2.0),
                (2, 4, 3.0),
            ],
        );
        let res = dinic(&g, 0, 4, false).unwrap();
        assert!((res.flow - 5.0).abs() < 1e-12);

        let cut = dinic(&g, 0, 4, true).unwrap();
        assert!((cut.flow - 5.0).abs() < 1e-12);
        assert!(cut.source_side.contains(&0));
        assert!(!cut.source_side.contains(&4));

        // CLRS Figure 26.1(a): max flow = 23.
        let clrs = graph(
            6,
            true,
            &[
                (0, 1, 16.0),
                (0, 2, 13.0),
                (1, 3, 12.0),
                (2, 1, 4.0),
                (2, 4, 14.0),
                (3, 2, 9.0),
                (3, 5, 20.0),
                (4, 3, 7.0),
                (4, 5, 4.0),
            ],
        );
        let res2 = dinic(&clrs, 0, 5, false).unwrap();
        assert!((res2.flow - 23.0).abs() < 1e-12);
    }

    #[test]
    fn parallel_edges_sum_and_self_loops_ignored_and_undirected() {
        let g = graph(
            3,
            true,
            &[(0, 1, 3.0), (0, 1, 4.0), (1, 1, 99.0), (1, 2, 10.0)],
        );
        let res = dinic(&g, 0, 2, false).unwrap();
        assert!((res.flow - 7.0).abs() < 1e-12);

        let u = graph(3, false, &[(0, 1, 5.0), (1, 2, 5.0)]);
        assert!((dinic(&u, 0, 2, false).unwrap().flow - 5.0).abs() < 1e-12);
        assert!((dinic(&u, 2, 0, false).unwrap().flow - 5.0).abs() < 1e-12);
    }

    #[test]
    fn negative_weight_and_source_equals_sink() {
        let neg = graph(2, true, &[(0, 1, -1.0)]);
        assert_eq!(dinic(&neg, 0, 1, false).err(), Some(Fault::NEGATIVE_WEIGHT));

        let g = graph(2, true, &[(0, 1, 5.0)]);
        let same = dinic(&g, 0, 0, true).unwrap();
        assert_eq!(same.flow, 0.0);
        assert_eq!(same.source_side, vec![0]);
        assert!(same.cut_edges.is_empty());
    }
}
