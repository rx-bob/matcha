import { describe, expect, it } from "vitest"
import {
  compactReasonTags,
  diffFilePath,
  fileSignalsMap,
  filterBySignalCategory,
  formatFunctionMetricChips,
  formatRiskTooltip,
  formatSignalMarkdown,
  functionMetricAnchor,
  functionMetricBars,
  orderFilesForMode,
  orderReviewFileDiffs,
  partitionNoiseFiles,
  recommendedStartFile,
  signalCategoryCounts,
  signalCategoryLabels,
  signalItemsForPath,
  sortFilesByRisk,
  topStructuralSpikes,
} from "./reviewSignals.ts"
import type {
  DiffFileSummary,
  FileSignals,
  FunctionDelta,
  ReviewSignals,
  SignalItem,
} from "./reviewTypes.ts"

function summary(path: string, additions = 1, deletions = 0): DiffFileSummary {
  return { oldPath: path, newPath: path, status: "modified", additions, deletions }
}

function fn(name: string, startLine: number, patch: Partial<FunctionDelta> = {}): FunctionDelta {
  return {
    name,
    startLine,
    endLine: startLine + 10,
    cyclomaticBefore: 4,
    cyclomaticAfter: 4,
    cyclomaticDelta: 0,
    maxNestingBefore: 2,
    maxNestingAfter: 2,
    maxNestingDelta: 0,
    lineCountBefore: 20,
    lineCountAfter: 20,
    lineCountDelta: 0,
    paramCountBefore: 1,
    paramCountAfter: 1,
    signatureChanged: false,
    isPublic: true,
    emptyCatchAdded: 0,
    ...patch,
  }
}

function fileSignals(path: string, patch: Partial<FileSignals> = {}): FileSignals {
  return {
    path,
    riskTier: "low",
    riskScore: 10,
    riskReasons: [],
    noiseKind: null,
    churnTouches: 0,
    isHotspot: false,
    highRiskPathCategory: null,
    hasMatchingTestChange: null,
    escapeHatchCount: 0,
    maxFanIn: null,
    functions: [],
    changedSymbols: [],
    ...patch,
  }
}

function item(id: string, category: SignalItem["category"], file: string, relatedPaths: string[] = []): SignalItem {
  return {
    id,
    category,
    severity: "warning",
    title: id,
    reason: "reason",
    anchor: { file, side: "new", startLine: 1, endLine: 1 },
    relatedPaths,
  }
}

function signals(files: FileSignals[], items: SignalItem[] = [], patch: Partial<ReviewSignals["summary"]> = {}): ReviewSignals {
  return {
    summary: {
      highRiskFiles: 0,
      mediumRiskFiles: 0,
      lowRiskFiles: 0,
      noiseFiles: 0,
      complexitySpikes: 0,
      missingCoChanges: [],
      untestedFiles: 0,
      weakenedTests: 0,
      escapeHatches: 0,
      highRiskPaths: 0,
      historyAvailable: true,
      historyDays: 365,
      historyCommitCap: 2000,
      ...patch,
    },
    files,
    items,
  }
}

describe("reviewSignals", () => {
  it("indexes file signals and tolerates v1 documents without signals", () => {
    const risky = fileSignals("src/a.ts")
    expect(fileSignalsMap(signals([risky]))).toEqual(new Map([["src/a.ts", risky]]))
    expect(fileSignalsMap(null).size).toBe(0)
    expect(fileSignalsMap(undefined).size).toBe(0)
  })

  it("sorts by tier, then risk score desc, then path asc", () => {
    const map = fileSignalsMap(signals([
      fileSignals("src/low.ts", { riskTier: "low", riskScore: 99 }),
      fileSignals("src/high-b.ts", { riskTier: "high", riskScore: 40 }),
      fileSignals("src/high-a.ts", { riskTier: "high", riskScore: 40 }),
      fileSignals("src/high-top.ts", { riskTier: "high", riskScore: 90 }),
      fileSignals("src/medium.ts", { riskTier: "medium", riskScore: 55 }),
      fileSignals("pnpm-lock.yaml", { riskTier: "noise", riskScore: 0 }),
    ]))
    const files = [
      summary("src/low.ts"),
      summary("src/high-b.ts"),
      summary("src/high-a.ts"),
      summary("src/high-top.ts"),
      summary("src/medium.ts"),
      summary("pnpm-lock.yaml"),
    ]
    expect(sortFilesByRisk(files, map).map(diffFilePath)).toEqual([
      "src/high-top.ts",
      "src/high-a.ts",
      "src/high-b.ts",
      "src/medium.ts",
      "src/low.ts",
      "pnpm-lock.yaml",
    ])
  })

  it("sorts v1 documents without signals by path", () => {
    const map = fileSignalsMap(null)
    expect(sortFilesByRisk([summary("src/b.ts"), summary("src/a.ts")], map).map(diffFilePath)).toEqual([
      "src/a.ts",
      "src/b.ts",
    ])
  })

  it("partitions noise files away from substantive files", () => {
    const map = fileSignalsMap(signals([
      fileSignals("src/a.ts", { riskTier: "high" }),
      fileSignals("dist/a.js", { riskTier: "noise", noiseKind: "generated" }),
    ]))
    const partitioned = partitionNoiseFiles([summary("src/a.ts"), summary("dist/a.js")], map)
    expect(partitioned.substantive.map(diffFilePath)).toEqual(["src/a.ts"])
    expect(partitioned.noise.map(diffFilePath)).toEqual(["dist/a.js"])
  })

  it("recommends the highest risk file for a risky review", () => {
    const map = fileSignalsMap(signals([
      fileSignals("src/small.ts", { riskTier: "high", riskScore: 70 }),
      fileSignals("src/large.ts", { riskTier: "low", riskScore: 5 }),
      fileSignals("dist/large.js", { riskTier: "noise", riskScore: 0 }),
    ]))
    expect(diffFilePath(recommendedStartFile([
      summary("src/small.ts", 2, 1),
      summary("src/large.ts", 400, 120),
      summary("dist/large.js", 900, 900),
    ], map) ?? summary(""))).toBe("src/small.ts")
  })

  it("recommends the largest substantive file for an all-clear review", () => {
    const map = fileSignalsMap(signals([
      fileSignals("src/small.ts", { riskTier: "low", riskScore: 5 }),
      fileSignals("src/large.ts", { riskTier: "low", riskScore: 5 }),
      fileSignals("dist/huge.js", { riskTier: "noise", riskScore: 0 }),
    ]))
    expect(diffFilePath(recommendedStartFile([
      summary("src/small.ts", 2, 1),
      summary("src/large.ts", 40, 12),
      summary("dist/huge.js", 900, 900),
    ], map) ?? summary(""))).toBe("src/large.ts")
    expect(recommendedStartFile([], map)).toBeNull()
  })

  it("orders structural spikes by complexity, nesting, line growth, then path and line", () => {
    const risky = signals([
      fileSignals("src/b.ts", {
        riskTier: "high",
        functions: [
          fn("beta", 40, { cyclomaticDelta: 7, maxNestingDelta: 1, lineCountDelta: 10 }),
          fn("alpha", 10, { cyclomaticDelta: 7, maxNestingDelta: 3, lineCountDelta: 4 }),
        ],
      }),
      fileSignals("src/a.ts", {
        riskTier: "medium",
        functions: [
          fn("gamma", 20, { cyclomaticDelta: 7, maxNestingDelta: 3, lineCountDelta: 9 }),
          fn("flat", 1),
        ],
      }),
      fileSignals("dist/a.js", {
        riskTier: "noise",
        functions: [fn("noise", 1, { cyclomaticDelta: 99 })],
      }),
    ])
    const spikes = topStructuralSpikes(risky, 5)
    expect(spikes.map((spike) => `${spike.path}:${spike.fn.name}`)).toEqual([
      "src/a.ts:gamma",
      "src/b.ts:alpha",
      "src/b.ts:beta",
    ])
    expect(topStructuralSpikes(risky, 2)).toHaveLength(2)
    expect(topStructuralSpikes(null)).toEqual([])
  })

  it("filters files by signal category and ignores missing signals", () => {
    const payload = signals(
      [fileSignals("src/a.ts"), fileSignals("src/b.ts")],
      [item("sig:1", "complexity", "src/a.ts"), item("sig:2", "missing_co_change", "src/b.ts", ["src/c.ts"])],
    )
    const files = [summary("src/a.ts"), summary("src/b.ts"), summary("src/c.ts"), summary("src/d.ts")]
    expect(filterBySignalCategory(files, payload, "complexity").map(diffFilePath)).toEqual(["src/a.ts"])
    expect(filterBySignalCategory(files, payload, "missing_co_change").map(diffFilePath)).toEqual(["src/b.ts", "src/c.ts"])
    expect(filterBySignalCategory(files, payload, "hotspot")).toEqual([])
    expect(filterBySignalCategory(files, null, "complexity")).toHaveLength(4)
    expect(filterBySignalCategory(files, payload, null)).toHaveLength(4)
  })

  it("formats risk tooltips and function metric chips", () => {
    expect(formatRiskTooltip(null)).toBe("")
    expect(formatRiskTooltip(fileSignals("src/a.ts", { riskTier: "high", riskReasons: ["CC +7", "Hotspot (18 touches)"] }))).toBe("CC +7 · Hotspot (18 touches)")
    expect(formatRiskTooltip(fileSignals("src/a.ts"))).toBe("low risk · no threshold breaches")
    const delta = fn("capture", 40, {
      cyclomaticAfter: 11,
      cyclomaticDelta: 7,
      maxNestingAfter: 5,
      maxNestingDelta: 3,
      lineCountDelta: 24,
      signatureChanged: true,
      emptyCatchAdded: 1,
    })
    expect(formatFunctionMetricChips(delta, {
      symbolName: "Order#capture",
      file: "src/a.ts",
      line: 40,
      callerFiles: 14,
      totalRefs: 31,
      signatureOrDefChanged: true,
    })).toEqual(["CC 4→11 (+7)", "Nesting 2→5", "+24 lines", "API changed", "14 callers", "empty catch"])
    expect(formatFunctionMetricChips(fn("quiet", 1))).toEqual(["CC 4→4"])
    expect(formatFunctionMetricChips(fn("shrunk", 1, { lineCountDelta: -6 }))).toEqual(["CC 4→4", "−6 lines"])
  })

  it("orders diff files by risk or by tree path", () => {
    const payload = signals([
      fileSignals("src/z.ts", { riskTier: "medium", riskScore: 40 }),
      fileSignals("src/a.ts", { riskTier: "low", riskScore: 5 }),
      fileSignals("docs/lock.json", { riskTier: "noise", riskScore: 0, noiseKind: "lockfile" }),
    ])
    const files = [summary("src/a.ts"), summary("docs/lock.json"), summary("src/z.ts")]
    expect(orderFilesForMode(files, fileSignalsMap(payload), "risk").map(diffFilePath)).toEqual([
      "src/z.ts",
      "src/a.ts",
      "docs/lock.json",
    ])
    expect(orderFilesForMode(files, fileSignalsMap(payload), "tree").map(diffFilePath)).toEqual([
      "docs/lock.json",
      "src/a.ts",
      "src/z.ts",
    ])
  })

  it("orders rail switcher and diff column identically for reverse-ordered input", () => {
    const payload = signals([
      fileSignals("src/low.ts", { riskTier: "low", riskScore: 2 }),
      fileSignals("src/high.ts", { riskTier: "high", riskScore: 92 }),
      fileSignals("src/medium.ts", { riskTier: "medium", riskScore: 44 }),
      fileSignals("pnpm-lock.yaml", { riskTier: "noise", riskScore: 0, noiseKind: "lockfile" }),
    ])
    const map = fileSignalsMap(payload)
    const reversed = [summary("pnpm-lock.yaml"), summary("src/low.ts"), summary("src/medium.ts"), summary("src/high.ts")]
    const rail = orderFilesForMode(reversed, map, "risk").map(diffFilePath)
    const column = orderReviewFileDiffs(
      reversed.map((file) => ({ path: diffFilePath(file), summary: file, patch: "", parsed: undefined })),
      map,
      "risk",
    ).map((file) => file.path)
    expect(rail).toEqual(["src/high.ts", "src/medium.ts", "src/low.ts", "pnpm-lock.yaml"])
    expect(column).toEqual(rail)
    expect(orderFilesForMode(reversed, map, "tree").map(diffFilePath)).toEqual([
      "pnpm-lock.yaml",
      "src/high.ts",
      "src/low.ts",
      "src/medium.ts",
    ])
  })

  it("compacts risk reasons into short switcher tags", () => {
    expect(compactReasonTags(["CC +7", "Hotspot (18 touches)"])).toEqual(["CC +7", "Hotspot"])
    expect(compactReasonTags(["Public API changed", "No test change", "Escape hatch (2)"], 3)).toEqual([
      "API change",
      "No test",
      "Escape hatch",
    ])
    expect(compactReasonTags(["Missing co-change (src/x.ts)"])).toEqual(["Missing co-change"])
    expect(compactReasonTags(["CC +7"], 0)).toEqual([])
  })

  it("anchors function metric bars at startLine or clamps them to the first overlapping hunk", () => {
    const hunks = [{ additionStart: 39, additionCount: 5, firstAdditionLine: 41 }]
    expect(functionMetricAnchor(fn("capture", 40, { endLine: 48 }), hunks)).toEqual({ line: 40, clamped: false })
    expect(functionMetricAnchor(fn("capture", 3, { endLine: 48 }), hunks)).toEqual({ line: 41, clamped: true })
    expect(functionMetricAnchor(fn("capture", 3, { endLine: 44 }), [{ additionStart: 39, additionCount: 5 }])).toEqual({
      line: 39,
      clamped: true,
    })
    expect(functionMetricAnchor(fn("capture", 3, { endLine: 20 }), hunks)).toBeNull()
    expect(functionMetricAnchor(fn("capture", 40, { endLine: 48 }), [{ additionStart: 39, additionCount: 0 }])).toBeNull()
  })

  it("builds quiet metric bars for every modified function, stacking shared anchor lines", () => {
    const deep = fn("capture", 3, {
      endLine: 60,
      cyclomaticAfter: 11,
      cyclomaticDelta: 7,
      maxNestingAfter: 5,
      maxNestingDelta: 3,
      lineCountDelta: 24,
      signatureChanged: true,
      emptyCatchAdded: 1,
    })
    const twin = fn("captureTwin", 3, { endLine: 60, cyclomaticAfter: 6, cyclomaticDelta: 2 })
    const shallow = fn("settle", 40, { endLine: 44 })
    const fanIn = [{
      symbolName: "Order#capture",
      file: "src/a.ts",
      line: 12,
      callerFiles: 14,
      totalRefs: 31,
      signatureOrDefChanged: true,
    }]
    const bars = functionMetricBars(
      [deep, twin, shallow],
      [{ additionStart: 39, additionCount: 6, firstAdditionLine: 40 }],
      fanIn,
    )
    expect(bars).toEqual([
      {
        line: 40,
        label: "capture",
        chips: ["CC 4→11 (+7)", "Nesting 2→5", "+24 lines", "API changed", "14 callers", "empty catch"],
        clamped: true,
      },
      {
        line: 40,
        label: "captureTwin",
        chips: ["CC 4→6 (+2)", "14 callers"],
        clamped: true,
      },
      {
        line: 40,
        label: "settle",
        chips: ["CC 4→4"],
        clamped: false,
      },
    ])
    expect(functionMetricBars([deep, { ...deep }], [{ additionStart: 39, additionCount: 6 }], fanIn)).toHaveLength(1)
    expect(functionMetricBars([], [])).toEqual([])
  })

  it("groups signals per file and renders signal markdown", () => {
    const items = [item("sig:1", "complexity", "src/a.ts"), item("sig:2", "hotspot", "src/b.ts")]
    expect(signalItemsForPath(items, "src/a.ts").map((entry) => entry.id)).toEqual(["sig:1"])
    expect(signalItemsForPath(items, "src/c.ts")).toEqual([])
    const markdown = formatSignalMarkdown({
      ...items[0],
      anchor: { file: "src/a.ts", side: "new", startLine: 39, endLine: 41 },
      reason: "Complexity grew from 4 to 11.",
    })
    expect(markdown).toContain("**WARNING: sig:1**")
    expect(markdown).toContain("`src/a.ts:39-41`")
    expect(markdown).toContain("Signal: complexity")
  })

  it("counts non-zero signal categories with human labels and drops dismissed items", () => {
    const items = [
      item("sig:1", "complexity", "src/a.ts"),
      item("sig:2", "complexity", "src/b.ts"),
      item("sig:3", "missing_co_change", "src/c.ts"),
      item("sig:4", "high_risk_path", "src/d.ts"),
      item("sig:5", "function_length", "src/e.ts"),
    ]
    expect(signalCategoryCounts(items)).toEqual([
      { category: "complexity", label: "Complexity", count: 2 },
      { category: "missing_co_change", label: "Co-change", count: 1 },
      { category: "function_length", label: "Function length", count: 1 },
      { category: "high_risk_path", label: "High-risk path", count: 1 },
    ])
    expect(signalCategoryCounts(items, { "sig:1": "dismissed", "sig:5": "dismissed" })).toEqual([
      { category: "missing_co_change", label: "Co-change", count: 1 },
      { category: "complexity", label: "Complexity", count: 1 },
      { category: "high_risk_path", label: "High-risk path", count: 1 },
    ])
    expect(signalCategoryCounts([])).toEqual([])
    expect(signalCategoryLabels.blast_radius).toBe("Blast radius")
  })
})
