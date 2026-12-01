import type { AgentBackend } from "./reviewThreads.ts"
import type { ReviewFinding } from "./reviewTypes.ts"

export type LspState = "idle" | "warming_up" | "ready" | "unavailable"

export interface ReviewStatusResponse {
  available: boolean
  checkoutExists: boolean
  lsp: { state: LspState; language?: string; message?: string }
}

export interface ReviewFileResponse {
  path: string
  language: string
  content: string
  lineCount: number
  truncated: boolean
}

export interface NavigationLocation {
  path?: string
  external?: boolean
  token?: string
  startLine: number
  startCol?: number
  endLine?: number
  endCol?: number
  preview?: string
}

export interface LocationsResponse {
  state: LspState
  locations?: NavigationLocation[]
  message?: string
}

export interface HoverResponse {
  state: LspState
  markdown?: string
  message?: string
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
  label?: string
  token?: string
  startLine?: number
  endLine?: number
}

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

export function createNavigationHistory(initial?: NavigationEntry): NavigationHistory {
  return { entries: initial ? [initial] : [], index: initial ? 0 : -1 }
}

export function pushNavigation(history: NavigationHistory, entry: NavigationEntry): NavigationHistory {
  const entries = history.entries.slice(0, history.index + 1)
  entries.push(entry)
  return { entries, index: entries.length - 1 }
}

export function updateCurrentNavigation(history: NavigationHistory, entry: NavigationEntry): NavigationHistory {
  if (history.index < 0) return pushNavigation(history, entry)
  const entries = history.entries.slice()
  entries[history.index] = entry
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

export function createReviewApi(artifact: string | null, baseUrl = ""): {
  online: boolean
  fetchStatus(warm?: boolean, path?: string, signal?: AbortSignal): Promise<ReviewStatusResponse>
  fetchFile(path: string, token?: string, signal?: AbortSignal): Promise<ReviewFileResponse>
  fetchDefinition(path: string | null, line: number, col: number, signal?: AbortSignal, token?: string): Promise<LocationsResponse>
  fetchReferences(path: string | null, line: number, col: number, signal?: AbortSignal, token?: string): Promise<LocationsResponse>
  fetchHover(path: string | null, line: number, col: number, signal?: AbortSignal, token?: string): Promise<HoverResponse>
  fetchBackends(signal?: AbortSignal): Promise<BackendCatalogResponse>
  discussFinding(payload: DiscussRequest, signal?: AbortSignal): Promise<DiscussResponse>
} {
  const online = typeof window !== "undefined" && window.location.protocol !== "file:" && artifact !== null
  const url = (route: string, params: Record<string, string | undefined>) => {
    const query = new URLSearchParams({ artifact: artifact ?? "", ...Object.fromEntries(Object.entries(params).filter((entry): entry is [string, string] => entry[1] !== undefined)) })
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
  async function poll<T extends { state: LspState }>(request: () => Promise<T>, signal?: AbortSignal): Promise<T> {
    let delay = 250
    while (true) {
      if (signal?.aborted) throw new DOMException("Navigation cancelled", "AbortError")
      const result = await request()
      if (result.state !== "warming_up") return result
      await new Promise<void>((resolve, reject) => {
        const finish = () => { signal?.removeEventListener("abort", abort); resolve() }
        const timer = setTimeout(finish, delay)
        const abort = () => { clearTimeout(timer); signal?.removeEventListener("abort", abort); reject(new DOMException("Navigation cancelled", "AbortError")) }
        signal?.addEventListener("abort", abort, { once: true })
      })
      delay = Math.min(1800, Math.round(delay * 1.6))
    }
  }
  return {
    online,
    fetchStatus: (warm = false, path, signal) => online
      ? get(url("status", { warm: warm ? "1" : undefined, path }), signal)
      : Promise.resolve({ available: false, checkoutExists: false, lsp: { state: "unavailable", message: "Serve with matcha serve for live source & LSP navigation" } }),
    fetchFile: async (path, token, signal) => {
      if (!online) throw new Error("Serve with matcha serve for live source & LSP navigation")
      const key = `${artifact}:${token ?? path}`
      const saved = cachedFile(key)
      if (saved && !token) {
        const status = await get<ReviewStatusResponse>(url("status", {}), signal)
        if (!status.available) throw new Error(status.lsp.message ?? "The review checkout is unavailable")
        return saved
      }
      const result = await get<ReviewFileResponse>(url("file", { path: token ? undefined : path, token }), signal)
      cacheFile(key, result)
      return result
    },
    fetchDefinition: (path, line, col, signal, token) => online
      ? poll(() => get<LocationsResponse>(url("definition", { path: token ? undefined : path ?? undefined, token, line: String(line), col: String(col) }), signal), signal)
      : Promise.resolve({ state: "unavailable", locations: [], message: "Serve with matcha serve for live source & LSP navigation" }),
    fetchReferences: (path, line, col, signal, token) => online
      ? poll(() => get<LocationsResponse>(url("references", { path: token ? undefined : path ?? undefined, token, line: String(line), col: String(col) }), signal), signal)
      : Promise.resolve({ state: "unavailable", locations: [], message: "Serve with matcha serve for live source & LSP navigation" }),
    fetchHover: (path, line, col, signal, token) => online
      ? poll(() => get<HoverResponse>(url("hover", { path: token ? undefined : path ?? undefined, token, line: String(line), col: String(col) }), signal), signal)
      : Promise.resolve({ state: "unavailable", message: "Serve with matcha serve for live source & LSP navigation" }),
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
