<script lang="ts">
  import { onMount, onDestroy, tick } from "svelte";
  import { File as PierreFile } from "@pierre/diffs";
  import { ArrowLeft, ArrowRight, ChevronRight, Maximize2, Minimize2, X } from "@lucide/svelte";
  import type {
    NavSide,
    NavigationEntry,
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
  } from "../../lib/reviewNav.ts";

  export let open = false;
  export let api: ReturnType<
    typeof import("../../lib/reviewNav.ts").createReviewApi
  >;
  export let onClose: () => void = () => {};

  let history: NavigationHistory = createNavigationHistory();
  let width = 520;
  let viewportWidth = 1024;
  let expanded = false;
  let file: ReviewFileResponse | null = null;
  let loading = false;
  let error = "";
  let codeHost: HTMLElement;
  let code: InstanceType<typeof PierreFile> | undefined;
  let requestController: AbortController | undefined;
  let resizeStart: { x: number; width: number } | null = null;
  let lastLoadedKey = "";

  $: current = navigationCurrent(history);
  $: maxWidth = Math.round(viewportWidth * 0.88);
  $: minWidth = Math.min(360, maxWidth);
  $: drawerWidth = Math.min(expanded ? 1100 : width, maxWidth);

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

  async function openEntry(entry: NavigationEntry, push = true) {
    history = push ? pushNavigation(history, entry) : history;
    await tick();
    await loadCurrent(true);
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

  function stepHistory(nextHistory: NavigationHistory) {
    history = nextHistory;
    lastLoadedKey = "";
    void tick().then(() => loadCurrent(true));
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
    requestController?.abort();
    onClose();
  }

  onMount(() => {
    window.addEventListener("keydown", onKeydown);
  });

  onDestroy(() => {
    window.removeEventListener("keydown", onKeydown);
    stopResize();
    requestController?.abort();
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
    {#if file}
      <div class="drawer-meta">
        <span>
          {file.language} · {file.lineCount} lines{file.truncated
            ? " · truncated"
            : ""}
        </span>
      </div>
    {/if}
    {#if !api.online}
      <div class="offline">
        Serve with matcha serve to open full source files. Diff and review data
        remain available.
      </div>
    {/if}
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
  .drawer-controls {
    display: flex;
    gap: 3px;
  }
  .drawer-controls button {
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
  .breadcrumbs button:hover {
    background: var(--rv-accent-soft);
  }
  .drawer-controls button:disabled {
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
  .drawer-meta {
    display: flex;
    align-items: center;
    padding: 6px 10px;
    border-bottom: 1px solid var(--rv-line);
  }
  .drawer-meta span {
    margin-left: auto;
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
  }
  .offline {
    padding: 8px 10px;
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    font-size: 11px;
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
    .drawer-title {
      flex-basis: 40%;
    }
  }
</style>
