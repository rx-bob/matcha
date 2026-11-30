import { describe, expect, it } from "vitest"
import { formatFindingMarkdown, loadTriage, saveTriage, setFindingStatus, setFileViewed } from "./reviewTriage.ts"
import type { ReviewFinding } from "./reviewTypes.ts"

function storage(): Storage {
  const values = new Map<string, string>()
  return {
    get length() { return values.size },
    clear: () => values.clear(),
    getItem: (key) => values.get(key) ?? null,
    key: (index) => [...values.keys()][index] ?? null,
    removeItem: (key) => { values.delete(key) },
    setItem: (key, value) => { values.set(key, value) },
  } as Storage
}

const anchored: ReviewFinding = { id: "f1", severity: "critical", title: "Check ownership", reason: "Verify tenant.", anchor: { file: "src/Order.java", side: "new", startLine: 12, endLine: 14 }, suggestedFix: "authorize(order);", relatedLocations: [{ file: "src/Controller.java", startLine: 3, endLine: 4, label: "Caller" }] }

describe("reviewTriage", () => {
  it("persists viewed files and finding states per review", () => {
    const target = storage()
    let state = loadTriage("review-a", target)
    state = setFileViewed(state, "src/Order.java", true)
    state = setFindingStatus(state, "f1", "flagged")
    saveTriage("review-a", state, target)
    expect(loadTriage("review-a", target)).toEqual(state)
    expect(loadTriage("review-b", target)).toEqual({ viewedFiles: {}, findingStatus: {} })
  })

  it("recovers from corrupt stored JSON", () => {
    const target = storage()
    target.setItem("matcha-review-triage:v1:bad", "{")
    expect(loadTriage("bad", target)).toEqual({ viewedFiles: {}, findingStatus: {} })
  })

  it("formats diff anchored, repository-wide, and suggested fix Markdown", () => {
    const markdown = formatFindingMarkdown(anchored, "Security")
    expect(markdown).toContain("CRITICAL: Check ownership")
    expect(markdown).toContain("`src/Order.java:12-14`")
    expect(markdown).toContain("Suggested fix:")
    expect(markdown).toContain("Caller")
    expect(formatFindingMarkdown({ ...anchored, anchor: null, suggestedFix: null }, "Security")).toContain("Repository-wide")
  })
})
