import type { JsonValue } from "../../../src/plan.ts"

export type ArtifactKind = "plan" | "map" | "review"

export interface CatalogArtifact {
  relPath: string
  url: string
  kind: ArtifactKind
  group: string
  size: number
  mtime: number
  title?: string
  project?: string
  status?: string
  generatedAt?: string
  diagramKind?: string
  prNumber?: number
  findingCount?: number
}

export interface CatalogWarning {
  relPath: string
  reason: string
}

export interface CatalogProject {
  name: string
  artifacts: CatalogArtifact[]
}

export interface Catalog {
  projects: CatalogProject[]
  warnings: CatalogWarning[]
}

const MAX_SAFE_MTIME_NS = Number.MAX_SAFE_INTEGER

export function mtimeToMillis(mtime: number): number | null {
  if (!Number.isFinite(mtime) || mtime <= 0) return null
  if (mtime > MAX_SAFE_MTIME_NS) {
    const ms = Number(BigInt(Math.trunc(mtime)) / 1_000_000n)
    return Number.isFinite(ms) ? ms : null
  }
  return Math.trunc(mtime / 1_000_000)
}

export function formatMtime(mtime: number): string {
  const ms = mtimeToMillis(mtime)
  if (ms === null || !Number.isFinite(ms)) return ""
  const date = new Date(ms)
  if (Number.isNaN(date.getTime())) return ""
  return date.toLocaleString(undefined, {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  })
}

export function formatGeneratedAt(generatedAt: string | undefined): string {
  if (!generatedAt) return ""
  const date = new Date(generatedAt)
  if (Number.isNaN(date.getTime())) return ""
  return date.toLocaleString(undefined, {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  })
}

export interface ArtifactDisplay {
  relPath: string
  url: string
  kind: ArtifactKind
  title: string
  status: string
  generatedAt: string
  generatedAtRaw: string
  diagramKind: string
  filename: string
  mtime: string
  size: number
  prNumber?: number
  findingCount?: number
}

export interface ProjectDisplay {
  name: string
  artifacts: ArtifactDisplay[]
}

export function basename(relPath: string): string {
  const idx = relPath.lastIndexOf("/")
  return idx === -1 ? relPath : relPath.slice(idx + 1)
}

export function displayTitle(artifact: CatalogArtifact): string {
  if (artifact.title && artifact.title.trim().length > 0) {
    return artifact.title
  }
  return basename(artifact.relPath)
}

export function toArtifactDisplay(artifact: CatalogArtifact): ArtifactDisplay {
  return {
    relPath: artifact.relPath,
    url: artifact.url,
    kind: artifact.kind,
    title: displayTitle(artifact),
    status: artifact.status ?? "",
    generatedAt: formatGeneratedAt(artifact.generatedAt),
    generatedAtRaw: artifact.generatedAt ?? "",
    diagramKind: artifact.diagramKind ?? "",
    filename: basename(artifact.relPath),
    mtime: formatMtime(artifact.mtime),
    size: artifact.size,
    ...(artifact.prNumber === undefined ? {} : { prNumber: artifact.prNumber }),
    ...(artifact.findingCount === undefined ? {} : { findingCount: artifact.findingCount }),
  }
}

export function toProjectDisplays(catalog: Catalog): ProjectDisplay[] {
  return catalog.projects.map((project) => ({
    name: project.name,
    artifacts: project.artifacts.map(toArtifactDisplay),
  }))
}

export function totalArtifactCount(catalog: Catalog): number {
  let count = 0
  for (const project of catalog.projects) {
    count += project.artifacts.length
  }
  return count
}

export function isEmptyCatalog(catalog: Catalog): boolean {
  return totalArtifactCount(catalog) === 0
}

export function parseCatalog(value: unknown): Catalog {
  if (!isObject(value)) return { projects: [], warnings: [] }
  const projects = Array.isArray((value as { projects?: unknown }).projects)
    ? (value as { projects: unknown[] }).projects.map(parseProject).filter(Boolean) as CatalogProject[]
    : []
  const warnings = Array.isArray((value as { warnings?: unknown }).warnings)
    ? (value as { warnings: unknown[] }).warnings.map(parseWarning).filter(Boolean) as CatalogWarning[]
    : []
  return { projects, warnings }
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null
}

function parseProject(value: unknown): CatalogProject | null {
  if (!isObject(value)) return null
  const name = typeof value.name === "string" ? value.name : ""
  const artifacts = Array.isArray(value.artifacts)
    ? value.artifacts.map(parseArtifact).filter(Boolean) as CatalogArtifact[]
    : []
  return { name, artifacts }
}

function parseArtifact(value: unknown): CatalogArtifact | null {
  if (!isObject(value)) return null
  const relPath = typeof value.relPath === "string" ? value.relPath : ""
  const url = typeof value.url === "string" ? value.url : ""
  const kind: ArtifactKind = value.kind === "map" || value.kind === "review" ? value.kind : "plan"
  const group = typeof value.group === "string" ? value.group : ""
  const size = typeof value.size === "number" && Number.isFinite(value.size) ? value.size : 0
  const mtime = typeof value.mtime === "number" && Number.isFinite(value.mtime) ? value.mtime : 0
  const artifact: CatalogArtifact = {
    relPath,
    url,
    kind,
    group,
    size,
    mtime,
  }
  if (typeof value.title === "string") artifact.title = value.title
  if (typeof value.project === "string") artifact.project = value.project
  if (typeof value.status === "string") artifact.status = value.status
  if (typeof value.generatedAt === "string") artifact.generatedAt = value.generatedAt
  if (typeof value.diagramKind === "string") artifact.diagramKind = value.diagramKind
  if (typeof value.prNumber === "number" && Number.isInteger(value.prNumber) && value.prNumber > 0) artifact.prNumber = value.prNumber
  if (typeof value.findingCount === "number" && Number.isInteger(value.findingCount) && value.findingCount >= 0) artifact.findingCount = value.findingCount
  return artifact
}

function parseWarning(value: unknown): CatalogWarning | null {
  if (!isObject(value)) return null
  const relPath = typeof value.relPath === "string" ? value.relPath : ""
  const reason = typeof value.reason === "string" ? value.reason : ""
  return { relPath, reason }
}

export function isCatalog(value: unknown): value is Catalog {
  return isObject(value) && Array.isArray(value.projects) && Array.isArray(value.warnings)
}

export type TypeFilter = "all" | "plan" | "map" | "review"

export function normalizeSearch(query: string): string {
  if (!query) return ""
  return query.trim().toLowerCase().replace(/\s+/g, " ")
}

export function artifactMatchesSearch(
  artifact: ArtifactDisplay,
  projectName: string,
  normalizedQuery: string,
): boolean {
  if (normalizedQuery.length === 0) return true
  if (projectName.toLowerCase().includes(normalizedQuery)) return true
  if (artifact.title.toLowerCase().includes(normalizedQuery)) return true
  if (artifact.relPath.toLowerCase().includes(normalizedQuery)) return true
  return false
}

export function artifactMatchesFilter(artifact: ArtifactDisplay, filter: TypeFilter): boolean {
  if (filter === "all") return true
  return artifact.kind === filter
}

export function filterProjects(
  projects: ProjectDisplay[],
  normalizedQuery: string,
  filter: TypeFilter,
): ProjectDisplay[] {
  if (normalizedQuery.length === 0 && filter === "all") {
    return projects.filter((p) => p.artifacts.length > 0)
  }
  const result: ProjectDisplay[] = []
  for (const project of projects) {
    const matching = project.artifacts.filter(
      (artifact) =>
        artifactMatchesFilter(artifact, filter) &&
        artifactMatchesSearch(artifact, project.name, normalizedQuery),
    )
    if (matching.length > 0) {
      result.push({ name: project.name, artifacts: matching })
    }
  }
  return result
}

export function catalogsEqual(a: Catalog, b: Catalog): boolean {
  if (a === b) return true
  if (a.projects.length !== b.projects.length) return false
  if (a.warnings.length !== b.warnings.length) return false
  for (let i = 0; i < a.projects.length; i++) {
    const ap = a.projects[i]
    const bp = b.projects[i]
    if (ap.name !== bp.name) return false
    if (ap.artifacts.length !== bp.artifacts.length) return false
    for (let j = 0; j < ap.artifacts.length; j++) {
      if (!artifactsEqual(ap.artifacts[j], bp.artifacts[j])) return false
    }
  }
  for (let i = 0; i < a.warnings.length; i++) {
    if (a.warnings[i].relPath !== b.warnings[i].relPath) return false
    if (a.warnings[i].reason !== b.warnings[i].reason) return false
  }
  return true
}

function artifactsEqual(a: CatalogArtifact, b: CatalogArtifact): boolean {
  return (
    a.relPath === b.relPath &&
    a.url === b.url &&
    a.kind === b.kind &&
    a.group === b.group &&
    a.size === b.size &&
    a.mtime === b.mtime &&
    a.title === b.title &&
    a.project === b.project &&
    a.status === b.status &&
    a.generatedAt === b.generatedAt &&
    a.diagramKind === b.diagramKind &&
    a.prNumber === b.prNumber &&
    a.findingCount === b.findingCount
  )
}

export type PollState =
  | { phase: "idle" }
  | { phase: "fetching" }
  | { phase: "paused" }

export type PollEvent =
  | { type: "start" }
  | { type: "stop" }
  | { type: "fetch-succeeded"; catalog: Catalog; unchanged: boolean }
  | { type: "fetch-failed" }
  | { type: "visibility"; hidden: boolean }
  | { type: "interval-elapsed" }

export type PollEffect =
  | { kind: "none" }
  | { kind: "fetch" }
  | { kind: "schedule-next" }
  | { kind: "pause" }
  | { kind: "resume" }

export function reducePoll(
  state: PollState,
  event: PollEvent,
): { state: PollState; effect: PollEffect } {
  switch (event.type) {
    case "start":
      return { state: { phase: "fetching" }, effect: { kind: "fetch" } }
    case "stop":
      return { state: { phase: "idle" }, effect: { kind: "none" } }
    case "fetch-succeeded":
      if (state.phase === "idle") return { state, effect: { kind: "none" } }
      return { state: { phase: "fetching" }, effect: { kind: "schedule-next" } }
    case "fetch-failed":
      if (state.phase === "idle") return { state, effect: { kind: "none" } }
      return { state: { phase: "fetching" }, effect: { kind: "schedule-next" } }
    case "visibility":
      if (event.hidden) {
        if (state.phase === "fetching") {
          return { state: { phase: "paused" }, effect: { kind: "pause" } }
        }
        return { state, effect: { kind: "none" } }
      }
      if (state.phase === "paused") {
        return { state: { phase: "fetching" }, effect: { kind: "resume" } }
      }
      return { state, effect: { kind: "none" } }
    case "interval-elapsed":
      if (state.phase === "fetching") {
        return { state: { phase: "fetching" }, effect: { kind: "fetch" } }
      }
      return { state, effect: { kind: "none" } }
  }
}

export type { JsonValue }
