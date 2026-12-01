import type {
  DiffFileSummary,
  FileSignals,
  FunctionDelta,
  ReviewRiskTier,
  ReviewSignalCategory,
  ReviewSignals,
  SignalItem,
  SymbolFanIn,
} from "./reviewTypes"
import type { FindingTriageStatus } from "./reviewTriage"

export type ReviewSortMode = "risk" | "tree"

export const signalCategoryLabels: Record<ReviewSignalCategory, string> = {
  complexity: "Complexity",
  nesting: "Nesting",
  function_length: "Function length",
  api_change: "API change",
  hotspot: "Hotspot",
  missing_co_change: "Co-change",
  test_gap: "Test gap",
  weakened_test: "Weakened test",
  escape_hatch: "Escape hatch",
  high_risk_path: "High-risk path",
  blast_radius: "Blast radius",
}

export interface SignalCategoryCount {
  category: ReviewSignalCategory
  label: string
  count: number
}

export function signalCategoryCounts(
  items: readonly SignalItem[],
  statuses: Readonly<Record<string, FindingTriageStatus>> = {},
): SignalCategoryCount[] {
  const counts = new Map<ReviewSignalCategory, number>()
  for (const item of items) {
    if (statuses[item.id] === "dismissed") continue
    counts.set(item.category, (counts.get(item.category) ?? 0) + 1)
  }
  return [...counts.entries()]
    .map(([category, count]) => ({ category, label: signalCategoryLabels[category], count }))
    .sort((a, b) => b.count - a.count || a.label.localeCompare(b.label))
}

export const riskTierRank: Record<ReviewRiskTier, number> = {
  high: 0,
  medium: 1,
  low: 2,
  noise: 3,
}

export const riskTierBadge: Record<ReviewRiskTier, string> = {
  high: "H",
  medium: "M",
  low: "L",
  noise: "N",
}

export interface StructuralSpike {
  path: string
  fn: FunctionDelta
}

export interface DiffHunkRange {
  additionStart: number
  additionCount: number
  firstAdditionLine?: number
}

export interface FunctionMetricAnchor {
  line: number
  clamped: boolean
}

export interface FunctionMetricBar {
  line: number
  label: string
  chips: string[]
  clamped: boolean
}

export function diffFilePath(file: DiffFileSummary): string {
  return file.newPath || file.oldPath
}

export function fileSignalsMap(signals: ReviewSignals | null | undefined): Map<string, FileSignals> {
  const map = new Map<string, FileSignals>()
  for (const file of signals?.files ?? []) map.set(file.path, file)
  return map
}

function signalsFor(file: DiffFileSummary, signalsMap: Map<string, FileSignals>): FileSignals | null {
  return signalsMap.get(diffFilePath(file)) ?? signalsMap.get(file.oldPath) ?? null
}

export function sortFilesByRisk(
  files: DiffFileSummary[],
  signalsMap: Map<string, FileSignals>,
): DiffFileSummary[] {
  return [...files].sort((a, b) => {
    const left = signalsFor(a, signalsMap)
    const right = signalsFor(b, signalsMap)
    const tier = riskTierRank[left?.riskTier ?? "low"] - riskTierRank[right?.riskTier ?? "low"]
    if (tier !== 0) return tier
    const score = (right?.riskScore ?? 0) - (left?.riskScore ?? 0)
    if (score !== 0) return score
    return diffFilePath(a).localeCompare(diffFilePath(b))
  })
}

export function partitionNoiseFiles(
  files: DiffFileSummary[],
  signalsMap: Map<string, FileSignals>,
): { substantive: DiffFileSummary[]; noise: DiffFileSummary[] } {
  const substantive: DiffFileSummary[] = []
  const noise: DiffFileSummary[] = []
  for (const file of files) {
    if (signalsFor(file, signalsMap)?.riskTier === "noise") noise.push(file)
    else substantive.push(file)
  }
  return { substantive, noise }
}

export function orderFilesForMode(
  files: DiffFileSummary[],
  signalsMap: Map<string, FileSignals>,
  sortMode: ReviewSortMode,
): DiffFileSummary[] {
  if (sortMode === "risk") return sortFilesByRisk(files, signalsMap)
  return [...files].sort((a, b) => diffFilePath(a).localeCompare(diffFilePath(b)))
}

export function orderReviewFileDiffs<T extends { path: string; summary: DiffFileSummary }>(
  files: T[],
  signalsMap: Map<string, FileSignals>,
  sortMode: ReviewSortMode,
): T[] {
  if (sortMode === "tree") return [...files].sort((a, b) => a.path.localeCompare(b.path))
  const ranked = new Map<string, number>()
  orderFilesForMode(files.map((file) => file.summary), signalsMap, "risk").forEach((summary, index) => {
    ranked.set(summary.newPath, index)
    ranked.set(summary.oldPath, index)
  })
  return [...files].sort((a, b) => (ranked.get(a.path) ?? 0) - (ranked.get(b.path) ?? 0))
}

export function signalItemsForPath(items: SignalItem[], path: string): SignalItem[] {
  return items.filter((item) => item.anchor?.file === path)
}

export function recommendedStartFile(
  files: DiffFileSummary[],
  signalsMap: Map<string, FileSignals>,
): DiffFileSummary | null {
  if (!files.length) return null
  const { substantive } = partitionNoiseFiles(files, signalsMap)
  const candidates = substantive.length ? substantive : files
  const riskiest = sortFilesByRisk(candidates, signalsMap)[0]
  const tier = signalsFor(riskiest, signalsMap)?.riskTier
  if (tier === "high" || tier === "medium") return riskiest
  return [...candidates].sort((a, b) => {
    const size = b.additions + b.deletions - (a.additions + a.deletions)
    if (size !== 0) return size
    return diffFilePath(a).localeCompare(diffFilePath(b))
  })[0] ?? null
}

export function topStructuralSpikes(
  signals: ReviewSignals | null | undefined,
  limit = 5,
): StructuralSpike[] {
  const spikes: StructuralSpike[] = []
  for (const file of signals?.files ?? []) {
    if (file.riskTier === "noise") continue
    for (const fn of file.functions) {
      if (fn.cyclomaticDelta > 0 || fn.maxNestingDelta > 0) spikes.push({ path: file.path, fn })
    }
  }
  spikes.sort((a, b) => {
    const complexity = b.fn.cyclomaticDelta - a.fn.cyclomaticDelta
    if (complexity !== 0) return complexity
    const nesting = b.fn.maxNestingDelta - a.fn.maxNestingDelta
    if (nesting !== 0) return nesting
    const lines = b.fn.lineCountDelta - a.fn.lineCountDelta
    if (lines !== 0) return lines
    const path = a.path.localeCompare(b.path)
    if (path !== 0) return path
    return a.fn.startLine - b.fn.startLine
  })
  return spikes.slice(0, Math.max(limit, 0))
}

export function filterBySignalCategory(
  files: DiffFileSummary[],
  signals: ReviewSignals | null | undefined,
  category: ReviewSignalCategory | null,
): DiffFileSummary[] {
  if (!signals || !category) return [...files]
  const paths = new Set<string>()
  for (const item of signals.items) {
    if (item.category !== category) continue
    if (item.anchor?.file) paths.add(item.anchor.file)
    for (const path of item.relatedPaths) paths.add(path)
  }
  if (!paths.size) return []
  return files.filter((file) => paths.has(diffFilePath(file)) || paths.has(file.oldPath))
}

export function formatRiskTooltip(fileSignals: FileSignals | null | undefined): string {
  if (!fileSignals) return ""
  if (!fileSignals.riskReasons.length) return `${fileSignals.riskTier} risk · no threshold breaches`
  return fileSignals.riskReasons.join(" · ")
}

const compactReasonNames: Record<string, string> = {
  "Public API changed": "API change",
  "No test change": "No test",
}

export function compactReasonTags(reasons: string[], limit = 2): string[] {
  return reasons.slice(0, Math.max(limit, 0)).map((reason) => {
    const base = reason.replace(/\s*\(.*\)$/, "")
    return compactReasonNames[base] ?? base
  })
}

function signed(value: number): string {
  return `${value > 0 ? "+" : "−"}${Math.abs(value)}`
}

export function formatFunctionMetricChips(
  fnDelta: FunctionDelta,
  symbolFanIn?: SymbolFanIn | null,
): string[] {
  const chips = [
    `CC ${fnDelta.cyclomaticBefore}→${fnDelta.cyclomaticAfter}${fnDelta.cyclomaticDelta === 0 ? "" : ` (${signed(fnDelta.cyclomaticDelta)})`}`,
  ]
  if (fnDelta.maxNestingDelta !== 0) {
    chips.push(`Nesting ${fnDelta.maxNestingBefore}→${fnDelta.maxNestingAfter}`)
  }
  if (fnDelta.lineCountDelta !== 0) chips.push(`${signed(fnDelta.lineCountDelta)} lines`)
  if (fnDelta.signatureChanged) chips.push("API changed")
  if (symbolFanIn && symbolFanIn.callerFiles > 0) chips.push(`${symbolFanIn.callerFiles} callers`)
  if (fnDelta.emptyCatchAdded > 0) chips.push("empty catch")
  return chips
}

function hunkAdditionsEnd(hunk: DiffHunkRange): number {
  return hunk.additionStart + hunk.additionCount - 1
}

export function functionMetricAnchor(
  fnDelta: FunctionDelta,
  hunks: readonly DiffHunkRange[],
): FunctionMetricAnchor | null {
  let first: DiffHunkRange | null = null
  for (const hunk of hunks) {
    if (hunk.additionCount <= 0) continue
    if (hunk.additionStart > fnDelta.endLine || hunkAdditionsEnd(hunk) < fnDelta.startLine) continue
    if (!first || hunk.additionStart < first.additionStart) first = hunk
  }
  if (!first) return null
  if (fnDelta.startLine >= first.additionStart && fnDelta.startLine <= hunkAdditionsEnd(first)) {
    return { line: fnDelta.startLine, clamped: false }
  }
  return { line: first.firstAdditionLine ?? first.additionStart, clamped: true }
}

export function functionMetricBars(
  functions: readonly FunctionDelta[],
  hunks: readonly DiffHunkRange[],
  symbols: readonly SymbolFanIn[] = [],
): FunctionMetricBar[] {
  const bars: FunctionMetricBar[] = []
  const seen = new Set<string>()
  for (const fnDelta of functions) {
    const key = `${fnDelta.name}:${fnDelta.startLine}:${fnDelta.endLine}`
    if (seen.has(key)) continue
    const anchor = functionMetricAnchor(fnDelta, hunks)
    if (!anchor) continue
    seen.add(key)
    const fanIn = symbols.find(
      (symbol) => symbol.line >= fnDelta.startLine && symbol.line <= fnDelta.endLine,
    ) ?? null
    bars.push({
      line: anchor.line,
      label: fnDelta.name,
      chips: formatFunctionMetricChips(fnDelta, fanIn),
      clamped: anchor.clamped,
    })
  }
  return bars.sort((a, b) => a.line - b.line)
}

export function formatSignalMarkdown(signal: SignalItem): string {
  const anchor = signal.anchor
  const ref = anchor
    ? `\`${anchor.file}:${anchor.startLine}${anchor.endLine !== anchor.startLine ? `-${anchor.endLine}` : ""}\``
    : "Repository-wide"
  return [
    `**${signal.severity.toUpperCase()}: ${signal.title}**`,
    "",
    ref,
    "",
    signal.reason,
    "",
    `Signal: ${signal.category.replaceAll("_", " ")}`,
  ].join("\n")
}

