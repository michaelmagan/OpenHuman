# SwiftSoup (our copy)

The HTML parser used by `Packages/OpenHumanMailCore` (MailRender), kept in this repository with the changes listed below.

- Upstream: https://github.com/scinfu/SwiftSoup
- Tag: `2.14.1` (commit `9598b4f4e5a0a18f8d96e664f209e9022cddd30a`)
- License: MIT, see `LICENSE` (copied unchanged).
- Copied: `Sources/` and `LICENSE`. `Package.swift` is the upstream manifest without the profiling tool and the test
  targets. Upstream tests, benchmarks, tools, CI files and docs are left out.

## The changes

Each change is marked with an `OpenHuman change` comment in the source.

1. `Sources/Attributes.swift`: new internal `putClones(of:onlyMissingIgnoringCase:)`. It copies another collection's
   attributes as new `Attribute` objects (`clone()`, so boolean attributes stay boolean) and stores them in one step:
   the list changes once, owners are notified once, and the key indexes are carried over and extended instead of being
   rebuilt. Upstream's `put(attribute:)` invalidates the key index on every append and rebuilds it on the next put, so
   copying k attributes one by one costs k². An existing key (case-sensitive) is replaced, as `put` does. With
   `onlyMissingIgnoringCase`, keys the collection already has in any case are skipped instead.
2. `Sources/HtmlTreeBuilder.swift`, `reconstructFormattingElements()`: upstream copies the attributes of a
   reconstructed formatting element (`<b>`, `<font>` and so on) with `addAll(incoming:)`. That shares the original
   `Attribute` objects with the copy, and each copy registers as one more owner. Every later copy rescans the owner
   list, so parse time grows with the square of the number of reconstructions. Our copy uses `putClones(of:)`.
3. `Sources/HtmlTreeBuilderState.swift`, adoption agency (`</b>` and friends closing across a block): the adopter
   element got the formatting element's `Attribute` objects through `addAll(incoming:)`, and both stay in the tree.
   Our copy uses `putClones(of:)`, so the two elements no longer share mutable attributes.
4. `Sources/HtmlTreeBuilderState.swift`, repeated `<html>` and `<body>` start tags: upstream adds each attribute the
   element does not have yet (ignoring case) with `hasKeyIgnoreCase` and `put`, rebuilding an index per attribute.
   Our copy uses `putClones(of:onlyMissingIgnoringCase: true)`, with the same rule and order.

Keys, values, order and serialization are the same as upstream in all four places.

Measured with crafted mail (parse only, after `NestingLimiter` where it changes the input):

| Input | Size | Before | After |
|---|---|---|---|
| `<p><font face=x>` then `<p>x` repeated | 80 KB | 14.7 s | 0.06 s |
| `<b x><dd>x` repeated | 160 KB | 27 s | 0.08 s |
| `x<h1><table><y>"` table shape | 300 KB | 67 s | 0.2 s |
| `<p><font a0 … a1999>` then `<p>x` ×1,000 | 15 KB | 91 s | 0.4 s |
| `<b a0 … a1999><div>y</b>` ×20 | 218 KB | 6.1 s | 0.03 s |
| `<body>` then `<body bN>` ×10,000 | 119 KB | 10 s | 0.01 s |

`Packages/OpenHumanMailCore/Tests/MailRenderTests/SwiftSoupReconstructTests.swift` checks that copies no longer share
attribute objects, that wide copies keep every attribute in order with working lookups (including case-insensitive
ones), and that repeated `<html>`/`<body>` tags add only missing attributes.

The path package's identity is `swiftsoup`, the same as the upstream remote. If a dependency ever declares
`https://github.com/scinfu/SwiftSoup.git`, SwiftPM reports conflicting identities; point it at this copy instead.

## Refreshing the copy

1. Clone the new upstream tag: `git clone --depth 1 --branch <tag> https://github.com/scinfu/SwiftSoup`.
2. Replace `Sources/` and `LICENSE` here with the new ones. Compare the upstream `Package.swift` with ours and carry
   over changes to the library target or platforms.
3. Re-apply each change listed above: search the old copy for `OpenHuman change`. For each one, check whether upstream
   has fixed it (no longer shares attributes, or no longer puts attributes one by one); drop the ones it has fixed
   and update the list above.
4. Update the tag and commit above.
5. `NestingLimiter` replays the SwiftSoup tree builder. Run the MailRender tests, in particular
   `NestingLimiterParseTests` and `SwiftSoupReconstructTests`, and a fuzz run of the limiter before merging.
