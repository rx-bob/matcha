import { describe, expect, it } from "vitest"
import {
  diffFilePath,
  fileSignalsMap,
  filterBySignalCategory,
  formatFunctionMetricChips,
  formatRiskTooltip,
  partitionNoiseFiles,
  recommendedStartFile,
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
  })
})
