import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { createEmbeddedNavFromBundle, type DualBundle, type NavSnapshot } from "./embeddedNav.ts"
import {
  backNavigation,
  cacheFile,
  cachedFile,
  clearReviewFileCache,
  createNavigationHistory,
  createReviewApi,
  forwardNavigation,
  jumpToBreadcrumb,
  navigationCurrent,
  pushNavigation,
  reviewArtifactFromPath,
} from "./reviewNav.ts"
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

function makeTestBundle(options?: { headTruncated?: boolean }): DualBundle {
  const headFiles: NavSnapshot["files"] = [
    {
      path: "src/Main.java",
      blob_id: 0,
      occurrences: [
        {
          range: { start_line: 2, start_col: 6, end_line: 2, end_col: 12 },
          symbol_id: 0,
          is_definition: false,
        },
        {
          range: { start_line: 3, start_col: 6, end_line: 3, end_col: 10 },
          symbol_id: 1,
          is_definition: false,
        },
        {
          range: { start_line: 4, start_col: 6, end_line: 4, end_col: 12 },
          symbol_id: 2,
          is_definition: false,
        },
      ],
    },
    {
      path: "src/Helper.java",
      blob_id: 1,
      occurrences: [
        {
          range: { start_line: 1, start_col: 13, end_line: 1, end_col: 19 },
          symbol_id: 0,
          is_definition: true,
        },
      ],
    },
  ]

  const headSymbols: NavSnapshot["symbols"] = [
    {
      name: "Helper",
      hover_md: "```java\nclass Helper\n```\nHead helper.",
      external: false,
      def_file: 1,
      def_range: { start_line: 1, start_col: 13, end_line: 1, end_col: 19 },
    },
    {
      name: "java.util.List",
      hover_md: "```java\ninterface List<E>\n```\nExternal collection.",
      external: true,
      def_file: null,
      def_range: null,
    },
    {
      name: "OutOfSliceTarget",
      hover_md: "```java\nclass OutOfSliceTarget\n```",
      external: false,
      def_file: null,
      def_range: null,
    },
  ]

  const baseFiles: NavSnapshot["files"] = [
    {
      path: "src/Main.java",
      blob_id: 2,
      occurrences: [
        {
          range: { start_line: 1, start_col: 6, end_line: 1, end_col: 12 },
          symbol_id: 0,
          is_definition: false,
        },
      ],
    },
    {
      path: "src/Legacy.java",
      blob_id: 3,
      occurrences: [
        {
          range: { start_line: 0, start_col: 13, end_line: 0, end_col: 19 },
          symbol_id: 0,
          is_definition: true,
        },
      ],
    },
  ]

  const baseSymbols: NavSnapshot["symbols"] = [
    {
      name: "Legacy",
      hover_md: "```java\nclass Legacy\n```\nBase legacy.",
      external: false,
      def_file: 1,
      def_range: { start_line: 0, start_col: 13, end_line: 0, end_col: 19 },
    },
  ]

  const headTruncated = options?.headTruncated ?? true
  return {
    schema_version: 1,
    blobs: [
      "package app;\nclass Main {\n  Helper h;\n  List l;\n  OutOfSliceTarget o;\n}\n",
      "package app;\npublic class Helper {}\n",
      "package app;\nclass Main {\n  Legacy l;\n}\n",
      "public class Legacy {}\n",
    ],
    head: {
      schema_version: 1,
      files: headFiles,
      symbols: headSymbols,
      refs_offsets: [0, 2, 3, 4],
      refs: [
        { file_id: 0, range: headFiles[0].occurrences[0].range },
        { file_id: 1, range: headFiles[1].occurrences[0].range },
        { file_id: 0, range: headFiles[0].occurrences[1].range },
        { file_id: 0, range: headFiles[0].occurrences[2].range },
      ],
      truncated: headTruncated,
      included_files: 2,
      total_files: headTruncated ? 5 : 2,
    },
    base: {
      schema_version: 1,
      files: baseFiles,
      symbols: baseSymbols,
      refs_offsets: [0, 2],
      refs: [
        { file_id: 0, range: baseFiles[0].occurrences[0].range },
        { file_id: 1, range: baseFiles[1].occurrences[0].range },
      ],
      truncated: false,
      included_files: 2,
      total_files: 2,
    },
    head_status: {
      state: headTruncated ? "sliced" : "ready",
      truncated: headTruncated,
      included_files: 2,
      total_files: headTruncated ? 5 : 2,
      message: null,
    },
    base_status: {
      state: "ready",
      truncated: false,
      included_files: 2,
      total_files: 2,
      message: null,
    },
  }
}

describe("reviewNav", () => {
  beforeEach(clearReviewFileCache)
  afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals() })

  it("extracts and decodes artifact paths from serve URLs", () => {
    expect(reviewArtifactFromPath("/artifacts/reviews/pr%2F42.html")).toBe("reviews/pr/42.html")
    expect(reviewArtifactFromPath("file:///tmp/review.html")).toBeNull()
  })

  it("supports push, back, forward, breadcrumb branching, and default side tracking", () => {
    let history = createNavigationHistory({ path: "A.java", line: 1, col: 1 })
    expect(navigationCurrent(history)?.side).toBe("head")
    history = pushNavigation(history, { path: "B.java", line: 4, col: 2, side: "base" })
    history = pushNavigation(history, { path: "C.java", line: 8, col: 3 })
    history = backNavigation(history)
    expect(history.entries[history.index].path).toBe("B.java")
    expect(history.entries[history.index].side).toBe("base")
    history = jumpToBreadcrumb(history, 0)
    history = pushNavigation(history, { path: "D.java", line: 2, col: 1, side: "base" })
    expect(history.entries.map((entry) => `${entry.side}:${entry.path}`)).toEqual(["head:A.java", "base:D.java"])
    expect(forwardNavigation(history).index).toBe(history.index)
  })

  it("uses a bounded LRU cache for file reads", () => {
    cacheFile("a", { path: "a", language: "java", content: "a", lineCount: 1, truncated: false }, 2)
    cacheFile("b", { path: "b", language: "java", content: "b", lineCount: 1, truncated: false }, 2)
    expect(cachedFile("a")?.content).toBe("a")
    cacheFile("c", { path: "c", language: "java", content: "c", lineCount: 1, truncated: false }, 2)
    expect(cachedFile("b")).toBeNull()
  })

  it("returns a graceful offline state without embedded nav or browser serving", async () => {
    const api = createReviewApi(null, "", null)
    expect(api.online).toBe(false)
    expect(api.embedded).toBe(false)
    expect(api.navAvailable).toBe(false)
    expect((await api.fetchStatus()).lsp.state).toBe("unavailable")
    await expect(api.fetchFile("src/Main.java")).rejects.toThrow("Serve with matcha serve")
    expect(await api.fetchDefinition("src/Main.java", 1, 1)).toMatchObject({ state: "unavailable", locations: [] })
    expect(await api.fetchReferences("src/Main.java", 1, 1)).toMatchObject({ state: "unavailable", locations: [] })
    expect(await api.fetchHover("src/Main.java", 1, 1)).toMatchObject({ state: "unavailable", found: false })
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
    const api = createReviewApi("team/review 4.html", "", null)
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
    const api = createReviewApi("team/review.html", "", null)
    expect(await api.fetchBackends()).toEqual({ available: false, backends: [], message: "Artifact missing" })
    expect(await api.discussFinding(discussion)).toEqual({ available: false, message: "Agent timeout" })
    const controller = new AbortController()
    controller.abort()
    await expect(api.fetchBackends(controller.signal)).rejects.toMatchObject({ name: "AbortError" })
    await expect(api.discussFinding(discussion, controller.signal)).rejects.toMatchObject({ name: "AbortError" })
  })

  it("resolves embedded-first hits offline on both base and head with zero network requests", async () => {
    vi.stubGlobal("window", { location: { protocol: "file:" } })
    const fetchMock = vi.fn()
    vi.stubGlobal("fetch", fetchMock)
    const embedded = createEmbeddedNavFromBundle(makeTestBundle({ headTruncated: true }))
    const api = createReviewApi(null, "", embedded)

    expect(api.online).toBe(false)
    expect(api.embedded).toBe(true)
    expect(api.navAvailable).toBe(true)

    const headStatus = await api.fetchStatus("head")
    expect(headStatus.available).toBe(true)
    expect(headStatus.headReady).toBe(true)
    expect(headStatus.baseReady).toBe(true)
    expect(headStatus.nav?.state).toBe("sliced")

    const baseFile = await api.fetchFile("src/Main.java", "base")
    expect(baseFile.content).toContain("Legacy l;")

    const baseDef = await api.fetchDefinition("src/Main.java", 2, 8, "base")
    expect(baseDef.state).toBe("ready")
    expect(baseDef.locations).toEqual([
      { path: "src/Legacy.java", external: false, startLine: 1, startCol: 14, endLine: 1, endCol: 20 },
    ])

    const headRefs = await api.fetchReferences("src/Main.java", 3, 8, "head")
    expect(headRefs.state).toBe("ready")
    expect(headRefs.locations).toHaveLength(2)

    const externalHover = await api.fetchHover("src/Main.java", 4, 8, "head")
    expect(externalHover).toMatchObject({
      state: "ready",
      found: true,
      external: true,
      symbolName: "java.util.List",
    })

    const externalDef = await api.fetchDefinition("src/Main.java", 4, 8, "head")
    expect(externalDef).toMatchObject({
      state: "ready",
      external: true,
      symbolName: "java.util.List",
      locations: [],
    })

    expect(fetchMock).not.toHaveBeenCalled()
  })

  it("returns a clear standalone file:// slice-boundary notice when out-of-slice", async () => {
    vi.stubGlobal("window", { location: { protocol: "file:" } })
    const fetchMock = vi.fn()
    vi.stubGlobal("fetch", fetchMock)
    const embedded = createEmbeddedNavFromBundle(makeTestBundle({ headTruncated: true }))
    const api = createReviewApi(null, "", embedded)

    await expect(api.fetchFile("src/FarAway.java", "head")).rejects.toThrow("outside the embedded head slice")
    await expect(api.fetchFile("src/FarAway.java", "head")).rejects.toThrow("matcha serve")

    const outDef = await api.fetchDefinition("src/Main.java", 5, 8, "head")
    expect(outDef.state).toBe("unavailable")
    expect(outDef.locations).toEqual([])
    expect(outDef.message).toContain("outside the embedded head slice")

    const outRefs = await api.fetchReferences("src/FarAway.java", 1, 1, "head")
    expect(outRefs.state).toBe("unavailable")
    expect(outRefs.message).toContain("outside the embedded head slice")

    const outHover = await api.fetchHover("src/FarAway.java", 1, 1, "head")
    expect(outHover.state).toBe("unavailable")
    expect(outHover.found).toBe(false)
    expect(outHover.message).toContain("outside the embedded head slice")

    expect(fetchMock).not.toHaveBeenCalled()
  })

  it("falls back to matcha serve with side=base|head when out-of-slice and online", async () => {
    vi.stubGlobal("window", { location: { protocol: "http:" } })
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(Response.json({
        path: "src/FarAway.java",
        language: "java",
        content: "class FarAway {}",
        lineCount: 1,
        truncated: false,
      }))
      .mockResolvedValueOnce(Response.json({
        state: "ready",
        locations: [{ path: "src/OutOfSliceTarget.java", external: false, startLine: 1, startCol: 14, endLine: 1, endCol: 30 }],
      }))
      .mockResolvedValueOnce(Response.json({
        state: "ready",
        locations: [{ path: "src/Other.java", external: false, startLine: 4, startCol: 2, endLine: 4, endCol: 9 }],
      }))
      .mockResolvedValueOnce(Response.json({
        state: "ready",
        found: true,
        external: false,
        symbolName: "FarAway",
        markdown: "```java\nclass FarAway\n```",
      }))
    vi.stubGlobal("fetch", fetchMock)
    const embedded = createEmbeddedNavFromBundle(makeTestBundle({ headTruncated: true }))
    const api = createReviewApi("reviews/pr 42.html", "", embedded)

    const inSlice = await api.fetchFile("src/Helper.java", "head")
    expect(inSlice.content).toContain("public class Helper")
    expect(fetchMock).toHaveBeenCalledTimes(0)

    const outFile = await api.fetchFile("src/FarAway.java", "head")
    expect(outFile.content).toBe("class FarAway {}")

    const outDef = await api.fetchDefinition("src/Main.java", 5, 8, "head")
    expect(outDef.locations?.[0].path).toBe("src/OutOfSliceTarget.java")

    const outRefs = await api.fetchReferences("src/FarAway.java", 3, 2, "base")
    expect(outRefs.locations?.[0].path).toBe("src/Other.java")

    const outHover = await api.fetchHover("src/FarAway.java", 1, 7, "base")
    expect(outHover.markdown).toContain("class FarAway")

    expect(fetchMock).toHaveBeenCalledTimes(4)
    const fileUrl = new URL(fetchMock.mock.calls[0][0], "http://localhost")
    const defUrl = new URL(fetchMock.mock.calls[1][0], "http://localhost")
    const refsUrl = new URL(fetchMock.mock.calls[2][0], "http://localhost")
    const hoverUrl = new URL(fetchMock.mock.calls[3][0], "http://localhost")

    expect(fileUrl.pathname).toBe("/api/review/file")
    expect(fileUrl.searchParams.get("side")).toBe("head")
    expect(fileUrl.searchParams.get("path")).toBe("src/FarAway.java")
    expect(fileUrl.searchParams.get("artifact")).toBe("reviews/pr 42.html")

    expect(defUrl.pathname).toBe("/api/review/definition")
    expect(defUrl.searchParams.get("side")).toBe("head")
    expect(defUrl.searchParams.get("line")).toBe("5")
    expect(defUrl.searchParams.get("col")).toBe("8")

    expect(refsUrl.pathname).toBe("/api/review/references")
    expect(refsUrl.searchParams.get("side")).toBe("base")

    expect(hoverUrl.pathname).toBe("/api/review/hover")
    expect(hoverUrl.searchParams.get("side")).toBe("base")
  })

  it("forwards side=base and side=head and separates file cache entries by side", async () => {
    vi.stubGlobal("window", { location: { protocol: "http:" } })
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(Response.json({ path: "src/Shared.java", language: "java", content: "v1", lineCount: 1, truncated: false }))
      .mockResolvedValueOnce(Response.json({ path: "src/Shared.java", language: "java", content: "v2", lineCount: 1, truncated: false }))
      .mockResolvedValueOnce(Response.json({ available: true, checkoutExists: true, headReady: true, baseReady: true, nav: { state: "ready" }, lsp: { state: "ready" } }))
    vi.stubGlobal("fetch", fetchMock)
    const api = createReviewApi("review.html", "", null)

    expect((await api.fetchFile("src/Shared.java", "base")).content).toBe("v1")
    expect((await api.fetchFile("src/Shared.java", "head")).content).toBe("v2")
    expect((await api.fetchFile("src/Shared.java", "base")).content).toBe("v1")
    await api.fetchStatus("base", "src/Shared.java")

    expect(fetchMock).toHaveBeenCalledTimes(3)
    const baseFileUrl = new URL(fetchMock.mock.calls[0][0], "http://localhost")
    const headFileUrl = new URL(fetchMock.mock.calls[1][0], "http://localhost")
    const statusUrl = new URL(fetchMock.mock.calls[2][0], "http://localhost")
    expect(baseFileUrl.searchParams.get("side")).toBe("base")
    expect(headFileUrl.searchParams.get("side")).toBe("head")
    expect(statusUrl.searchParams.get("side")).toBe("base")
    expect(statusUrl.searchParams.get("path")).toBe("src/Shared.java")
  })
})
