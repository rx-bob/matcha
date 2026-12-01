import { afterEach, describe, expect, it, vi } from "vitest"
import {
  createEmbeddedNavFromBase64,
  createEmbeddedNavFromBundle,
  decodeEmbeddedNavBase64,
  languageForPath,
  loadEmbeddedNav,
  type DualBundle,
  type NavOccurrence,
  type NavSnapshot,
} from "./embeddedNav.ts"

async function gzipBase64(bundle: unknown, wrapLines = false): Promise<string> {
  const encoded = new TextEncoder().encode(JSON.stringify(bundle))
  const stream = new Blob([encoded]).stream().pipeThrough(new CompressionStream("gzip"))
  const bytes = new Uint8Array(await new Response(stream).arrayBuffer())
  let binary = ""
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i])
  }
  const b64 = btoa(binary)
  if (!wrapLines) return b64
  return b64.match(/.{1,64}/g)?.join("\n") ?? b64
}

function buildRefs(
  fileCount: number,
  symbolCount: number,
  files: NavSnapshot["files"],
): { refs_offsets: number[]; refs: NavSnapshot["refs"] } {
  const counts = new Array<number>(symbolCount).fill(0)
  for (const file of files) {
    for (const occ of file.occurrences) {
      counts[occ.symbol_id] += 1
    }
  }
  const refs_offsets = new Array<number>(symbolCount + 1)
  let offset = 0
  for (let i = 0; i < symbolCount; i++) {
    refs_offsets[i] = offset
    offset += counts[i]
  }
  refs_offsets[symbolCount] = offset
  const cursors = refs_offsets.slice(0, symbolCount)
  const refs = new Array<NavSnapshot["refs"][number]>(offset)
  for (let fileId = 0; fileId < fileCount; fileId++) {
    for (const occ of files[fileId].occurrences) {
      const idx = cursors[occ.symbol_id]
      refs[idx] = { file_id: fileId, range: occ.range }
      cursors[occ.symbol_id] = idx + 1
    }
  }
  return { refs_offsets, refs }
}

function makeSnapshot(
  files: NavSnapshot["files"],
  symbols: NavSnapshot["symbols"],
  options?: { truncated?: boolean; included_files?: number; total_files?: number },
): NavSnapshot {
  const { refs_offsets, refs } = buildRefs(files.length, symbols.length, files)
  return {
    schema_version: 1,
    files,
    symbols,
    refs_offsets,
    refs,
    truncated: options?.truncated ?? false,
    included_files: options?.included_files ?? files.length,
    total_files: options?.total_files ?? files.length,
  }
}

function makeFixtureBundle(): DualBundle {
  const sharedText = "package app;\n\npublic class Shared {\n  void greet() {}\n}\n"
  const headOnlyText = "package app;\n\npublic class Runner {\n  void run() {\n    new Shared().greet();\n  }\n}\n"
  const baseOnlyText = "package app;\n\npublic class Legacy {\n  void oldCall() {}\n}\n"

  const headFiles: NavSnapshot["files"] = [
    {
      path: "src/Shared.java",
      blob_id: 0,
      occurrences: [
        {
          range: { start_line: 2, start_col: 13, end_line: 2, end_col: 19 },
          symbol_id: 0,
          is_definition: true,
        },
        {
          range: { start_line: 3, start_col: 7, end_line: 3, end_col: 12 },
          symbol_id: 1,
          is_definition: true,
        },
      ],
    },
    {
      path: "src/Runner.java",
      blob_id: 1,
      occurrences: [
        {
          range: { start_line: 4, start_col: 4, end_line: 4, end_col: 24 },
          symbol_id: 1,
          is_definition: false,
        },
        {
          range: { start_line: 4, start_col: 8, end_line: 4, end_col: 14 },
          symbol_id: 0,
          is_definition: false,
        },
        {
          range: { start_line: 4, start_col: 17, end_line: 4, end_col: 22 },
          symbol_id: 2,
          is_definition: false,
        },
      ],
    },
  ]

  const headSymbols: NavSnapshot["symbols"] = [
    {
      name: "Shared",
      hover_md: "```java\nclass Shared\n```\nShared class — v2 ✨",
      external: false,
      def_file: 0,
      def_range: { start_line: 2, start_col: 13, end_line: 2, end_col: 19 },
    },
    {
      name: "Shared#greet",
      hover_md: "```java\nvoid greet()\n```",
      external: false,
      def_file: 0,
      def_range: { start_line: 3, start_col: 7, end_line: 3, end_col: 12 },
    },
    {
      name: "java.util.List",
      hover_md: "```java\npublic interface List<E>\n```\nAn ordered collection.",
      external: true,
      def_file: null,
      def_range: null,
    },
  ]

  const baseFiles: NavSnapshot["files"] = [
    {
      path: "src/Shared.java",
      blob_id: 0,
      occurrences: [
        {
          range: { start_line: 2, start_col: 13, end_line: 2, end_col: 19 },
          symbol_id: 0,
          is_definition: true,
        },
      ],
    },
    {
      path: "src/Legacy.java",
      blob_id: 2,
      occurrences: [
        {
          range: { start_line: 3, start_col: 7, end_line: 3, end_col: 14 },
          symbol_id: 1,
          is_definition: true,
        },
      ],
    },
  ]

  const baseSymbols: NavSnapshot["symbols"] = [
    {
      name: "Shared",
      hover_md: "```java\nclass Shared\n```\nShared class — v1",
      external: false,
      def_file: 0,
      def_range: { start_line: 2, start_col: 13, end_line: 2, end_col: 19 },
    },
    {
      name: "Legacy#oldCall",
      hover_md: "```java\nvoid oldCall()\n```",
      external: false,
      def_file: 1,
      def_range: { start_line: 3, start_col: 7, end_line: 3, end_col: 14 },
    },
  ]

  return {
    schema_version: 1,
    blobs: [sharedText, headOnlyText, baseOnlyText],
    head: makeSnapshot(headFiles, headSymbols, { truncated: true, included_files: 2, total_files: 5 }),
    base: makeSnapshot(baseFiles, baseSymbols, { truncated: false, included_files: 2, total_files: 2 }),
    head_status: { state: "sliced", truncated: true, included_files: 2, total_files: 5, message: null },
    base_status: { state: "ready", truncated: false, included_files: 2, total_files: 2, message: null },
  }
}

describe("embeddedNav", () => {
  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it("returns null from loadEmbeddedNav when #nav-data is absent or empty", () => {
    expect(loadEmbeddedNav()).toBeNull()

    vi.stubGlobal("document", { getElementById: () => null })
    expect(loadEmbeddedNav()).toBeNull()

    vi.stubGlobal("document", { getElementById: () => ({ textContent: "   \n  " }) })
    expect(loadEmbeddedNav()).toBeNull()
  })

  it("lazily decodes gzip+base64 #nav-data once on first query", async () => {
    const bundle = makeFixtureBundle()
    const payload = await gzipBase64(bundle, true)
    vi.stubGlobal("document", {
      getElementById: (id: string) => (id === "nav-data" ? { textContent: `\n${payload}\n` } : null),
    })

    const parseSpy = vi.spyOn(JSON, "parse")
    const OriginalDecompressionStream = globalThis.DecompressionStream
    let decompressCount = 0
    vi.stubGlobal("DecompressionStream", class extends OriginalDecompressionStream {
      constructor(format: CompressionFormat) {
        decompressCount += 1
        super(format)
      }
    })

    const nav = loadEmbeddedNav()
    expect(nav).not.toBeNull()
    expect(nav?.loaded).toBe(false)
    expect(parseSpy).not.toHaveBeenCalled()
    expect(decompressCount).toBe(0)

    const [defResult, hoverResult] = await Promise.all([
      nav!.getDefinition("src/Runner.java", 5, 10, "head"),
      nav!.getHover("src/Shared.java", 3, 14, "head"),
    ])

    expect(nav?.loaded).toBe(true)
    expect(decompressCount).toBe(1)
    expect(parseSpy).toHaveBeenCalledTimes(1)
    expect(defResult.inSlice).toBe(true)
    expect(defResult.locations).toEqual([
      {
        path: "src/Shared.java",
        external: false,
        startLine: 3,
        startCol: 14,
        endLine: 3,
        endCol: 20,
      },
    ])
    expect(hoverResult.found).toBe(true)
    expect(hoverResult.markdown).toContain("Shared class — v2 ✨")

    const fileResult = await nav!.getFile("src/Shared.java", "base")
    expect(fileResult.inSlice).toBe(true)
    expect(fileResult.file?.content).toBe(bundle.blobs[0])
    expect(decompressCount).toBe(1)
    expect(parseSpy).toHaveBeenCalledTimes(1)
  })

  it("decodes real gzip+base64 bundles via decodeEmbeddedNavBase64", async () => {
    const bundle = makeFixtureBundle()
    const decoded = await decodeEmbeddedNavBase64(await gzipBase64(bundle))
    expect(decoded).toEqual(bundle)
  })

  it("resolves deduplicated blobs, file metadata, and base vs head differences", async () => {
    const bundle = makeFixtureBundle()
    const nav = createEmbeddedNavFromBase64(await gzipBase64(bundle))

    const headShared = await nav.getFile("src/Shared.java", "head")
    const baseShared = await nav.getFile("src/Shared.java", "base")
    expect(headShared).toEqual({
      inSlice: true,
      truncated: true,
      file: {
        path: "src/Shared.java",
        language: "java",
        content: bundle.blobs[0],
        lineCount: 5,
        truncated: false,
      },
    })
    expect(baseShared).toEqual({
      inSlice: true,
      truncated: false,
      file: {
        path: "src/Shared.java",
        language: "java",
        content: bundle.blobs[0],
        lineCount: 5,
        truncated: false,
      },
    })

    const headHover = await nav.getHover("src/Shared.java", 3, 14, "head")
    const baseHover = await nav.getHover("src/Shared.java", 3, 14, "base")
    expect(headHover.markdown).toContain("v2 ✨")
    expect(baseHover.markdown).toContain("v1")

    const baseLegacyDef = await nav.getDefinition("src/Legacy.java", 4, 8, "base")
    expect(baseLegacyDef.inSlice).toBe(true)
    expect(baseLegacyDef.truncated).toBe(false)
    expect(baseLegacyDef.locations?.[0]?.path).toBe("src/Legacy.java")

    const headLegacyDef = await nav.getDefinition("src/Legacy.java", 4, 8, "head")
    expect(headLegacyDef.inSlice).toBe(false)
    expect(headLegacyDef.truncated).toBe(true)
    expect(headLegacyDef.state).toBe("unavailable")
    expect(headLegacyDef.locations).toEqual([])
  })

  it("handles nested spans, exact boundaries, multi-line ranges, and duplicate definitions", async () => {
    const symbols: NavSnapshot["symbols"] = [
      {
        name: "outer",
        hover_md: "outer sym",
        external: false,
        def_file: 0,
        def_range: { start_line: 0, start_col: 0, end_line: 0, end_col: 30 },
      },
      {
        name: "inner",
        hover_md: "inner sym",
        external: false,
        def_file: 0,
        def_range: { start_line: 0, start_col: 4, end_line: 0, end_col: 12 },
      },
      {
        name: "innermost",
        hover_md: "innermost sym",
        external: false,
        def_file: 0,
        def_range: { start_line: 0, start_col: 6, end_line: 0, end_col: 10 },
      },
      {
        name: "multiline",
        hover_md: "multiline sym",
        external: false,
        def_file: 0,
        def_range: { start_line: 2, start_col: 2, end_line: 5, end_col: 10 },
      },
      {
        name: "dupRef",
        hover_md: "dup ref",
        external: false,
        def_file: 0,
        def_range: { start_line: 6, start_col: 0, end_line: 6, end_col: 5 },
      },
      {
        name: "dupDef",
        hover_md: "dup def",
        external: false,
        def_file: 0,
        def_range: { start_line: 6, start_col: 0, end_line: 6, end_col: 5 },
      },
    ]

    const occs: NavOccurrence[] = [
      { range: { start_line: 0, start_col: 0, end_line: 0, end_col: 30 }, symbol_id: 0, is_definition: true },
      { range: { start_line: 0, start_col: 4, end_line: 0, end_col: 12 }, symbol_id: 1, is_definition: true },
      { range: { start_line: 0, start_col: 6, end_line: 0, end_col: 10 }, symbol_id: 2, is_definition: true },
      { range: { start_line: 2, start_col: 2, end_line: 5, end_col: 10 }, symbol_id: 3, is_definition: true },
      { range: { start_line: 3, start_col: 2, end_line: 3, end_col: 6 }, symbol_id: 2, is_definition: false },
      { range: { start_line: 4, start_col: 0, end_line: 4, end_col: 5 }, symbol_id: 1, is_definition: false },
      { range: { start_line: 6, start_col: 0, end_line: 6, end_col: 5 }, symbol_id: 4, is_definition: false },
      { range: { start_line: 6, start_col: 0, end_line: 6, end_col: 5 }, symbol_id: 5, is_definition: true },
    ]

    const bundle: DualBundle = {
      schema_version: 1,
      blobs: ["a\n"],
      head: makeSnapshot([{ path: "src/main.zig", blob_id: 0, occurrences: occs }], symbols),
      base: null,
      head_status: { state: "ready", truncated: false, included_files: 1, total_files: 1, message: null },
      base_status: { state: "unavailable", truncated: false, included_files: 0, total_files: 0, message: "no base scip" },
    }
    const nav = createEmbeddedNavFromBundle(bundle)

    expect((await nav.getHover("src/main.zig", 1, 1)).symbolName).toBe("outer")
    expect((await nav.getHover("src/main.zig", 1, 5)).symbolName).toBe("inner")
    expect((await nav.getHover("src/main.zig", 1, 7)).symbolName).toBe("innermost")
    expect((await nav.getHover("src/main.zig", 1, 10)).symbolName).toBe("innermost")
    expect((await nav.getHover("src/main.zig", 1, 11)).symbolName).toBe("inner")
    expect((await nav.getHover("src/main.zig", 1, 13)).symbolName).toBe("outer")
    expect((await nav.getHover("src/main.zig", 1, 30)).symbolName).toBe("outer")
    expect((await nav.getHover("src/main.zig", 1, 31)).found).toBe(false)

    expect((await nav.getHover("src/main.zig", 3, 2)).found).toBe(false)
    expect((await nav.getHover("src/main.zig", 3, 3)).symbolName).toBe("multiline")
    expect((await nav.getHover("src/main.zig", 4, 3)).symbolName).toBe("innermost")
    expect((await nav.getHover("src/main.zig", 4, 7)).symbolName).toBe("multiline")
    expect((await nav.getHover("src/main.zig", 5, 5)).symbolName).toBe("inner")
    expect((await nav.getHover("src/main.zig", 5, 8)).symbolName).toBe("multiline")
    expect((await nav.getHover("src/main.zig", 6, 10)).symbolName).toBe("multiline")
    expect((await nav.getHover("src/main.zig", 6, 11)).found).toBe(false)

    expect((await nav.getHover("src/main.zig", 7, 2)).symbolName).toBe("dupDef")
    expect((await nav.getHover("src/main.zig", 0, 1)).found).toBe(false)
    expect((await nav.getDefinition("src/main.zig", 1, 0)).locations).toEqual([])
  })

  it("performs O(log n) lookup across large sorted occurrence tables", async () => {
    const occs: NavOccurrence[] = []
    for (let i = 0; i < 10000; i++) {
      occs.push({
        range: { start_line: i, start_col: 2, end_line: i, end_col: 8 },
        symbol_id: 0,
        is_definition: i === 0,
      })
    }
    const bundle: DualBundle = {
      schema_version: 1,
      blobs: [],
      head: makeSnapshot(
        [{ path: "src/big.ts", blob_id: null, occurrences: occs }],
        [
          {
            name: "tick",
            hover_md: "function tick(): void",
            external: false,
            def_file: 0,
            def_range: { start_line: 0, start_col: 2, end_line: 0, end_col: 8 },
          },
        ],
      ),
      base: null,
      head_status: { state: "ready", truncated: false, included_files: 1, total_files: 1, message: null },
      base_status: { state: "unavailable", truncated: false, included_files: 0, total_files: 0, message: null },
    }
    const nav = createEmbeddedNavFromBundle(bundle)

    const hit = await nav.getDefinition("src/big.ts", 8766, 5)
    expect(hit.locations).toEqual([
      { path: "src/big.ts", external: false, startLine: 1, startCol: 3, endLine: 1, endCol: 9 },
    ])
    expect((await nav.getHover("src/big.ts", 8766, 9)).found).toBe(false)
  })

  it("handles external symbols, references, unavailable sides, and truncated slice boundaries", async () => {
    const bundle = makeFixtureBundle()
    bundle.head!.symbols.push({
      name: "PrunedHelper",
      hover_md: "```java\nclass PrunedHelper\n```",
      external: false,
      def_file: null,
      def_range: null,
    })
    bundle.head!.files[1].occurrences.push({
      range: { start_line: 5, start_col: 4, end_line: 5, end_col: 16 },
      symbol_id: 3,
      is_definition: false,
    })
    const rebuilt = makeSnapshot(bundle.head!.files, bundle.head!.symbols, {
      truncated: true,
      included_files: 2,
      total_files: 5,
    })
    bundle.head = rebuilt

    const nav = createEmbeddedNavFromBundle(bundle)

    const extHover = await nav.getHover("src/Runner.java", 5, 18, "head")
    expect(extHover).toEqual({
      inSlice: true,
      truncated: true,
      state: "ready",
      found: true,
      external: true,
      symbolName: "java.util.List",
      markdown: "```java\npublic interface List<E>\n```\nAn ordered collection.",
      range: { startLine: 5, startCol: 18, endLine: 5, endCol: 23 },
    })

    const extDef = await nav.getDefinition("src/Runner.java", 5, 18, "head")
    expect(extDef).toEqual({
      inSlice: true,
      truncated: true,
      state: "ready",
      external: true,
      symbolName: "java.util.List",
      markdown: "```java\npublic interface List<E>\n```\nAn ordered collection.",
      locations: [],
    })

    const refs = await nav.getReferences("src/Shared.java", 4, 8, "head")
    expect(refs.inSlice).toBe(true)
    expect(refs.truncated).toBe(true)
    expect(refs.locations).toEqual([
      { path: "src/Shared.java", external: false, startLine: 4, startCol: 8, endLine: 4, endCol: 13 },
      { path: "src/Runner.java", external: false, startLine: 5, startCol: 5, endLine: 5, endCol: 25 },
    ])

    const prunedDef = await nav.getDefinition("src/Runner.java", 6, 5, "head")
    expect(prunedDef.inSlice).toBe(false)
    expect(prunedDef.truncated).toBe(true)
    expect(prunedDef.state).toBe("unavailable")
    expect(prunedDef.locations).toEqual([])

    const missingFile = await nav.getFile("src/OutOfSlice.java", "head")
    expect(missingFile).toEqual({ inSlice: false, truncated: true, file: null })

    const missingBaseFile = await nav.getFile("src/OutOfSlice.java", "base")
    expect(missingBaseFile).toEqual({ inSlice: false, truncated: false, file: null })

    const unavailableBundle: DualBundle = {
      schema_version: 1,
      blobs: [],
      head: null,
      base: null,
      head_status: { state: "unavailable", truncated: false, included_files: 0, total_files: 0, message: "head missing" },
      base_status: { state: "unavailable", truncated: false, included_files: 0, total_files: 0, message: "base missing" },
    }
    const unavailableNav = createEmbeddedNavFromBundle(unavailableBundle)
    expect(await unavailableNav.getStatus("base")).toEqual(unavailableBundle.base_status)
    expect(await unavailableNav.getFile("a.ts", "head")).toEqual({
      inSlice: false,
      truncated: false,
      file: null,
      message: "head missing",
    })
    expect(await unavailableNav.getDefinition("a.ts", 1, 1, "base")).toEqual({
      inSlice: false,
      truncated: false,
      state: "unavailable",
      locations: [],
      message: "base missing",
    })
    expect(await unavailableNav.getReferences("a.ts", 1, 1, "base")).toEqual({
      inSlice: false,
      truncated: false,
      state: "unavailable",
      locations: [],
      message: "base missing",
    })
    expect(await unavailableNav.getHover("a.ts", 1, 1, "base")).toEqual({
      inSlice: false,
      truncated: false,
      state: "unavailable",
      found: false,
      external: false,
      message: "base missing",
    })
  })

  it("maps file extensions and line counts accurately", async () => {
    expect(languageForPath("src/App.svelte")).toBe("svelte")
    expect(languageForPath("src/main.zig")).toBe("zig")
    expect(languageForPath("src/index.ts")).toBe("typescript")
    expect(languageForPath(".gitignore")).toBe("text")
    expect(languageForPath("Makefile")).toBe("text")

    const bundle: DualBundle = {
      schema_version: 1,
      blobs: ["", "single line", "line1\nline2\n"],
      head: makeSnapshot(
        [
          { path: "empty.txt", blob_id: 0, occurrences: [] },
          { path: "noeol.py", blob_id: 1, occurrences: [] },
          { path: "eol.rs", blob_id: 2, occurrences: [] },
          { path: "noblob.rb", blob_id: null, occurrences: [] },
        ],
        [],
      ),
      base: null,
      head_status: { state: "ready", truncated: false, included_files: 4, total_files: 4, message: null },
      base_status: { state: "unavailable", truncated: false, included_files: 0, total_files: 0, message: null },
    }
    const nav = createEmbeddedNavFromBundle(bundle)
    expect((await nav.getFile("empty.txt")).file?.lineCount).toBe(0)
    expect((await nav.getFile("noeol.py")).file).toEqual({
      path: "noeol.py",
      language: "python",
      content: "single line",
      lineCount: 1,
      truncated: false,
    })
    expect((await nav.getFile("eol.rs")).file?.lineCount).toBe(2)
    expect(await nav.getFile("noblob.rb")).toEqual({ inSlice: false, truncated: false, file: null })
  })

  it("rejects malformed gzip, unsupported versions, unsorted occurrences, and bad indices", async () => {
    await expect(decodeEmbeddedNavBase64(btoa("not-gzip"))).rejects.toThrow()

    const badVersion = { ...makeFixtureBundle(), schema_version: 2 }
    await expect(decodeEmbeddedNavBase64(await gzipBase64(badVersion))).rejects.toThrow("Unsupported NavIndex bundle schema version")

    const badBlob = makeFixtureBundle()
    badBlob.head!.files[0].blob_id = 99
    await expect(createEmbeddedNavFromBundle(badBlob).ready()).rejects.toThrow("Invalid NavIndex blob reference")

    const unsorted = makeFixtureBundle()
    unsorted.head!.files[1].occurrences.reverse()
    await expect(createEmbeddedNavFromBundle(unsorted).ready()).rejects.toThrow("Unsorted NavIndex occurrences")
  })
})
