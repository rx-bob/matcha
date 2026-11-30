<script lang="ts">
  import { onMount, onDestroy, tick } from "svelte";
  import { File as PierreFile } from "@pierre/diffs";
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
    width = Math.max(
      360,
      Math.min(
        window.innerWidth * 0.88,
        resizeStart.width + resizeStart.x - event.clientX,
      ),
    );
  }

  function stopResize() {
    resizeStart = null;
    window.removeEventListener("pointermove", handleResize);
    window.removeEventListener("pointerup", stopResize);
  }

  function beginResize(event: PointerEvent) {
    resizeStart = { x: event.clientX, width };
    window.addEventListener("pointermove", handleResize);
    window.addEventListener("pointerup", stopResize);
  }

  function onKeydown(event: KeyboardEvent) {
    if (event.key === "Escape" && open) closeDrawer();
  }

  function closeDrawer() {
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
    window.removeEventListener("pointermove", handleResize);
    window.removeEventListener("pointerup", stopResize);
    if (statusTimer) clearTimeout(statusTimer);
    requestController?.abort();
    lspController?.abort();
    code?.cleanUp();
  });
</script>

{#if open}
  <aside
    class:expanded
    class="source-drawer"
    style={`--drawer-width:${expanded ? "min(88vw, 1100px)" : `${width}px`}`}
    aria-label="Source drawer"
  >
    <div
      class="resize-handle"
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize source drawer"
      onpointerdown={beginResize}
    ></div>
    <header class="drawer-header">
      <div class="drawer-title">
        <small>Source</small><strong title={current?.path}>
          {current?.path ?? "Choose a location"}
        </strong>
      </div>
      <div
        class="lsp-pill"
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
          disabled={history.index <= 0}
          onclick={() => {
            history = backNavigation(history);
            lastLoadedKey = "";
            void tick().then(() => loadCurrent(true));
          }}
        >
          ←
        </button>
        <button
          type="button"
          disabled={history.index >= history.entries.length - 1}
          onclick={() => {
            history = forwardNavigation(history);
            lastLoadedKey = "";
            void tick().then(() => loadCurrent(true));
          }}
        >
          →
        </button>
        <button
          type="button"
          onclick={() => (expanded = !expanded)}
          aria-label={expanded ? "Restore drawer width" : "Expand drawer"}
        >
          {expanded ? "▣" : "⛶"}
        </button>
        <button
          type="button"
          onclick={closeDrawer}
          aria-label="Close source drawer"
        >
          ×
        </button>
      </div>
    </header>
    <nav class="breadcrumbs" aria-label="Source history">
      {#each history.entries as entry, index}
        <button
          type="button"
          class:current={index === history.index}
          onclick={() => {
            history = jumpToBreadcrumb(history, index);
            lastLoadedKey = "";
            void tick().then(() => loadCurrent(true));
          }}
        >
          {entry.label || entry.path}
        </button>{#if index < history.entries.length - 1}<span>›</span>{/if}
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
    position: relative;
    display: flex;
    flex-direction: column;
    width: var(--drawer-width);
    min-width: 360px;
    max-width: 88vw;
    height: 100%;
    background: #fff;
    border-left: 1px solid #d9d8d1;
    box-shadow: -7px 0 22px #18201812;
    color: #292d28;
    font: 12px system-ui;
    z-index: 5;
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
    z-index: 2;
  }
  .resize-handle:hover {
    background: #73856a33;
  }
  .drawer-header {
    display: flex;
    align-items: center;
    gap: 12px;
    min-height: 54px;
    padding: 0 12px;
    border-bottom: 1px solid #e5e4dd;
  }
  .drawer-title {
    display: flex;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
    flex: 1;
  }
  .drawer-title small {
    font-size: 9px;
    color: #83877f;
    text-transform: uppercase;
    letter-spacing: 0.08em;
  }
  .drawer-title strong {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font:
      600 11px ui-monospace,
      monospace;
  }
  .lsp-pill {
    border-radius: 99px;
    background: #edf0ea;
    padding: 5px 8px;
    font-size: 10px;
    white-space: nowrap;
  }
  .lsp-pill.warming {
    background: #f8f0dd;
    color: #87611a;
  }
  .lsp-pill.unavailable {
    background: #f3e9e6;
    color: #984b3c;
  }
  .drawer-controls {
    display: flex;
    gap: 4px;
  }
  .drawer-controls button,
  .drawer-toolbar button {
    border: 1px solid #deddd6;
    background: #fff;
    border-radius: 5px;
    padding: 5px 8px;
    color: inherit;
    cursor: pointer;
  }
  .drawer-controls button:disabled,
  .drawer-toolbar button:disabled {
    opacity: 0.4;
    cursor: default;
  }
  .breadcrumbs {
    display: flex;
    gap: 6px;
    align-items: center;
    min-height: 34px;
    padding: 0 13px;
    border-bottom: 1px solid #ecebe6;
    overflow: auto;
    white-space: nowrap;
  }
  .breadcrumbs button {
    border: 0;
    background: transparent;
    color: #686e65;
    cursor: pointer;
    font: 10px system-ui;
  }
  .breadcrumbs button.current {
    font-weight: 700;
    color: #3f603c;
  }
  .drawer-toolbar {
    display: flex;
    align-items: center;
    gap: 5px;
    padding: 8px 12px;
    border-bottom: 1px solid #ecebe6;
  }
  .drawer-toolbar button {
    font-size: 10px;
  }
  .drawer-toolbar span {
    margin-left: auto;
    color: #83877f;
    font-size: 10px;
  }
  .offline,
  .notice {
    padding: 8px 12px;
    background: #f5f3e9;
    color: #777049;
    font-size: 11px;
  }
  .notice {
    background: #f7f6f2;
    color: #6a7068;
  }
  .hover-card {
    overflow: auto;
    max-height: 25vh;
    margin: 8px 12px;
    padding: 10px;
    background: #f5f5f0;
    border-radius: 7px;
  }
  .hover-card :global(p) {
    margin: 4px 0;
  }
  .hover-card :global(pre) {
    white-space: pre-wrap;
  }
  .hover-card :global(code) {
    background: #ecebe5;
    border-radius: 3px;
    padding: 1px 3px;
  }
  .candidate-list {
    display: grid;
    gap: 4px;
    padding: 8px 12px;
    border-bottom: 1px solid #ecebe6;
  }
  .candidate-list strong {
    font-size: 10px;
  }
  .candidate-list button {
    display: flex;
    justify-content: space-between;
    gap: 8px;
    border: 0;
    border-radius: 5px;
    background: #f5f5f1;
    padding: 6px;
    text-align: left;
    color: inherit;
    cursor: pointer;
    font:
      10px ui-monospace,
      monospace;
  }
  .candidate-list small {
    overflow: hidden;
    text-overflow: ellipsis;
    color: #777;
    font: 10px system-ui;
  }
  .source-code {
    flex: 1;
    overflow: auto;
  }
  .loading,
  .error {
    padding: 15px;
    color: #6a7068;
  }
  .error {
    color: #a43c35;
  }
</style>
