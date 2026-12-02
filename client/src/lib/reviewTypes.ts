import { parsePatchFiles } from "@pierre/diffs"

export type ReviewSeverity = "critical" | "warning" | "suggestion" | "nit"
export type ReviewMode = "clean" | "all" | string
export type ReviewSide = "new" | "old" | "file"
export type ReviewStatus = "ok" | "failed" | "timed_out" | "skipped"
export type ReviewRiskTier = "high" | "medium" | "low" | "noise"
export type ReviewNoiseKind = "lockfile" | "generated" | "rename_only" | "formatting_only"
export type ReviewHighRiskPathKind = "migration" | "auth" | "config" | "ci" | "schema"
export type ReviewSignalCategory =
  | "complexity"
  | "nesting"
  | "function_length"
  | "api_change"
  | "hotspot"
  | "missing_co_change"
  | "test_gap"
  | "weakened_test"
  | "escape_hatch"
  | "high_risk_path"
  | "blast_radius"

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
  schemaVersion: 1 | 2
  id: string
  title: string
  project: string
  generatedAt: string
  source: ReviewSource
  diff: { rawPatch: string; files: DiffFileSummary[] }
  reviews: PersonaReview[]
  signals?: ReviewSignals | null
}

export interface MissingCoChange {
  changedPath: string
  expectedPath: string
  confidencePct: number
  coChangeCount: number
  totalTouches: number
}

export interface FunctionDelta {
  name: string
  startLine: number
  endLine: number
  cyclomaticBefore: number
  cyclomaticAfter: number
  cyclomaticDelta: number
  maxNestingBefore: number
  maxNestingAfter: number
  maxNestingDelta: number
  lineCountBefore: number
  lineCountAfter: number
  lineCountDelta: number
  paramCountBefore: number
  paramCountAfter: number
  signatureChanged: boolean
  isPublic: boolean
  emptyCatchAdded: number
}

export interface SymbolFanIn {
  symbolName: string
  file: string
  line: number
  callerFiles: number
  totalRefs: number
  signatureOrDefChanged: boolean
}

export interface FileSignals {
  path: string
  riskTier: ReviewRiskTier
  riskScore: number
  riskReasons: string[]
  noiseKind?: ReviewNoiseKind | null
  churnTouches: number
  isHotspot: boolean
  highRiskPathCategory?: ReviewHighRiskPathKind | null
  hasMatchingTestChange?: boolean | null
  escapeHatchCount: number
  maxFanIn?: number | null
  functions: FunctionDelta[]
  changedSymbols: SymbolFanIn[]
}

export interface SignalItem {
  id: string
  category: ReviewSignalCategory
  severity: ReviewSeverity
  title: string
  reason: string
  anchor?: ReviewAnchor | null
  relatedPaths: string[]
}

export interface SignalsSummary {
  highRiskFiles: number
  mediumRiskFiles: number
  lowRiskFiles: number
  noiseFiles: number
  complexitySpikes: number
  missingCoChanges: MissingCoChange[]
  untestedFiles: number
  weakenedTests: number
  escapeHatches: number
  highRiskPaths: number
  historyAvailable: boolean
  historyDays: number
  historyCommitCap: number
}

export interface ReviewSignals {
  summary: SignalsSummary
  files: FileSignals[]
  items: SignalItem[]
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
const riskTiers = new Set<ReviewRiskTier>(["high", "medium", "low", "noise"])
const noiseKinds = new Set<ReviewNoiseKind>(["lockfile", "generated", "rename_only", "formatting_only"])
const highRiskPathKinds = new Set<ReviewHighRiskPathKind>(["migration", "auth", "config", "ci", "schema"])
const signalCategories = new Set<ReviewSignalCategory>([
  "complexity", "nesting", "function_length", "api_change", "hotspot", "missing_co_change",
  "test_gap", "weakened_test", "escape_hatch", "high_risk_path", "blast_radius",
])
const maxSignalRecords = 10_000
const maxU32 = 4_294_967_295
const maxI32 = 2_147_483_647
const minI32 = -2_147_483_648
const reviewDocumentKeys = new Set([
  "schemaVersion", "id", "title", "project", "generatedAt", "source", "diff", "reviews", "signals",
])
const reviewSignalsKeys = new Set(["summary", "files", "items"])
const signalsSummaryKeys = new Set([
  "highRiskFiles", "mediumRiskFiles", "lowRiskFiles", "noiseFiles", "complexitySpikes",
  "missingCoChanges", "untestedFiles", "weakenedTests", "escapeHatches", "highRiskPaths",
  "historyAvailable", "historyDays", "historyCommitCap",
])
const missingCoChangeKeys = new Set([
  "changedPath", "expectedPath", "confidencePct", "coChangeCount", "totalTouches",
])
const fileSignalsKeys = new Set([
  "path", "riskTier", "riskScore", "riskReasons", "noiseKind", "churnTouches", "isHotspot",
  "highRiskPathCategory", "hasMatchingTestChange", "escapeHatchCount", "maxFanIn", "functions",
  "changedSymbols",
])
const functionDeltaKeys = new Set([
  "name", "startLine", "endLine", "cyclomaticBefore", "cyclomaticAfter", "cyclomaticDelta",
  "maxNestingBefore", "maxNestingAfter", "maxNestingDelta", "lineCountBefore", "lineCountAfter",
  "lineCountDelta", "paramCountBefore", "paramCountAfter", "signatureChanged", "isPublic",
  "emptyCatchAdded",
])
const symbolFanInKeys = new Set([
  "symbolName", "file", "line", "callerFiles", "totalRefs", "signatureOrDefChanged",
])
const signalItemKeys = new Set(["id", "category", "severity", "title", "reason", "anchor", "relatedPaths"])
const anchorKeys = new Set(["file", "side", "startLine", "endLine"])

function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

function string(value: unknown): value is string {
  return typeof value === "string"
}

function nonEmptyString(value: unknown): value is string {
  return string(value) && value.length > 0
}

function listOf(value: unknown, limit: number, check: (entry: unknown) => boolean): boolean {
  return Array.isArray(value) && value.length <= limit && value.every(check)
}

function onlyKeys(value: Record<string, unknown>, allowed: ReadonlySet<string>): boolean {
  return Object.keys(value).every((key) => allowed.has(key))
}

function finiteNumber(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value)
}

function count(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= maxU32
}

function signedInteger(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= minI32 && value <= maxI32
}

function flag(value: unknown): value is boolean {
  return typeof value === "boolean"
}

function absentOr(value: unknown, check: (candidate: unknown) => boolean): boolean {
  return value === undefined || value === null || check(value)
}

function validAnchor(value: unknown): value is ReviewAnchor | null {
  if (value === null) return true
  if (!record(value) || !onlyKeys(value, anchorKeys)) return false
  return nonEmptyString(value.file) && ["new", "old", "file"].includes(String(value.side)) &&
    count(value.startLine) && count(value.endLine) &&
    (value.side === "file" || (value.startLine >= 1 && value.endLine >= value.startLine))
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

function validMissingCoChange(value: unknown): value is MissingCoChange {
  if (!record(value) || !onlyKeys(value, missingCoChangeKeys)) return false
  return nonEmptyString(value.changedPath) && nonEmptyString(value.expectedPath) &&
    count(value.confidencePct) && value.confidencePct <= 100 &&
    count(value.coChangeCount) && count(value.totalTouches) && value.coChangeCount <= value.totalTouches
}

function validFunctionDelta(value: unknown): value is FunctionDelta {
  if (!record(value) || !onlyKeys(value, functionDeltaKeys)) return false
  return nonEmptyString(value.name) && count(value.startLine) && value.startLine >= 1 &&
    count(value.endLine) && value.endLine >= value.startLine &&
    count(value.cyclomaticBefore) && count(value.cyclomaticAfter) && signedInteger(value.cyclomaticDelta) &&
    count(value.maxNestingBefore) && count(value.maxNestingAfter) && signedInteger(value.maxNestingDelta) &&
    count(value.lineCountBefore) && count(value.lineCountAfter) && signedInteger(value.lineCountDelta) &&
    count(value.paramCountBefore) && count(value.paramCountAfter) &&
    flag(value.signatureChanged) && flag(value.isPublic) && count(value.emptyCatchAdded)
}

function validSymbolFanIn(value: unknown): value is SymbolFanIn {
  if (!record(value) || !onlyKeys(value, symbolFanInKeys)) return false
  return nonEmptyString(value.symbolName) && nonEmptyString(value.file) &&
    count(value.line) && value.line >= 1 && count(value.callerFiles) && count(value.totalRefs) &&
    flag(value.signatureOrDefChanged)
}

function validFileSignals(value: unknown): value is FileSignals {
  if (!record(value) || !onlyKeys(value, fileSignalsKeys)) return false
  return nonEmptyString(value.path) && riskTiers.has(value.riskTier as ReviewRiskTier) &&
    count(value.riskScore) && listOf(value.riskReasons, maxSignalRecords, nonEmptyString) &&
    absentOr(value.noiseKind, (candidate) => noiseKinds.has(candidate as ReviewNoiseKind)) &&
    count(value.churnTouches) && flag(value.isHotspot) &&
    absentOr(value.highRiskPathCategory, (candidate) => highRiskPathKinds.has(candidate as ReviewHighRiskPathKind)) &&
    absentOr(value.hasMatchingTestChange, flag) &&
    count(value.escapeHatchCount) && absentOr(value.maxFanIn, count) &&
    listOf(value.functions, maxSignalRecords, validFunctionDelta) &&
    listOf(value.changedSymbols, maxSignalRecords, validSymbolFanIn)
}

function validSignalItem(value: unknown): value is SignalItem {
  if (!record(value) || !onlyKeys(value, signalItemKeys)) return false
  return nonEmptyString(value.id) && signalCategories.has(value.category as ReviewSignalCategory) &&
    severities.has(value.severity as ReviewSeverity) && nonEmptyString(value.title) && nonEmptyString(value.reason) &&
    absentOr(value.anchor, validAnchor) && listOf(value.relatedPaths, maxSignalRecords, nonEmptyString)
}

function validSignalsSummary(value: unknown): value is SignalsSummary {
  if (!record(value) || !onlyKeys(value, signalsSummaryKeys)) return false
  return count(value.highRiskFiles) && count(value.mediumRiskFiles) && count(value.lowRiskFiles) &&
    count(value.noiseFiles) && count(value.complexitySpikes) &&
    listOf(value.missingCoChanges, maxSignalRecords, validMissingCoChange) &&
    count(value.untestedFiles) && count(value.weakenedTests) && count(value.escapeHatches) &&
    count(value.highRiskPaths) && flag(value.historyAvailable) &&
    count(value.historyDays) && count(value.historyCommitCap)
}

function uniqueSignalIds(items: SignalItem[]): boolean {
  const seen = new Set<string>()
  for (const item of items) {
    if (seen.has(item.id)) return false
    seen.add(item.id)
  }
  return true
}

function duplicateFindingId(review: PersonaReview): string | null {
  const seen = new Set<string>()
  for (const finding of review.findings) {
    if (seen.has(finding.id)) return finding.id
    seen.add(finding.id)
  }
  return null
}

function validSignals(value: unknown): value is ReviewSignals {
  if (!record(value) || !onlyKeys(value, reviewSignalsKeys) || !validSignalsSummary(value.summary) ||
      !listOf(value.files, maxSignalRecords, validFileSignals) ||
      !listOf(value.items, maxSignalRecords, validSignalItem)) {
    return false
  }
  return uniqueSignalIds(value.items as SignalItem[])
}

export function parseReviewData(raw: unknown): ReviewDocument {
  const value = typeof raw === "string" ? JSON.parse(raw) as unknown : raw
  if (!record(value) || !onlyKeys(value, reviewDocumentKeys) ||
      (value.schemaVersion !== 1 && value.schemaVersion !== 2) || !string(value.id) || !value.id ||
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
  const validSignalPayload = absentOr(value.signals, validSignals)
  if (!validFiles || !validReviews || !validSignalPayload) throw new Error("Invalid review document")
  for (const review of value.reviews as PersonaReview[]) {
    const duplicate = duplicateFindingId(review)
    if (duplicate) {
      throw new Error(`Invalid review document: duplicate finding id "${duplicate}" in review "${review.personaId}"`)
    }
  }
  return value as unknown as ReviewDocument
}

export function loadReviewData(): ReviewDocument {
  const embedded = document.getElementById("review-data")?.textContent
  const globalValue = (window as Window & { REVIEW_DATA?: unknown }).REVIEW_DATA
  if (embedded?.trim()) return parseReviewData(embedded)
  if (globalValue) return parseReviewData(globalValue)
  throw new Error("Review data is missing")
}

export function findingKey(finding: Pick<ReviewFinding, "id" | "personaId">): string {
  return `${finding.personaId ?? ""}:${finding.id}`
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
