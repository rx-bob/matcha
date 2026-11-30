import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { backNavigation, cacheFile, cachedFile, clearReviewFileCache, createNavigationHistory, createReviewApi, forwardNavigation, jumpToBreadcrumb, pushNavigation, reviewArtifactFromPath } from "./reviewNav.ts"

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
