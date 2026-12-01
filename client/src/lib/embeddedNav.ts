import type { HoverResponse, LocationsResponse, NavigationLocation, ReviewFileResponse } from "./reviewNav.ts"

export const navSchemaVersion = 1

export type NavSide = "head" | "base"
export type NavSideState = "ready" | "sliced" | "unavailable"

export interface NavSideStatus {
  state: NavSideState
  truncated: boolean
  included_files: number
  total_files: number
  message: string | null
}

export interface NavRange {
  start_line: number
  start_col: number
  end_line: number
  end_col: number
}

export interface NavOccurrence {
  range: NavRange
  symbol_id: number
  is_definition: boolean
}

export interface NavSymbol {
  name: string
  hover_md: string
  external: boolean
  def_file: number | null
  def_range: NavRange | null
}

export interface NavRefLocation {
  file_id: number
  range: NavRange
}

export interface NavFileIndex {
  path: string
  blob_id: number | null
  occurrences: NavOccurrence[]
}

export interface NavSnapshot {
  schema_version: number
  files: NavFileIndex[]
  symbols: NavSymbol[]
  refs_offsets: number[]
  refs: NavRefLocation[]
  truncated: boolean
  included_files: number
  total_files: number
}

export interface DualBundle {
  schema_version: number
  blobs: string[]
  head: NavSnapshot | null
  base: NavSnapshot | null
  head_status: NavSideStatus
  base_status: NavSideStatus
}

export interface EmbeddedFileResult {
  inSlice: boolean
  truncated: boolean
  file: ReviewFileResponse | null
  message?: string
}

export interface EmbeddedLocationsResult extends LocationsResponse {
  inSlice: boolean
  truncated: boolean
  external?: boolean
  symbolName?: string
  markdown?: string
}

export interface EmbeddedHoverResult extends HoverResponse {
  inSlice: boolean
  truncated: boolean
  found: boolean
  external: boolean
  symbolName?: string
  range?: {
    startLine: number
    startCol: number
    endLine: number
    endCol: number
  }
}

export interface EmbeddedNav {
  readonly loaded: boolean
  ready(): Promise<DualBundle>
  getStatus(side?: NavSide): Promise<NavSideStatus>
  getFile(path: string, side?: NavSide): Promise<EmbeddedFileResult>
  getDefinition(path: string, line: number, col: number, side?: NavSide): Promise<EmbeddedLocationsResult>
  getReferences(path: string, line: number, col: number, side?: NavSide): Promise<EmbeddedLocationsResult>
  getHover(path: string, line: number, col: number, side?: NavSide): Promise<EmbeddedHoverResult>
}

interface PreparedSnapshot {
  raw: NavSnapshot
  pathIndex: Map<string, number>
  maxEndOffsets: Uint32Array
  maxEndLines: Uint32Array
  maxEndCols: Uint32Array
}

interface PreparedDualBundle {
  raw: DualBundle
  head: PreparedSnapshot | null
  base: PreparedSnapshot | null
}

const extensionLanguages: Record<string, string> = {
  ".java": "java",
  ".rb": "ruby",
  ".zig": "zig",
  ".ts": "typescript",
  ".tsx": "tsx",
  ".js": "javascript",
  ".jsx": "jsx",
  ".svelte": "svelte",
  ".json": "json",
  ".md": "markdown",
  ".html": "html",
  ".css": "css",
  ".xml": "xml",
  ".py": "python",
  ".sh": "shellscript",
  ".yml": "yaml",
  ".yaml": "yaml",
  ".go": "go",
  ".rs": "rust",
  ".sql": "sql",
  ".kt": "kotlin",
  ".c": "c",
  ".cpp": "cpp",
}

export function languageForPath(path: string): string {
  const slash = Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\"))
  const base = slash >= 0 ? path.slice(slash + 1) : path
  const dot = base.lastIndexOf(".")
  if (dot <= 0) return "text"
  const ext = base.slice(dot).toLowerCase()
  return extensionLanguages[ext] ?? "text"
}

function countLines(text: string): number {
  if (text.length === 0) return 0
  let count = 1
  for (let i = 0; i < text.length; i++) {
    if (text.charCodeAt(i) === 10) count += 1
  }
  if (text.charCodeAt(text.length - 1) === 10) count -= 1
  return count
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

function isUint(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0
}

function isValidRange(range: unknown): range is NavRange {
  if (!isObject(range)) return false
  if (!isUint(range.start_line) || !isUint(range.start_col) || !isUint(range.end_line) || !isUint(range.end_col)) {
    return false
  }
  return range.start_line < range.end_line ||
    (range.start_line === range.end_line && range.start_col <= range.end_col)
}

function comparePos(aLine: number, aCol: number, bLine: number, bCol: number): number {
  if (aLine !== bLine) return aLine < bLine ? -1 : 1
  if (aCol !== bCol) return aCol < bCol ? -1 : 1
  return 0
}

function compareOccurrenceOrder(a: NavOccurrence, b: NavOccurrence): number {
  const startCmp = comparePos(a.range.start_line, a.range.start_col, b.range.start_line, b.range.start_col)
  if (startCmp !== 0) return startCmp
  const endCmp = comparePos(a.range.end_line, a.range.end_col, b.range.end_line, b.range.end_col)
  if (endCmp !== 0) return endCmp
  if (a.symbol_id === b.symbol_id) return 0
  return a.symbol_id < b.symbol_id ? -1 : 1
}

function isTighterOccurrence(candidate: NavOccurrence, current: NavOccurrence): boolean {
  const candLines = candidate.range.end_line - candidate.range.start_line
  const currLines = current.range.end_line - current.range.start_line
  if (candLines !== currLines) return candLines < currLines
  if (candLines === 0) {
    const candCols = candidate.range.end_col - candidate.range.start_col
    const currCols = current.range.end_col - current.range.start_col
    if (candCols !== currCols) return candCols < currCols
  } else {
    const startCmp = comparePos(
      candidate.range.start_line,
      candidate.range.start_col,
      current.range.start_line,
      current.range.start_col,
    )
    if (startCmp !== 0) return startCmp > 0
    const endCmp = comparePos(
      candidate.range.end_line,
      candidate.range.end_col,
      current.range.end_line,
      current.range.end_col,
    )
    if (endCmp !== 0) return endCmp < 0
  }
  if (candidate.is_definition !== current.is_definition) return candidate.is_definition
  return false
}

function validateSideStatus(raw: unknown): NavSideStatus {
  if (!isObject(raw)) throw new Error("Invalid NavIndex side status")
  if (raw.state !== "ready" && raw.state !== "sliced" && raw.state !== "unavailable") {
    throw new Error("Invalid NavIndex side state")
  }
  if (typeof raw.truncated !== "boolean" || !isUint(raw.included_files) || !isUint(raw.total_files)) {
    throw new Error("Invalid NavIndex side status counts")
  }
  if (raw.message !== null && raw.message !== undefined && typeof raw.message !== "string") {
    throw new Error("Invalid NavIndex side status message")
  }
  return {
    state: raw.state,
    truncated: raw.truncated,
    included_files: raw.included_files,
    total_files: raw.total_files,
    message: raw.message ?? null,
  }
}

function fillMaxEnds(
  occurrences: NavOccurrence[],
  maxEndLines: Uint32Array,
  maxEndCols: Uint32Array,
  offset: number,
  lo: number,
  hi: number,
): [number, number] {
  const mid = lo + ((hi - lo) >>> 1)
  let maxLine = occurrences[mid].range.end_line
  let maxCol = occurrences[mid].range.end_col
  if (lo < mid) {
    const [leftLine, leftCol] = fillMaxEnds(occurrences, maxEndLines, maxEndCols, offset, lo, mid)
    if (comparePos(leftLine, leftCol, maxLine, maxCol) > 0) {
      maxLine = leftLine
      maxCol = leftCol
    }
  }
  if (mid + 1 < hi) {
    const [rightLine, rightCol] = fillMaxEnds(occurrences, maxEndLines, maxEndCols, offset, mid + 1, hi)
    if (comparePos(rightLine, rightCol, maxLine, maxCol) > 0) {
      maxLine = rightLine
      maxCol = rightCol
    }
  }
  maxEndLines[offset + mid] = maxLine
  maxEndCols[offset + mid] = maxCol
  return [maxLine, maxCol]
}

function prepareSnapshot(raw: unknown, blobCount: number): PreparedSnapshot {
  if (!isObject(raw)) throw new Error("Invalid NavIndex snapshot")
  if (raw.schema_version !== navSchemaVersion) throw new Error("Unsupported NavIndex schema version")
  if (!Array.isArray(raw.files) || !Array.isArray(raw.symbols) || !Array.isArray(raw.refs_offsets) || !Array.isArray(raw.refs)) {
    throw new Error("Invalid NavIndex snapshot arrays")
  }
  if (typeof raw.truncated !== "boolean" || !isUint(raw.included_files) || !isUint(raw.total_files)) {
    throw new Error("Invalid NavIndex snapshot metadata")
  }

  const symbolCount = raw.symbols.length
  const fileCount = raw.files.length
  const pathIndex = new Map<string, number>()
  let totalOccurrences = 0

  for (let i = 0; i < fileCount; i++) {
    const file = raw.files[i]
    if (!isObject(file) || typeof file.path !== "string" || file.path.length === 0 || !Array.isArray(file.occurrences)) {
      throw new Error("Invalid NavIndex file entry")
    }
    if (file.blob_id !== null && file.blob_id !== undefined) {
      if (!isUint(file.blob_id) || file.blob_id >= blobCount) throw new Error("Invalid NavIndex blob reference")
    }
    if (pathIndex.has(file.path)) throw new Error("Duplicate NavIndex file path")
    pathIndex.set(file.path, i)

    let prevOcc: NavOccurrence | null = null
    for (let j = 0; j < file.occurrences.length; j++) {
      const occ = file.occurrences[j]
      if (!isObject(occ) || !isValidRange(occ.range) || !isUint(occ.symbol_id) || occ.symbol_id >= symbolCount || typeof occ.is_definition !== "boolean") {
        throw new Error("Invalid NavIndex occurrence")
      }
      const typedOcc = occ as unknown as NavOccurrence
      if (prevOcc !== null && compareOccurrenceOrder(prevOcc, typedOcc) > 0) {
        throw new Error("Unsorted NavIndex occurrences")
      }
      prevOcc = typedOcc
    }
    totalOccurrences += file.occurrences.length
  }

  for (let i = 0; i < symbolCount; i++) {
    const sym = raw.symbols[i]
    if (!isObject(sym) || typeof sym.name !== "string" || typeof sym.hover_md !== "string" || typeof sym.external !== "boolean") {
      throw new Error("Invalid NavIndex symbol")
    }
    const hasDefFile = sym.def_file !== null && sym.def_file !== undefined
    const hasDefRange = sym.def_range !== null && sym.def_range !== undefined
    if (hasDefFile !== hasDefRange) throw new Error("Inconsistent NavIndex symbol definition")
    if (hasDefFile) {
      if (!isUint(sym.def_file) || sym.def_file >= fileCount || !isValidRange(sym.def_range)) {
        throw new Error("Invalid NavIndex symbol definition target")
      }
      if (sym.external) throw new Error("External NavIndex symbol cannot define a file")
    }
  }

  if (symbolCount === 0) {
    if (raw.refs.length !== 0 || raw.refs_offsets.length > 1 || (raw.refs_offsets.length === 1 && raw.refs_offsets[0] !== 0)) {
      throw new Error("Invalid NavIndex empty refs")
    }
  } else {
    if (raw.refs_offsets.length !== symbolCount + 1 || raw.refs_offsets[0] !== 0) {
      throw new Error("Invalid NavIndex refs offsets")
    }
    for (let i = 0; i < symbolCount; i++) {
      const cur = raw.refs_offsets[i]
      const next = raw.refs_offsets[i + 1]
      if (!isUint(cur) || !isUint(next) || cur > next) throw new Error("Invalid NavIndex refs offsets order")
    }
    if (raw.refs_offsets[symbolCount] !== raw.refs.length) throw new Error("Invalid NavIndex refs length")
  }

  for (let i = 0; i < raw.refs.length; i++) {
    const ref = raw.refs[i]
    if (!isObject(ref) || !isUint(ref.file_id) || ref.file_id >= fileCount || !isValidRange(ref.range)) {
      throw new Error("Invalid NavIndex reference")
    }
  }

  const snapshot = raw as unknown as NavSnapshot
  const maxEndOffsets = new Uint32Array(fileCount + 1)
  const maxEndLines = new Uint32Array(totalOccurrences)
  const maxEndCols = new Uint32Array(totalOccurrences)
  let cursor = 0
  for (let i = 0; i < fileCount; i++) {
    maxEndOffsets[i] = cursor
    const occs = snapshot.files[i].occurrences
    if (occs.length > 0) {
      fillMaxEnds(occs, maxEndLines, maxEndCols, cursor, 0, occs.length)
      cursor += occs.length
    }
  }
  maxEndOffsets[fileCount] = cursor

  return {
    raw: snapshot,
    pathIndex,
    maxEndOffsets,
    maxEndLines,
    maxEndCols,
  }
}

function prepareDualBundle(raw: unknown): PreparedDualBundle {
  if (!isObject(raw)) throw new Error("Invalid NavIndex bundle")
  if (raw.schema_version !== navSchemaVersion) throw new Error("Unsupported NavIndex bundle schema version")
  if (!Array.isArray(raw.blobs) || !raw.blobs.every((blob) => typeof blob === "string")) {
    throw new Error("Invalid NavIndex blobs")
  }
  const headStatus = validateSideStatus(raw.head_status)
  const baseStatus = validateSideStatus(raw.base_status)
  const head = raw.head === null || raw.head === undefined ? null : prepareSnapshot(raw.head, raw.blobs.length)
  const base = raw.base === null || raw.base === undefined ? null : prepareSnapshot(raw.base, raw.blobs.length)
  return {
    raw: {
      schema_version: navSchemaVersion,
      blobs: raw.blobs,
      head: head?.raw ?? null,
      base: base?.raw ?? null,
      head_status: headStatus,
      base_status: baseStatus,
    },
    head,
    base,
  }
}

function searchTree(
  occurrences: NavOccurrence[],
  maxEndLines: Uint32Array,
  maxEndCols: Uint32Array,
  offset: number,
  lo: number,
  hi: number,
  line: number,
  col: number,
  best: NavOccurrence | null,
): NavOccurrence | null {
  if (lo >= hi) return best
  const mid = lo + ((hi - lo) >>> 1)
  if (comparePos(maxEndLines[offset + mid], maxEndCols[offset + mid], line, col) <= 0) {
    return best
  }
  const occ = occurrences[mid]
  if (comparePos(occ.range.start_line, occ.range.start_col, line, col) <= 0) {
    if (comparePos(line, col, occ.range.end_line, occ.range.end_col) < 0) {
      if (best === null || isTighterOccurrence(occ, best)) {
        best = occ
      }
    }
    if (mid + 1 < hi) {
      best = searchTree(occurrences, maxEndLines, maxEndCols, offset, mid + 1, hi, line, col, best)
    }
  }
  if (lo < mid) {
    best = searchTree(occurrences, maxEndLines, maxEndCols, offset, lo, mid, line, col, best)
  }
  return best
}

function queryOccurrence(snapshot: PreparedSnapshot, fileId: number, line: number, col: number): NavOccurrence | null {
  const occs = snapshot.raw.files[fileId]?.occurrences
  if (!occs || occs.length === 0) return null
  const offset = snapshot.maxEndOffsets[fileId]
  return searchTree(occs, snapshot.maxEndLines, snapshot.maxEndCols, offset, 0, occs.length, line, col, null)
}

function toUiLocation(path: string, range: NavRange, external: boolean): NavigationLocation {
  return {
    path,
    external,
    startLine: range.start_line + 1,
    startCol: range.start_col + 1,
    endLine: range.end_line + 1,
    endCol: range.end_col + 1,
  }
}

function decodeBase64(base64: string): Uint8Array<ArrayBuffer> {
  const clean = base64.replace(/\s+/g, "")
  const binary = atob(clean)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes
}

async function gunzipToText(compressed: Uint8Array<ArrayBuffer>): Promise<string> {
  if (typeof DecompressionStream === "undefined") {
    throw new Error("DecompressionStream is unavailable in this environment")
  }
  const stream = new Blob([compressed]).stream().pipeThrough(new DecompressionStream("gzip"))
  return await new Response(stream).text()
}

export async function decodeEmbeddedNavBase64(base64: string): Promise<DualBundle> {
  const compressed = decodeBase64(base64)
  const jsonText = await gunzipToText(compressed)
  return prepareDualBundle(JSON.parse(jsonText)).raw
}

function buildEmbeddedNav(loadPrepared: () => Promise<PreparedDualBundle>): EmbeddedNav {
  let isLoaded = false
  let pending: Promise<PreparedDualBundle> | null = null

  function ensurePrepared(): Promise<PreparedDualBundle> {
    if (!pending) {
      pending = loadPrepared().then((prepared) => {
        isLoaded = true
        return prepared
      }).catch((err) => {
        pending = null
        throw err
      })
    }
    return pending
  }

  function sideContext(bundle: PreparedDualBundle, side: NavSide): {
    snapshot: PreparedSnapshot | null
    status: NavSideStatus
    truncated: boolean
  } {
    const status = side === "base" ? bundle.raw.base_status : bundle.raw.head_status
    const snapshot = side === "base" ? bundle.base : bundle.head
    return {
      snapshot,
      status,
      truncated: Boolean(snapshot?.raw.truncated || status.truncated),
    }
  }

  return {
    get loaded() {
      return isLoaded
    },
    async ready() {
      const bundle = await ensurePrepared()
      return bundle.raw
    },
    async getStatus(side: NavSide = "head") {
      const bundle = await ensurePrepared()
      return side === "base" ? bundle.raw.base_status : bundle.raw.head_status
    },
    async getFile(path: string, side: NavSide = "head") {
      const bundle = await ensurePrepared()
      const { snapshot, status, truncated } = sideContext(bundle, side)
      if (!snapshot) {
        return {
          inSlice: false,
          truncated,
          file: null,
          message: status.message ?? undefined,
        }
      }
      const fileId = snapshot.pathIndex.get(path)
      if (fileId === undefined) {
        return { inSlice: false, truncated, file: null }
      }
      const blobId = snapshot.raw.files[fileId].blob_id
      if (blobId === null || blobId === undefined || blobId < 0 || blobId >= bundle.raw.blobs.length) {
        return { inSlice: false, truncated, file: null }
      }
      const content = bundle.raw.blobs[blobId]
      return {
        inSlice: true,
        truncated,
        file: {
          path,
          language: languageForPath(path),
          content,
          lineCount: countLines(content),
          truncated: false,
        },
      }
    },
    async getDefinition(path: string, line: number, col: number, side: NavSide = "head") {
      const bundle = await ensurePrepared()
      const { snapshot, status, truncated } = sideContext(bundle, side)
      if (!snapshot) {
        return {
          inSlice: false,
          truncated,
          state: "unavailable",
          locations: [],
          message: status.message ?? undefined,
        }
      }
      const fileId = snapshot.pathIndex.get(path)
      if (fileId === undefined) {
        return {
          inSlice: false,
          truncated,
          state: "unavailable",
          locations: [],
        }
      }
      if (!Number.isInteger(line) || !Number.isInteger(col) || line <= 0 || col <= 0) {
        return { inSlice: true, truncated, state: "ready", locations: [] }
      }
      const occ = queryOccurrence(snapshot, fileId, line - 1, col - 1)
      if (!occ) {
        return { inSlice: true, truncated, state: "ready", locations: [] }
      }
      const sym = snapshot.raw.symbols[occ.symbol_id]
      if (sym.external) {
        return {
          inSlice: true,
          truncated,
          state: "ready",
          external: true,
          symbolName: sym.name,
          markdown: sym.hover_md || undefined,
          locations: [],
        }
      }
      if (sym.def_file === null || sym.def_file === undefined || !sym.def_range) {
        return {
          inSlice: !truncated,
          truncated,
          state: truncated ? "unavailable" : "ready",
          external: false,
          symbolName: sym.name,
          locations: [],
        }
      }
      const targetPath = snapshot.raw.files[sym.def_file].path
      return {
        inSlice: true,
        truncated,
        state: "ready",
        external: false,
        symbolName: sym.name,
        locations: [toUiLocation(targetPath, sym.def_range, false)],
      }
    },
    async getReferences(path: string, line: number, col: number, side: NavSide = "head") {
      const bundle = await ensurePrepared()
      const { snapshot, status, truncated } = sideContext(bundle, side)
      if (!snapshot) {
        return {
          inSlice: false,
          truncated,
          state: "unavailable",
          locations: [],
          message: status.message ?? undefined,
        }
      }
      const fileId = snapshot.pathIndex.get(path)
      if (fileId === undefined) {
        return {
          inSlice: false,
          truncated,
          state: "unavailable",
          locations: [],
        }
      }
      if (!Number.isInteger(line) || !Number.isInteger(col) || line <= 0 || col <= 0) {
        return { inSlice: true, truncated, state: "ready", locations: [] }
      }
      const occ = queryOccurrence(snapshot, fileId, line - 1, col - 1)
      if (!occ) {
        return { inSlice: true, truncated, state: "ready", locations: [] }
      }
      const sym = snapshot.raw.symbols[occ.symbol_id]
      const start = snapshot.raw.refs_offsets[occ.symbol_id] ?? 0
      const end = snapshot.raw.refs_offsets[occ.symbol_id + 1] ?? start
      const locations: NavigationLocation[] = []
      for (let i = start; i < end; i++) {
        const ref = snapshot.raw.refs[i]
        locations.push(toUiLocation(snapshot.raw.files[ref.file_id].path, ref.range, sym.external))
      }
      return {
        inSlice: true,
        truncated,
        state: "ready",
        external: sym.external,
        symbolName: sym.name,
        locations,
      }
    },
    async getHover(path: string, line: number, col: number, side: NavSide = "head") {
      const bundle = await ensurePrepared()
      const { snapshot, status, truncated } = sideContext(bundle, side)
      if (!snapshot) {
        return {
          inSlice: false,
          truncated,
          state: "unavailable",
          found: false,
          external: false,
          message: status.message ?? undefined,
        }
      }
      const fileId = snapshot.pathIndex.get(path)
      if (fileId === undefined) {
        return {
          inSlice: false,
          truncated,
          state: "unavailable",
          found: false,
          external: false,
        }
      }
      if (!Number.isInteger(line) || !Number.isInteger(col) || line <= 0 || col <= 0) {
        return {
          inSlice: true,
          truncated,
          state: "ready",
          found: false,
          external: false,
        }
      }
      const occ = queryOccurrence(snapshot, fileId, line - 1, col - 1)
      if (!occ) {
        return {
          inSlice: true,
          truncated,
          state: "ready",
          found: false,
          external: false,
        }
      }
      const sym = snapshot.raw.symbols[occ.symbol_id]
      return {
        inSlice: true,
        truncated,
        state: "ready",
        found: true,
        external: sym.external,
        symbolName: sym.name,
        markdown: sym.hover_md || undefined,
        range: {
          startLine: occ.range.start_line + 1,
          startCol: occ.range.start_col + 1,
          endLine: occ.range.end_line + 1,
          endCol: occ.range.end_col + 1,
        },
      }
    },
  }
}

export function createEmbeddedNavFromBase64(base64: string): EmbeddedNav {
  return buildEmbeddedNav(async () => {
    const compressed = decodeBase64(base64)
    const jsonText = await gunzipToText(compressed)
    return prepareDualBundle(JSON.parse(jsonText))
  })
}

export function createEmbeddedNavFromBundle(bundle: DualBundle): EmbeddedNav {
  return buildEmbeddedNav(async () => prepareDualBundle(bundle))
}

export function loadEmbeddedNav(): EmbeddedNav | null {
  if (typeof document === "undefined") return null
  const el = document.getElementById("nav-data")
  const raw = el?.textContent?.trim() ?? ""
  if (!raw) return null
  return createEmbeddedNavFromBase64(raw)
}
