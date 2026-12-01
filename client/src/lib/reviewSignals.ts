import type {
  DiffFileSummary,
  FileSignals,
  FunctionDelta,
  ReviewRiskTier,
  ReviewSignalCategory,
  ReviewSignals,
  SymbolFanIn,
} from "./reviewTypes"

export const riskTierRank: Record<ReviewRiskTier, number> = {
  high: 0,
  medium: 1,
  low: 2,
  noise: 3,
}

export interface StructuralSpike {
  path: string
  fn: FunctionDelta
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
