# Query execution

`../../runtime/execution.zig` owns exact work accounting, cancellation and scope
lifetime. Operators and other Core consumers import that single owner directly.

Owned search begins with a single-owner context. `current()` promotes the full
ancestor chain before publishing a pointer that may be used by joined workers.
Public/manual scopes remain shared by default. `borrowCurrent()` is restricted
to synchronous loops without callbacks, allocation or pointer publication.

stream.zig provides synchronous borrowed candidate blocks and
block_union.zig for arbitrary-arity term/grouped execution. Consumers must finish
using decoded slices before the producer advances their owning iterators.
Score demand is selected at execution entry; filtering consumers may request
only surviving scores. Provider/nonlinear fallbacks remain demand-driven.

Constructors register specialization identity; callback addresses are not type
witnesses. Generic handles keep their callbacks and demand-driven semantics.
Numeric field consumers retain cursor/window traversal so their column proof can
reject an interval before materializing its scores. Their ordering and proof
belong to collect/fields.zig; result storage and allocation belong to results.zig.
Native block transport keeps its separate score-demand and borrowed lifetime.

This directory owns operator execution, not IndexReader, query preparation or
final result allocation. Snapshot data is borrowed; cursor and candidate scratch
are request-owned.

Term, phrase and conjunction cursor state lives in term.zig, phrase.zig and
conjunction.zig. composite.zig owns required/optional, boost and exclusion
state plus capability registration. union_plan.zig owns concrete union selection
and flat union execution; it never calls back into IndexReader.

Compile-time demand policy is in ../prepare/compile_mode.zig. Candidate consumers
and result/key ownership are in ../collect/relevance.zig and results.zig.
A source move does not establish performance preservation.

scorer.zig owns the low-level Scorer, ScoreWindow and ScoreBound contracts.
Operators import it directly rather than the public ../model.zig query/binding
namespace. ../model.zig exposes type aliases for callers; no runtime
forwarding layer is introduced. This does not remove unrelated dependencies
such as positional highlighting or snapshot-owned posting inputs.
