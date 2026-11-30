import { describe, expect, it } from "vitest"
import { activeFindings, fileFindingCounts, filterReviewFiles, nextFinding, prevFinding } from "./reviewState.ts"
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
})
