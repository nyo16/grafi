//! Graph random walks (unbiased & Node2Vec biased `(p, q)`) and FastRP
//! (Fast Random Projection) node embeddings.

use crate::csr::Graph;
use crate::fault::{At, Fault};

/// Generates random walks starting from `starts` (or all vertices if `starts`
/// is empty).
///
/// - `walk_length`: number of vertices in each walk (at least 1).
/// - `walks_per_node`: number of walks per start vertex (at least 1).
/// - `p`: Node2Vec return parameter (`> 0`). Smaller `p` encourages backtracking.
/// - `q`: Node2Vec in-out parameter (`> 0`). Smaller `q` encourages outward DFS-like exploration.
/// - `weighted`: sample proportional to edge weights (must be non-negative).
#[allow(clippy::too_many_arguments)]
pub fn random_walks(
    g: &Graph,
    starts: &[usize],
    walk_length: usize,
    walks_per_node: usize,
    p: f64,
    q: f64,
    weighted: bool,
    seed: u64,
) -> Result<Vec<Vec<u32>>, Fault> {
    if walk_length == 0 {
        return Err(Fault("invalid_walk_length"));
    }
    if walks_per_node == 0 {
        return Err(Fault("invalid_walks_per_node"));
    }
    if !p.is_finite() || p <= 0.0 {
        return Err(Fault("invalid_p"));
    }
    if !q.is_finite() || q <= 0.0 {
        return Err(Fault("invalid_q"));
    }
    if weighted {
        g.require_non_negative_weights()?;
    }

    let n = g.vertex_count();
    for &s in starts {
        if s >= n {
            return Err(Fault::OUT_OF_BOUNDS);
        }
    }

    let adj = g.outgoing()?;
    let unbiased = (p - 1.0).abs() < 1.0e-12 && (q - 1.0).abs() < 1.0e-12;
    let inv_p = 1.0 / p;
    let inv_q = 1.0 / q;

    let start_list: Vec<usize> = if starts.is_empty() {
        (0..n).collect()
    } else {
        starts.to_vec()
    };

    let mut rng = splitmix64_seed(seed);
    let mut walks = Vec::with_capacity(start_list.len().saturating_mul(walks_per_node));
    let mut weights_buf: Vec<f64> = Vec::new();

    for _ in 0..walks_per_node {
        for &start in &start_list {
            let mut walk = Vec::with_capacity(walk_length);
            walk.push(start as u32);
            let mut curr = start;
            let mut prev: Option<usize> = None;

            for _step in 1..walk_length {
                let nbrs = adj.neighbors(curr);
                if nbrs.is_empty() {
                    break;
                }

                let next_v = if unbiased && !weighted {
                    let pick = (next_u64(&mut rng) as usize) % nbrs.len();
                    *nbrs.at(pick)? as usize
                } else {
                    weights_buf.clear();
                    let raw_weights = adj.weights(curr);
                    let mut total = 0.0f64;

                    let prev_nbrs: &[u32] = match prev {
                        Some(pr) if !unbiased => adj.neighbors(pr),
                        _ => &[],
                    };

                    for (&x_u32, &ew) in nbrs.iter().zip(raw_weights) {
                        let base = if weighted { ew } else { 1.0 };
                        let bias = match prev {
                            Some(pr) if !unbiased => {
                                let x = x_u32 as usize;
                                if x == pr {
                                    inv_p
                                } else if prev_nbrs.binary_search(&x_u32).is_ok() {
                                    1.0
                                } else {
                                    inv_q
                                }
                            }
                            _ => 1.0,
                        };
                        let w = base * bias;
                        total += w;
                        weights_buf.push(total);
                    }

                    if total <= 0.0 {
                        break;
                    }
                    let r = next_f64(&mut rng) * total;
                    let idx = weights_buf
                        .partition_point(|&cum| cum <= r)
                        .min(nbrs.len().saturating_sub(1));
                    *nbrs.at(idx)? as usize
                };

                walk.push(next_v as u32);
                prev = Some(curr);
                curr = next_v;
            }

            walks.push(walk);
        }
    }

    Ok(walks)
}

/// FastRP (Fast Random Projection, Chen et al. CIKM 2019) node embeddings.
///
/// Returns a flat `Vec<f64>` of length `n_vertices * dim` (row-major).
pub fn fast_rp(
    g: &Graph,
    dim: usize,
    iteration_weights: &[f64],
    normalization_strength: f64,
    weighted: bool,
    seed: u64,
) -> Result<Vec<f64>, Fault> {
    if dim == 0 || dim > 4096 {
        return Err(Fault("invalid_dim"));
    }
    if iteration_weights.is_empty() || iteration_weights.iter().any(|w| !w.is_finite()) {
        return Err(Fault("invalid_iteration_weights"));
    }
    if !normalization_strength.is_finite() {
        return Err(Fault("invalid_normalization_strength"));
    }
    if weighted {
        g.require_non_negative_weights()?;
    }

    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let adj = g.outgoing()?;
    let total_elems = n.checked_mul(dim).ok_or(Fault("invalid_dim"))?;

    // Compute per-vertex weighted degree (or unweighted degree).
    let mut deg = vec![0.0f64; n];
    for v in 0..n {
        let d: f64 = if weighted {
            adj.weights(v).iter().sum()
        } else {
            adj.neighbors(v).len() as f64
        };
        *deg.at_mut(v)? = d;
    }

    // Step 0: Achlioptas sparse random projection R (s = 3: +sqrt(3/d), -sqrt(3/d), 0).
    let mut rng = splitmix64_seed(seed);
    let base_scale = (3.0 / dim as f64).sqrt();
    let mut curr = vec![0.0f64; total_elems];

    for v in 0..n {
        let dv = *deg.at(v)?;
        if dv <= 0.0 {
            continue;
        }
        let scale = base_scale * dv.powf(normalization_strength);
        let row_start = v * dim;
        for j in 0..dim {
            let draw = next_u64(&mut rng) % 6;
            let val = match draw {
                0 => scale,
                1 => -scale,
                _ => 0.0,
            };
            if val != 0.0 {
                *curr.at_mut(row_start + j)? = val;
            }
        }
    }

    // Iterative normalized adjacency propagation & weighted sum.
    let mut next_buf = vec![0.0f64; total_elems];
    let mut emb = vec![0.0f64; total_elems];

    for &iter_w in iteration_weights {
        next_buf.fill(0.0);

        for v in 0..n {
            let dv = *deg.at(v)?;
            if dv <= 0.0 {
                continue;
            }
            let inv_d = 1.0 / dv;
            let dst_start = v * dim;
            let dst_end = dst_start + dim;

            for (&u_u32, &ew) in adj.neighbors(v).iter().zip(adj.weights(v)) {
                let factor = (if weighted { ew } else { 1.0 }) * inv_d;
                if factor == 0.0 {
                    continue;
                }
                let src_start = (u_u32 as usize) * dim;
                let src_end = src_start + dim;
                let src_row = curr.get(src_start..src_end).ok_or(Fault::INTERNAL)?;
                let dst_row = next_buf
                    .get_mut(dst_start..dst_end)
                    .ok_or(Fault::INTERNAL)?;
                for (d_val, &s_val) in dst_row.iter_mut().zip(src_row.iter()) {
                    *d_val += factor * s_val;
                }
            }

            // L2-normalize row of N_k.
            let dst_row = next_buf
                .get_mut(dst_start..dst_end)
                .ok_or(Fault::INTERNAL)?;
            let norm_sq: f64 = dst_row.iter().map(|&x| x * x).sum();
            if norm_sq > 0.0 {
                let inv_norm = 1.0 / norm_sq.sqrt();
                for x in dst_row.iter_mut() {
                    *x *= inv_norm;
                }
            }

            if iter_w != 0.0 {
                let emb_row = emb.get_mut(dst_start..dst_end).ok_or(Fault::INTERNAL)?;
                let n_row = next_buf.get(dst_start..dst_end).ok_or(Fault::INTERNAL)?;
                for (e_val, &n_val) in emb_row.iter_mut().zip(n_row.iter()) {
                    *e_val += iter_w * n_val;
                }
            }
        }

        std::mem::swap(&mut curr, &mut next_buf);
    }

    Ok(emb)
}

fn splitmix64_seed(seed: u64) -> u64 {
    seed ^ 0x9E37_79B9_7F4A_7C15
}

fn next_u64(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut z = *state;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

fn next_f64(state: &mut u64) -> f64 {
    ((next_u64(state) >> 11) as f64) * (1.0 / ((1u64 << 53) as f64))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    fn cosine(a: &[f64], b: &[f64]) -> f64 {
        let dot: f64 = a.iter().zip(b).map(|(x, y)| x * y).sum();
        let na: f64 = a.iter().map(|x| x * x).sum::<f64>().sqrt();
        let nb: f64 = b.iter().map(|x| x * x).sum::<f64>().sqrt();
        if na == 0.0 || nb == 0.0 {
            0.0
        } else {
            dot / (na * nb)
        }
    }

    #[test]
    fn random_walks_deterministic_and_valid_edges() {
        let g = graph(4, false, &[(0, 1, 1.0), (1, 2, 1.0), (2, 3, 1.0)]);
        let w1 = random_walks(&g, &[0, 3], 6, 3, 0.5, 2.0, false, 99).unwrap();
        let w2 = random_walks(&g, &[0, 3], 6, 3, 0.5, 2.0, false, 99).unwrap();
        assert_eq!(w1, w2);
        assert_eq!(w1.len(), 6);
        let adj = g.outgoing().unwrap();
        for walk in &w1 {
            assert_eq!(walk.len(), 6);
            for pair in walk.windows(2) {
                assert!(adj.has_arc(pair[0] as usize, pair[1] as usize));
            }
        }
    }

    #[test]
    fn fast_rp_clusters_same_clique_closer_than_distant_clique() {
        // Two K5 cliques joined by a single bridge 4--5
        let mut edges = Vec::new();
        for u in 0u32..5 {
            for v in (u + 1)..5 {
                edges.push((u, v, 1.0));
            }
        }
        for u in 5u32..10 {
            for v in (u + 1)..10 {
                edges.push((u, v, 1.0));
            }
        }
        edges.push((4, 5, 1.0));
        let g = graph(10, false, &edges);
        let dim = 128;
        let emb = fast_rp(&g, dim, &[0.0, 1.0, 1.0], -0.5, false, 42).unwrap();
        assert_eq!(emb.len(), 10 * dim);

        let v0 = &emb[0..dim];
        let v1 = &emb[dim..(2 * dim)];
        let v9 = &emb[(9 * dim)..(10 * dim)];
        let same_clique = cosine(v0, v1);
        let diff_clique = cosine(v0, v9);
        assert!(
            same_clique > diff_clique + 0.3,
            "same={same_clique}, diff={diff_clique}"
        );
    }
}
