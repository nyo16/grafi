//! Network flow & global cut algorithms:
//!
//! - [`min_cost_max_flow`]: Successive Shortest Augmenting Path with Johnson
//!   potentials (SPFA initial potentials when negative edge costs exist,
//!   followed by Dijkstra on reduced costs).
//! - [`stoer_wagner`]: Global minimum cut of an undirected graph with
//!   non-negative edge weights.

use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::cmp::Ordering;
use std::collections::{BinaryHeap, HashMap, VecDeque};

const EPS: f64 = 1.0e-12;

#[derive(Debug, Clone, Copy)]
struct MinF64(f64, usize);

impl PartialEq for MinF64 {
    fn eq(&self, other: &Self) -> bool {
        self.0 == other.0 && self.1 == other.1
    }
}
impl Eq for MinF64 {}
impl PartialOrd for MinF64 {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for MinF64 {
    fn cmp(&self, other: &Self) -> Ordering {
        // Reverse order for min-heap
        other
            .0
            .total_cmp(&self.0)
            .then_with(|| other.1.cmp(&self.1))
    }
}

#[derive(Debug, Clone, Copy)]
struct MaxF64(f64, usize);

impl PartialEq for MaxF64 {
    fn eq(&self, other: &Self) -> bool {
        self.0 == other.0 && self.1 == other.1
    }
}
impl Eq for MaxF64 {}
impl PartialOrd for MaxF64 {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for MaxF64 {
    fn cmp(&self, other: &Self) -> Ordering {
        self.0
            .total_cmp(&other.0)
            .then_with(|| other.1.cmp(&self.1))
    }
}

#[derive(Debug, Clone)]
struct FlowEdge {
    to: usize,
    rev: usize,
    cap: f64,
    cost: f64,
    orig_cap: f64,
    is_forward: bool,
}

/// Result of [`min_cost_max_flow`]: `(total_flow, total_cost, net_flows)`.
pub type MinCostFlowResult = (f64, f64, Vec<(u32, u32, f64)>);

/// Computes minimum-cost maximum s–t flow (or minimum-cost flow up to
/// `max_flow_limit` when positive/finite).
///
/// `edges` is a slice of `(u, v, capacity, unit_cost)` entries.
pub fn min_cost_max_flow(
    n: usize,
    directed: bool,
    edges: &[(u32, u32, f64, f64)],
    source: usize,
    sink: usize,
    max_flow_limit: f64,
) -> Result<MinCostFlowResult, Fault> {
    if source >= n || sink >= n {
        return Err(Fault::OUT_OF_BOUNDS);
    }
    if max_flow_limit.is_nan() || max_flow_limit < 0.0 {
        return Err(Fault("invalid_demand"));
    }

    for &(u, v, cap, cost) in edges {
        if (u as usize) >= n || (v as usize) >= n {
            return Err(Fault::OUT_OF_BOUNDS);
        }
        if !cap.is_finite() || cap < 0.0 {
            return Err(Fault("negative_capacity"));
        }
        if !cost.is_finite() {
            return Err(Fault("badarg_costs"));
        }
    }

    if source == sink || max_flow_limit == 0.0 {
        return Ok((0.0, 0.0, Vec::new()));
    }

    let mut adj: Vec<Vec<FlowEdge>> = vec![Vec::new(); n];
    let mut has_negative_cost = false;

    for &(u_u32, v_u32, cap, cost) in edges {
        let u = u_u32 as usize;
        let v = v_u32 as usize;
        if u == v || cap == 0.0 {
            continue;
        }
        if cost < 0.0 {
            has_negative_cost = true;
        }
        add_flow_edge(&mut adj, u, v, cap, cost)?;
        if !directed {
            add_flow_edge(&mut adj, v, u, cap, cost)?;
        }
    }

    // Initialize Johnson potentials.
    let mut pi = vec![0.0f64; n];
    if has_negative_cost {
        spfa_potentials(&adj, source, &mut pi)?;
    }

    let mut total_flow = 0.0f64;
    let mut total_cost = 0.0f64;
    let mut dist = vec![f64::INFINITY; n];
    let mut parent_v = vec![usize::MAX; n];
    let mut parent_e = vec![usize::MAX; n];
    let mut heap: BinaryHeap<MinF64> = BinaryHeap::new();

    while total_flow + EPS < max_flow_limit {
        dist.fill(f64::INFINITY);
        parent_v.fill(usize::MAX);
        parent_e.fill(usize::MAX);
        heap.clear();

        *dist.at_mut(source)? = 0.0;
        heap.push(MinF64(0.0, source));

        while let Some(MinF64(d, u)) = heap.pop() {
            if d > *dist.at(u)? + EPS {
                continue;
            }
            let pu = *pi.at(u)?;
            let edges = adj.at(u)?;
            for (ei, e) in edges.iter().enumerate() {
                if e.cap <= EPS {
                    continue;
                }
                let rc = (e.cost + pu - *pi.at(e.to)?).max(0.0);
                let nd = d + rc;
                if nd + EPS < *dist.at(e.to)? {
                    *dist.at_mut(e.to)? = nd;
                    *parent_v.at_mut(e.to)? = u;
                    *parent_e.at_mut(e.to)? = ei;
                    heap.push(MinF64(nd, e.to));
                }
            }
        }

        if !dist.at(sink)?.is_finite() {
            break;
        }

        // Update potentials for all vertices reached in this iteration.
        for v in 0..n {
            let dv = *dist.at(v)?;
            if dv.is_finite() {
                *pi.at_mut(v)? += dv;
            }
        }

        // Compute bottleneck along the augmenting path.
        let mut push = if max_flow_limit.is_finite() {
            (max_flow_limit - total_flow).max(0.0)
        } else {
            f64::INFINITY
        };
        let mut cur = sink;
        let mut path_unit_cost = 0.0f64;
        while cur != source {
            let pv = *parent_v.at(cur)?;
            let pe = *parent_e.at(cur)?;
            let edge = adj.at(pv)?.at(pe)?;
            if edge.cap < push {
                push = edge.cap;
            }
            path_unit_cost += edge.cost;
            cur = pv;
        }

        if push <= EPS || !push.is_finite() {
            break;
        }

        // Augment flow along path.
        cur = sink;
        while cur != source {
            let pv = *parent_v.at(cur)?;
            let pe = *parent_e.at(cur)?;
            let rev_idx = adj.at(pv)?.at(pe)?.rev;
            adj.at_mut(pv)?.at_mut(pe)?.cap -= push;
            adj.at_mut(cur)?.at_mut(rev_idx)?.cap += push;
            cur = pv;
        }

        total_flow += push;
        total_cost += push * path_unit_cost;
    }

    // Aggregate net positive flows per directed pair.
    let mut agg: HashMap<(u32, u32), f64> = HashMap::new();
    for (u, edges) in adj.iter().enumerate() {
        for e in edges {
            if e.is_forward {
                let used = e.orig_cap - e.cap;
                if used > EPS {
                    *agg.entry((u as u32, e.to as u32)).or_insert(0.0) += used;
                }
            }
        }
    }

    // For undirected graphs cancel opposing flows on (u,v) and (v,u).
    let mut flows: Vec<(u32, u32, f64)> = Vec::with_capacity(agg.len());
    if directed {
        for ((u, v), f) in agg {
            if f > EPS {
                flows.push((u, v, f));
            }
        }
    } else {
        let mut seen = HashMap::new();
        for ((u, v), f) in agg {
            let (a, b, signed) = if u < v { (u, v, f) } else { (v, u, -f) };
            *seen.entry((a, b)).or_insert(0.0) += signed;
        }
        for ((a, b), net) in seen {
            if net > EPS {
                flows.push((a, b, net));
            } else if net < -EPS {
                flows.push((b, a, -net));
            }
        }
    }
    flows.sort_unstable_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));

    Ok((total_flow, total_cost, flows))
}

fn add_flow_edge(
    adj: &mut [Vec<FlowEdge>],
    u: usize,
    v: usize,
    cap: f64,
    cost: f64,
) -> Result<(), Fault> {
    let fwd_idx = adj.at(u)?.len();
    let rev_idx = adj.at(v)?.len();
    adj.at_mut(u)?.push(FlowEdge {
        to: v,
        rev: rev_idx,
        cap,
        cost,
        orig_cap: cap,
        is_forward: true,
    });
    adj.at_mut(v)?.push(FlowEdge {
        to: u,
        rev: fwd_idx,
        cap: 0.0,
        cost: -cost,
        orig_cap: 0.0,
        is_forward: false,
    });
    Ok(())
}

fn spfa_potentials(adj: &[Vec<FlowEdge>], source: usize, pi: &mut [f64]) -> Result<(), Fault> {
    let n = adj.len();
    pi.fill(f64::INFINITY);
    let mut in_queue = vec![false; n];
    let mut relax_count = vec![0usize; n];
    let mut queue: VecDeque<usize> = VecDeque::with_capacity(n);

    *pi.at_mut(source)? = 0.0;
    *in_queue.at_mut(source)? = true;
    queue.push_back(source);

    while let Some(u) = queue.pop_front() {
        *in_queue.at_mut(u)? = false;
        let pu = *pi.at(u)?;
        for e in adj.at(u)? {
            if e.cap <= EPS {
                continue;
            }
            let cand = pu + e.cost;
            if cand + EPS < *pi.at(e.to)? {
                *pi.at_mut(e.to)? = cand;
                if !*in_queue.at(e.to)? {
                    let cnt = relax_count.at_mut(e.to)?;
                    *cnt += 1;
                    if *cnt > n {
                        return Err(Fault::NEGATIVE_CYCLE);
                    }
                    *in_queue.at_mut(e.to)? = true;
                    queue.push_back(e.to);
                }
            }
        }
    }

    // Set unreachable vertices to 0.0 potential so finite arithmetic stays valid.
    for p in pi.iter_mut() {
        if !p.is_finite() {
            *p = 0.0;
        }
    }
    Ok(())
}

/// Global minimum cut of an undirected graph via the Stoer–Wagner algorithm.
///
/// Returns `(cut_value, side_a_indices)`.
/// Errors: `directed_unsupported`, `too_few_vertices` (`n < 2`), `negative_weight`.
pub fn stoer_wagner(g: &Graph) -> Result<(f64, Vec<u32>), Fault> {
    if g.is_directed() {
        return Err(Fault::DIRECTED_UNSUPPORTED);
    }
    let n = g.vertex_count();
    if n < 2 {
        return Err(Fault("too_few_vertices"));
    }
    g.require_non_negative_weights()?;

    // Build loopless symmetric adjacency with summed parallel edge weights.
    let mut adj: Vec<HashMap<usize, f64>> = vec![HashMap::new(); n];
    let raw = g.stored();
    for u in 0..n {
        for (v, w) in raw.arcs(u) {
            if u == v || w == 0.0 {
                continue;
            }
            *adj.at_mut(u)?.entry(v).or_insert(0.0) += w;
            *adj.at_mut(v)?.entry(u).or_insert(0.0) += w;
        }
    }

    let mut active = vec![true; n];
    let mut active_count = n;
    let mut members: Vec<Vec<u32>> = (0..n).map(|v| vec![v as u32]).collect();

    let mut best_cut = f64::INFINITY;
    let mut best_side: Vec<u32> = Vec::new();

    let mut in_a = vec![false; n];
    let mut key = vec![0.0f64; n];
    let mut heap: BinaryHeap<MaxF64> = BinaryHeap::with_capacity(n);

    while active_count > 1 {
        in_a.fill(false);
        key.fill(0.0);
        heap.clear();

        // Pick first active vertex as phase seed.
        let Some(start) = active.iter().position(|&a| a) else {
            break;
        };

        // Push all active vertices with initial key 0.0 (start gets +inf so it pops first).
        for (v, &is_act) in active.iter().enumerate() {
            if is_act {
                let k = if v == start { f64::INFINITY } else { 0.0 };
                *key.at_mut(v)? = k;
                heap.push(MaxF64(k, v));
            }
        }

        let mut prev = start;
        let mut last = start;
        let mut last_weight = 0.0;
        let mut added = 0usize;

        while added < active_count {
            let Some(MaxF64(w_popped, v)) = heap.pop() else {
                break;
            };
            if *in_a.at(v)? || !*active.at(v)? {
                continue;
            }
            if w_popped != *key.at(v)? {
                continue;
            }

            *in_a.at_mut(v)? = true;
            prev = last;
            last = v;
            last_weight = if added == 0 { 0.0 } else { w_popped };
            added += 1;

            for (&u, &ew) in adj.at(v)? {
                if *active.at(u)? && !*in_a.at(u)? {
                    let ku = key.at_mut(u)?;
                    *ku += ew;
                    let nk = *ku;
                    heap.push(MaxF64(nk, u));
                }
            }
        }

        if last_weight < best_cut {
            best_cut = last_weight;
            best_side = members.at(last)?.clone();
            if best_cut == 0.0 {
                break;
            }
        }

        // Contract `last` into `prev`.
        let merged_members = std::mem::take(members.at_mut(last)?);
        members.at_mut(prev)?.extend(merged_members);
        *active.at_mut(last)? = false;
        active_count -= 1;

        let last_edges = std::mem::take(adj.at_mut(last)?);
        for (u, ew) in last_edges {
            adj.at_mut(u)?.remove(&last);
            if u != prev && *active.at(u)? {
                *adj.at_mut(prev)?.entry(u).or_insert(0.0) += ew;
                *adj.at_mut(u)?.entry(prev).or_insert(0.0) += ew;
            }
        }
    }

    best_side.sort_unstable();
    Ok((best_cut, best_side))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn min_cost_max_flow_picks_cheaper_route_first() {
        // 0 -> 1 (cap 3, cost 1), 1 -> 3 (cap 3, cost 1)  => total cost 2/unit
        // 0 -> 2 (cap 2, cost 5), 2 -> 3 (cap 2, cost 5)  => total cost 10/unit
        let edges = vec![
            (0, 1, 3.0, 1.0),
            (0, 2, 2.0, 5.0),
            (1, 3, 3.0, 1.0),
            (2, 3, 2.0, 5.0),
        ];

        // Full max flow = 5, cost = 3*2 + 2*10 = 26
        let (f, c, flows) = min_cost_max_flow(4, true, &edges, 0, 3, f64::INFINITY).unwrap();
        assert!((f - 5.0).abs() < 1e-9);
        assert!((c - 26.0).abs() < 1e-9);
        assert_eq!(flows.len(), 4);

        // Demand-capped flow = 4 => 3 on cheap path + 1 on expensive path => cost = 16
        let (f2, c2, _) = min_cost_max_flow(4, true, &edges, 0, 3, 4.0).unwrap();
        assert!((f2 - 4.0).abs() < 1e-9);
        assert!((c2 - 16.0).abs() < 1e-9);
    }

    #[test]
    fn stoer_wagner_finds_exact_global_min_cut() {
        // Classic two K4 cliques (weights 5) joined by a single bridge of weight 2
        let mut edges = Vec::new();
        for u in 0u32..4 {
            for v in (u + 1)..4 {
                edges.push((u, v, 5.0));
            }
        }
        for u in 4u32..8 {
            for v in (u + 1)..8 {
                edges.push((u, v, 5.0));
            }
        }
        edges.push((3, 4, 2.0));
        let g = graph(8, false, &edges);
        let (cut, side) = stoer_wagner(&g).unwrap();
        assert!((cut - 2.0).abs() < 1e-9);
        assert!(side == vec![0, 1, 2, 3] || side == vec![4, 5, 6, 7]);
    }
}
