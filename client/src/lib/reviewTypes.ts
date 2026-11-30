import { parsePatchFiles } from "@pierre/diffs"

export type ReviewSeverity = "critical" | "warning" | "suggestion" | "nit"
export type ReviewMode = "clean" | "all" | string
export type ReviewSide = "new" | "old" | "file"
export type ReviewStatus = "ok" | "failed" | "timed_out" | "skipped"

export interface ReviewSource {
  kind: "commit_range" | "pr"
  repoRoot: string
  checkoutRoot: string
  baseRef: string
  baseSha: string
  headRef: string
  headSha: string
  prUrl?: string | null
  prNumber?: number | null
  commits: Array<{ sha: string; subject: string }>
}

export interface DiffFileSummary {
  oldPath: string
  newPath: string
  status: "added" | "modified" | "deleted" | "renamed" | "copied" | "untracked"
  additions: number
  deletions: number
}

export interface ReviewAnchor {
  file: string
  side: ReviewSide
  startLine: number
  endLine: number
}

export interface RelatedLocation {
  file: string
  startLine: number
  endLine: number
  label: string
}

export interface ReviewFinding {
  id: string
  severity: ReviewSeverity
  title: string
  reason: string
  anchor: ReviewAnchor | null
  suggestedFix?: string | null
  relatedLocations: RelatedLocation[]
  personaId?: string
  personaName?: string
}

export interface PersonaReview {
  personaId: string
  personaName: string
  description: string
  backend: string
  model: string
  status: ReviewStatus
  errorMessage?: string | null
  durationMs: number
  summary: string
  findings: ReviewFinding[]
}

export interface ReviewDocument {
  schemaVersion: 1
  id: string
  title: string
  project: string
  generatedAt: string
  source: ReviewSource
  diff: { rawPatch: string; files: DiffFileSummary[] }
  reviews: PersonaReview[]
}

export interface ReviewFileDiff {
  path: string
  summary: DiffFileSummary
  patch: string
  parsed?: unknown
}

export function parsePatchReviewFiles(rawPatch: string, summaries: DiffFileSummary[]): ReviewFileDiff[] {
  const parsed = parsePatchFiles(rawPatch).flatMap((patch) => patch.files)
  return parsed.flatMap((fileDiff) => {
    const summary = summaries.find((candidate) => candidate.newPath === fileDiff.name || candidate.oldPath === fileDiff.name || candidate.newPath === fileDiff.prevName)
    if (!summary) return []
    const path = summary.newPath || summary.oldPath
    const patch = rawPatch.split(/(?=^diff --git )/m).find((part) => part.includes(` b/${fileDiff.name}`)) ?? ""
    return [{ path, summary, patch, parsed: fileDiff }]
  })
}

const severities = new Set<ReviewSeverity>(["critical", "warning", "suggestion", "nit"])
const statuses = new Set<ReviewStatus>(["ok", "failed", "timed_out", "skipped"])
const fileStatuses = new Set<DiffFileSummary["status"]>([
  "added", "modified", "deleted", "renamed", "copied", "untracked",
])

function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

function string(value: unknown): value is string {
  return typeof value === "string"
}

function finiteNumber(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value)
}

function validAnchor(value: unknown): value is ReviewAnchor | null {
  if (value === null) return true
  if (!record(value)) return false
  return string(value.file) && ["new", "old", "file"].includes(String(value.side)) &&
    finiteNumber(value.startLine) && finiteNumber(value.endLine) &&
    (value.side === "file" || (Number(value.startLine) >= 1 && Number(value.endLine) >= Number(value.startLine)))
}

function validFinding(value: unknown): value is ReviewFinding {
  if (!record(value)) return false
  return string(value.id) && string(value.title) && string(value.reason) &&
    severities.has(value.severity as ReviewSeverity) && validAnchor(value.anchor) &&
    (value.suggestedFix === undefined || value.suggestedFix === null || string(value.suggestedFix)) &&
    Array.isArray(value.relatedLocations) && value.relatedLocations.every((location) =>
      record(location) && string(location.file) && string(location.label) &&
      finiteNumber(location.startLine) && finiteNumber(location.endLine))
}

export function parseReviewData(raw: unknown): ReviewDocument {
  const value = typeof raw === "string" ? JSON.parse(raw) as unknown : raw
  if (!record(value) || value.schemaVersion !== 1 || !string(value.id) || !value.id ||
      !string(value.title) || !value.title || !string(value.project) || !string(value.generatedAt) ||
      !record(value.source) || !["commit_range", "pr"].includes(String(value.source.kind)) ||
      !string(value.source.repoRoot) || !string(value.source.checkoutRoot) || !string(value.source.baseRef) ||
      !string(value.source.baseSha) || !string(value.source.headRef) || !string(value.source.headSha) ||
      !Array.isArray(value.source.commits) || !record(value.diff) || !string(value.diff.rawPatch) ||
      !Array.isArray(value.diff.files) || !Array.isArray(value.reviews)) {
    throw new Error("Invalid review document")
  }
  const validFiles = value.diff.files.every((file) => record(file) && string(file.oldPath) && string(file.newPath) &&
    fileStatuses.has(file.status as DiffFileSummary["status"]) && finiteNumber(file.additions) && finiteNumber(file.deletions))
  const validReviews = value.reviews.every((review) => record(review) && string(review.personaId) &&
    string(review.personaName) && string(review.description) && string(review.backend) && string(review.model) &&
    statuses.has(review.status as ReviewStatus) && finiteNumber(review.durationMs) && string(review.summary) &&
    Array.isArray(review.findings) && review.findings.every(validFinding))
  if (!validFiles || !validReviews) throw new Error("Invalid review document")
  return value as unknown as ReviewDocument
}

export function loadReviewData(): ReviewDocument {
  const embedded = document.getElementById("review-data")?.textContent
  const globalValue = (window as Window & { REVIEW_DATA?: unknown }).REVIEW_DATA
  if (embedded?.trim()) return parseReviewData(embedded)
  if (globalValue) return parseReviewData(globalValue)
  throw new Error("Review data is missing")
}

export function findingsForReviews(reviews: PersonaReview[], mode: ReviewMode): ReviewFinding[] {
  const selected = mode === "clean" ? [] : mode === "all" ? reviews : reviews.filter((r) => r.personaId === mode)
  return selected.flatMap((review) => review.findings.map((finding) => ({
    ...finding,
    personaId: review.personaId,
    personaName: review.personaName,
  })))
}

export function filePathForFinding(finding: ReviewFinding): string | null {
  return finding.anchor?.file ?? null
}
