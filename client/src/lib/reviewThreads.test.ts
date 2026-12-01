import { describe, expect, it } from "vitest"
import { AGENT_BACKENDS, createFindingThread, defaultModelForBackend, formatDiscussionPrompt, loadAgentPreference, loadThreads, saveAgentPreference, saveThreads, type ThreadMessage } from "./reviewThreads.ts"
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
  }
}

const finding: ReviewFinding = {
  id: "ownership",
  severity: "critical",
  title: "Check ownership",
  reason: "Verify tenant scope.",
  anchor: { file: "src/Order.java", side: "new", startLine: 12, endLine: 14 },
  suggestedFix: "authorize(order);",
  relatedLocations: [],
}
const messages: ThreadMessage[] = [
  { id: "1", role: "user", text: "Where?", createdAt: "2026-11-30T12:00:00Z" },
  { id: "2", role: "assistant", text: "At the repository boundary.", backend: "codex", model: "gpt-5.4", createdAt: "2026-11-30T12:00:01Z" },
  { id: "3", role: "notice", text: "notice text", createdAt: "2026-11-30T12:00:02Z" },
]

describe("reviewThreads", () => {
  it("round-trips per-review messages, selected backend, custom model and collapse state", () => {
    const target = storage()
    const thread = { ...createFindingThread(finding.id, "opencode", "a/custom-model"), messages, collapsed: true, sessionId: "session" }
    saveThreads("a", { [finding.id]: thread }, target)
    expect(JSON.parse(target.getItem("matcha-review-threads:v1:a")!)[finding.id]).toEqual(thread)
    expect(loadThreads("a", target)).toEqual({ [finding.id]: thread })
    expect(loadThreads("b", target)).toEqual({})
  })

  it("recovers from malformed storage and falls back to an independent in-memory copy", () => {
    const target = storage()
    target.setItem("matcha-review-threads:v1:bad", "{")
    expect(loadThreads("bad", target)).toEqual({})
    const thread = createFindingThread(finding.id)
    saveThreads("memory", { [finding.id]: thread }, null)
    loadThreads("memory", null)[finding.id].collapsed = true
    expect(loadThreads("memory", null)[finding.id]).toEqual(thread)
  })

  it("provides model defaults for all backends and remembers the selected custom model", () => {
    const target = storage()
    target.setItem("matcha-review-agent-pref:v1", "{")
    expect(loadAgentPreference(target)).toEqual({ backend: "codex", model: defaultModelForBackend("codex") })
    for (const backend of AGENT_BACKENDS) {
      expect(createFindingThread(finding.id, backend).model).toBeTruthy()
      expect(createFindingThread(finding.id, backend, "custom").model).toBe("custom")
    }
    saveAgentPreference("cursor", "custom model", target)
    expect(JSON.parse(target.getItem("matcha-review-agent-pref:v1")!)).toEqual({ backend: "cursor", model: "custom model" })
    expect(loadAgentPreference(target)).toEqual({ backend: "cursor", model: "custom model" })
    expect(loadAgentPreference(null)).toEqual({ backend: "cursor", model: "custom model" })
  })

  it("formats a paste-ready prompt with context, history and the current question", () => {
    const prompt = formatDiscussionPrompt(finding, messages, "What would a patch look like?")
    for (const part of ["read-only", "[CRITICAL]: Check ownership", "src/Order.java:12-14", finding.reason, "authorize(order);", "Reviewer: Where?", "Agent: At the repository boundary.", "Question: What would a patch look like?"]) {
      expect(prompt).toContain(part)
    }
    expect(prompt).not.toContain("notice text")
    expect(formatDiscussionPrompt({ ...finding, anchor: null }, [], "Why?")).toContain("Location: Repository-wide")
  })
})
