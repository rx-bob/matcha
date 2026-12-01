import type { ReviewFinding } from "./reviewTypes"

export type FindingTriageStatus = "flagged" | "resolved" | "dismissed"
export type FindingLifecycleState = "in_progress" | "open" | "resolved" | "dismissed"

export interface ReviewTriage {
  viewedFiles: Record<string, boolean>
  findingStatus: Record<string, FindingTriageStatus>
}

const memory = new Map<string, ReviewTriage>()
const storageKey = (reviewId: string) => `matcha-review-triage:v1:${reviewId}`

function browserStorage(): Storage | null {
  try { return typeof localStorage === "undefined" ? null : localStorage } catch { return null }
}

function emptyTriage(): ReviewTriage {
  return { viewedFiles: {}, findingStatus: {} }
}

export function loadTriage(reviewId: string, storage?: Storage | null): ReviewTriage {
  const fallback = memory.get(reviewId)
  const target = storage === undefined ? browserStorage() : storage
  if (!target) return fallback ? structuredClone(fallback) : emptyTriage()
  try {
    const raw = target.getItem(storageKey(reviewId))
    if (!raw) return fallback ? structuredClone(fallback) : emptyTriage()
    const parsed = JSON.parse(raw) as Partial<ReviewTriage>
    if (!parsed || typeof parsed !== "object" || !parsed.viewedFiles || !parsed.findingStatus) return emptyTriage()
    const triage = {
      viewedFiles: Object.fromEntries(Object.entries(parsed.viewedFiles).filter(([, value]) => typeof value === "boolean")),
      findingStatus: Object.fromEntries(Object.entries(parsed.findingStatus).filter(([, value]) => value === "flagged" || value === "resolved" || value === "dismissed")) as ReviewTriage["findingStatus"],
    }
    memory.set(reviewId, triage)
    return structuredClone(triage)
  } catch {
    return fallback ? structuredClone(fallback) : emptyTriage()
  }
}

export function saveTriage(reviewId: string, triage: ReviewTriage, storage?: Storage | null): void {
  const copy = structuredClone(triage)
  memory.set(reviewId, copy)
  const target = storage === undefined ? browserStorage() : storage
  try { target?.setItem(storageKey(reviewId), JSON.stringify(copy)) } catch {}
}

export function setFileViewed(triage: ReviewTriage, file: string, viewed: boolean): ReviewTriage {
  return { ...triage, viewedFiles: { ...triage.viewedFiles, [file]: viewed } }
}

export function setFindingStatus(triage: ReviewTriage, id: string, status: FindingTriageStatus | null): ReviewTriage {
  const findingStatus = { ...triage.findingStatus }
  if (status === null) delete findingStatus[id]
  else findingStatus[id] = status
  return { ...triage, findingStatus }
}

export function findingLifecycleState(status: FindingTriageStatus | undefined, messageCount = 0): FindingLifecycleState {
  if (status === "dismissed") return "dismissed"
  if (status === "resolved") return "resolved"
  if (status === "flagged" || messageCount > 0) return "in_progress"
  return "open"
}

export function countLifecycleStates(
  findings: readonly Pick<ReviewFinding, "id">[],
  statuses: Readonly<Record<string, FindingTriageStatus>>,
  messageCounts: Readonly<Record<string, number>> = {},
) {
  const counts = { inProgress: 0, open: 0, resolved: 0, dismissed: 0, total: findings.length }
  for (const { id } of findings) {
    const state = findingLifecycleState(statuses[id], messageCounts[id])
    counts[state === "in_progress" ? "inProgress" : state]++
  }
  return counts
}

export function formatFindingMarkdown(finding: ReviewFinding, personaName?: string): string {
  const anchor = finding.anchor
  const ref = anchor ? `\`${anchor.file}:${anchor.startLine}${anchor.endLine !== anchor.startLine ? `-${anchor.endLine}` : ""}\`` : "Repository-wide"
  const persona = personaName ?? finding.personaName
  const lines = [`**${finding.severity.toUpperCase()}: ${finding.title}**`, "", ref, "", finding.reason]
  if (persona) lines.push("", `Reviewer: ${persona}`)
  if (finding.suggestedFix) {
    const fence = finding.suggestedFix.includes("```") ? "````" : "```"
    lines.push("", "Suggested fix:", fence, finding.suggestedFix, fence)
  }
  if (finding.relatedLocations.length) {
    lines.push("", "Related locations:", ...finding.relatedLocations.map((loc) => `- ${loc.label}: \`${loc.file}:${loc.startLine}${loc.endLine !== loc.startLine ? `-${loc.endLine}` : ""}\``))
  }
  return lines.join("\n")
}
