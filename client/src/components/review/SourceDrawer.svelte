<script lang="ts">
  import { onMount, onDestroy, tick } from "svelte";
  import { File as PierreFile } from "@pierre/diffs";
  import { ArrowLeft, ArrowRight, ChevronRight, Maximize2, Minimize2, X } from "@lucide/svelte";
  import { renderReviewMarkdown } from "../../lib/reviewMarkdown.ts";
  import type {
    NavSide,
    NavState,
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
    side: NavSide,
  ) => void = () => {};

  interface ExternalSymbolCard {
    name: string;
    markdown: string;
  }

  let history: NavigationHistory = createNavigationHistory();
  let width = 520;
  let viewportWidth = 1024;
  let expanded = false;
  let file: ReviewFileResponse | null = null;
  let loading = false;
  let error = "";
  let navState: NavState = api.navAvailable ? "idle" : "unavailable";
  let navMessage = "";
  let targets: NavigationLocation[] = [];
  let references: NavigationLocation[] = [];
  let hover = "";
  let externalSymbol: ExternalSymbolCard | null = null;
  let codeHost: HTMLElement;
  let code: InstanceType<typeof PierreFile> | undefined;
  let requestController: AbortController | undefined;
  let navController: AbortController | undefined;
  let resizeStart: { x: number; width: number } | null = null;
  let lastLoadedKey = "";
  let navSeq = 0;

  $: current = navigationCurrent(history);
  $: hoverHtml = renderReviewMarkdown(hover);
  $: externalHoverHtml = externalSymbol?.markdown ? renderReviewMarkdown(externalSymbol.markdown) : "";
  $: maxWidth = Math.round(viewportWidth * 0.88);
  $: minWidth = Math.min(360, maxWidth);
  $: drawerWidth = Math.min(expanded ? 1100 : width, maxWidth);

  function locationEntry(
    location: NavigationLocation,
    side: NavSide,
    label?: string,
  ): NavigationEntry {
    return {
      path: location.path ?? location.preview ?? "External source",
      side,
      line: location.startLine,
      col: location.startCol ?? 1,
      label: label ?? location.path ?? "Definition",
      startLine: location.startLine,
      endLine: location.endLine,
    };
  }

  async function refreshStatus(side?: NavSide, path?: string) {
    if (!api.navAvailable) {
      navState = "unavailable";
      return;
    }
    try {
      const result = await api.fetchStatus(side, path);
      navState = result.nav?.state ?? result.lsp.state;
      navMessage = result.nav?.message ?? result.lsp.message ?? "";
    } catch {
      navState = "unavailable";
    }
  }

  async function loadCurrent(force = false) {
    if (!current || !open) return;
    const key = `${current.side}:${current.path}:${current.line}:${current.endLine ?? current.line}`;
    if (!force && key === lastLoadedKey) return;
    lastLoadedKey = key;
    requestController?.abort();
    requestController = new AbortController();
    loading = true;
    error = "";
    try {
      file = await api.fetchFile(
        current.path,
        current.side,
        requestController.signal,
      );
      if (code) {
        code.cleanUp();
        code = undefined;
      }
      requestAnimationFrame(() => renderCode());
    } catch (reason) {
      if ((reason as DOMException)?.name !== "AbortError") {
        error =
          reason instanceof Error
            ? reason.message
            : "Unable to load source file";
      }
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
        void inspectToken(token.lineNumber, tokenColumn(token));
      },
      onTokenClick: (token, event) => {
        if (!inspectMode && !event.metaKey && !event.ctrlKey) return;
        event.preventDefault();
        onSymbolClick(
          file?.path ?? current?.path ?? "",
          token.lineNumber,
          tokenColumn(token),
          current?.side ?? "head",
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

  function aborted(reason: unknown): boolean {
    return (reason as DOMException)?.name === "AbortError";
  }

  async function inspectToken(line: number, col: number) {
    if (!api.navAvailable || !current) return;
    const seq = ++navSeq;
    navController?.abort();
    navController = new AbortController();
    let result: Awaited<ReturnType<typeof api.fetchHover>>;
    try {
      result = await api.fetchHover(
        current.path,
        line,
        col,
        current.side,
        navController.signal,
      );
    } catch (reason) {
      if (aborted(reason)) return;
      navState = "unavailable";
      navMessage = reason instanceof Error ? reason.message : "Hover request failed";
      return;
    }
    if (seq !== navSeq) return;
    navState = result.state;
    navMessage = result.message ?? "";
    if (result.external) {
      externalSymbol = {
        name: result.symbolName ?? "External symbol",
        markdown: result.markdown ?? result.message ?? "",
      };
      hover = "";
      return;
    }
    externalSymbol = null;
    hover = result.markdown ?? result.message ?? "No hover information.";
  }

  async function openEntry(entry: NavigationEntry, push = true) {
    history = push ? pushNavigation(history, entry) : history;
    targets = [];
    references = [];
    hover = "";
    externalSymbol = null;
    navMessage = "";
    await tick();
    await loadCurrent(true);
    void refreshStatus(entry.side, entry.path);
  }

  export function openLocation(location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
    side?: NavSide;
  }) {
    open = true;
    void openEntry({
      path: location.file,
      side: location.side ?? "head",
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
    side: NavSide = "head",
  ) {
    open = true;
    const entry: NavigationEntry = {
      path: filePath,
      side,
      line,
      col,
      startLine: line,
      endLine: line,
      label: filePath,
    };
    if (current && current.path === filePath && current.side === side) {
      targets = [];
      references = [];
      hover = "";
      externalSymbol = null;
      history = updateCurrentNavigation(history, entry);
      void tick().then(() => loadCurrent(true));
    } else {
      void openEntry(entry);
    }
    void navigateSymbol(filePath, line, col, side);
  }

  async function resolveDefinitionResult(
    filePath: string,
    line: number,
    col: number,
    side: NavSide,
  ) {
    const seq = ++navSeq;
    navController?.abort();
    navController = new AbortController();
    try {
      const result = await api.fetchDefinition(
        filePath,
        line,
        col,
        side,
        navController.signal,
      );
      if (seq !== navSeq) return;
      navState = result.state;
      navMessage = result.message ?? "";
      const resolvedTargets = result.locations ?? [];
      if (result.external) {
        let markdown = result.markdown ?? "";
        let name = result.symbolName ?? "External symbol";
        if (!markdown) {
          const hoverResult = await api.fetchHover(
            filePath,
            line,
            col,
            side,
            navController.signal,
          );
          if (seq !== navSeq) return;
          markdown = hoverResult.markdown ?? "";
          name = hoverResult.symbolName ?? name;
        }
        targets = [];
        hover = "";
        externalSymbol = { name, markdown };
        return;
      }
      if (resolvedTargets.length === 0 && result.state === "ready") {
        const hoverResult = await api.fetchHover(
          filePath,
          line,
          col,
          side,
          navController.signal,
        );
        if (seq !== navSeq) return;
        if (hoverResult.external) {
          targets = [];
          hover = "";
          externalSymbol = {
            name: hoverResult.symbolName ?? "External symbol",
            markdown: hoverResult.markdown ?? "",
          };
          return;
        }
        if (hoverResult.found && hoverResult.markdown) {
          hover = hoverResult.markdown;
        }
      }
      targets = resolvedTargets;
      if (targets.length === 1) {
        const single = targets[0];
        if (!single.external && single.path) {
          await openEntry(locationEntry(single, side, "Definition"));
        } else {
          targets = [];
          externalSymbol = {
            name: single.preview ?? "External symbol",
            markdown: "",
          };
        }
      }
    } catch (reason) {
      if (aborted(reason)) return;
      targets = [];
      navState = "unavailable";
      navMessage = reason instanceof Error ? reason.message : "Definition request failed";
    }
  }

  async function findDefinition(
    line = current?.line ?? 1,
    col = current?.col ?? 1,
    path = current?.path ?? "",
    side = current?.side ?? "head",
  ) {
    if (!api.navAvailable || !path) return;
    await resolveDefinitionResult(path, line, col, side);
  }

  async function findReferences() {
    if (!current || !api.navAvailable) return;
    const seq = ++navSeq;
    navController?.abort();
    navController = new AbortController();
    try {
      const result = await api.fetchReferences(
        current.path,
        current.line,
        current.col,
        current.side,
        navController.signal,
      );
      if (seq !== navSeq) return;
      navState = result.state;
      navMessage = result.message ?? "";
      references = result.locations ?? [];
      if (result.external && references.length === 0) {
        const hoverResult = await api.fetchHover(
          current.path,
          current.line,
          current.col,
          current.side,
          navController.signal,
        );
        if (seq !== navSeq) return;
        externalSymbol = {
          name: hoverResult.symbolName ?? result.symbolName ?? "External symbol",
          markdown: hoverResult.markdown ?? "",
        };
      }
    } catch (reason) {
      if (aborted(reason)) return;
      references = [];
      navState = "unavailable";
      navMessage = reason instanceof Error ? reason.message : "References request failed";
    }
  }

  async function inspectHover() {
    if (!current || !api.navAvailable) return;
    await inspectToken(current.line, current.col);
  }

  async function navigateSymbol(
    filePath: string,
    line: number,
    col: number,
    side: NavSide,
  ) {
    if (!api.navAvailable) return;
    await resolveDefinitionResult(filePath, line, col, side);
  }

  function stepHistory(nextHistory: NavigationHistory) {
    history = nextHistory;
    lastLoadedKey = "";
    targets = [];
    references = [];
    hover = "";
    externalSymbol = null;
    navMessage = "";
    void tick().then(() => loadCurrent(true));
    const entry = navigationCurrent(history);
    if (entry) void refreshStatus(entry.side, entry.path);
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
    navController?.abort();
    requestController?.abort();
    onClose();
  }

  onMount(() => {
    window.addEventListener("keydown", onKeydown);
    if (api.navAvailable) {
      void refreshStatus(current?.side, current?.path);
    }
  });

  onDestroy(() => {
    window.removeEventListener("keydown", onKeydown);
    stopResize();
    requestController?.abort();
    navController?.abort();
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
        <div class="drawer-title-row">
          <small>Source</small>
          {#if current}
            <span
              class="side-badge"
              class:base={current.side === "base"}
              class:head={current.side === "head"}
            >
              {current.side}
            </span>
          {/if}
        </div>
        <strong title={current?.path}>
          {current?.path ?? "Choose a location"}
        </strong>
      </div>
      <div
        class="lsp-pill"
        class:ready={navState === "ready"}
        class:sliced={navState === "sliced"}
        class:unavailable={navState === "unavailable"}
      >
        {navState === "ready"
          ? "Navigation ready"
          : navState === "sliced"
            ? "Embedded slice"
            : navState === "unavailable"
              ? "Navigation offline"
              : "Navigation idle"}
      </div>
      <div class="drawer-controls">
        <button
          type="button"
          aria-label="Previous source location"
          disabled={history.index <= 0}
          onclick={() => stepHistory(backNavigation(history))}
        >
          <ArrowLeft size={14} strokeWidth={1.75} aria-hidden="true" />
        </button>
        <button
          type="button"
          aria-label="Next source location"
          disabled={history.index >= history.entries.length - 1}
          onclick={() => stepHistory(forwardNavigation(history))}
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
          title={`${entry.path} (${entry.side})`}
          onclick={() => stepHistory(jumpToBreadcrumb(history, index))}
        >
          <span class="crumb-side" class:base={entry.side === "base"}>{entry.side}</span>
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
        disabled={!api.navAvailable || !current}
        onclick={() => void findDefinition()}
      >
        Go to definition
      </button>
      <button
        type="button"
        disabled={!api.navAvailable || !current}
        onclick={() => void findReferences()}
      >
        Find references
      </button>
      <button
        type="button"
        disabled={!api.navAvailable || !current}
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
    {#if !api.navAvailable}<div class="offline">
        Serve with matcha serve or embed SCIP navigation data for source
        navigation. Diff and review data remain available.
      </div>{/if}
    {#if navMessage}<div class="notice">{navMessage}</div>{/if}
    {#if externalSymbol}
      <div class="hover-card external-card" role="region" aria-label="External symbol documentation">
        <div class="external-header">
          <strong>{externalSymbol.name}</strong>
          <span class="external-badge">External symbol · hover-only</span>
        </div>
        {#if externalHoverHtml}
          {@html externalHoverHtml}
        {:else}
          <p class="external-empty">No external documentation available.</p>
        {/if}
      </div>
    {/if}
    {#if hover}<div class="hover-card">{@html hoverHtml}</div>{/if}
    {#if targets.length > 1}<div class="candidate-list">
        <strong>Choose a definition</strong>{#each targets as target}{#if target.external || !target.path}<div class="external-candidate">
              <span>{target.preview ?? "External symbol"}:{target.startLine}</span>
              <small>External · hover-only</small>
            </div>{:else}<button
              type="button"
              onclick={() => void openEntry(locationEntry(target, current?.side ?? "head", "Definition"))}
            >
              {target.path}:{target.startLine}{#if target.preview}<small>
                  {target.preview}
                </small>{/if}
            </button>{/if}{/each}
      </div>{/if}
    {#if references.length}<div class="candidate-list">
        <strong>References</strong>{#each references as target}{#if target.external || !target.path}<div class="external-candidate">
              <span>{target.preview ?? "External symbol"}:{target.startLine}</span>
              <small>External · hover-only</small>
            </div>{:else}<button
              type="button"
              onclick={() => void openEntry(locationEntry(target, current?.side ?? "head", "Reference"))}
            >
              {target.path}:{target.startLine}{#if target.preview}<small>
                  {target.preview}
                </small>{/if}
            </button>{/if}{/each}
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
  .drawer-title-row {
    display: flex;
    align-items: center;
    gap: 6px;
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
  .side-badge,
  .crumb-side {
    display: inline-flex;
    align-items: center;
    border-radius: 4px;
    padding: 1px 5px;
    font: 600 9px var(--rv-mono);
    text-transform: uppercase;
    letter-spacing: 0.03em;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    border: 1px solid var(--rv-line);
  }
  .side-badge.base,
  .crumb-side.base {
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    border-color: color-mix(in srgb, var(--rv-amber) 35%, transparent);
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
  .lsp-pill.sliced {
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
    display: inline-flex;
    align-items: center;
    gap: 4px;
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
  .external-header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    margin-bottom: 6px;
  }
  .external-header strong {
    font: 600 11px var(--rv-mono);
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .external-badge {
    flex-shrink: 0;
    border-radius: 4px;
    padding: 1px 5px;
    background: var(--rv-surface);
    border: 1px solid var(--rv-line);
    color: var(--rv-muted);
    font: 600 9px var(--rv-sans);
  }
  .external-empty {
    margin: 0;
    color: var(--rv-muted);
    font-size: 11px;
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
  .candidate-list button,
  .external-candidate {
    display: flex;
    justify-content: space-between;
    gap: 8px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface-soft);
    padding: 6px;
    text-align: left;
    color: inherit;
    font: 10px var(--rv-mono);
    overflow-wrap: anywhere;
  }
  .candidate-list button {
    cursor: pointer;
  }
  .external-candidate {
    opacity: 0.85;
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
