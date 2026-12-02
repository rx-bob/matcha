import { describe, expect, it } from "vitest"
import {
  activeFindings,
  countUnifiedLifecycle,
  defaultReviewView,
  fileFindingCounts,
  filterReviewFiles,
  filterUnifiedItems,
  nextFinding,
  parseReviewHash,
  prevFinding,
  serializeReviewHash,
  unifiedReviewItems,
  unifiedSteppingPool,
} from "./reviewState.ts"
import type { PersonaReview, ReviewFinding, ReviewSignals, SignalItem } from "./reviewTypes.ts"

const finding = (id: string, severity: ReviewFinding["severity"], file: string, startLine: number): ReviewFinding => ({
  id, severity, title: id, reason: "reason", anchor: { file, side: "new", startLine, endLine: startLine }, relatedLocations: [],
})
const signal = (id: string, category: SignalItem["category"], severity: SignalItem["severity"], file: string, startLine: number): SignalItem => ({
  id, category, severity, title: id, reason: "reason", anchor: { file, side: "new", startLine, endLine: startLine }, relatedPaths: [],
})
const signals: ReviewSignals = {
  summary: {
    highRiskFiles: 1, mediumRiskFiles: 0, lowRiskFiles: 1, noiseFiles: 0, complexitySpikes: 1,
    missingCoChanges: [], untestedFiles: 0, weakenedTests: 0, escapeHatches: 0, highRiskPaths: 0,
    historyAvailable: true, historyDays: 365, historyCommitCap: 2000,
  },
  files: [],
  items: [
    signal("sig-nesting", "nesting", "warning", "src/N.java", 7),
    signal("sig-complexity", "complexity", "critical", "src/A.java", 5),
    signal("sig-hotspot", "hotspot", "suggestion", "src/A.java", 9),
  ],
}
const reviews: PersonaReview[] = [
  { personaId: "security", personaName: "Security", description: "", backend: "codex", model: "", status: "ok", durationMs: 1, summary: "", findings: [finding("warn", "warning", "src/Z.java", 8), finding("crit", "critical", "src/A.java", 3)] },
  { personaId: "failed", personaName: "Failed", description: "", backend: "codex", model: "", status: "failed", errorMessage: "unavailable", durationMs: 1, summary: "", findings: [] },
]

describe("reviewState", () => {
  it("sorts by severity, then file and line, and filters clean, all, and persona modes", () => {
    expect(activeFindings(reviews, "all").map((item) => item.id)).toEqual(["crit", "warn"])
    expect(activeFindings(reviews, "security")).toHaveLength(2)
    expect(activeFindings(reviews, "clean")).toEqual([])
    expect(activeFindings(reviews, "failed")).toEqual([])
  })

  it("counts findings by file and filters by finding/search", () => {
    const counts = fileFindingCounts(reviews, "all")
    expect(counts["src/A.java"]).toBe(1)
    const files = [{ oldPath: "src/A.java", newPath: "src/A.java", status: "modified" as const, additions: 1, deletions: 0 }, { oldPath: "src/B.java", newPath: "src/B.java", status: "modified" as const, additions: 0, deletions: 1 }]
    expect(filterReviewFiles(files, counts, { onlyWithFindings: true, search: "" })).toHaveLength(1)
    expect(filterReviewFiles(files, counts, { onlyWithFindings: false, search: "B.java" })).toHaveLength(1)
  })

  it("wraps next and previous finding navigation and supports empty sets", () => {
    const list = activeFindings(reviews, "all")
    expect(nextFinding(list, "warn")?.id).toBe("crit")
    expect(prevFinding(list, "crit")?.id).toBe("warn")
    expect(nextFinding([], null)).toBeNull()
  })

  it("parses and serializes the four review sections", () => {
    for (const view of ["overview", "diff", "signals", "files"] as const) {
      expect(parseReviewHash(`#${view}`)).toEqual({ view, file: "", line: 0, category: null })
      expect(serializeReviewHash({ view })).toBe(`#${view}`)
    }
    expect(parseReviewHash("#diff")).toEqual({ view: "diff", file: "", line: 0, category: null })
  })

  it("round-trips diff deep links with encoded paths and anchored lines", () => {
    const hash = serializeReviewHash({ view: "diff", file: "src/lib/reviewSignals.ts", line: 42 })
    expect(hash).toBe("#diff/src%2Flib%2FreviewSignals.ts:42")
    expect(parseReviewHash(hash)).toEqual({ view: "diff", file: "src/lib/reviewSignals.ts", line: 42, category: null })
    expect(serializeReviewHash({ view: "diff", file: "src/a.ts" })).toBe("#diff/src%2Fa.ts")
    expect(parseReviewHash("#diff/src%2Fa.ts")).toEqual({ view: "diff", file: "src/a.ts", line: 0, category: null })
  })

  it("round-trips signal category deep links and drops unknown categories", () => {
    expect(serializeReviewHash({ view: "signals", category: "complexity" })).toBe("#signals/complexity")
    expect(parseReviewHash("#signals/complexity")).toEqual({ view: "signals", file: "", line: 0, category: "complexity" })
    expect(parseReviewHash("#signals/not-a-category")).toEqual({ view: "signals", file: "", line: 0, category: null })
    expect(serializeReviewHash({ view: "signals" })).toBe("#signals")
  })

  it("falls back to overview for unknown hashes", () => {
    expect(parseReviewHash("#epics")).toEqual({ view: "overview", file: "", line: 0, category: null })
    expect(parseReviewHash("#diff/")).toEqual({ view: "diff", file: "", line: 0, category: null })
    expect(parseReviewHash("")).toEqual({ view: "overview", file: "", line: 0, category: null })
    expect(serializeReviewHash({ view: "nope" as never })).toBe("#overview")
  })

  it("selects the default section for v2 and v1 documents", () => {
    expect(defaultReviewView(true)).toBe("overview")
    expect(defaultReviewView(false)).toBe("diff")
    expect(parseReviewHash("", defaultReviewView(true)).view).toBe("overview")
    expect(parseReviewHash("", defaultReviewView(false)).view).toBe("diff")
    expect(parseReviewHash("#unknown", defaultReviewView(false)).view).toBe("overview")
  })

  it("mixes deterministic signals and AI findings into one severity-ordered list", () => {
    const items = unifiedReviewItems(signals, activeFindings(reviews, "all"))
    expect(items.map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "sig-nesting", "security:warn", "sig-hotspot"])
    expect(items.map((item) => item.kind)).toEqual(["finding", "signal", "signal", "finding", "signal"])
    expect(items[1].category).toBe("complexity")
    expect(items[0].personaName).toBe("Security")
    expect(unifiedReviewItems(null, [])).toEqual([])
    expect(unifiedReviewItems(signals, [])).toHaveLength(3)
  })

  it("filters the unified list by source and category", () => {
    const items = unifiedReviewItems(signals, activeFindings(reviews, "all"))
    expect(filterUnifiedItems(items, { source: "all" }).map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "sig-nesting", "security:warn", "sig-hotspot"])
    expect(filterUnifiedItems(items, { source: "signals" }).map((item) => item.id)).toEqual(["sig-complexity", "sig-nesting", "sig-hotspot"])
    expect(filterUnifiedItems(items, { source: "ai" }).map((item) => item.id)).toEqual(["security:crit", "security:warn"])
    expect(filterUnifiedItems(items, { category: "complexity" }).map((item) => item.id)).toEqual(["sig-complexity"])
    expect(filterUnifiedItems(items, { source: "ai", category: "complexity" })).toEqual([])
    expect(filterUnifiedItems(items, { source: "signals", category: "hotspot" }).map((item) => item.id)).toEqual(["sig-hotspot"])
  })

  it("hides dismissed items unless dismissed items are requested", () => {
    const items = unifiedReviewItems(signals, activeFindings(reviews, "all"))
    const statuses = { "sig-complexity": "dismissed" as const, "security:warn": "resolved" as const }
    expect(filterUnifiedItems(items, { statuses }).map((item) => item.id)).toEqual(["security:crit", "sig-nesting", "security:warn", "sig-hotspot"])
    expect(filterUnifiedItems(items, { statuses, showDismissed: true }).map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "sig-nesting", "security:warn", "sig-hotspot"])
  })

  it("counts lifecycle states across the mixed list", () => {
    const items = unifiedReviewItems(signals, activeFindings(reviews, "all"))
    const statuses = { "sig-complexity": "dismissed" as const, "sig-nesting": "flagged" as const, "security:warn": "resolved" as const }
    expect(countUnifiedLifecycle(items, statuses)).toEqual({
      inProgress: 1,
      open: 2,
      resolved: 1,
      dismissed: 1,
      total: 5,
    })
    expect(countUnifiedLifecycle(items, {}, { "sig-hotspot": 2 })).toEqual({
      inProgress: 1,
      open: 4,
      resolved: 0,
      dismissed: 0,
      total: 5,
    })
    expect(countUnifiedLifecycle([], {})).toEqual({ inProgress: 0, open: 0, resolved: 0, dismissed: 0, total: 0 })
  })

  it("keys duplicate finding ids from separate personas independently", () => {
    const duplicated: PersonaReview[] = [
      { ...reviews[0], personaId: "alpha", personaName: "Alpha", findings: [finding("ai-1", "warning", "src/A.java", 3)] },
      { ...reviews[0], personaId: "beta", personaName: "Beta", findings: [finding("ai-1", "warning", "src/A.java", 3)] },
    ]
    const all = activeFindings(duplicated, "all")
    const items = unifiedReviewItems(null, all)
    expect(items.map((item) => item.id)).toEqual(["alpha:ai-1", "beta:ai-1"])
    expect(items.map((item) => item.personaName)).toEqual(["Alpha", "Beta"])

    const statuses = { "alpha:ai-1": "flagged" as const }
    expect(countUnifiedLifecycle(items, statuses).inProgress).toBe(1)
    expect(countUnifiedLifecycle(items, statuses).open).toBe(1)
    expect(countUnifiedLifecycle(items, { ...statuses, "beta:ai-1": "dismissed" as const }).dismissed).toBe(1)

    const pool = unifiedSteppingPool(null, all)
    expect(nextFinding(pool, null)?.id).toBe("alpha:ai-1")
    expect(nextFinding(pool, "alpha:ai-1")?.id).toBe("beta:ai-1")
    expect(prevFinding(pool, "alpha:ai-1")?.id).toBe("beta:ai-1")

    const dismissed = filterUnifiedItems(items, { statuses: { "alpha:ai-1": "dismissed" as const } })
    expect(dismissed.map((item) => item.id)).toEqual(["beta:ai-1"])
  })

  it("steps next and previous across the mixed signal and finding list", () => {
    const items = filterUnifiedItems(unifiedReviewItems(signals, activeFindings(reviews, "all")), { source: "all" })
    expect(nextFinding(items, null)?.id).toBe("security:crit")
    expect(nextFinding(items, "security:crit")?.id).toBe("sig-complexity")
    expect(nextFinding(items, "sig-hotspot")?.id).toBe("security:crit")
    expect(prevFinding(items, "security:crit")?.id).toBe("sig-hotspot")
    expect(prevFinding(items, "sig-complexity")?.id).toBe("security:crit")
    expect(nextFinding(filterUnifiedItems(items, { source: "signals" }), "sig-hotspot")?.id).toBe("sig-complexity")
    expect(nextFinding([], null)).toBeNull()
  })

  it("derives the stepping pool from the active source and category filters", () => {
    const all = activeFindings(reviews, "all")
    expect(unifiedSteppingPool(signals, all).map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "sig-nesting", "security:warn", "sig-hotspot"])
    expect(unifiedSteppingPool(signals, all, { source: "signals" }).map((item) => item.id)).toEqual(["sig-complexity", "sig-nesting", "sig-hotspot"])
    expect(unifiedSteppingPool(signals, all, { source: "ai" }).map((item) => item.id)).toEqual(["security:crit", "security:warn"])
    expect(unifiedSteppingPool(signals, all, { source: "signals", category: "nesting" }).map((item) => item.id)).toEqual(["sig-nesting"])
    expect(unifiedSteppingPool(signals, all, { category: "complexity" }).map((item) => item.id)).toEqual(["sig-complexity"])
  })

  it("keeps only navigable anchors in the diff stepping pool", () => {
    const all = activeFindings(reviews, "all")
    const steps = unifiedSteppingPool(signals, all, { anchorPaths: new Set(["src/A.java"]) })
    expect(steps.map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "sig-hotspot"])
    expect(unifiedSteppingPool(signals, all, { anchorPaths: new Set<never>() })).toEqual([])
    expect(unifiedSteppingPool(signals, all, { anchorPaths: new Set(["src/Z.java"]) }).map((item) => item.id)).toEqual(["security:warn"])
  })

  it("drops dismissed items from the stepping pool unless dismissed items are shown", () => {
    const all = activeFindings(reviews, "all")
    const statuses = { "sig-nesting": "dismissed" as const, "security:crit": "resolved" as const }
    expect(unifiedSteppingPool(signals, all, { statuses }).map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "security:warn", "sig-hotspot"])
    expect(unifiedSteppingPool(signals, all, { statuses, showDismissed: true }).map((item) => item.id)).toEqual(["security:crit", "sig-complexity", "sig-nesting", "security:warn", "sig-hotspot"])
  })
})
