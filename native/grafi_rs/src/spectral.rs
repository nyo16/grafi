//! Iterative spectral/power-iteration centralities on the CSR:
//! HITS (Kleinberg), Katz, and Eigenvector centrality.
//!
//! All three match `Grafi.Algo.Centrality`'s exact Elixir iteration formulas,
//! parallel-edge semantics, L2 normalization, and L1 convergence checks.

use crate::csr::Graph;
use crate::fault::{At, Fault};

/// HITS (Kleinberg's algorithm): returns `(hubs, authorities)`.
///
/// Unweighted simple adjacency: parallel edges count once.
pub fn hits(g: &Graph, max_iter: usize, tol: f64) -> Result<(Vec<f64>, Vec<f64>), Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok((Vec::new(), Vec::new()));
    }

    let out = g.outgoing()?.simple();
    let inc = g.incoming()?.simple();

    let init = 1.0 / (n as f64);
    let mut h = vec![init; n];
    let mut a = vec![init; n];
    let mut a_new = vec![0.0; n];
    let mut h_new = vec![0.0; n];

    for _ in 0..max_iter {
        for v in 0..n {
            let mut sum = 0.0;
            for &u in inc.neighbors(v) {
                sum += *h.at(u as usize)?;
            }
            *a_new.at_mut(v)? = sum;
        }
        l2_normalize(&mut a_new);

        for v in 0..n {
            let mut sum = 0.0;
            for &w in out.neighbors(v) {
                sum += *a_new.at(w as usize)?;
            }
            *h_new.at_mut(v)? = sum;
        }
        l2_normalize(&mut h_new);

        let dh = l1_delta(&h, &h_new);
        let da = l1_delta(&a, &a_new);
        std::mem::swap(&mut h, &mut h_new);
        std::mem::swap(&mut a, &mut a_new);

        if dh < tol && da < tol {
            break;
        }
    }

    Ok((h, a))
}

/// Katz centrality: `x <- alpha * A^T * x + beta * 1`.
///
/// Unweighted simple adjacency: parallel edges count once.
pub fn katz(
    g: &Graph,
    alpha: f64,
    beta: f64,
    max_iter: usize,
    tol: f64,
) -> Result<Vec<f64>, Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let inc = g.incoming()?.simple();
    let mut x = vec![0.0; n];
    let mut x_new = vec![0.0; n];

    for _ in 0..max_iter {
        for v in 0..n {
            let mut sum = 0.0;
            for &u in inc.neighbors(v) {
                sum += *x.at(u as usize)?;
            }
            *x_new.at_mut(v)? = alpha * sum + beta;
        }

        let delta = l1_delta(&x, &x_new);
        std::mem::swap(&mut x, &mut x_new);
        if delta < tol {
            break;
        }
    }

    Ok(x)
}

/// Eigenvector centrality via power iteration on `A^T` (L2-normalized).
///
/// When `weighted` is `true`, parallel edge weights (and both copies of an
/// undirected self-loop) are summed, matching `Grafi.Algo.Centrality.eigenvector/2`.
/// When `weighted` is `false`, parallel edges collapse to a single unit entry.
pub fn eigenvector(
    g: &Graph,
    weighted: bool,
    max_iter: usize,
    tol: f64,
) -> Result<Vec<f64>, Fault> {
    if weighted {
        g.require_non_negative_weights()?;
    }

    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let inc_raw = g.incoming()?;
    let inc_simple = if weighted {
        None
    } else {
        Some(inc_raw.simple())
    };

    let init = 1.0 / (n as f64).sqrt();
    let mut x = vec![init; n];
    let mut x_new = vec![0.0; n];

    for _ in 0..max_iter {
        if let Some(ref simple) = inc_simple {
            for v in 0..n {
                let mut sum = 0.0;
                for &u in simple.neighbors(v) {
                    sum += *x.at(u as usize)?;
                }
                *x_new.at_mut(v)? = sum;
            }
        } else {
            for v in 0..n {
                let mut sum = 0.0;
                for (u, w) in inc_raw.arcs(v) {
                    sum += w * *x.at(u)?;
                }
                *x_new.at_mut(v)? = sum;
            }
        }

        l2_normalize(&mut x_new);
        let delta = l1_delta(&x, &x_new);
        std::mem::swap(&mut x, &mut x_new);
        if delta < tol {
            break;
        }
    }

    Ok(x)
}

fn l2_normalize(values: &mut [f64]) {
    let norm_sq: f64 = values.iter().map(|&v| v * v).sum();
    let norm = norm_sq.sqrt();
    if norm > 0.0 && norm.is_finite() {
        let inv = 1.0 / norm;
        for v in values.iter_mut() {
            *v *= inv;
        }
    } else if !norm.is_finite() {
        let max_abs = values.iter().fold(0.0f64, |acc, &v| acc.max(v.abs()));
        if max_abs > 0.0 && max_abs.is_finite() {
            let scaled_norm: f64 = values
                .iter()
                .map(|&v| {
                    let s = v / max_abs;
                    s * s
                })
                .sum::<f64>()
                .sqrt();
            if scaled_norm > 0.0 {
                let inv = 1.0 / scaled_norm;
                for v in values.iter_mut() {
                    *v = (*v / max_abs) * inv;
                }
            }
        }
    }
}

fn l1_delta(old: &[f64], new: &[f64]) -> f64 {
    old.iter()
        .zip(new.iter())
        .map(|(&a, &b)| (b - a).abs())
        .sum()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn empty_graphs() {
        let g = graph(0, true, &[]);
        assert_eq!(hits(&g, 100, 1e-6), Ok((vec![], vec![])));
        assert_eq!(katz(&g, 0.1, 1.0, 100, 1e-6), Ok(vec![]));
        assert_eq!(eigenvector(&g, false, 100, 1e-6), Ok(vec![]));
    }

    #[test]
    fn hits_star_identifies_hub_and_authorities() {
        // 0 -> 1, 0 -> 2, 0 -> 3: 0 is the sole hub, 1..3 are equal authorities.
        let g = graph(4, true, &[(0, 1, 1.0), (0, 2, 1.0), (0, 3, 1.0)]);
        let (h, a) = hits(&g, 100, 1e-12).unwrap();
        assert!((h[0] - 1.0).abs() < 1e-12);
        assert_eq!(h[1], 0.0);
        assert_eq!(a[0], 0.0);
        let expected_a = 1.0 / 3.0f64.sqrt();
        for &val in &a[1..] {
            assert!((val - expected_a).abs() < 1e-12);
        }
    }

    #[test]
    fn katz_and_eigenvector_on_triangle() {
        let g = graph(3, false, &[(0, 1, 1.0), (1, 2, 1.0), (2, 0, 1.0)]);
        let k = katz(&g, 0.1, 1.0, 200, 1e-12).unwrap();
        // Fixed point: x = 0.1 * 2 * x + 1 => x = 1 / 0.8 = 1.25.
        for &val in &k {
            assert!((val - 1.25).abs() < 1e-10, "katz={val}");
        }

        let e = eigenvector(&g, false, 200, 1e-12).unwrap();
        let expected = 1.0 / 3.0f64.sqrt();
        for &val in &e {
            assert!((val - expected).abs() < 1e-10, "eigen={val}");
        }
    }
}
