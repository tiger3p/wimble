# Query Syntax Reference

`wimble.query_parser.parse` and `parseWithOptions` parse a Lucene-style query grammar against a `Schema`. Punctuation-safe literal text matching is available through `wimble.query_parser.matchText`.

---

## Operators & Precedence

From highest to lowest precedence:

1. Grouping `( ... )` and field scoping `field:...`
2. Unary modifiers:
   - `+clause` (required / `MUST`)
   - `-clause` or `NOT clause` (prohibited / `MUST_NOT`)
3. `AND`
4. `OR` (implicit default between adjacent terms, configurable via `Options.default_operator = .all`)

Examples:

```text
zig search
zig AND (vector OR hybrid) -legacy
+title:"pure zig" -status:archived
```

---

## Field Scope & Multi-Field Queries

- Unqualified terms search all indexed `.text` fields (or `Options.default_fields` when provided).
- Prefix a clause or group with `field:` to restrict it to one field:

```text
title:wimble
body:(inverted index AND wand)
category:"systems programming"
```

- Boost any clause or group with `^<weight>`:

```text
title:zig^3.0 body:zig^1.0
```

---

## Phrases & Slop

Wrap multiple tokens in double quotes for an exact phrase match, or append `~<slop>` to allow positional slack:

```text
"full text search"
"zig kernel"~2
```

---

## Prefix, Fuzzy & Regex Queries

- **Prefix**: `search*`
- **Fuzzy** (Levenshtein edit distance, default `~1` or `~2`): `wimbil~1`
- **Regex**: `/z[io]g/`

Fuzzy expansion limits and rewrite modes (`constant_score` vs top-terms) can be tuned via `query_parser.Options`:
- `fuzzy_rewrite`
- `fuzzy_max_expansions` (default `1024`)
- `fuzzy_prefix_length`
- `fuzzy_transpositions`

---

## Range Queries

Supported on numeric (`u64`, `i64`, `f64`, `f32`), `date`, `string`, and `ip` fields:

- `[a TO b]` — inclusive bounds
- `{a TO b}` — exclusive bounds
- `[a TO b}` / `{a TO b]` — mixed bounds
- `*` — unbounded side

```text
price:[1000 TO 5000]
score:{0.8 TO *]
created_at:[2026-01-01T00:00:00Z TO 2026-12-31T23:59:59Z]
```

---

## Literal Text Matching (`matchText`)

When accepting raw user input that may contain colons, quotes, parentheses, or dashes (URLs, code snippets, chat messages), use `matchText` instead of `parse` so punctuation is never interpreted as query syntax:

```zig
const query = try wimble.query_parser.matchText(
    arena,
    &reader.schema,
    body_field_id,
    "error: unexpected ')' in C++",
    .{ .mode = .any }, // .any | .all | .phrase
);
```
