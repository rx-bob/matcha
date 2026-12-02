import { findingKey, findingsForReviews, type DiffFileSummary, type PersonaReview, type ReviewAnchor, type ReviewFinding, type ReviewMode, type ReviewSignalCategory, type ReviewSeverity, type ReviewSignals } from "./reviewTypes"
import { countLifecycleStates, type FindingTriageStatus } from "./reviewTriage"

export const severityRank = { critical: 0, warning: 1, suggestion: 2, nit: 3 } as const

export type ReviewSourceFilter = "all" | "signals" | "ai"

export interface UnifiedReviewItem {
  id: string
  kind: "signal" | "finding"
  severity: ReviewSeverity
  category: ReviewSignalCategory | null
  title: string
  reason: string
  anchor: ReviewAnchor | null
  personaName: string | null
}

export const REVIEW_VIEW_IDS = ["overview", "diff", "signals", "files"] as const

export type ReviewViewId = (typeof REVIEW_VIEW_IDS)[number]

export interface ReviewRoute {
  view: ReviewViewId
  file: string
  line: number
  category: ReviewSignalCategory | null
}

const signalCategories = new Set<ReviewSignalCategory>([
  "complexity",
  "nesting",
  "function_length",
  "api_change",
  "hotspot",
  "missing_co_change",
  "test_gap",
  "weakened_test",
  "escape_hatch",
  "high_risk_path",
  "blast_radius",
])

export function isReviewViewId(value: string): value is ReviewViewId {
  return (REVIEW_VIEW_IDS as readonly string[]).includes(value)
}

export function defaultReviewView(hasSignals: boolean): ReviewViewId {
  return hasSignals ? "overview" : "diff"
}

function decodeHashPart(value: string): string {
  try {
    return decodeURIComponent(value)
  } catch {
    return value
  }
}

export function parseReviewHash(hash: string, emptyFallback: ReviewViewId = "overview"): ReviewRoute {
  const body = hash.startsWith("#") ? hash.slice(1) : hash
  if (!body) return { view: emptyFallback, file: "", line: 0, category: null }
  const slash = body.indexOf("/")
  const head = decodeHashPart(slash < 0 ? body : body.slice(0, slash))
  const rest = slash < 0 ? "" : decodeHashPart(body.slice(slash + 1))
  if (!isReviewViewId(head)) return { view: "overview", file: "", line: 0, category: null }
  if (head === "diff" && rest) {
    const match = /^(.*):(\d+)$/.exec(rest)
    const file = (match ? match[1] : rest).trim()
    const line = match ? Number(match[2]) : 0
    return { view: "diff", file, line: Number.isFinite(line) ? line : 0, category: null }
  }
  if (head === "signals" && rest) {
    const category = signalCategories.has(rest as ReviewSignalCategory) ? rest as ReviewSignalCategory : null
    return { view: "signals", file: "", line: 0, category }
  }
  return { view: head, file: "", line: 0, category: null }
}

export function serializeReviewHash(route: Partial<ReviewRoute>): string {
  const view = route.view && isReviewViewId(route.view) ? route.view : "overview"
  if (view === "diff" && route.file) {
    const line = route.line && route.line > 0 ? `:${route.line}` : ""
    return `#diff/${encodeURIComponent(route.file)}${line}`
  }
  if (view === "signals" && route.category) return `#signals/${route.category}`
  return `#${view}`
}

export function activeFindings(reviews: PersonaReview[], mode: ReviewMode): ReviewFinding[] {
  return findingsForReviews(reviews, mode).sort((a, b) => {
    const severity = severityRank[a.severity] - severityRank[b.severity]
    if (severity !== 0) return severity
    const file = (a.anchor?.file ?? "").localeCompare(b.anchor?.file ?? "")
    if (file !== 0) return file
    return (a.anchor?.startLine ?? 0) - (b.anchor?.startLine ?? 0)
  })
}

export function unifiedReviewItems(signals: ReviewSignals | null | undefined, findings: ReviewFinding[]): UnifiedReviewItem[] {
  const items: UnifiedReviewItem[] = []
  for (const signal of signals?.items ?? []) {
    items.push({
      id: signal.id,
      kind: "signal",
      severity: signal.severity,
      category: signal.category,
      title: signal.title,
      reason: signal.reason,
      anchor: signal.anchor ?? null,
      personaName: null,
    })
  }
  for (const finding of findings) {
    items.push({
      id: findingKey(finding),
      kind: "finding",
      severity: finding.severity,
      category: null,
      title: finding.title,
      reason: finding.reason,
      anchor: finding.anchor ?? null,
      personaName: finding.personaName || null,
    })
  }
  return items.sort((a, b) => {
    const severity = severityRank[a.severity] - severityRank[b.severity]
    if (severity !== 0) return severity
    const file = (a.anchor?.file ?? "").localeCompare(b.anchor?.file ?? "")
    if (file !== 0) return file
    const line = (a.anchor?.startLine ?? 0) - (b.anchor?.startLine ?? 0)
    if (line !== 0) return line
    const kind = a.kind.localeCompare(b.kind)
    if (kind !== 0) return kind
    return a.id.localeCompare(b.id)
  })
}

export function filterUnifiedItems(
  items: UnifiedReviewItem[],
  options: {
    source?: ReviewSourceFilter
    category?: ReviewSignalCategory | null
    statuses?: Readonly<Record<string, FindingTriageStatus>>
    showDismissed?: boolean
  } = {},
): UnifiedReviewItem[] {
  const source = options.source ?? "all"
  const category = options.category ?? null
  const statuses = options.statuses
  return items.filter((item) => {
    if (source === "signals" && item.kind !== "signal") return false
    if (source === "ai" && item.kind !== "finding") return false
    if (category && item.category !== category) return false
    if (statuses && !options.showDismissed && statuses[item.id] === "dismissed") return false
    return true
  })
}

export function countUnifiedLifecycle(
  items: readonly { id: string }[],
  statuses: Readonly<Record<string, FindingTriageStatus>>,
  messageCounts: Readonly<Record<string, number>> = {},
) {
  return countLifecycleStates(items, statuses, messageCounts)
}

export function unifiedSteppingPool(
  signals: ReviewSignals | null | undefined,
  findings: ReviewFinding[],
  options: {
    source?: ReviewSourceFilter
    category?: ReviewSignalCategory | null
    statuses?: Readonly<Record<string, FindingTriageStatus>>
    showDismissed?: boolean
    anchorPaths?: ReadonlySet<string> | null
  } = {},
): UnifiedReviewItem[] {
  const items = filterUnifiedItems(unifiedReviewItems(signals, findings), options)
  const anchorPaths = options.anchorPaths
  if (!anchorPaths) return items
  return items.filter((item) => Boolean(item.anchor && anchorPaths.has(item.anchor.file)))
}

export function fileFindingCounts(reviews: PersonaReview[], mode: ReviewMode): Record<string, number> {
  const counts: Record<string, number> = {}
  for (const finding of findingsForReviews(reviews, mode)) {
    if (finding.anchor) counts[finding.anchor.file] = (counts[finding.anchor.file] ?? 0) + 1
  }
  return counts
}

export function filterReviewFiles(files: DiffFileSummary[], counts: Record<string, number>, options: { onlyWithFindings: boolean; search: string }): DiffFileSummary[] {
  const query = options.search.trim().toLowerCase()
  return files.filter((file) => {
    const path = file.newPath || file.oldPath
    return (!options.onlyWithFindings || (counts[path] ?? counts[file.oldPath] ?? 0) > 0) &&
      (!query || path.toLowerCase().includes(query))
  })
}

export function nextFinding<T extends { id: string }>(findings: T[], currentId: string | null): T | null {
  if (!findings.length) return null
  const index = findings.findIndex((finding) => finding.id === currentId)
  return findings[(index + 1 + findings.length) % findings.length]
}

export function prevFinding<T extends { id: string }>(findings: T[], currentId: string | null): T | null {
  if (!findings.length) return null
  const index = findings.findIndex((finding) => finding.id === currentId)
  return findings[(index - 1 + findings.length) % findings.length]
}

export function highestSeverity(findings: ReviewFinding[]): ReviewFinding["severity"] | null {
  return findings.reduce<ReviewFinding["severity"] | null>((highest, finding) =>
    highest === null || severityRank[finding.severity] < severityRank[highest] ? finding.severity : highest, null)
}
