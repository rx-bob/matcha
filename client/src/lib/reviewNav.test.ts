import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { backNavigation, cacheFile, cachedFile, clearReviewFileCache, createNavigationHistory, createReviewApi, forwardNavigation, jumpToBreadcrumb, pushNavigation, reviewArtifactFromPath } from "./reviewNav.ts"
import type { DiscussRequest } from "./reviewNav.ts"

const discussion: DiscussRequest = {
  findingId: "finding-1",
  title: "Ownership check",
  reason: "Verify the owner",
  severity: "critical",
  anchor: { file: "src/Order.java", startLine: 5, endLine: 8 },
  backend: "codex",
  model: "gpt-5.4",
  messages: [{ role: "user", text: "How should this be fixed?" }],
}

describe("reviewNav", () => {
  beforeEach(clearReviewFileCache)
  afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals() })

  it("extracts and decodes artifact paths from serve URLs", () => {
    expect(reviewArtifactFromPath("/artifacts/reviews/pr%2F42.html")).toBe("reviews/pr/42.html")
    expect(reviewArtifactFromPath("file:///tmp/review.html")).toBeNull()
  })

  it("supports push, back, forward, and breadcrumb branching", () => {
    let history = createNavigationHistory({ path: "A.java", line: 1, col: 1 })
    history = pushNavigation(history, { path: "B.java", line: 4, col: 2 })
    history = pushNavigation(history, { path: "C.java", line: 8, col: 3 })
    history = backNavigation(history)
    expect(history.entries[history.index].path).toBe("B.java")
    history = jumpToBreadcrumb(history, 0)
    history = pushNavigation(history, { path: "D.java", line: 2, col: 1 })
    expect(history.entries.map((entry) => entry.path)).toEqual(["A.java", "D.java"])
    expect(forwardNavigation(history).index).toBe(history.index)
  })

  it("uses a bounded LRU cache for file reads", () => {
    cacheFile("a", { path: "a", language: "java", content: "a", lineCount: 1, truncated: false }, 2)
    cacheFile("b", { path: "b", language: "java", content: "b", lineCount: 1, truncated: false }, 2)
    expect(cachedFile("a")?.content).toBe("a")
    cacheFile("c", { path: "c", language: "java", content: "c", lineCount: 1, truncated: false }, 2)
    expect(cachedFile("b")).toBeNull()
  })

  it("returns a graceful offline state without browser serving", async () => {
    const api = createReviewApi(null)
    expect(api.online).toBe(false)
    expect((await api.fetchStatus()).lsp.state).toBe("unavailable")
    await expect(api.fetchFile("src/Main.java")).rejects.toThrow("Serve with matcha serve")
    expect(await api.fetchBackends()).toEqual({ available: false, backends: [] })
    expect(await api.discussFinding(discussion)).toMatchObject({ available: false, message: expect.stringContaining("Offline") })
  })

  it("fetches the catalog and posts a discussion with its artifact and abort signal", async () => {
    vi.stubGlobal("window", { location: { protocol: "http:" } })
    const backends = [{ id: "codex", available: true, models: [{ id: "gpt-5.4", name: "GPT 5.4" }] }]
    const reply = { reply: "**Check the owner.**", backend: "codex", model: "gpt-5.4", sessionId: "thread-1" }
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(Response.json({ backends }))
      .mockResolvedValueOnce(Response.json(reply))
    vi.stubGlobal("fetch", fetchMock)
    const api = createReviewApi("team/review 4.html")
    const { signal } = new AbortController()
    expect(await api.fetchBackends(signal)).toEqual({ available: true, backends })
    expect(await api.discussFinding(discussion, signal)).toEqual({ available: true, ...reply })
    expect(fetchMock).toHaveBeenNthCalledWith(1, "/api/review/backends?artifact=team%2Freview+4.html", expect.objectContaining({ method: "GET", signal }))
    expect(fetchMock).toHaveBeenNthCalledWith(2, "/api/review/discuss?artifact=team%2Freview+4.html", expect.objectContaining({ method: "POST", body: JSON.stringify(discussion), signal }))
  })

  it("returns HTTP errors and propagates aborts for discussion requests", async () => {
    vi.stubGlobal("window", { location: { protocol: "http:" } })
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(Response.json({ message: "Artifact missing" }, { status: 404 }))
      .mockResolvedValueOnce(Response.json({ message: "Agent timeout" }, { status: 504 }))
      .mockImplementation(async (_url, { signal }) => signal.throwIfAborted())
    vi.stubGlobal("fetch", fetchMock)
    const api = createReviewApi("team/review.html")
    expect(await api.fetchBackends()).toEqual({ available: false, backends: [], message: "Artifact missing" })
    expect(await api.discussFinding(discussion)).toEqual({ available: false, message: "Agent timeout" })
    const controller = new AbortController()
    controller.abort()
    await expect(api.fetchBackends(controller.signal)).rejects.toMatchObject({ name: "AbortError" })
    await expect(api.discussFinding(discussion, controller.signal)).rejects.toMatchObject({ name: "AbortError" })
  })

  it("retries navigation while the server reports warming_up and returns unavailable cleanly", async () => {
    vi.useFakeTimers()
    vi.stubGlobal("window", { location: { protocol: "http:" } })
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ state: "warming_up", message: "indexing" }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ state: "ready", locations: [{ path: "src/Order.java", startLine: 7, startCol: 1 }] }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ state: "unavailable", message: "jdtls missing" }), { status: 200 }))
    vi.stubGlobal("fetch", fetchMock)
    const api = createReviewApi("review.html")
    const pending = api.fetchDefinition("src/Main.java", 2, 4)
    await vi.advanceTimersByTimeAsync(250)
    expect((await pending).locations?.[0].startLine).toBe(7)
    expect((await api.fetchDefinition("src/Main.java", 2, 4)).state).toBe("unavailable")
    expect(fetchMock).toHaveBeenCalledTimes(3)
  })

  it("uses an opaque source token without exposing a client path for recursive LSP reads", async () => {
    vi.stubGlobal("window", { location: { protocol: "http:" } })
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ state: "ready", locations: [] }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ path: "String.java", language: "java", content: "class String {}", lineCount: 1, truncated: false }), { status: 200 }))
    vi.stubGlobal("fetch", fetchMock)
    const api = createReviewApi("reviews/pr 42.html")
    await api.fetchDefinition(null, 3, 4, undefined, "source token")
    await api.fetchFile("ignored/path", "source token")
    const navigationUrl = new URL(fetchMock.mock.calls[0][0], "http://localhost")
    const fileUrl = new URL(fetchMock.mock.calls[1][0], "http://localhost")
    expect(navigationUrl.searchParams.get("token")).toBe("source token")
    expect(navigationUrl.searchParams.has("path")).toBe(false)
    expect(navigationUrl.searchParams.get("col")).toBe("4")
    expect(fileUrl.searchParams.get("token")).toBe("source token")
    expect(fileUrl.searchParams.has("path")).toBe(false)
    expect(navigationUrl.searchParams.get("artifact")).toBe("reviews/pr 42.html")
  })
})
