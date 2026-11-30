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

  it("maps patch files to canonical file summaries", () => {
    const parsed = parseReviewData(review)
    const files = parsePatchReviewFiles(parsed.diff.rawPatch, parsed.diff.files)
    expect(files).toHaveLength(1)
    expect(files[0].path).toBe("src/Order.java")
    expect(files[0].parsed).toBeTruthy()
  })
})
