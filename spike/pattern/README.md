# Pattern-cost spike

The probe behind PLAN-M4-BUG phase 2, kept so the number in `t.string`'s docstring can be re-run.
Nothing here ships; the rule lives in `src/types/init.luau` (`scanPattern`, `PATTERN_STEPS`).

## Running

```sh
lune run spike/pattern/cost
```

## What it measured (2026-09-08, lune, this machine)

The reader runs `string.find(value, "^" .. pattern .. "$")` on a peer's string. With `k` unbounded
items the anchored match is about `n^k` steps in the input length `n`:

| input | `(.*)x(.*)y` on `x^n` | `(.*)@(.*)%.(.*)` on `@^n` | `[%w_]+` (control) |
|---|---|---|---|
| 1,024 B | 5.5 ms | 7.7 ms | 0.008 ms |
| 4,096 B | 88 ms | 123 ms | 0.034 ms |
| 16,384 B | 1,415–1,512 ms | 2,096–2,162 ms | 0.14 ms |

4× the input, ~16× the time — quadratic, as the item count says. SECURITY-REPORT-M4-1 measured
the three-item pattern at 65,535 bytes, the default `max`, at 34 seconds; the probe stops at 16 KB
so it finishes in seconds. Before phase 2, `t.string(0, 65535, { pattern = "(.*)@(.*)%.(.*)" })`
was accepted.

The rule admits `max^k ≤ 2^16`. At the boundary it allows:

| declaration | worst case |
|---|---|
| two items, `max = 256` | 0.38–0.40 ms |
| three items, `max = 40` | 0.014 ms |

which a `rate` can budget, and which is why the budget is on the product rather than on the item
count: a short field keeps its two `.*`.

## What the rule missed (2026-12-04, M6 audit CODEC-3)

~~The rule admits `max^k ≤ 2^16`.~~ It counted `*`, `+` and `-` and called `?` bounded and `%b`
linear. Neither holds on a value that fails at its last byte, and the same probe measures both
now (lune, this machine, fastest–slowest of three):

| optional items in a row | `%w?` × n on n − 1 letters and a `!` |
|---|---|
| 12 | 0.056–0.068 ms |
| 16 | 0.95–1.68 ms |
| 20 | 18.5–23.5 ms |
| 24 | 250–290 ms |

Four more items, ~16× the time: 2^n, at any `max`, with no unbounded item at all. The old rule's
own refusal recommended the spelling (`[%w]?[%w]?`).

| input | `.-%b()` on `(` × n |
|---|---|
| 256 B | 0.026–0.030 ms |
| 4,096 B | 6.2–10.6 ms |
| 16,384 B | 101–110 ms |

Quadratic with one unbounded item, which the old rule admitted at any length: `%b` scans to the
end of the value each time the matcher reaches it. Found while fixing the first; 65,535 bytes
measured 2.0 s in a one-off run.

The rule is `max^k × 2^q ≤ 2^16` now — k unbounded items, q optional ones, a `max` under 2
counted as 2 — and a `%b` is one more factor of `max` over the items in front of it. At the
boundary it allows (fastest–slowest of five):

| declaration | worst case |
|---|---|
| sixteen `%w?`, `max = 40` | 0.92–1.17 ms |
| `%w*` and eight `%w?`, `max = 256` | 0.88–0.95 ms |
| `%a+%a?`, `max = 32768` | 0.74–0.76 ms |
| `.-%b()`, `max = 256` | 0.027–0.028 ms |
| `[%w_]+`, `max = 65535` (one item, unchanged) | 0.78–1.11 ms |

So the budget is about a millisecond for the worst packet a declaration admits, where the
two-item boundary above measured 0.4. `tests/serdes_runtime.luau` holds each of these to 50 ms
through the real reader, and `tests/types_runtime.luau` asserts the next item or byte is refused.
