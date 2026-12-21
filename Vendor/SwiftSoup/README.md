# SwiftSoup (our copy)

The HTML parser used by `Packages/OpenHumanMailCore` (MailRender), kept in this repository with one change.

- Upstream: https://github.com/scinfu/SwiftSoup
- Tag: `2.14.1` (commit `9598b4f4e5a0a18f8d96e664f209e9022cddd30a`)
- License: MIT, see `LICENSE` (copied unchanged).
- Copied: `Sources/` and `LICENSE`. `Package.swift` is the upstream manifest without the profiling tool and the test
  targets. Upstream tests, benchmarks, tools, CI files and docs are left out.

## The change

`Sources/HtmlTreeBuilder.swift`, in `reconstructFormattingElements()`, marked with an `OpenHuman change` comment.

Upstream copies the attributes of a reconstructed formatting element (`<b>`, `<font>` and so on) with
`addAll(incoming:)`. That shares the original `Attribute` objects with the copy, and each copy registers as one more
owner. Every later copy rescans the owner list, so parse time grows with the square of the number of reconstructions.
Our copy clones each attribute into the new element instead. Keys, values, order and serialization are the same.

Measured with crafted mail (parse after `NestingLimiter`):

| Input | Size | Before | After |
|---|---|---|---|
| `<p><font face=x>` then `<p>x` repeated | 80 KB | 14.7 s | 0.06 s |
| `<b x><dd>x` repeated | 160 KB | 27 s | 0.08 s |
| `x<h1><table><y>"` table shape | 300 KB | 67 s | 0.2 s |

`Packages/OpenHumanMailCore/Tests/MailRenderTests/SwiftSoupReconstructTests.swift` checks that reconstructed elements
no longer share attribute objects.

## Refreshing the copy

1. Clone the new upstream tag: `git clone --depth 1 --branch <tag> https://github.com/scinfu/SwiftSoup`.
2. Replace `Sources/` and `LICENSE` here with the new ones. Compare the upstream `Package.swift` with ours and carry
   over changes to the library target or platforms.
3. Check whether upstream still shares attributes in `reconstructFormattingElements()`. If it does, apply the change
   again; if it no longer does, drop it and remove the "change" section above.
4. Update the tag and commit above.
5. `NestingLimiter` replays the SwiftSoup tree builder. Run the MailRender tests, in particular
   `NestingLimiterParseTests` and `SwiftSoupReconstructTests`, and a fuzz run of the limiter before merging.
