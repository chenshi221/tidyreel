# Core engine performance and recovery

## Measurements

Apple Silicon, Swift 6.4.2, arm64 Debug, in-memory SQLite, synthetic local data. Each figure is one elapsed time. Input generation precedes timing. The history lookup includes building the index on a cold store. The follower timing includes building the lazy postings on the first fuzzy query and excludes creating the basic video index.

| Fixture | Before, seconds | After, seconds | Correctness check |
| --- | ---: | ---: | --- |
| 1,000 fuzzy subtitles against 1,000 distinct video titles in one folder | 2.265191792 | 0.069547791 | All 1,000 matched the expected video |
| 1,000 organized-path queries against one batch of 1,000 folder moves and 1,000 file moves | 0.326030833 | 0.019005750 | All 1,000 matched the committed history |
| 1,000 relocations in a chain ending at an occupied name | 0.628634791 | 0.004162334 | Same rejected operations in the same order |
| 5,000 absolute episode numbers across 500 seasons including empty seasons | 0.026387542 | 0.003359333 | Same season and episode for every input |

Run the fixtures using the repository's build flags.

```sh
tool/swift_debug.sh test --filter 'fuzzyFolderScale|organizedLookupScale|blockedRelocationChainScale|splitSeasonBoundaryScale'
```

The first two baselines ran the same fixtures before the respective indexing changes. They can be reproduced on parent revision `ed73470b004dfb30f5486aac7d76c1c7289dd9ea` by copying the corresponding individual test methods into their suites. The last two fixtures time reference pruning and season selection alongside their indexed counterparts. Single-run timings vary with build configuration and load. The tests assert outputs and order, with no wall-clock thresholds.

## Findings and implementation

| Source | Finding and change |
| --- | --- |
| [FollowerTokenIndex.swift](../Sources/TidyreelModels/FollowerTokenIndex.swift#L4), [Follow.swift](../Sources/TidyreelPlanner/Follow.swift#L204), [FollowerMatcher.swift](../Sources/TidyreelExecution/FollowerMatcher.swift#L617) | Every fuzzy query scored every same-directory video. The first fuzzy query builds token-to-offset postings under a lock. Later queries visit candidates sharing a nonnumeric token, in input order. All shared tokens still count toward the original score and ambiguity threshold. Both engines now apply the existing one-year tolerance to multi-video fuzzy matches. Common title words can still select the whole folder. |
| [ExecutorBatch.swift](../Sources/TidyreelExecution/ExecutorBatch.swift#L7), [ExecutorUndo.swift](../Sources/TidyreelExecution/ExecutorUndo.swift#L202) | Removing one blocked move could force a full pass over the rest. Reference counts and reverse dependencies propagate a blocked name when its last vacater disappears. Expected time and temporary space are linear in the number of moves. Stable rejection rounds preserve retry order. Parked undo operations claim no public name as vacated. |
| [DefaultTaskManager.swift](../Sources/TidyreelExecution/DefaultTaskManager.swift#L1746) | Importing R selected siblings scanned a cached listing of N entries R times. A path dictionary gives expected O(N + R) work, retaining the first duplicate listing entry and the user's root order. |
| [SQLiteHistoryStore.swift](../Sources/TidyreelPersistence/SQLiteHistoryStore.swift#L16) | Checking P paths against M historical folder moves cost O(P × M). An index by destination prefix and batch finds matching enclosing moves. Journal offsets strictly decrease as each path is reverse-mapped. Lookup work depends on path depth, matching batches and moves, with binary search for earlier offsets. Chunked lookups reuse cached statements. Batch summaries count rows through the existing batch/status index. |
| [SQLiteHistoryStore.swift](../Sources/TidyreelPersistence/SQLiteHistoryStore.swift#L90) | A missing journal row could leave a partial cycle-phase transition that appeared successful. Each update must match one row or the transaction rolls back before execution can cross the phase boundary. |
| [SQLiteFolderStatsStore.swift](../Sources/TidyreelPersistence/SQLiteFolderStatsStore.swift#L50) | Completion checks issued one statement per ancestor. Each indexed IN query now handles up to 400 ancestors, reading only path and timestamp. |
| [FileStores.swift](../Sources/TidyreelPersistence/FileStores.swift#L214) | Debounced serialization held the mutation lock, and failed flushes cleared pending changes. The serial I/O queue encodes a snapshot outside the lock and acknowledges the matching version after successful replacement. A later flush can retry. Preferences use atomic replacement. Secret writes create a unique private staging file, check writes, sync and close it, then rename. Corrupt-file backups retain previous backups. |
| [AnchorRecognizer.swift](../Sources/TidyreelPlanner/AnchorRecognizer.swift#L607) | Repeated scans across all roots or drafts scaled with roots × directories. Root membership and promotion now use ancestor lookups and per-root uniqueness. For bounded path lengths promotion takes expected O(drafts × depth + roots). Root iteration retains input order. Title-directory lookup stops at its first nonstructural ancestor. |
| [Strategy.swift](../Sources/TidyreelPlanner/Strategy.swift#L67), [PlanScrapeAndJunk.swift](../Sources/TidyreelPlanner/PlanScrapeAndJunk.swift#L328) | Splitting E episodes previously walked up to S cumulative season totals for each episode. Binary search over increasing boundaries takes O(S + E log S). Season poster selection also indexes metadata once, preserving the first entry for duplicate season numbers. |
| [RuleBasedParser.swift](../Sources/TidyreelParser/RuleBasedParser.swift#L14), [ParserRules.swift](../Sources/TidyreelParser/ParserRules.swift#L388), [Numerals.swift](../Sources/TidyreelParser/Numerals.swift#L32) | Bare filenames incurred separator replacement and a URL scheme regex pass. Classification skips path extraction for bare names. Parsing finds the final separator directly. Positional Chinese numerals avoid a character array and reject overflow before multiplication. |
| [Template.swift](../Sources/TidyreelPlanner/Template.swift#L354), [OrganizedDetector.swift](../Sources/TidyreelParser/OrganizedDetector.swift#L391) | Many unmatched opening braces caused repeated searches to the end of a template. Rendering and organized-name preview stop searching once the suffix has no closing brace. Brace lookup goes from quadratic to linear on this input. |
| [HealthScannerActor.swift](../Sources/TidyreelServices/HealthScannerActor.swift#L276) | Videos in the same folder rebuilt identical parent chains and names. The scanner shares them per directory, yields during parsing and checks cancellation before and during duplicate probes. In-place bucket insertion avoids copying a growing dictionary of duplicate copies on each insertion. A title-count tie now uses lexical order. |
| [ScanPreviewService.swift](../Sources/TidyreelServices/ScanPreviewService.swift#L33) | Initial files incurred individual actor calls, overlapping selections double-counted files, and concurrent requests could exceed the directory limit. One actor call prepares selections. A listed file fills an unknown size once. Each request reserves its budget before I/O, including requests that fail. |
| [SizeScannerActor.swift](../Sources/TidyreelServices/SizeScannerActor.swift#L518) | Building the root total and child rows separately could classify immediate files twice. The snapshot accumulates the root total while building child rows and preserves subtree memoization. |

## Verification and remaining costs

`tool/check.sh` exited 0 with version 1.0.0 build 10 synchronized, the strict build passing, and 241 parallel tests passing. The existing swap, partial undo, interrupted landing, selective SQLite undo, duplicate identity, task-summary and lazy review tests passed. New coverage exercises a missing-row WAL rollback, nested reverse-mapping order, duplicate providers, empty seasons, fuzzy year conflicts, cancellation, overlapping previews, directory budgets, failed preference flush retry and numeric overflow.

The fuzzy and journal indexes consume memory proportional to their indexed tokens and moves. Rare failure recovery in [ExecutorBatch.swift](../Sources/TidyreelExecution/ExecutorBatch.swift#L219) still walks staged moves in retry order after a remote partial failure. Nested folder undo still applies surviving outer moves in journal order. The timings above cover the measured local computation and SQLite workloads. They do not quantify network throughput, disk power-loss behavior or peak RSS.
