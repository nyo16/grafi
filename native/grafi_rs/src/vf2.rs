//! Iterative, deadline-bounded VF2-style (sub)graph isomorphism on the CSR.
//!
//! Semantics match Grafi's Elixir engine (`Grafi.Algo.Isomorphism`):
//!
//! - Parallel edges collapse into a single adjacency.
//! - A pattern self-loop maps only onto a host self-loop (and for full
//!   isomorphism, self-loop presence must match both ways).
//! - Sub-isomorphism is non-induced (monomorphism): every pattern edge must
//!   map onto a host edge, while extra host edges between matched vertices
//!   are allowed.
//! - Counting counts distinct mappings, so pattern automorphisms count
//!   separately (e.g., a triangle into K3 yields 6).
//!
//! The search is completely iterative (explicit cursor stack, zero recursion,
//! zero heap allocations in the search loop) and checks a monotonic deadline
//! every 1024 steps.

use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::collections::VecDeque;
use std::time::{Duration, Instant};

/// Mirrors `@max_timeout` in `Grafi.Algo.Isomorphism` and `kMaxVf2TimeoutMs`
/// in `c_src/grafi_nif.cpp`. A timeout of 0 or above this value disables the
/// deadline.
const MAX_TIMEOUT_MS: i64 = 0xFFFF_FFFF;

/// Maximum vertex count for building an O(1) bitset adjacency matrix
/// (~512 KiB at 2048 vertices). Larger graphs use binary search on sorted rows.
const BITMATRIX_LIMIT: usize = 2048;

/// Colour refinement seed BFS depth and density cutoff (mirrors
/// `Grafi.Algo.Isomorphism`).
const PROFILE_DEPTH: usize = 3;
const PROFILE_MAX_MEAN_DEGREE: usize = 16;
const REFINE_ROUNDS_PER_BIT: usize = 2;

/// Monotonic deadline tracker checked periodically during preprocessing and
/// search.
struct Budget {
    deadline: Option<Instant>,
    tick: u32,
}

impl Budget {
    fn new(timeout_ms: i64) -> Self {
        let deadline = if timeout_ms > 0 && timeout_ms <= MAX_TIMEOUT_MS {
            Instant::now().checked_add(Duration::from_millis(timeout_ms as u64))
        } else {
            None
        };
        Self { deadline, tick: 0 }
    }

    #[inline]
    fn check(&mut self) -> Result<(), Fault> {
        if let Some(deadline) = self.deadline {
            self.tick = self.tick.wrapping_add(1);
            if (self.tick & 1023) == 0 && Instant::now() >= deadline {
                return Err(Fault::TIMEOUT);
            }
        }
        Ok(())
    }

    #[inline]
    fn check_now(&self) -> Result<(), Fault> {
        if let Some(deadline) = self.deadline {
            if Instant::now() >= deadline {
                return Err(Fault::TIMEOUT);
            }
        }
        Ok(())
    }
}

/// Optional packed bitset adjacency matrix for O(1) edge membership tests.
struct BitMatrix {
    words_per_row: usize,
    bits: Vec<u64>,
}

impl BitMatrix {
    fn build(n: usize, offsets: &[usize], targets: &[u32]) -> Result<Option<Self>, Fault> {
        if n == 0 || n > BITMATRIX_LIMIT {
            return Ok(None);
        }
        let words_per_row = n.div_ceil(64);
        let mut bits = vec![0u64; n * words_per_row];
        for u in 0..n {
            let start = *offsets.at(u)?;
            let end = *offsets.at(u + 1)?;
            let row = targets.get(start..end).ok_or(Fault::INTERNAL)?;
            let row_base = u * words_per_row;
            for &v in row {
                let v_idx = v as usize;
                let word = bits.at_mut(row_base + (v_idx >> 6))?;
                *word |= 1u64 << (v_idx & 63);
            }
        }
        Ok(Some(Self {
            words_per_row,
            bits,
        }))
    }

    #[inline]
    fn has(&self, u: usize, v: usize) -> bool {
        let idx = u * self.words_per_row + (v >> 6);
        self.bits
            .get(idx)
            .is_some_and(|&word| (word & (1u64 << (v & 63))) != 0)
    }
}

/// Simple projection of a CSR [`Graph`]: parallel edges deduplicated,
/// self-loops separated into `has_loop`, and proper neighbors sorted.
struct SimpleGraph {
    n: usize,
    directed: bool,
    out_offsets: Vec<usize>,
    out_targets: Vec<u32>,
    /// Empty for undirected graphs (mirrors `out_*`).
    in_offsets: Vec<usize>,
    in_targets: Vec<u32>,
    has_loop: Vec<bool>,
    edge_count: usize,
    loop_count: usize,
    out_bits: Option<BitMatrix>,
}

impl SimpleGraph {
    fn from_graph(g: &Graph, budget: &mut Budget) -> Result<Self, Fault> {
        let n = g.vertex_count();
        let directed = g.is_directed();
        let raw_out = g.outgoing()?;
        let simple_out = raw_out.simple();

        let mut out_offsets = Vec::with_capacity(n + 1);
        let mut out_targets = Vec::with_capacity(simple_out.arc_count());
        let mut has_loop = vec![false; n];
        let mut loop_count = 0usize;
        out_offsets.push(0);

        for u in 0..n {
            budget.check()?;
            for &v in simple_out.neighbors(u) {
                if v as usize == u {
                    *has_loop.at_mut(u)? = true;
                    loop_count += 1;
                } else {
                    out_targets.push(v);
                }
            }
            out_offsets.push(out_targets.len());
        }

        let (in_offsets, in_targets) = if directed {
            let mut offsets = vec![0usize; n + 1];
            for &v in &out_targets {
                *offsets.at_mut(v as usize + 1)? += 1;
            }
            let mut total = 0;
            for slot in &mut offsets {
                total += *slot;
                *slot = total;
            }
            let mut cursor = offsets.clone();
            let mut targets = vec![0u32; out_targets.len()];
            for u in 0..n {
                budget.check()?;
                let start = *out_offsets.at(u)?;
                let end = *out_offsets.at(u + 1)?;
                let row = out_targets.get(start..end).ok_or(Fault::INTERNAL)?;
                for &v in row {
                    let slot = cursor.at_mut(v as usize)?;
                    let pos = *slot;
                    *slot += 1;
                    *targets.at_mut(pos)? = u as u32;
                }
            }
            (offsets, targets)
        } else {
            (Vec::new(), Vec::new())
        };

        let edge_count = if directed {
            out_targets.len()
        } else {
            out_targets.len() / 2
        };

        let out_bits = BitMatrix::build(n, &out_offsets, &out_targets)?;

        Ok(Self {
            n,
            directed,
            out_offsets,
            out_targets,
            in_offsets,
            in_targets,
            has_loop,
            edge_count,
            loop_count,
            out_bits,
        })
    }

    #[inline]
    fn out_neighbors(&self, u: usize) -> &[u32] {
        match (self.out_offsets.get(u), self.out_offsets.get(u + 1)) {
            (Some(&s), Some(&e)) => self.out_targets.get(s..e).unwrap_or(&[]),
            _ => &[],
        }
    }

    #[inline]
    fn in_neighbors(&self, u: usize) -> &[u32] {
        if !self.directed {
            return self.out_neighbors(u);
        }
        match (self.in_offsets.get(u), self.in_offsets.get(u + 1)) {
            (Some(&s), Some(&e)) => self.in_targets.get(s..e).unwrap_or(&[]),
            _ => &[],
        }
    }

    #[inline]
    fn out_deg(&self, u: usize) -> usize {
        self.out_neighbors(u).len()
    }

    #[inline]
    fn in_deg(&self, u: usize) -> usize {
        self.in_neighbors(u).len()
    }

    #[inline]
    fn has_loop(&self, u: usize) -> bool {
        self.has_loop.get(u).copied().unwrap_or(false)
    }

    #[inline]
    fn has_out_arc(&self, u: usize, v: usize) -> bool {
        if let Some(ref bits) = self.out_bits {
            bits.has(u, v)
        } else {
            u32::try_from(v).is_ok_and(|v32| self.out_neighbors(u).binary_search(&v32).is_ok())
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Dir {
    Out,
    In,
}

/// One step in the precomputed pattern search order.
struct Step {
    pat_v: u32,
    /// `(parent_depth, edge_direction_from_parent_to_pat_v)`.
    parent: Option<(usize, Dir)>,
    /// Depths `< d` of earlier pattern vertices `u` with edge `pat_v -> u`.
    back_out: Vec<usize>,
    /// Directed only: depths `< d` of earlier pattern vertices `u` with edge `u -> pat_v`.
    back_in: Vec<usize>,
    has_loop: bool,
    out_deg: usize,
    in_deg: usize,
    color: u32,
}

enum SearchMode {
    FindOne,
    Count,
}

enum SearchOutcome {
    Found(Vec<u32>),
    NotFound,
    Count(u64),
}

// ── Public entry points ─────────────────────────────────────────────────

pub fn is_isomorphic(g1: &Graph, g2: &Graph, timeout_ms: i64) -> Result<bool, Fault> {
    Ok(find_isomorphism(g1, g2, timeout_ms)?.is_some())
}

pub fn isomorphism(g1: &Graph, g2: &Graph, timeout_ms: i64) -> Result<Vec<u32>, Fault> {
    find_isomorphism(g1, g2, timeout_ms)?.ok_or(Fault::NO_ISOMORPHISM)
}

pub fn is_subisomorphic(host: &Graph, pattern: &Graph, timeout_ms: i64) -> Result<bool, Fault> {
    Ok(find_subisomorphism(host, pattern, timeout_ms)?.is_some())
}

/// Returns `map12` of length `|V(host)|`: entry `h` is the pattern vertex
/// mapped onto host vertex `h`, or `-1` if `h` is unmatched.
pub fn subgraph_isomorphism(
    host: &Graph,
    pattern: &Graph,
    timeout_ms: i64,
) -> Result<Vec<i64>, Fault> {
    let pat_to_host =
        find_subisomorphism(host, pattern, timeout_ms)?.ok_or(Fault::NO_ISOMORPHISM)?;
    let mut host_to_pat = vec![-1i64; host.vertex_count()];
    for (p, &h) in pat_to_host.iter().enumerate() {
        *host_to_pat.at_mut(h as usize)? = p as i64;
    }
    Ok(host_to_pat)
}

pub fn count_subisomorphisms(host: &Graph, pattern: &Graph, timeout_ms: i64) -> Result<u64, Fault> {
    if host.is_directed() != pattern.is_directed() {
        return Err(Fault::MIXED_DIRECTEDNESS);
    }
    let n_pat = pattern.vertex_count();
    let n_host = host.vertex_count();
    if n_pat == 0 {
        return Ok(1);
    }
    if n_pat > n_host {
        return Ok(0);
    }

    let mut budget = Budget::new(timeout_ms);
    let s_host = SimpleGraph::from_graph(host, &mut budget)?;
    let s_pat = SimpleGraph::from_graph(pattern, &mut budget)?;
    if s_pat.edge_count > s_host.edge_count || s_pat.loop_count > s_host.loop_count {
        return Ok(0);
    }

    let steps = build_search_order(&s_pat, None, &[])?;
    let all_host: Vec<u32> = (0..n_host as u32).collect();
    match search(
        &s_host,
        &steps,
        false,
        &[],
        &[],
        &all_host,
        SearchMode::Count,
        &mut budget,
    )? {
        SearchOutcome::Count(c) => Ok(c),
        _ => Err(Fault::INTERNAL),
    }
}

// ── Full isomorphism & sub-isomorphism drivers ──────────────────────────

fn find_isomorphism(g1: &Graph, g2: &Graph, timeout_ms: i64) -> Result<Option<Vec<u32>>, Fault> {
    if g1.is_directed() != g2.is_directed() {
        return Err(Fault::MIXED_DIRECTEDNESS);
    }
    let n = g1.vertex_count();
    if n != g2.vertex_count() {
        return Ok(None);
    }
    if n == 0 {
        return Ok(Some(Vec::new()));
    }

    let mut budget = Budget::new(timeout_ms);
    let s1 = SimpleGraph::from_graph(g1, &mut budget)?;
    let s2 = SimpleGraph::from_graph(g2, &mut budget)?;

    if s1.edge_count != s2.edge_count || s1.loop_count != s2.loop_count {
        return Ok(None);
    }

    let Some((c1, c2, n_classes)) = colour_refine(&s1, &s2, &mut budget)? else {
        return Ok(None);
    };

    let mut class_sizes = vec![0usize; n_classes];
    for &c in &c1 {
        *class_sizes.at_mut(c as usize)? += 1;
    }

    let mut host_classes: Vec<Vec<u32>> = vec![Vec::new(); n_classes];
    for (v, &c) in c2.iter().enumerate() {
        host_classes.at_mut(c as usize)?.push(v as u32);
    }

    let steps = build_search_order(&s1, Some(&c1), &class_sizes)?;
    match search(
        &s2,
        &steps,
        true,
        &c2,
        &host_classes,
        &[],
        SearchMode::FindOne,
        &mut budget,
    )? {
        SearchOutcome::Found(mapping) => Ok(Some(mapping)),
        SearchOutcome::NotFound => Ok(None),
        SearchOutcome::Count(_) => Err(Fault::INTERNAL),
    }
}

fn find_subisomorphism(
    host: &Graph,
    pattern: &Graph,
    timeout_ms: i64,
) -> Result<Option<Vec<u32>>, Fault> {
    if host.is_directed() != pattern.is_directed() {
        return Err(Fault::MIXED_DIRECTEDNESS);
    }
    let n_pat = pattern.vertex_count();
    let n_host = host.vertex_count();
    if n_pat == 0 {
        return Ok(Some(Vec::new()));
    }
    if n_pat > n_host {
        return Ok(None);
    }

    let mut budget = Budget::new(timeout_ms);
    let s_host = SimpleGraph::from_graph(host, &mut budget)?;
    let s_pat = SimpleGraph::from_graph(pattern, &mut budget)?;
    if s_pat.edge_count > s_host.edge_count || s_pat.loop_count > s_host.loop_count {
        return Ok(None);
    }

    let steps = build_search_order(&s_pat, None, &[])?;
    let all_host: Vec<u32> = (0..n_host as u32).collect();
    match search(
        &s_host,
        &steps,
        false,
        &[],
        &[],
        &all_host,
        SearchMode::FindOne,
        &mut budget,
    )? {
        SearchOutcome::Found(mapping) => Ok(Some(mapping)),
        SearchOutcome::NotFound => Ok(None),
        SearchOutcome::Count(_) => Err(Fault::INTERNAL),
    }
}

// ── 1-WL Colour refinement (full isomorphism) ───────────────────────────

type Refinement = (Vec<u32>, Vec<u32>, usize);

/// Joint 1-dimensional Weisfeiler–Leman colour refinement on `g1` and `g2`.
///
/// Returns `Ok(None)` as soon as the colour histograms differ (ruling out any
/// isomorphism), or `Ok(Some((c1, c2, n_classes)))`.
fn colour_refine(
    g1: &SimpleGraph,
    g2: &SimpleGraph,
    budget: &mut Budget,
) -> Result<Option<Refinement>, Fault> {
    let n = g1.n;
    let depth = profile_depth(g1);

    let seed1 = seed_signatures(g1, depth, budget)?;
    let seed2 = seed_signatures(g2, depth, budget)?;
    let (mut c1, mut c2, mut n_classes) = intern_signatures(&seed1, &seed2)?;

    let bit_len = (usize::BITS - n.leading_zeros()).max(1) as usize;
    let max_rounds = REFINE_ROUNDS_PER_BIT * bit_len;

    let mut hist1 = vec![0usize; n.max(1)];
    let mut hist2 = vec![0usize; n.max(1)];

    for _ in 0..=max_rounds {
        budget.check_now()?;
        if !same_histogram(&c1, &c2, n_classes, &mut hist1, &mut hist2)? {
            return Ok(None);
        }
        if n_classes == n {
            // Every vertex has a unique colour: no further split possible.
            return Ok(Some((c1, c2, n_classes)));
        }

        let sig1 = round_signatures(g1, &c1, budget)?;
        let sig2 = round_signatures(g2, &c2, budget)?;
        let (next1, next2, next_classes) = intern_signatures(&sig1, &sig2)?;
        if next_classes == n_classes {
            return Ok(Some((c1, c2, n_classes)));
        }
        c1 = next1;
        c2 = next2;
        n_classes = next_classes;
    }

    if !same_histogram(&c1, &c2, n_classes, &mut hist1, &mut hist2)? {
        return Ok(None);
    }
    Ok(Some((c1, c2, n_classes)))
}

fn profile_depth(g: &SimpleGraph) -> usize {
    let mut sum = 0usize;
    let mut sum_sq = 0usize;
    for v in 0..g.n {
        let d = g.out_deg(v) + g.in_deg(v);
        sum = sum.saturating_add(d);
        sum_sq = sum_sq.saturating_add(d.saturating_mul(d));
    }
    if sum_sq > PROFILE_MAX_MEAN_DEGREE.saturating_mul(sum) {
        0
    } else {
        PROFILE_DEPTH
    }
}

type SeedSig = (usize, usize, bool, [u32; PROFILE_DEPTH]);

fn seed_signatures(
    g: &SimpleGraph,
    depth: usize,
    budget: &mut Budget,
) -> Result<Vec<SeedSig>, Fault> {
    let n = g.n;
    let mut sigs = Vec::with_capacity(n);
    let mut seen = if depth > 0 { vec![0u32; n] } else { Vec::new() };
    let mut frontier: Vec<usize> = Vec::new();
    let mut next_frontier: Vec<usize> = Vec::new();
    let mut stamp = 0u32;

    for v in 0..n {
        budget.check()?;
        let mut profile = [0u32; PROFILE_DEPTH];
        if depth > 0 {
            stamp += 1;
            *seen.at_mut(v)? = stamp;
            frontier.clear();
            frontier.push(v);

            for layer in 0..depth {
                next_frontier.clear();
                for &u in &frontier {
                    for &nbr in g.out_neighbors(u) {
                        let idx = nbr as usize;
                        let slot = seen.at_mut(idx)?;
                        if *slot != stamp {
                            *slot = stamp;
                            next_frontier.push(idx);
                        }
                    }
                    if g.directed {
                        for &nbr in g.in_neighbors(u) {
                            let idx = nbr as usize;
                            let slot = seen.at_mut(idx)?;
                            if *slot != stamp {
                                *slot = stamp;
                                next_frontier.push(idx);
                            }
                        }
                    }
                }
                *profile.at_mut(layer)? = next_frontier.len() as u32;
                std::mem::swap(&mut frontier, &mut next_frontier);
                if frontier.is_empty() {
                    break;
                }
            }
        }
        sigs.push((g.out_deg(v), g.in_deg(v), g.has_loop(v), profile));
    }

    Ok(sigs)
}

type RoundSig = (u32, Vec<u32>, Vec<u32>);

fn round_signatures(
    g: &SimpleGraph,
    colors: &[u32],
    budget: &mut Budget,
) -> Result<Vec<RoundSig>, Fault> {
    let mut sigs = Vec::with_capacity(g.n);
    for v in 0..g.n {
        budget.check()?;
        let mut out_c: Vec<u32> = Vec::with_capacity(g.out_deg(v));
        for &u in g.out_neighbors(v) {
            out_c.push(*colors.at(u as usize)?);
        }
        out_c.sort_unstable();

        let mut in_c = if g.directed {
            let mut buf = Vec::with_capacity(g.in_deg(v));
            for &u in g.in_neighbors(v) {
                buf.push(*colors.at(u as usize)?);
            }
            buf.sort_unstable();
            buf
        } else {
            Vec::new()
        };
        in_c.shrink_to_fit();

        sigs.push((*colors.at(v)?, out_c, in_c));
    }
    Ok(sigs)
}

/// Maps signatures from both graphs jointly onto compact colour ids `0..k-1`.
fn intern_signatures<T: Ord>(s1: &[T], s2: &[T]) -> Result<(Vec<u32>, Vec<u32>, usize), Fault> {
    let n = s1.len();
    let mut order: Vec<(bool, usize)> = Vec::with_capacity(2 * n);
    for i in 0..n {
        order.push((false, i));
        order.push((true, i));
    }
    let key = |&(is_second, idx): &(bool, usize)| -> Option<&T> {
        if is_second {
            s2.get(idx)
        } else {
            s1.get(idx)
        }
    };
    order.sort_by(|a, b| key(a).cmp(&key(b)));

    let mut c1 = vec![0u32; n];
    let mut c2 = vec![0u32; n];
    let mut cur_id = 0u32;
    let mut prev: Option<&T> = None;

    for &(is_second, idx) in &order {
        let sig = if is_second { s2.at(idx)? } else { s1.at(idx)? };
        if let Some(p) = prev {
            if p != sig {
                cur_id += 1;
            }
        }
        prev = Some(sig);
        if is_second {
            *c2.at_mut(idx)? = cur_id;
        } else {
            *c1.at_mut(idx)? = cur_id;
        }
    }

    let n_classes = if order.is_empty() {
        0
    } else {
        cur_id as usize + 1
    };
    Ok((c1, c2, n_classes))
}

fn same_histogram(
    c1: &[u32],
    c2: &[u32],
    n_classes: usize,
    hist1: &mut Vec<usize>,
    hist2: &mut Vec<usize>,
) -> Result<bool, Fault> {
    if hist1.len() < n_classes {
        hist1.resize(n_classes, 0);
        hist2.resize(n_classes, 0);
    }
    for slot in hist1.get_mut(0..n_classes).ok_or(Fault::INTERNAL)? {
        *slot = 0;
    }
    for slot in hist2.get_mut(0..n_classes).ok_or(Fault::INTERNAL)? {
        *slot = 0;
    }
    for &c in c1 {
        *hist1.at_mut(c as usize)? += 1;
    }
    for &c in c2 {
        *hist2.at_mut(c as usize)? += 1;
    }
    Ok(hist1.get(0..n_classes) == hist2.get(0..n_classes))
}

// ── Search order ────────────────────────────────────────────────────────

/// Builds a BFS search order across components of `pat`, prioritising the
/// most constrained vertices (smallest colour class, loop presence, highest
/// degree).
fn build_search_order(
    pat: &SimpleGraph,
    pat_colors: Option<&[u32]>,
    class_sizes: &[usize],
) -> Result<Vec<Step>, Fault> {
    let n = pat.n;
    let rank_key = |v: usize| -> Result<(usize, bool, std::cmp::Reverse<usize>, usize), Fault> {
        let cls_sz = match pat_colors {
            Some(colors) => *class_sizes.at(*colors.at(v)? as usize)?,
            None => 0,
        };
        let deg = pat.out_deg(v) + pat.in_deg(v);
        // Prefer smaller class size, self-loop vertices (false < true), higher degree.
        Ok((cls_sz, !pat.has_loop(v), std::cmp::Reverse(deg), v))
    };

    let mut ranked: Vec<usize> = (0..n).collect();
    let mut keys = Vec::with_capacity(n);
    for v in 0..n {
        keys.push(rank_key(v)?);
    }
    ranked.sort_by_key(|&v| keys.get(v).copied());

    let mut seen = vec![false; n];
    let mut order: Vec<(usize, Option<(usize, Dir)>)> = Vec::with_capacity(n);
    let mut queue: VecDeque<(usize, Option<(usize, Dir)>)> = VecDeque::new();
    let mut next_buf: Vec<(usize, Dir)> = Vec::new();

    for &root in &ranked {
        if *seen.at(root)? {
            continue;
        }
        *seen.at_mut(root)? = true;
        queue.push_back((root, None));

        while let Some((v, parent_vertex)) = queue.pop_front() {
            order.push((v, parent_vertex));
            next_buf.clear();

            for &u in pat.out_neighbors(v) {
                let idx = u as usize;
                if !*seen.at(idx)? {
                    *seen.at_mut(idx)? = true;
                    next_buf.push((idx, Dir::Out));
                }
            }
            if pat.directed {
                for &u in pat.in_neighbors(v) {
                    let idx = u as usize;
                    if !*seen.at(idx)? {
                        *seen.at_mut(idx)? = true;
                        next_buf.push((idx, Dir::In));
                    }
                }
            }

            next_buf.sort_by_key(|&(u, _)| keys.get(u).copied());
            for &(u, dir) in &next_buf {
                queue.push_back((u, Some((v, dir))));
            }
        }
    }

    let mut depth_of = vec![0usize; n];
    for (d, &(v, _)) in order.iter().enumerate() {
        *depth_of.at_mut(v)? = d;
    }

    let mut steps = Vec::with_capacity(n);
    for (d, &(v, parent_vertex)) in order.iter().enumerate() {
        let parent = match parent_vertex {
            Some((p, dir)) => Some((*depth_of.at(p)?, dir)),
            None => None,
        };

        let mut back_out = Vec::new();
        for &u in pat.out_neighbors(v) {
            let ud = *depth_of.at(u as usize)?;
            if ud < d {
                back_out.push(ud);
            }
        }

        let mut back_in = Vec::new();
        if pat.directed {
            for &u in pat.in_neighbors(v) {
                let ud = *depth_of.at(u as usize)?;
                if ud < d {
                    back_in.push(ud);
                }
            }
        }

        let color = match pat_colors {
            Some(colors) => *colors.at(v)?,
            None => 0,
        };

        steps.push(Step {
            pat_v: v as u32,
            parent,
            back_out,
            back_in,
            has_loop: pat.has_loop(v),
            out_deg: pat.out_deg(v),
            in_deg: pat.in_deg(v),
            color,
        });
    }

    Ok(steps)
}

// ── Iterative backtracking search ───────────────────────────────────────

#[allow(clippy::too_many_arguments)]
fn search(
    host: &SimpleGraph,
    steps: &[Step],
    strict: bool,
    host_colors: &[u32],
    host_classes: &[Vec<u32>],
    all_host: &[u32],
    mode: SearchMode,
    budget: &mut Budget,
) -> Result<SearchOutcome, Fault> {
    let n_pat = steps.len();
    let n_host = host.n;

    let mut used = vec![false; n_host];
    // For every host vertex `h`:
    // - `mapped_out_nbrs[h]` = count of currently mapped host vertices `x` with `h -> x`.
    // - `mapped_in_nbrs[h]`  = count of currently mapped host vertices `x` with `x -> h`.
    // For full isomorphism, these give an O(1) induced non-edge check.
    let mut mapped_out_nbrs = vec![0u32; n_host];
    let mut mapped_in_nbrs = if host.directed {
        vec![0u32; n_host]
    } else {
        Vec::new()
    };

    // Explicit search stack: at each depth `0..n_pat`, `cursor[d]` is the next
    // index to try in depth `d`'s candidate slice, and `mapped_host[d]` is the
    // host vertex currently assigned to `steps[d].pat_v`.
    let mut cursor = vec![0usize; n_pat];
    let mut mapped_host = vec![0u32; n_pat];
    let mut depth = 0usize;
    let mut count = 0u64;

    loop {
        budget.check()?;
        let step = steps.at(depth)?;

        let cands: &[u32] = match step.parent {
            Some((p_depth, Dir::Out)) => host.out_neighbors(*mapped_host.at(p_depth)? as usize),
            Some((p_depth, Dir::In)) => host.in_neighbors(*mapped_host.at(p_depth)? as usize),
            None => {
                if strict {
                    host_classes.at(step.color as usize)?.as_slice()
                } else {
                    all_host
                }
            }
        };

        let cur = cursor.at_mut(depth)?;
        let mut chosen: Option<u32> = None;

        while let Some(&h32) = cands.get(*cur) {
            *cur += 1;
            budget.check()?;
            let h = h32 as usize;

            if *used.at(h)? {
                continue;
            }

            if strict {
                if *host_colors.at(h)? != step.color {
                    continue;
                }
                if *mapped_out_nbrs.at(h)? as usize != step.back_out.len() {
                    continue;
                }
                if host.directed && *mapped_in_nbrs.at(h)? as usize != step.back_in.len() {
                    continue;
                }
            } else {
                if host.out_deg(h) < step.out_deg || host.in_deg(h) < step.in_deg {
                    continue;
                }
                if step.has_loop && !host.has_loop(h) {
                    continue;
                }
                if (*mapped_out_nbrs.at(h)? as usize) < step.back_out.len() {
                    continue;
                }
                if host.directed && (*mapped_in_nbrs.at(h)? as usize) < step.back_in.len() {
                    continue;
                }
            }

            let mut ok = true;
            for &ud in &step.back_out {
                let target_h = *mapped_host.at(ud)? as usize;
                if !host.has_out_arc(h, target_h) {
                    ok = false;
                    break;
                }
            }
            if !ok {
                continue;
            }

            if host.directed {
                for &ud in &step.back_in {
                    let source_h = *mapped_host.at(ud)? as usize;
                    if !host.has_out_arc(source_h, h) {
                        ok = false;
                        break;
                    }
                }
                if !ok {
                    continue;
                }
            }

            chosen = Some(h32);
            break;
        }

        if let Some(h32) = chosen {
            *mapped_host.at_mut(depth)? = h32;
            if depth + 1 == n_pat {
                match mode {
                    SearchMode::FindOne => {
                        let mut pat_to_host = vec![0u32; n_pat];
                        for (d, s) in steps.iter().enumerate() {
                            *pat_to_host.at_mut(s.pat_v as usize)? = *mapped_host.at(d)?;
                        }
                        return Ok(SearchOutcome::Found(pat_to_host));
                    }
                    SearchMode::Count => {
                        count = count.saturating_add(1);
                        // Stay at leaf depth to count remaining feasible candidates.
                        continue;
                    }
                }
            }

            // Place `h32` and descend.
            let h = h32 as usize;
            *used.at_mut(h)? = true;
            for &nbr in host.in_neighbors(h) {
                *mapped_out_nbrs.at_mut(nbr as usize)? += 1;
            }
            if host.directed {
                for &nbr in host.out_neighbors(h) {
                    *mapped_in_nbrs.at_mut(nbr as usize)? += 1;
                }
            }
            depth += 1;
            *cursor.at_mut(depth)? = 0;
        } else {
            // Backtrack.
            if depth == 0 {
                break;
            }
            depth -= 1;
            let h = *mapped_host.at(depth)? as usize;
            *used.at_mut(h)? = false;
            for &nbr in host.in_neighbors(h) {
                *mapped_out_nbrs.at_mut(nbr as usize)? -= 1;
            }
            if host.directed {
                for &nbr in host.out_neighbors(h) {
                    *mapped_in_nbrs.at_mut(nbr as usize)? -= 1;
                }
            }
        }
    }

    match mode {
        SearchMode::FindOne => Ok(SearchOutcome::NotFound),
        SearchMode::Count => Ok(SearchOutcome::Count(count)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};
    use petgraph::algo::is_isomorphic as pg_is_isomorphic;
    use petgraph::graph::{DiGraph, UnGraph};

    fn relabel_edges(edges: &[(u32, u32, f64)], perm: &[u32]) -> Vec<(u32, u32, f64)> {
        edges
            .iter()
            .map(|&(u, v, w)| (perm[u as usize], perm[v as usize], w))
            .collect()
    }

    fn verify_iso_mapping(g1: &Graph, g2: &Graph, map12: &[u32]) {
        assert_eq!(map12.len(), g1.vertex_count());
        let mut seen = vec![false; g2.vertex_count()];
        for &j in map12 {
            assert!(!seen[j as usize], "not a bijection");
            seen[j as usize] = true;
        }
        let mut b = Budget::new(0);
        let s1 = SimpleGraph::from_graph(g1, &mut b).unwrap();
        let s2 = SimpleGraph::from_graph(g2, &mut b).unwrap();
        for (u, &mu32) in map12.iter().enumerate().take(s1.n) {
            let mu = mu32 as usize;
            assert_eq!(s1.has_loop(u), s2.has_loop(mu));
            for (v, &mv32) in map12.iter().enumerate().take(s1.n) {
                let mv = mv32 as usize;
                assert_eq!(s1.has_out_arc(u, v), s2.has_out_arc(mu, mv));
            }
        }
    }

    fn verify_subiso_mapping(host: &Graph, pat: &Graph, host_to_pat: &[i64]) {
        assert_eq!(host_to_pat.len(), host.vertex_count());
        let mut pat_to_host = vec![usize::MAX; pat.vertex_count()];
        for (h, &p) in host_to_pat.iter().enumerate() {
            if p != -1 {
                let pu = p as usize;
                assert_eq!(pat_to_host[pu], usize::MAX, "duplicate pattern image");
                pat_to_host[pu] = h;
            }
        }
        assert!(pat_to_host.iter().all(|&h| h != usize::MAX));
        let mut b = Budget::new(0);
        let sh = SimpleGraph::from_graph(host, &mut b).unwrap();
        let sp = SimpleGraph::from_graph(pat, &mut b).unwrap();
        for u in 0..sp.n {
            let hu = pat_to_host[u];
            if sp.has_loop(u) {
                assert!(sh.has_loop(hu));
            }
            for &v in sp.out_neighbors(u) {
                let hv = pat_to_host[v as usize];
                assert!(sh.has_out_arc(hu, hv));
            }
        }
    }

    #[test]
    fn empty_and_singleton_graphs() {
        let e_u = graph(0, false, &[]);
        let e_d = graph(0, true, &[]);
        assert_eq!(is_isomorphic(&e_u, &e_u, 0), Ok(true));
        assert_eq!(isomorphism(&e_u, &e_u, 0), Ok(vec![]));
        assert_eq!(is_subisomorphic(&e_u, &e_u, 0), Ok(true));
        assert_eq!(subgraph_isomorphism(&e_u, &e_u, 0), Ok(vec![]));
        assert_eq!(count_subisomorphisms(&e_u, &e_u, 0), Ok(1));
        assert_eq!(is_isomorphic(&e_u, &e_d, 0), Err(Fault::MIXED_DIRECTEDNESS));
    }

    #[test]
    fn triangle_into_k3_and_path_into_triangle() {
        let k3 = graph(3, false, &[(0, 1, 1.0), (1, 2, 1.0), (2, 0, 1.0)]);
        let p3 = graph(3, false, &[(0, 1, 1.0), (1, 2, 1.0)]);
        assert_eq!(count_subisomorphisms(&k3, &k3, 0), Ok(6));
        assert_eq!(count_subisomorphisms(&k3, &p3, 0), Ok(6));
        assert_eq!(is_subisomorphic(&k3, &p3, 0), Ok(true));
        assert_eq!(is_isomorphic(&k3, &p3, 0), Ok(false));
        let map = subgraph_isomorphism(&k3, &p3, 0).unwrap();
        verify_subiso_mapping(&k3, &p3, &map);
    }

    #[test]
    fn parallel_edges_collapse_and_self_loops_match_elixir_semantics() {
        // Two edges between 0 and 1 vs one edge between 0 and 1: isomorphic under
        // Elixir's simple-projection semantics.
        let multi = graph(2, false, &[(0, 1, 1.0), (0, 1, 5.0)]);
        let simple = graph(2, false, &[(0, 1, 1.0)]);
        assert_eq!(is_isomorphic(&multi, &simple, 0), Ok(true));

        // Self-loop maps only onto a self-loop.
        let with_loop = graph(2, false, &[(0, 1, 1.0), (0, 0, 1.0)]);
        let no_loop = graph(2, false, &[(0, 1, 1.0)]);
        assert_eq!(is_isomorphic(&with_loop, &no_loop, 0), Ok(false));
        assert_eq!(is_subisomorphic(&no_loop, &with_loop, 0), Ok(false));
        assert_eq!(is_subisomorphic(&with_loop, &no_loop, 0), Ok(true));
        assert_eq!(count_subisomorphisms(&with_loop, &with_loop, 0), Ok(1));
        assert_eq!(count_subisomorphisms(&with_loop, &no_loop, 0), Ok(2));
    }

    #[test]
    fn agrees_with_petgraph_on_random_simple_graphs() {
        for seed in 1..=20u64 {
            let n = 10usize;
            let raw = random_edges(n as u32, 18, seed);
            // Strip self-loops and duplicates so petgraph's simple-graph assumptions hold.
            let mut simple_edges: Vec<(u32, u32, f64)> = raw
                .into_iter()
                .filter(|&(u, v, _)| u != v)
                .map(|(u, v, _)| if u < v { (u, v, 1.0) } else { (v, u, 1.0) })
                .collect();
            simple_edges.sort_by_key(|&(u, v, _)| (u, v));
            simple_edges.dedup_by_key(|&mut (u, v, _)| (u, v));

            let g1 = graph(n, false, &simple_edges);
            let perm: Vec<u32> = (0..n as u32).rev().collect();
            let g2_iso = graph(n, false, &relabel_edges(&simple_edges, &perm));

            assert_eq!(is_isomorphic(&g1, &g2_iso, 0), Ok(true));
            let witness = isomorphism(&g1, &g2_iso, 0).unwrap();
            verify_iso_mapping(&g1, &g2_iso, &witness);

            // Compare with a different random graph against petgraph.
            let raw_b = random_edges(n as u32, 18, seed + 100);
            let mut edges_b: Vec<(u32, u32, f64)> = raw_b
                .into_iter()
                .filter(|&(u, v, _)| u != v)
                .map(|(u, v, _)| if u < v { (u, v, 1.0) } else { (v, u, 1.0) })
                .collect();
            edges_b.sort_by_key(|&(u, v, _)| (u, v));
            edges_b.dedup_by_key(|&mut (u, v, _)| (u, v));
            let gb = graph(n, false, &edges_b);

            let mut pg1 = UnGraph::<(), ()>::new_undirected();
            let mut pgb = UnGraph::<(), ()>::new_undirected();
            let n1: Vec<_> = (0..n).map(|_| pg1.add_node(())).collect();
            let nb: Vec<_> = (0..n).map(|_| pgb.add_node(())).collect();
            for &(u, v, _) in &simple_edges {
                pg1.add_edge(n1[u as usize], n1[v as usize], ());
            }
            for &(u, v, _) in &edges_b {
                pgb.add_edge(nb[u as usize], nb[v as usize], ());
            }
            assert_eq!(
                is_isomorphic(&g1, &gb, 0).unwrap(),
                pg_is_isomorphic(&pg1, &pgb)
            );
        }

        // Directed oracle check.
        for seed in 1..=15u64 {
            let n = 10usize;
            let mut edges_a: Vec<(u32, u32, f64)> = random_edges(n as u32, 20, seed + 500)
                .into_iter()
                .filter(|&(u, v, _)| u != v)
                .map(|(u, v, _)| (u, v, 1.0))
                .collect();
            edges_a.sort_by_key(|&(u, v, _)| (u, v));
            edges_a.dedup_by_key(|&mut (u, v, _)| (u, v));

            let mut edges_b: Vec<(u32, u32, f64)> = random_edges(n as u32, 20, seed + 600)
                .into_iter()
                .filter(|&(u, v, _)| u != v)
                .map(|(u, v, _)| (u, v, 1.0))
                .collect();
            edges_b.sort_by_key(|&(u, v, _)| (u, v));
            edges_b.dedup_by_key(|&mut (u, v, _)| (u, v));

            let ga = graph(n, true, &edges_a);
            let gb = graph(n, true, &edges_b);

            let mut pga = DiGraph::<(), ()>::new();
            let mut pgb = DiGraph::<(), ()>::new();
            let na: Vec<_> = (0..n).map(|_| pga.add_node(())).collect();
            let nb: Vec<_> = (0..n).map(|_| pgb.add_node(())).collect();
            for &(u, v, _) in &edges_a {
                pga.add_edge(na[u as usize], na[v as usize], ());
            }
            for &(u, v, _) in &edges_b {
                pgb.add_edge(nb[u as usize], nb[v as usize], ());
            }
            assert_eq!(
                is_isomorphic(&ga, &gb, 0).unwrap(),
                pg_is_isomorphic(&pga, &pgb)
            );
        }
    }

    #[test]
    fn strongly_regular_shrikhande_vs_rook_4x4_are_non_isomorphic() {
        // Both are srg(16, 6, 2, 2): 1-WL cannot split them, so backtracking
        // proves they are non-isomorphic.
        let mut rook = Vec::new();
        let mut shrikhande = Vec::new();
        for x in 0..4i32 {
            for y in 0..4i32 {
                let u = (x * 4 + y) as u32;
                for dx in 0..4i32 {
                    for dy in 0..4i32 {
                        let v = (dx * 4 + dy) as u32;
                        if u >= v {
                            continue;
                        }
                        if x == dx || y == dy {
                            rook.push((u, v, 1.0));
                        }
                        let rx = (dx - x).rem_euclid(4);
                        let ry = (dy - y).rem_euclid(4);
                        if matches!(
                            (rx, ry),
                            (0, 1) | (0, 3) | (1, 0) | (3, 0) | (1, 1) | (3, 3)
                        ) {
                            shrikhande.push((u, v, 1.0));
                        }
                    }
                }
            }
        }
        let g_rook = graph(16, false, &rook);
        let g_shrik = graph(16, false, &shrikhande);
        assert_eq!(is_isomorphic(&g_rook, &g_shrik, 0), Ok(false));
        assert_eq!(
            isomorphism(&g_rook, &g_shrik, 0),
            Err(Fault::NO_ISOMORPHISM)
        );
    }

    #[test]
    fn timeout_fires_on_hard_count_instance() {
        // Counting K12 inside K25 has 25! / 13! > 1e15 mappings: must hit timeout.
        let complete = |n: u32| {
            let mut es = Vec::new();
            for i in 0..n {
                for j in (i + 1)..n {
                    es.push((i, j, 1.0));
                }
            }
            graph(n as usize, false, &es)
        };
        let host = complete(25);
        let pat = complete(12);
        assert_eq!(count_subisomorphisms(&host, &pat, 20), Err(Fault::TIMEOUT));
    }
}
