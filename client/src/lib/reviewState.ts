import { findingsForReviews, type DiffFileSummary, type PersonaReview, type ReviewFinding, type ReviewMode } from "./reviewTypes"

export const severityRank = { critical: 0, warning: 1, suggestion: 2, nit: 3 } as const

export function activeFindings(reviews: PersonaReview[], mode: ReviewMode): ReviewFinding[] {
  return findingsForReviews(reviews, mode).sort((a, b) => {
    const severity = severityRank[a.severity] - severityRank[b.severity]
    if (severity !== 0) return severity
    const file = (a.anchor?.file ?? "").localeCompare(b.anchor?.file ?? "")
    if (file !== 0) return file
    return (a.anchor?.startLine ?? 0) - (b.anchor?.startLine ?? 0)
  })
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

export function nextFinding(findings: ReviewFinding[], currentId: string | null): ReviewFinding | null {
  if (!findings.length) return null
  const index = findings.findIndex((finding) => finding.id === currentId)
  return findings[(index + 1 + findings.length) % findings.length]
}

export function prevFinding(findings: ReviewFinding[], currentId: string | null): ReviewFinding | null {
  if (!findings.length) return null
  const index = findings.findIndex((finding) => finding.id === currentId)
  return findings[(index - 1 + findings.length) % findings.length]
}

export function highestSeverity(findings: ReviewFinding[]): ReviewFinding["severity"] | null {
  return findings.reduce<ReviewFinding["severity"] | null>((highest, finding) =>
    highest === null || severityRank[finding.severity] < severityRank[highest] ? finding.severity : highest, null)
}
