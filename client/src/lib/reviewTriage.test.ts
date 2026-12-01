import { describe, expect, it } from "vitest"
import { countLifecycleStates, findingLifecycleState, formatFindingMarkdown, loadTriage, saveTriage, setFindingStatus, setFileViewed } from "./reviewTriage.ts"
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

  it("preserves legacy statuses and round-trips a resolved finding under the same key", () => {
    const target = storage()
    const key = "matcha-review-triage:v1:legacy"
    target.setItem(key, JSON.stringify({ viewedFiles: {}, findingStatus: { a: "flagged", b: "dismissed", c: "invalid" } }))
    const state = loadTriage("legacy", target)
    expect(state.findingStatus).toEqual({ a: "flagged", b: "dismissed" })
    saveTriage("legacy", setFindingStatus(state, "b", "resolved"), target)
    expect(JSON.parse(target.getItem(key)!).findingStatus.b).toBe("resolved")
    expect(loadTriage("legacy", target).findingStatus.b).toBe("resolved")
  })

  it("derives and counts lifecycle states with explicit decisions taking precedence", () => {
    expect(findingLifecycleState(undefined)).toBe("open")
    expect(findingLifecycleState(undefined, 1)).toBe("in_progress")
    expect(findingLifecycleState("flagged")).toBe("in_progress")
    expect(findingLifecycleState("resolved", 2)).toBe("resolved")
    expect(findingLifecycleState("dismissed", 2)).toBe("dismissed")
    expect(countLifecycleStates(
      ["open", "conversation", "flagged", "fixed", "discarded"].map((id) => ({ id })),
      { flagged: "flagged", fixed: "resolved", discarded: "dismissed" },
      { conversation: 1, fixed: 2, discarded: 3 },
    )).toEqual({ inProgress: 2, open: 1, resolved: 1, dismissed: 1, total: 5 })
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
