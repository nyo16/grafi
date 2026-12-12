//! Iterative 2-opt local search refinement for symmetric TSP tours.

use crate::fault::{At, Fault};

const EPS: f64 = 1.0e-12;

/// Refines an open tour permutation `initial_tour` (length `n`, representing
/// the closed cycle `t[0] -> t[1] -> ... -> t[n-1] -> t[0]`) against a flat
/// row-major `n * n` symmetric distance matrix `dists`.
///
/// Returns `(improved_open_tour, total_cycle_cost)`.
pub fn two_opt(
    n: usize,
    dists: &[f64],
    initial_tour: &[u32],
    max_passes: usize,
) -> Result<(Vec<u32>, f64), Fault> {
    if n == 0 || initial_tour.len() != n {
        return Err(Fault("invalid_tour"));
    }
    let expected_len = n.checked_mul(n).ok_or(Fault("invalid_matrix"))?;
    if dists.len() != expected_len {
        return Err(Fault("invalid_matrix"));
    }
    for &v in initial_tour {
        if (v as usize) >= n {
            return Err(Fault::OUT_OF_BOUNDS);
        }
    }

    let mut tour = initial_tour.to_vec();
    if n <= 3 {
        let cost = tour_cost(n, dists, &tour)?;
        return Ok((tour, cost));
    }

    let cap = if max_passes == 0 {
        usize::MAX
    } else {
        max_passes
    };

    let mut passes = 0usize;
    let mut improved = true;

    while improved && passes < cap {
        improved = false;
        passes += 1;

        for i in 0..(n - 2) {
            let a = *tour.at(i)? as usize;
            let b = *tour.at(i + 1)? as usize;
            let dab = *dists.at(a * n + b)?;

            let j_end = if i == 0 { n - 1 } else { n };
            for j in (i + 2)..j_end {
                let c = *tour.at(j)? as usize;
                let d = *tour.at((j + 1) % n)? as usize;
                let old_cost = dab + *dists.at(c * n + d)?;
                let new_cost = *dists.at(a * n + c)? + *dists.at(b * n + d)?;
                if new_cost + EPS < old_cost {
                    if let Some(seg) = tour.get_mut((i + 1)..=j) {
                        seg.reverse();
                    }
                    improved = true;
                    break;
                }
            }
        }
    }

    let cost = tour_cost(n, dists, &tour)?;
    Ok((tour, cost))
}

fn tour_cost(n: usize, dists: &[f64], tour: &[u32]) -> Result<f64, Fault> {
    if n <= 1 {
        return Ok(0.0);
    }
    let mut total = 0.0f64;
    for i in 0..n {
        let u = *tour.at(i)? as usize;
        let v = *tour.at((i + 1) % n)? as usize;
        total += *dists.at(u * n + v)?;
    }
    Ok(total)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_opt_untangles_crossed_square() {
        // Unit square corners (0,0), (1,0), (1,1), (0,1).
        // Crossed initial tour: 0 -> 2 -> 1 -> 3 -> 0 has length 2*sqrt(2) + 2 ~= 4.828
        // Optimal tour has length 4.0.
        let pts = [(0.0f64, 0.0f64), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)];
        let mut dists = vec![0.0; 16];
        for i in 0..4 {
            for j in 0..4 {
                let dx = pts[i].0 - pts[j].0;
                let dy = pts[i].1 - pts[j].1;
                dists[i * 4 + j] = (dx * dx + dy * dy).sqrt();
            }
        }
        let (_tour, cost) = two_opt(4, &dists, &[0, 2, 1, 3], 0).unwrap();
        assert!((cost - 4.0).abs() < 1e-9);
    }
}
