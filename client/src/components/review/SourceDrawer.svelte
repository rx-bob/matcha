<script lang="ts">
  import { onMount, onDestroy, tick } from "svelte";
  import { File as PierreFile } from "@pierre/diffs";
  import { ArrowLeft, ArrowRight, ChevronRight, Maximize2, Minimize2, X } from "@lucide/svelte";
  import { renderReviewMarkdown } from "../../lib/reviewMarkdown.ts";
  import type {
    NavigationEntry,
    NavigationLocation,
    NavigationHistory,
    ReviewFileResponse,
  } from "../../lib/reviewNav.ts";
  import {
    backNavigation,
    createNavigationHistory,
    forwardNavigation,
    jumpToBreadcrumb,
    navigationCurrent,
    pushNavigation,
    updateCurrentNavigation,
  } from "../../lib/reviewNav.ts";

  export let open = false;
  export let api: ReturnType<
    typeof import("../../lib/reviewNav.ts").createReviewApi
  >;
  export let onClose: () => void = () => {};
  export let inspectMode = false;
  export let onSymbolClick: (
    file: string,
    line: number,
    col: number,
    kind: "new" | "old",
    token?: string,
  ) => void = () => {};

  let history: NavigationHistory = createNavigationHistory();
  let width = 520;
  let viewportWidth = 1024;
  let expanded = false;
  let file: ReviewFileResponse | null = null;
  let loading = false;
  let error = "";
  let lspState = api.online ? "idle" : "unavailable";
  let lspMessage = "";
  let targets: NavigationLocation[] = [];
  let references: NavigationLocation[] = [];
  let hover = "";
  let codeHost: HTMLElement;
  let code: InstanceType<typeof PierreFile> | undefined;
  let statusTimer: ReturnType<typeof setTimeout> | undefined;
  let requestController: AbortController | undefined;
  let lspController: AbortController | undefined;
  let resizeStart: { x: number; width: number } | null = null;
  let lastLoadedKey = "";
  $: current = navigationCurrent(history);
  $: hoverHtml = renderReviewMarkdown(hover);
  $: maxWidth = Math.round(viewportWidth * 0.88);
  $: minWidth = Math.min(360, maxWidth);
  $: drawerWidth = Math.min(expanded ? 1100 : width, maxWidth);

  function locationEntry(
    location: NavigationLocation,
    label?: string,
  ): NavigationEntry {
    return {
      path: location.path ?? location.preview ?? "External source",
      token: location.token,
      line: location.startLine,
      col: location.startCol ?? 1,
      label: label ?? location.path ?? "Definition",
      startLine: location.startLine,
      endLine: location.endLine,
    };
  }

  async function loadCurrent(force = false) {
    if (!current || !open) return;
    const key = `${current.token ?? current.path}:${current.line}:${current.endLine ?? current.line}`;
    if (!force && key === lastLoadedKey) return;
    lastLoadedKey = key;
    requestController?.abort();
    requestController = new AbortController();
    loading = true;
    error = "";
    try {
      file = await api.fetchFile(
        current.path,
        current.token,
        requestController.signal,
      );
      if (code) {
        code.cleanUp();
        code = undefined;
      }
      requestAnimationFrame(() => renderCode());
    } catch (reason) {
      if ((reason as DOMException)?.name !== "AbortError")
        error =
          reason instanceof Error
            ? reason.message
            : "Unable to load source file";
      file = null;
    } finally {
      loading = false;
    }
  }

  function renderCode() {
    if (!file || !codeHost) return;
    const targetStart = current?.startLine ?? current?.line;
    const scrollToTarget = (attempt = 0) => {
      if (!targetStart || !codeHost) return;
      const target = codeHost.shadowRoot?.querySelector<HTMLElement>(
        `[data-line="${targetStart}"]`,
      );
      if (target) {
        codeHost.dataset.targetRendered = "true";
        target.scrollIntoView({ block: "center" });
      } else if (attempt < 20) {
        requestAnimationFrame(() => scrollToTarget(attempt + 1));
      }
    };
    code = new PierreFile({
      theme: { light: "github-light", dark: "github-dark" },
      onPostRender: () => requestAnimationFrame(() => scrollToTarget()),
      onTokenEnter: (token, event) => {
        if (!inspectMode && !event.metaKey && !event.ctrlKey) return;
        void inspectToken(token.lineNumber, tokenColumn(token), current?.token);
      },
      onTokenClick: (token, event) => {
        if (!inspectMode && !event.metaKey && !event.ctrlKey) return;
        event.preventDefault();
        onSymbolClick(
          file?.path ?? current?.path ?? "",
          token.lineNumber,
          tokenColumn(token),
          "new",
          current?.token,
        );
      },
    });
    codeHost.replaceChildren();
    code.render({
      file: { name: file.path, contents: file.content },
      fileContainer: codeHost,
    });
    if (targetStart) {
      const targetEnd = current?.endLine ?? targetStart;
      code.setSelectedLines({ start: targetStart, end: targetEnd });
      requestAnimationFrame(() => scrollToTarget());
    }
  }

  function tokenColumn(token: {
    tokenElement?: Element;
    lineCharStart: number;
  }): number {
    const line = token.tokenElement?.closest("[data-line]");
    if (!line || !token.tokenElement) return token.lineCharStart + 1;
    const range = document.createRange();
    range.selectNodeContents(line);
    range.setEndBefore(token.tokenElement);
    return range.toString().length + 1;
  }

  async function inspectToken(line: number, col: number, token?: string) {
    if (!api.online || !current) return;
    lspController?.abort();
    lspController = new AbortController();
    const result = await api.fetchHover(
      token ? null : current.path,
      line,
      col,
      lspController.signal,
      token,
    );
    lspState = result.state;
    lspMessage = result.message ?? "";
    hover = result.markdown ?? result.message ?? "No hover information.";
  }

  async function openEntry(entry: NavigationEntry, push = true) {
    history = push ? pushNavigation(history, entry) : history;
    targets = [];
    references = [];
    hover = "";
    await tick();
    await loadCurrent(true);
  }

  export function openLocation(location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) {
    open = true;
    void openEntry({
      path: location.file,
      line: location.startLine,
      col: 1,
      startLine: location.startLine,
      endLine: location.endLine,
      label: location.label,
    });
  }

  export function openSymbol(
    filePath: string,
    line: number,
    col: number,
    kind: "new" | "old" = "new",
    token?: string,
  ) {
    if (kind === "old") return;
    open = true;
    const entry = {
      path: filePath,
      token,
      line,
      col,
      startLine: line,
      endLine: line,
      label: filePath,
    };
    if (current && current.path === filePath && current.token === token) {
      history = updateCurrentNavigation(history, entry);
      void tick().then(() => loadCurrent(true));
    } else {
      void openEntry(entry);
    }
    void navigateSymbol(filePath, line, col, token);
  }

  async function findDefinition(
    line = current?.line ?? 1,
    col = current?.col ?? 1,
    path = current?.path ?? "",
  ) {
    if (!api.online) return;
    lspController?.abort();
    lspController = new AbortController();
    const result = await api.fetchDefinition(
      current?.token ? null : path,
      line,
      col,
      lspController.signal,
      current?.token,
    );
    lspState = result.state;
    lspMessage = result.message ?? "";
    targets = result.locations ?? [];
    if (targets.length === 1)
      await openEntry(locationEntry(targets[0], "Definition"));
  }

  async function findReferences() {
    if (!current || !api.online) return;
    lspController?.abort();
    lspController = new AbortController();
    const result = await api.fetchReferences(
      current.token ? null : current.path,
      current.line,
      current.col,
      lspController.signal,
      current.token,
    );
    lspState = result.state;
    lspMessage = result.message ?? "";
    references = result.locations ?? [];
  }

  async function inspectHover() {
    if (!current || !api.online) return;
    lspController?.abort();
    lspController = new AbortController();
    const result = await api.fetchHover(
      current.token ? null : current.path,
      current.line,
      current.col,
      lspController.signal,
      current.token,
    );
    lspState = result.state;
    lspMessage = result.message ?? "";
    hover = result.markdown ?? result.message ?? "No hover information.";
  }

  async function navigateSymbol(
    filePath: string,
    line: number,
    col: number,
    token?: string,
  ) {
    if (!api.online) return;
    lspController?.abort();
    lspController = new AbortController();
    const result = await api.fetchDefinition(
      token ? null : filePath,
      line,
      col,
      lspController.signal,
      token,
    );
    lspState = result.state;
    lspMessage = result.message ?? "";
    targets = result.locations ?? [];
    if (targets.length === 1)
      await openEntry(locationEntry(targets[0], "Definition"));
  }

  function handleResize(event: PointerEvent) {
    if (!resizeStart) return;
    setWidth(resizeStart.width + resizeStart.x - event.clientX);
  }

  function setWidth(value: number) {
    width = Math.max(minWidth, Math.min(maxWidth, value));
  }

  function stopResize() {
    resizeStart = null;
    window.removeEventListener("pointermove", handleResize);
    window.removeEventListener("pointerup", stopResize);
    window.removeEventListener("pointercancel", stopResize);
  }

  function beginResize(event: PointerEvent) {
    if (event.button !== 0) return;
    event.preventDefault();
    resizeStart = { x: event.clientX, width: drawerWidth };
    setWidth(resizeStart.width);
    expanded = false;
    window.addEventListener("pointermove", handleResize);
    window.addEventListener("pointerup", stopResize);
    window.addEventListener("pointercancel", stopResize);
  }

  function resizeWithKeyboard(event: KeyboardEvent) {
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    event.preventDefault();
    expanded = false;
    setWidth(drawerWidth + (event.key === "ArrowLeft" ? 24 : -24));
  }

  function onKeydown(event: KeyboardEvent) {
    if (event.key === "Escape" && open) closeDrawer();
  }

  function closeDrawer() {
    stopResize();
    lspController?.abort();
    requestController?.abort();
    if (statusTimer) clearTimeout(statusTimer);
    onClose();
  }

  onMount(() => {
    window.addEventListener("keydown", onKeydown);
    if (api.online) {
      const poll = async () => {
        try {
          lspController?.abort();
          lspController = new AbortController();
          const result = await api.fetchStatus(
            true,
            current?.token ? undefined : current?.path,
            lspController.signal,
          );
          lspState = result.lsp.state;
          lspMessage = result.lsp.message ?? "";
          if (lspState === "warming_up" || lspState === "idle")
            statusTimer = setTimeout(poll, 700);
        } catch {
          lspState = "unavailable";
        }
      };
      void poll();
    }
  });

  onDestroy(() => {
    window.removeEventListener("keydown", onKeydown);
    stopResize();
    if (statusTimer) clearTimeout(statusTimer);
    requestController?.abort();
    lspController?.abort();
    code?.cleanUp();
  });
</script>

<svelte:window bind:innerWidth={viewportWidth} />

{#if open}
  <aside
    class:expanded
    class="source-drawer"
    style={`--drawer-width:${expanded ? "min(88vw, 1100px)" : `${width}px`}`}
    aria-label="Source drawer"
  >
    <div
      class="resize-handle"
      role="slider"
      aria-label="Resize source drawer"
      tabindex="0"
      aria-valuenow={Math.round(drawerWidth)}
      aria-valuemin={minWidth}
      aria-valuemax={maxWidth}
      onpointerdown={beginResize}
      onkeydown={resizeWithKeyboard}
    ></div>
    <header class="drawer-header">
      <div class="drawer-title">
        <small>Source</small><strong title={current?.path}>
          {current?.path ?? "Choose a location"}
        </strong>
      </div>
      <div
        class="lsp-pill"
        class:ready={lspState === "ready"}
        class:warming={lspState === "warming_up"}
        class:unavailable={lspState === "unavailable"}
      >
        {lspState === "warming_up"
          ? "Language server indexing…"
          : lspState === "ready"
            ? "Language server ready"
            : lspState === "unavailable"
              ? "Live navigation offline"
              : "Language server idle"}
      </div>
      <div class="drawer-controls">
        <button
          type="button"
          aria-label="Previous source location"
          disabled={history.index <= 0}
          onclick={() => {
            history = backNavigation(history);
            lastLoadedKey = "";
            void tick().then(() => loadCurrent(true));
          }}
        >
          <ArrowLeft size={14} strokeWidth={1.75} aria-hidden="true" />
        </button>
        <button
          type="button"
          aria-label="Next source location"
          disabled={history.index >= history.entries.length - 1}
          onclick={() => {
            history = forwardNavigation(history);
            lastLoadedKey = "";
            void tick().then(() => loadCurrent(true));
          }}
        >
          <ArrowRight size={14} strokeWidth={1.75} aria-hidden="true" />
        </button>
        <button
          type="button"
          onclick={() => (expanded = !expanded)}
          aria-label={expanded ? "Restore drawer width" : "Expand drawer"}
        >
          {#if expanded}
            <Minimize2 size={14} strokeWidth={1.75} aria-hidden="true" />
          {:else}
            <Maximize2 size={14} strokeWidth={1.75} aria-hidden="true" />
          {/if}
        </button>
        <button
          type="button"
          onclick={closeDrawer}
          aria-label="Close source drawer"
        >
          <X size={14} strokeWidth={1.75} aria-hidden="true" />
        </button>
      </div>
    </header>
    <nav class="breadcrumbs" aria-label="Source history">
      {#each history.entries as entry, index}
        <button
          type="button"
          class:current={index === history.index}
          aria-current={index === history.index ? "location" : undefined}
          title={entry.path}
          onclick={() => {
            history = jumpToBreadcrumb(history, index);
            lastLoadedKey = "";
            void tick().then(() => loadCurrent(true));
          }}
        >
          {entry.label || entry.path}
        </button>
        {#if index < history.entries.length - 1}
          <ChevronRight size={12} strokeWidth={1.75} aria-hidden="true" />
        {/if}
      {/each}
    </nav>
    <div class="drawer-toolbar">
      <button
        type="button"
        disabled={!api.online || !current}
        onclick={() => void findDefinition()}
      >
        Go to definition
      </button>
      <button
        type="button"
        disabled={!api.online || !current}
        onclick={() => void findReferences()}
      >
        Find references
      </button>
      <button
        type="button"
        disabled={!api.online || !current}
        onclick={() => void inspectHover()}
      >
        Inspect hover
      </button>
      {#if file}<span>
          {file.language} · {file.lineCount} lines{file.truncated
            ? " · truncated"
            : ""}
        </span>{/if}
    </div>
    {#if !api.online}<div class="offline">
        Serve with matcha serve for live source &amp; LSP navigation. Diff and
        review data remain available.
      </div>{/if}
    {#if lspMessage}<div class="notice">{lspMessage}</div>{/if}
    {#if hover}<div class="hover-card">{@html hoverHtml}</div>{/if}
    {#if targets.length > 1}<div class="candidate-list">
        <strong>Choose a definition</strong>{#each targets as target}<button
            type="button"
            onclick={() => void openEntry(locationEntry(target, "Definition"))}
          >
            {target.path ??
              target.preview ??
              "External source"}:{target.startLine}{#if target.preview}<small>
                {target.preview}
              </small>{/if}
          </button>{/each}
      </div>{/if}
    {#if references.length}<div class="candidate-list">
        <strong>References</strong>{#each references as target}<button
            type="button"
            onclick={() => void openEntry(locationEntry(target, "Reference"))}
          >
            {target.path ??
              target.preview ??
              "External source"}:{target.startLine}<small>
              {target.preview}
            </small>
          </button>{/each}
      </div>{/if}
    {#if loading}<p class="loading">Loading source…</p>{:else if error}<p
        class="error"
      >
        {error}
      </p>{:else if file}<svelte:element
        this={"diffs-container"}
        bind:this={codeHost}
        class="source-code"
        data-target-start={current?.startLine ?? current?.line}
        data-target-end={current?.endLine ??
          current?.startLine ??
          current?.line}
      />{/if}
  </aside>
{/if}

<style>
  .source-drawer {
    position: absolute;
    inset: 0 0 0 auto;
    display: flex;
    flex-direction: column;
    box-sizing: border-box;
    width: var(--drawer-width);
    min-width: min(360px, 88vw);
    max-width: 88vw;
    height: 100%;
    background: var(--rv-surface);
    border-left: 1px solid var(--rv-line);
    border-top: 4px double var(--rv-rule);
    box-shadow: var(--rv-shadow);
    color: var(--rv-text);
    font: 12px var(--rv-sans);
    z-index: 6;
  }
  .source-drawer.expanded {
    width: min(88vw, 1100px);
  }
  .resize-handle {
    position: absolute;
    left: -4px;
    top: 0;
    bottom: 0;
    width: 8px;
    cursor: col-resize;
    touch-action: none;
    z-index: 2;
  }
  .resize-handle:hover {
    background: color-mix(in srgb, var(--rv-rule) 25%, transparent);
  }
  .drawer-header {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px;
    min-height: 54px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--rv-line);
  }
  .drawer-title {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
    flex: 1;
  }
  .drawer-title small {
    color: var(--rv-muted);
    font: 500 17px var(--rv-display);
  }
  .drawer-title strong {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font: 600 11px var(--rv-mono);
  }
  .lsp-pill {
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    padding: 4px 6px;
    font-size: 10px;
    white-space: nowrap;
  }
  .lsp-pill.ready {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .lsp-pill.warming {
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
  }
  .lsp-pill.unavailable {
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  .drawer-controls {
    display: flex;
    gap: 3px;
  }
  .drawer-controls button,
  .drawer-toolbar button {
    display: grid;
    place-items: center;
    border: 1px solid var(--rv-line);
    background: var(--rv-surface);
    border-radius: var(--rv-radius);
    padding: 4px 6px;
    color: inherit;
    font: 600 11px var(--rv-sans);
    cursor: pointer;
  }
  .drawer-controls button:enabled:hover,
  .drawer-toolbar button:enabled:hover,
  .breadcrumbs button:hover,
  .candidate-list button:hover {
    background: var(--rv-accent-soft);
  }
  .drawer-controls button:disabled,
  .drawer-toolbar button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  .breadcrumbs {
    display: flex;
    align-items: center;
    gap: 4px;
    min-height: 34px;
    padding: 3px 10px;
    border-bottom: 1px solid var(--rv-line);
    overflow: auto;
    white-space: nowrap;
  }
  .breadcrumbs > :global(svg) {
    flex-shrink: 0;
    color: var(--rv-muted);
  }
  .breadcrumbs button {
    flex-shrink: 0;
    border: 0;
    border-radius: var(--rv-radius);
    padding: 4px;
    background: transparent;
    color: var(--rv-muted);
    cursor: pointer;
    font: 10px var(--rv-mono);
  }
  .breadcrumbs button.current {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    font-weight: 600;
  }
  .drawer-toolbar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 5px;
    padding: 8px 10px;
    border-bottom: 1px solid var(--rv-line);
  }
  .drawer-toolbar span {
    margin-left: auto;
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
  }
  .offline,
  .notice {
    padding: 8px 10px;
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    font-size: 11px;
  }
  .notice {
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
  }
  .hover-card {
    overflow: auto;
    max-height: 25vh;
    margin: 8px 10px;
    padding: 8px;
    background: var(--rv-surface-soft);
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
  }
  .hover-card :global(p) {
    margin: 4px 0;
  }
  .hover-card :global(pre) {
    white-space: pre-wrap;
  }
  .hover-card :global(code) {
    background: var(--rv-code);
    border-radius: 3px;
    padding: 1px 3px;
  }
  .candidate-list {
    display: grid;
    gap: 4px;
    overflow: auto;
    max-height: 25vh;
    padding: 8px 10px;
    border-bottom: 1px solid var(--rv-line);
  }
  .candidate-list strong {
    font: 500 15px var(--rv-display);
  }
  .candidate-list button {
    display: flex;
    justify-content: space-between;
    gap: 8px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface-soft);
    padding: 6px;
    text-align: left;
    color: inherit;
    cursor: pointer;
    font: 10px var(--rv-mono);
    overflow-wrap: anywhere;
  }
  .candidate-list small {
    overflow: hidden;
    text-overflow: ellipsis;
    color: var(--rv-muted);
    font: 10px var(--rv-sans);
  }
  .source-code {
    flex: 1;
    min-height: 0;
    overflow: auto;
  }
  .loading,
  .error {
    padding: 15px;
    color: var(--rv-muted);
  }
  .error {
    color: var(--rv-danger);
  }
  @media (max-width: 480px) {
    .lsp-pill {
      order: 1;
    }
    .drawer-title {
      flex-basis: 40%;
    }
  }
</style>
