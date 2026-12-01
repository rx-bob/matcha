import { describe, expect, it } from "vitest"
import {
  activeFindings,
  defaultReviewView,
  fileFindingCounts,
  filterReviewFiles,
  nextFinding,
  parseReviewHash,
  prevFinding,
  serializeReviewHash,
} from "./reviewState.ts"
import type { PersonaReview, ReviewFinding } from "./reviewTypes.ts"

const finding = (id: string, severity: ReviewFinding["severity"], file: string, startLine: number): ReviewFinding => ({
  id, severity, title: id, reason: "reason", anchor: { file, side: "new", startLine, endLine: startLine }, relatedLocations: [],
})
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
})
