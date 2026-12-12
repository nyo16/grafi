//! All-pairs shortest paths (Floyd-Warshall, Johnson's) and transitive closure.
//!
//! Contracts:
//! - `floyd_warshall`: O(V³), handles negative weights, takes min weight on
//!   parallel edges, ignores non-negative self-loops, returns `negative_cycle`
//!   when any `dist[v][v] < 0`. Returns sparse rows `(j, dist)` (plus optional
//!   predecessor rows `(j, pred)` where `pred` of `i` itself is omitted).
//! - `johnson`: O(V·E·log V), virtual-source Bellman-Ford + reweighted
//!   Dijkstra per vertex. Returns `negative_cycle` if any negative cycle exists.
//! - `transitive_closure`: iterative BFS from each vertex returning reachable
//!   vertex indices (always including the vertex itself).

use crate::csr::Graph;
use crate::dijkstra::{extend, SingleSource};
use crate::fault::{At, Fault};

/// Sparse distance row: `(target_index, distance)` for reachable targets.
pub type DistRow = Vec<(u32, f64)>;
/// Sparse predecessor row: `(target_index, pred_index)`.
pub type PredRow = Vec<(u32, u32)>;
/// Floyd-Warshall result: sparse distance rows and optional predecessor rows.
pub type FloydWarshallResult = (Vec<DistRow>, Option<Vec<PredRow>>);

/// Floyd-Warshall all-pairs shortest path, optionally recording predecessors.
pub fn floyd_warshall(g: &Graph, record_preds: bool) -> Result<FloydWarshallResult, Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok((Vec::new(), record_preds.then(Vec::new)));
    }
    let total = n.checked_mul(n).ok_or(Fault::INTERNAL)?;
    let adj = g.outgoing()?;

    let mut dist = vec![f64::INFINITY; total];
    let mut pred = if record_preds {
        vec![u32::MAX; total]
    } else {
        Vec::new()
    };

    for u in 0..n {
        *dist.at_mut(u * n + u)? = 0.0;
        let u_u32 = u as u32;
        for (v, w) in adj.arcs(u) {
            if v == u && w >= 0.0 {
                continue;
            }
            let slot = dist.at_mut(u * n + v)?;
            if w < *slot {
                *slot = w;
                if record_preds {
                    *pred.at_mut(u * n + v)? = u_u32;
                }
            }
        }
    }

    for k in 0..n {
        if *dist.at(k * n + k)? < 0.0 {
            return Err(Fault::NEGATIVE_CYCLE);
        }
        let k_start = k * n;
        let k_u32 = k as u32;

        // Split dist (and pred) around row `k` so `row_i` and `row_k` are
        // disjoint slices, letting the inner loop auto-vectorize safely.
        if record_preds {
            let (dist_before, dist_from_k) = dist.split_at_mut(k_start);
            let (dist_k, dist_after) = dist_from_k.split_at_mut(n);
            let (pred_before, pred_from_k) = pred.split_at_mut(k_start);
            let (pred_k, pred_after) = pred_from_k.split_at_mut(n);

            relax_half_with_preds(dist_before, pred_before, dist_k, pred_k, n, k, k_u32)?;
            relax_half_with_preds(dist_after, pred_after, dist_k, pred_k, n, k, k_u32)?;
        } else {
            let (dist_before, dist_from_k) = dist.split_at_mut(k_start);
            let (dist_k, dist_after) = dist_from_k.split_at_mut(n);

            relax_half(dist_before, dist_k, n, k)?;
            relax_half(dist_after, dist_k, n, k)?;
        }
    }

    for v in 0..n {
        if *dist.at(v * n + v)? < 0.0 {
            return Err(Fault::NEGATIVE_CYCLE);
        }
    }

    let mut dist_rows = Vec::with_capacity(n);
    let mut pred_rows = if record_preds {
        Some(Vec::with_capacity(n))
    } else {
        None
    };

    for i in 0..n {
        let base = i * n;
        let d_slice = dist.get(base..base + n).ok_or(Fault::INTERNAL)?;
        let mut d_row = Vec::new();
        for (j, &d) in d_slice.iter().enumerate() {
            if d.is_finite() {
                d_row.push((j as u32, d));
            }
        }
        dist_rows.push(d_row);

        if let Some(ref mut p_rows) = pred_rows {
            let p_slice = pred.get(base..base + n).ok_or(Fault::INTERNAL)?;
            let mut p_row = Vec::new();
            for (j, &p) in p_slice.iter().enumerate() {
                if p != u32::MAX {
                    p_row.push((j as u32, p));
                }
            }
            p_rows.push(p_row);
        }
    }

    Ok((dist_rows, pred_rows))
}

fn relax_half(block: &mut [f64], row_k: &[f64], n: usize, k: usize) -> Result<(), Fault> {
    for row_i in block.chunks_exact_mut(n) {
        let dik = *row_i.at(k)?;
        if dik.is_infinite() {
            continue;
        }
        for (dij, &dkj) in row_i.iter_mut().zip(row_k.iter()) {
            let alt = dik + dkj;
            if alt < *dij {
                *dij = alt;
            }
        }
    }
    Ok(())
}

fn relax_half_with_preds(
    dist_block: &mut [f64],
    pred_block: &mut [u32],
    dist_k: &[f64],
    pred_k: &[u32],
    n: usize,
    k: usize,
    k_u32: u32,
) -> Result<(), Fault> {
    for (row_i, pred_i) in dist_block
        .chunks_exact_mut(n)
        .zip(pred_block.chunks_exact_mut(n))
    {
        let dik = *row_i.at(k)?;
        if dik.is_infinite() {
            continue;
        }
        for (((dij, &dkj), pij), &pkj) in row_i
            .iter_mut()
            .zip(dist_k.iter())
            .zip(pred_i.iter_mut())
            .zip(pred_k.iter())
        {
            let alt = dik + dkj;
            if alt < *dij {
                *dij = alt;
                *pij = if pkj == u32::MAX { k_u32 } else { pkj };
            }
        }
    }
    Ok(())
}

/// Johnson's all-pairs shortest path algorithm: Bellman-Ford reweighting +
/// Dijkstra from each vertex.
pub fn johnson(g: &Graph) -> Result<Vec<DistRow>, Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let outgoing = g.outgoing()?;
    let simple = outgoing.simple();

    // Virtual source with a 0-weight edge to every vertex => initial h[v] = 0.0.
    let mut h = vec![0.0_f64; n];
    for pass in 0..n {
        let mut changed = false;
        for u in 0..n {
            let hu = *h.at(u)?;
            for (v, w) in simple.arcs(u) {
                let cand = hu + w;
                let hv = h.at_mut(v)?;
                if cand < *hv {
                    *hv = cand;
                    changed = true;
                }
            }
        }
        if !changed {
            break;
        }
        if pass + 1 == n {
            return Err(Fault::NEGATIVE_CYCLE);
        }
    }

    let mut search = SingleSource::new(n);
    let mut rows = Vec::with_capacity(n);

    for u in 0..n {
        search.start(u)?;
        let hu = *h.at(u)?;
        let mut row = Vec::new();
        while let Some((v, d_prime)) = search.settle_next()? {
            let hv = *h.at(v)?;
            let dist = if v == u { 0.0 } else { d_prime - hu + hv };
            row.push((v as u32, dist));

            for (next, w) in simple.arcs(v) {
                let rw = (w + hv - *h.at(next)?).max(0.0);
                search.relax(next, extend(d_prime, rw))?;
            }
        }
        rows.push(row);
    }

    Ok(rows)
}

/// Transitive closure: for each vertex `u`, all vertices reachable from `u`
/// (always including `u` itself).
pub fn transitive_closure(g: &Graph) -> Result<Vec<Vec<u32>>, Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let outgoing = g.outgoing()?;
    let simple = outgoing.simple();
    let mut stamp = vec![0u32; n];
    let mut cur_stamp = 0u32;
    let mut rows = Vec::with_capacity(n);

    for start in 0..n {
        cur_stamp = cur_stamp.saturating_add(1);
        let mut queue = Vec::new();
        *stamp.at_mut(start)? = cur_stamp;
        queue.push(start as u32);

        let mut head = 0;
        while head < queue.len() {
            let u = *queue.at(head)? as usize;
            head += 1;
            for &v in simple.neighbors(u) {
                let vs = stamp.at_mut(v as usize)?;
                if *vs != cur_stamp {
                    *vs = cur_stamp;
                    queue.push(v);
                }
            }
        }
        rows.push(queue);
    }

    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn floyd_warshall_and_johnson_agree_with_negative_edges() {
        let g = graph(
            4,
            true,
            &[
                (0, 1, 4.0),
                (0, 2, 5.0),
                (1, 2, -3.0),
                (2, 3, 2.0),
                (1, 3, 6.0),
            ],
        );
        let (fw, preds) = floyd_warshall(&g, true).unwrap();
        let jo = johnson(&g).unwrap();
        assert_eq!(fw.len(), 4);
        assert_eq!(jo.len(), 4);

        // 0 -> 1 -> 2 = 1.0, 0 -> 1 -> 2 -> 3 = 3.0
        let find = |row: &DistRow, t: u32| row.iter().find(|&&(j, _)| j == t).map(|&(_, d)| d);
        assert!((find(&fw[0], 2).unwrap() - 1.0).abs() < 1e-12);
        assert!((find(&fw[0], 3).unwrap() - 3.0).abs() < 1e-12);
        assert!((find(&jo[0], 2).unwrap() - 1.0).abs() < 1e-12);
        assert!((find(&jo[0], 3).unwrap() - 3.0).abs() < 1e-12);

        let p = preds.unwrap();
        // Predecessor of 3 on 0->3 is 2; predecessor of 2 is 1; predecessor of 1 is 0.
        let pfind = |row: &PredRow, t: u32| row.iter().find(|&&(j, _)| j == t).map(|&(_, pr)| pr);
        assert_eq!(pfind(&p[0], 3), Some(2));
        assert_eq!(pfind(&p[0], 2), Some(1));
        assert_eq!(pfind(&p[0], 1), Some(0));
        assert_eq!(pfind(&p[0], 0), None);
    }

    #[test]
    fn negative_cycle_detected_by_both() {
        let cyc = graph(3, true, &[(0, 1, -1.0), (1, 2, -1.0), (2, 0, -1.0)]);
        assert_eq!(
            floyd_warshall(&cyc, false).err(),
            Some(Fault::NEGATIVE_CYCLE)
        );
        assert_eq!(johnson(&cyc).err(), Some(Fault::NEGATIVE_CYCLE));

        let self_neg = graph(1, true, &[(0, 0, -0.5)]);
        assert_eq!(
            floyd_warshall(&self_neg, false).err(),
            Some(Fault::NEGATIVE_CYCLE)
        );
        assert_eq!(johnson(&self_neg).err(), Some(Fault::NEGATIVE_CYCLE));
    }

    #[test]
    fn transitive_closure_chain_and_disconnected() {
        let g = graph(4, true, &[(0, 1, 1.0), (1, 2, 1.0)]);
        let tc = transitive_closure(&g).unwrap();
        let mut r0 = tc[0].clone();
        r0.sort_unstable();
        assert_eq!(r0, vec![0, 1, 2]);
        assert_eq!(tc[3], vec![3]);
    }
}
