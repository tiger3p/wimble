# Contributing to Wimble

Thank you for your interest in contributing to **Wimble**!

## Core Invariants

Before opening a pull request, please keep Wimble's core design boundaries in mind:

1. **100% Pure Zig, Zero C Dependencies**: `src/core/` and `src/lib.zig` must never depend on `libc` or external C libraries.
2. **Single-Shard Embedded Kernel Scope**: Wimble owns indexing, storage formats, compression, text analysis, vector search, columnar values, and query/aggregation execution. Distributed consensus, routing, and cluster coordination belong in higher layers (such as Burnish), not in Wimble.
3. **Explicit Lifetimes & Budgets**: All allocations use an explicit `std.mem.Allocator`; all I/O uses `std.Io`; long-running query/index paths must respect memory and work-unit cancellation scopes.
4. **Tests First**: Every bug fix or feature must include focused unit/contract tests verified with `zig build test` (which uses Zig's leak-detecting test allocator).

## Development Workflow

```sh
# Ensure Zig 0.17.1 is active (or run `mise trust && mise install`)
zig version

# Run the full test suite
zig build test --summary all

# Verify standalone package consumption
(cd examples/quickstart && zig build run)
```

## AI Assistance

If you used AI coding tools while preparing a pull request, please mention it in the PR description and ensure you understand and have tested every line you submit.

## License

By contributing to Wimble, you agree that your contributions will be licensed under the [MIT License](LICENSE).
