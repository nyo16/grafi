//! Error replies and panic-free indexing.

/// An `{:error, atom}` reply, named by its atom. The names are the igraph
/// NIF's (`c_src/grafi_nif.cpp`), so both native engines report the same
/// reasons.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fault(pub &'static str);

impl Fault {
    pub const INVALID_CSR: Fault = Fault("invalid_csr");
    pub const NEGATIVE_WEIGHT: Fault = Fault("negative_weight");
    pub const NON_POSITIVE_WEIGHT: Fault = Fault("non_positive_weight");
    pub const DIRECTED_UNSUPPORTED: Fault = Fault("directed_unsupported");
    pub const OUT_OF_BOUNDS: Fault = Fault("out_of_bounds");
    pub const HAS_CYCLE: Fault = Fault("has_cycle");
    pub const NEGATIVE_CYCLE: Fault = Fault("negative_cycle");
    pub const MIXED_DIRECTEDNESS: Fault = Fault("mixed_directedness");
    pub const NO_ISOMORPHISM: Fault = Fault("no_isomorphism");
    pub const TIMEOUT: Fault = Fault("timeout");
    /// Betweenness only: two vertices are joined by more shortest paths than
    /// an `f64` can count (above 1.8e308, e.g. corner to corner of a
    /// 520 x 520 grid), so no score can be given. Not an igraph atom; the
    /// Elixir engine raises `ArithmeticError` on the same overflow.
    pub const PATH_COUNT_OVERFLOW: Fault = Fault("path_count_overflow");
    /// A broken internal invariant: an index outside an array this crate
    /// built. Unreachable on a validated CSR; reported instead of panicking.
    pub const INTERNAL: Fault = Fault("unknown_nif_error");
}

/// `slice[i]` as a `Result`, so algorithm code propagates an impossible
/// index with `?` rather than panicking (the crate denies
/// `clippy::indexing_slicing`). The check is the one `[]` performs.
pub trait At<T> {
    fn at(&self, i: usize) -> Result<&T, Fault>;
    fn at_mut(&mut self, i: usize) -> Result<&mut T, Fault>;
}

impl<T> At<T> for [T] {
    #[inline]
    fn at(&self, i: usize) -> Result<&T, Fault> {
        self.get(i).ok_or(Fault::INTERNAL)
    }

    #[inline]
    fn at_mut(&mut self, i: usize) -> Result<&mut T, Fault> {
        self.get_mut(i).ok_or(Fault::INTERNAL)
    }
}
