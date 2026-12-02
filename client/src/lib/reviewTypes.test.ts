import { describe, expect, it } from "vitest"
import { parsePatchReviewFiles, parseReviewData } from "./reviewTypes.ts"

const review = {
  schemaVersion: 1,
  id: "pr-42-order-validation",
  title: "Validate order totals before payment capture",
  project: "billing-service",
  generatedAt: "2026-11-30T00:00:00Z",
  source: { kind: "commit_range", repoRoot: "/repo", checkoutRoot: "/repo", baseRef: "main", baseSha: "abc", headRef: "HEAD", headSha: "def", commits: [] },
  diff: { rawPatch: "diff --git a/src/Order.java b/src/Order.java\nindex 1..2 100644\n--- a/src/Order.java\n+++ b/src/Order.java\n@@ -1 +1,2 @@\n-old\n+new\n+extra\n", files: [{ oldPath: "src/Order.java", newPath: "src/Order.java", status: "modified", additions: 2, deletions: 1 }] },
  reviews: [{ personaId: "security", personaName: "Security", description: "Security review", backend: "codex", model: "test", status: "ok", durationMs: 5, summary: "Check order ownership.", findings: [{ id: "f1", severity: "warning", title: "Missing ownership", reason: "Check tenant.", anchor: { file: "src/Order.java", side: "new", startLine: 1, endLine: 2 }, relatedLocations: [] }] }],
}

const signals = {
  summary: {
    highRiskFiles: 1,
    mediumRiskFiles: 0,
    lowRiskFiles: 0,
    noiseFiles: 1,
    complexitySpikes: 1,
    missingCoChanges: [{ changedPath: "src/Order.java", expectedPath: "src/OrderTest.java", confidencePct: 72, coChangeCount: 18, totalTouches: 25 }],
    untestedFiles: 1,
    weakenedTests: 0,
    escapeHatches: 1,
    highRiskPaths: 1,
    historyAvailable: true,
    historyDays: 365,
    historyCommitCap: 2000,
  },
  files: [
    {
      path: "src/Order.java",
      riskTier: "high",
      riskScore: 68,
      riskReasons: ["CC +7", "Hotspot (18 touches)"],
      noiseKind: null,
      churnTouches: 18,
      isHotspot: true,
      highRiskPathCategory: "auth",
      hasMatchingTestChange: false,
      escapeHatchCount: 1,
      maxFanIn: 12,
      functions: [{
        name: "capture",
        startLine: 40,
        endLine: 96,
        cyclomaticBefore: 4,
        cyclomaticAfter: 11,
        cyclomaticDelta: 7,
        maxNestingBefore: 2,
        maxNestingAfter: 5,
        maxNestingDelta: 3,
        lineCountBefore: 30,
        lineCountAfter: 57,
        lineCountDelta: 27,
        paramCountBefore: 1,
        paramCountAfter: 2,
        signatureChanged: true,
        isPublic: true,
        emptyCatchAdded: 0,
      }],
      changedSymbols: [{ symbolName: "Order#capture", file: "src/Order.java", line: 40, callerFiles: 12, totalRefs: 31, signatureOrDefChanged: true }],
    },
    {
      path: "assets/generated/client.js",
      riskTier: "noise",
      riskScore: 0,
      riskReasons: [],
      noiseKind: "formatting_only",
      churnTouches: 3,
      isHotspot: false,
      highRiskPathCategory: null,
      hasMatchingTestChange: null,
      escapeHatchCount: 0,
      maxFanIn: null,
      functions: [],
      changedSymbols: [],
    },
  ],
  items: [
    {
      id: "sig:complexity:src/Order.java:capture",
      category: "complexity",
      severity: "warning",
      title: "Cyclomatic complexity +7 in capture",
      reason: "Complexity grew from 4 to 11.",
      anchor: { file: "src/Order.java", side: "new", startLine: 12, endLine: 12 },
      relatedPaths: ["src/Order.java"],
    },
    {
      id: "sig:missing_co_change:src/Order.java:src/OrderTest.java",
      category: "missing_co_change",
      severity: "suggestion",
      title: "Missing co-change for OrderTest",
      reason: "Edited together in 72% of 25 touches.",
      anchor: null,
      relatedPaths: ["src/OrderTest.java"],
    },
  ],
}

const reviewV2 = { ...review, schemaVersion: 2, signals }

function withSignals(mutate: (draft: Record<string, any>) => void) {
  const draft = structuredClone(reviewV2) as Record<string, any>
  mutate(draft.signals)
  return draft
}

describe("parseReviewData", () => {
  it("accepts canonical review data and retains persona finding metadata", () => {
    const parsed = parseReviewData(JSON.stringify(review))
    expect(parsed.id).toBe("pr-42-order-validation")
    expect(parsed.reviews[0].findings[0].anchor?.side).toBe("new")
  })

  it("rejects malformed payloads and invalid enum values", () => {
    expect(() => parseReviewData("{}" )).toThrow("Invalid review document")
    const bad = structuredClone(review)
    bad.reviews[0].findings[0].severity = "blocker"
    expect(() => parseReviewData(bad)).toThrow("Invalid review document")
  })

  it("rejects duplicate finding ids inside one review", () => {
    const duplicated = structuredClone(review)
    duplicated.reviews[0].findings.push(structuredClone(review.reviews[0].findings[0]))
    expect(() => parseReviewData(duplicated)).toThrow('Invalid review document: duplicate finding id "f1" in review "security"')
  })

  it("accepts the same finding id from separate personas", () => {
    const duplicated = structuredClone(review)
    duplicated.reviews.push({
      ...structuredClone(review.reviews[0]),
      personaId: "correctness",
      personaName: "Correctness",
    })
    expect(parseReviewData(duplicated).reviews).toHaveLength(2)
  })

  it("maps patch files to canonical file summaries", () => {
    const parsed = parseReviewData(review)
    const files = parsePatchReviewFiles(parsed.diff.rawPatch, parsed.diff.files)
    expect(files).toHaveLength(1)
    expect(files[0].path).toBe("src/Order.java")
    expect(files[0].parsed).toBeTruthy()
  })
})

describe("parseReviewData signals", () => {
  it("accepts a v1 document without signals", () => {
    const parsed = parseReviewData(review)
    expect(parsed.schemaVersion).toBe(1)
    expect(parsed.signals).toBeUndefined()
  })

  it("accepts a v2 document with full signals", () => {
    const parsed = parseReviewData(JSON.stringify(reviewV2))
    expect(parsed.schemaVersion).toBe(2)
    expect(parsed.signals?.summary.highRiskFiles).toBe(1)
    expect(parsed.signals?.summary.missingCoChanges[0].confidencePct).toBe(72)
    expect(parsed.signals?.files[0].riskTier).toBe("high")
    expect(parsed.signals?.files[0].functions[0].cyclomaticDelta).toBe(7)
    expect(parsed.signals?.files[0].changedSymbols[0].callerFiles).toBe(12)
    expect(parsed.signals?.files[1].noiseKind).toBe("formatting_only")
    expect(parsed.signals?.items[0].category).toBe("complexity")
    expect(parsed.signals?.items[1].category).toBe("missing_co_change")
  })

  it("rejects malformed signal payloads", () => {
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.missingCoChanges[0].confidencePct = 150 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].id = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].title = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.startLine = 0 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].functions[0].startLine = 0 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].riskTier = "severe" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].category = "unknown" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].changedSymbols[0].signatureOrDefChanged = "yes" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[1].id = draft.items[0].id })))
      .toThrow("Invalid review document")
  })

  it("rejects duplicate signal ids", () => {
    expect(() => parseReviewData(withSignals((draft) => { draft.items[1].id = draft.items[0].id })))
      .toThrow("Invalid review document")
  })

  it("rejects unsupported schema versions", () => {
    const bad = structuredClone(review) as Record<string, any>
    bad.schemaVersion = 3
    expect(() => parseReviewData(bad)).toThrow("Invalid review document")
  })

  it("rejects fractional and empty anchor fields", () => {
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.startLine = 12.5 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.endLine = 12.5 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.file = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].path = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].reason = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].riskReasons[0] = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].relatedPaths[0] = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].functions[0].name = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].changedSymbols[0].file = "" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.missingCoChanges[0].expectedPath = "" })))
      .toThrow("Invalid review document")
  })

  it("rejects unknown signal properties", () => {
    expect(() => parseReviewData(withSignals((draft) => { draft.personaId = "security" })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.extra = 1 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.missingCoChanges[0].extra = 1 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].extra = 1 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].functions[0].extra = 1 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].changedSymbols[0].extra = 1 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].extra = 1 })))
      .toThrow("Invalid review document")
  })

  it("rejects oversized signal collections", () => {
    expect(() => parseReviewData(withSignals((draft) => { draft.files = new Array(10_001).fill(draft.files[0]) })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items = new Array(10_001).fill(draft.items[0]) })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.missingCoChanges = new Array(10_001).fill(draft.summary.missingCoChanges[0]) })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].riskReasons = new Array(10_001).fill("CC +7") })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].functions = new Array(10_001).fill(draft.files[0].functions[0]) })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].changedSymbols = new Array(10_001).fill(draft.files[0].changedSymbols[0]) })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].relatedPaths = new Array(10_001).fill("src/Order.java") })))
      .toThrow("Invalid review document")
  })

  it("rejects numbers outside the u32 and i32 contract", () => {
    expect(() => parseReviewData(withSignals((draft) => {
      draft.items[0].anchor.side = "file"
      draft.items[0].anchor.startLine = -1
      draft.items[0].anchor.endLine = -1
    }))).toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => {
      draft.items[0].anchor.side = "file"
      draft.items[0].anchor.startLine = 4_294_967_296
    }))).toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => {
      draft.items[0].anchor.side = "file"
      draft.items[0].anchor.endLine = 4_294_967_296
    }))).toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.startLine = 0 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.startLine = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].riskScore = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].maxFanIn = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].churnTouches = -1 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].functions[0].startLine = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].functions[0].cyclomaticDelta = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.files[0].changedSymbols[0].callerFiles = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.historyDays = 4_294_967_296 })))
      .toThrow("Invalid review document")
    expect(() => parseReviewData(withSignals((draft) => { draft.summary.missingCoChanges[0].totalTouches = 4_294_967_296 })))
      .toThrow("Invalid review document")
  })

  it("accepts file-side anchors with zero lines", () => {
    const parsed = parseReviewData(withSignals((draft) => {
      draft.items[0].anchor = { file: "src/Order.java", side: "file", startLine: 0, endLine: 0 }
    }))
    expect(parsed.signals?.items[0].anchor?.side).toBe("file")
    expect(parsed.signals?.items[0].anchor?.startLine).toBe(0)
  })

  it("rejects unknown anchor and document keys", () => {
    expect(() => parseReviewData(withSignals((draft) => { draft.items[0].anchor.extra = 1 })))
      .toThrow("Invalid review document")
    const badRoot = structuredClone(reviewV2) as Record<string, any>
    badRoot.extra = 1
    expect(() => parseReviewData(badRoot)).toThrow("Invalid review document")
  })
})
