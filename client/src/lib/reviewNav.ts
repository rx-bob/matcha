import type { AgentBackend } from "./reviewThreads.ts"
import type { ReviewFinding } from "./reviewTypes.ts"

export type NavSide = "head" | "base"

export interface ReviewFileResponse {
  path: string
  language: string
  content: string
  lineCount: number
  truncated: boolean
}

export interface DiscussRequest {
  findingId: string
  title: string
  reason: string
  severity?: ReviewFinding["severity"]
  suggestedFix?: string | null
  anchor?: Omit<NonNullable<ReviewFinding["anchor"]>, "side"> & { side?: NonNullable<ReviewFinding["anchor"]>["side"] } | null
  backend: AgentBackend
  model: string
  sessionId?: string
  messages: Array<{ role: "user" | "assistant"; text: string }>
}

export interface DiscussResponse {
  available: boolean
  reply?: string
  backend?: AgentBackend
  model?: string
  sessionId?: string | null
  message?: string
}

export interface BackendCatalogEntry {
  id: AgentBackend
  available: boolean
  models: Array<{ id: string; name: string }>
}

export interface BackendCatalogResponse {
  available: boolean
  backends: BackendCatalogEntry[]
  message?: string
}

export interface NavigationEntry {
  path: string
  line: number
  col: number
  side: NavSide
  label?: string
  startLine?: number
  endLine?: number
}

export type NavigationEntryInput = Omit<NavigationEntry, "side"> & { side?: NavSide }

export interface NavigationHistory {
  entries: NavigationEntry[]
  index: number
}

const fileCache = new Map<string, ReviewFileResponse>()
const maxCachedFiles = 12

export function reviewArtifactFromPath(pathname: string): string | null {
  const prefix = "/artifacts/"
  const index = pathname.indexOf(prefix)
  if (index < 0) return null
  const encoded = pathname.slice(index + prefix.length)
  if (!encoded) return null
  try { return decodeURIComponent(encoded) } catch { return null }
}

function normalizeEntry(entry: NavigationEntryInput): NavigationEntry {
  return { ...entry, side: entry.side ?? "head" }
}

export function createNavigationHistory(initial?: NavigationEntryInput): NavigationHistory {
  return { entries: initial ? [normalizeEntry(initial)] : [], index: initial ? 0 : -1 }
}

export function pushNavigation(history: NavigationHistory, entry: NavigationEntryInput): NavigationHistory {
  const entries = history.entries.slice(0, history.index + 1)
  entries.push(normalizeEntry(entry))
  return { entries, index: entries.length - 1 }
}

export function updateCurrentNavigation(history: NavigationHistory, entry: NavigationEntryInput): NavigationHistory {
  if (history.index < 0) return pushNavigation(history, entry)
  const entries = history.entries.slice()
  entries[history.index] = normalizeEntry(entry)
  return { entries, index: history.index }
}

export function backNavigation(history: NavigationHistory): NavigationHistory {
  return history.index > 0 ? { ...history, index: history.index - 1 } : history
}

export function forwardNavigation(history: NavigationHistory): NavigationHistory {
  return history.index >= 0 && history.index < history.entries.length - 1 ? { ...history, index: history.index + 1 } : history
}

export function jumpToBreadcrumb(history: NavigationHistory, index: number): NavigationHistory {
  return index >= 0 && index < history.entries.length ? { ...history, index } : history
}

export function navigationCurrent(history: NavigationHistory): NavigationEntry | null {
  return history.index >= 0 ? history.entries[history.index] ?? null : null
}

export function cacheFile(key: string, file: ReviewFileResponse, capacity = maxCachedFiles): void {
  fileCache.delete(key)
  fileCache.set(key, file)
  while (fileCache.size > capacity) fileCache.delete(fileCache.keys().next().value as string)
}

export function cachedFile(key: string): ReviewFileResponse | null {
  const value = fileCache.get(key)
  if (!value) return null
  fileCache.delete(key)
  fileCache.set(key, value)
  return value
}

export function clearReviewFileCache(): void { fileCache.clear() }

export function createReviewApi(
  artifact: string | null,
  baseUrl = "",
): {
  online: boolean
  fetchFile(path: string, side?: NavSide, signal?: AbortSignal): Promise<ReviewFileResponse>
  fetchBackends(signal?: AbortSignal): Promise<BackendCatalogResponse>
  discussFinding(payload: DiscussRequest, signal?: AbortSignal): Promise<DiscussResponse>
} {
  const online = typeof window !== "undefined" && window.location.protocol !== "file:" && artifact !== null
  const url = (route: string, params: Record<string, string | undefined>) => {
    const query = new URLSearchParams({
      artifact: artifact ?? "",
      ...Object.fromEntries(Object.entries(params).filter((entry): entry is [string, string] => entry[1] !== undefined)),
    })
    return `${baseUrl}/api/review/${route}?${query.toString()}`
  }

  async function get<T>(href: string, signal?: AbortSignal): Promise<T> {
    const response = await fetch(href, { method: "GET", headers: { Accept: "application/json" }, signal })
    if (!response.ok) {
      const problem = await response.json().catch(() => null)
      throw new Error(typeof problem?.message === "string" ? problem.message : `Review API returned ${response.status}`)
    }
    return response.json() as Promise<T>
  }

  return {
    online,
    fetchFile: async (path, side = "head", signal) => {
      if (!online) throw new Error("Serve with matcha serve to view full source files")
      const key = `${artifact}:${side}:${path}`
      const saved = cachedFile(key)
      if (saved) return saved
      const result = await get<ReviewFileResponse>(url("file", { path, side }), signal)
      cacheFile(key, result)
      return result
    },
    fetchBackends: async (signal) => {
      if (!online) return { available: false, backends: [] }
      try {
        const { backends } = await get<{ backends: BackendCatalogEntry[] }>(url("backends", {}), signal)
        if (!Array.isArray(backends)) throw new Error("Invalid review backend catalog.")
        return { available: true, backends }
      } catch (reason) {
        if (signal?.aborted || (reason as DOMException)?.name === "AbortError") throw reason
        return { available: false, backends: [], message: reason instanceof Error ? reason.message : "Unable to load review backends." }
      }
    },
    discussFinding: async (payload, signal) => {
      if (!online) {
        return {
          available: false,
          message: `Offline artifact — run \`matcha serve\` to send directly to ${payload.backend} (${payload.model}), or copy the thread prompt below.`,
        }
      }
      try {
        const response = await fetch(url("discuss", {}), {
          method: "POST",
          headers: { Accept: "application/json", "Content-Type": "application/json" },
          body: JSON.stringify(payload),
          signal,
        })
        if (!response.ok) {
          const problem = await response.json().catch(() => null)
          return {
            available: false,
            message: typeof problem?.message === "string"
              ? problem.message
              : `Live agent discussion returned HTTP ${response.status}.`,
          }
        }
        const body = await response.json() as Omit<DiscussResponse, "available">
        if (typeof body?.reply === "string" && body.reply.trim()) {
          return { ...body, available: true, reply: body.reply }
        }
        return {
          available: false,
          message: body?.message || `No reply returned from ${payload.backend} (${payload.model}).`,
        }
      } catch (reason) {
        if (signal?.aborted || (reason as DOMException)?.name === "AbortError") throw reason
        return {
          available: false,
          message: reason instanceof Error ? reason.message : "Unable to reach the review discussion server.",
        }
      }
    },
  }
}
