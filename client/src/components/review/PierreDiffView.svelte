<script lang="ts">
  import { mount, onMount, onDestroy, unmount } from "svelte";
  import { derived, writable } from "svelte/store";
  import { ChevronDown, ChevronRight, FileText } from "@lucide/svelte";
  import {
    FileDiff,
    preloadHighlighter,
    type DiffLineAnnotation,
    type FileDiffMetadata,
  } from "@pierre/diffs";
  import FindingCard from "./FindingCard.svelte";
  import type { BackendCatalogEntry, NavSide, createReviewApi } from "../../lib/reviewNav.ts";
  import type { FindingThread, ReviewThreads } from "../../lib/reviewThreads.ts";
  import type { FindingTriageStatus } from "../../lib/reviewTriage.ts";
  import type { ReviewFinding, ReviewFileDiff } from "../../lib/reviewTypes.ts";

  export let file: ReviewFileDiff;
  export let findings: ReviewFinding[] = [];
  export let diffStyle: "split" | "unified" = "unified";
  export let expanded = true;
  export let viewed = false;
  export let reveal = 0;
  export let revealLine = 0;
  export let inspectMode = false;
  export let onRendered: (file: string) => void = () => {};
  export let statuses: Record<string, FindingTriageStatus> = {};
  export let threads: ReviewThreads = {};
  export let catalog: BackendCatalogEntry[] = [];
  export let api: ReturnType<typeof createReviewApi> | undefined = undefined;
  export let onDiscuss: (finding: ReviewFinding) => void = () => {};
  export let onCollapse: (finding: ReviewFinding) => void = () => {};
  export let onExpand: (finding: ReviewFinding) => void = () => {};
  export let onThreadChange: (finding: ReviewFinding, patch: Partial<FindingThread>) => void = () => {};
  export let showDismissed = false;
  export let allMode = false;
  export let onViewedChange: (file: string, viewed: boolean) => void = () => {};
  export let onOpenLocation: (location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
    side?: NavSide;
  }) => void = () => {};
  export let onSymbolClick: (
    file: string,
    line: number,
    col: number,
    kind: "new" | "old",
  ) => void = () => {};
  export let onStatusChange: (
    id: string,
    status: FindingTriageStatus | null,
  ) => void = () => {};

  type AnnotationMeta = {
    finding: ReviewFinding;
    personaName: string;
  };

  let host: HTMLElement;
  let sentinel: HTMLDivElement;
  let mounted = false;
  let instance: FileDiff<AnnotationMeta> | undefined;
  let observer: IntersectionObserver | undefined;
  let error = "";
  let annotationComponents = new Map<HTMLElement, Record<string, unknown>>();
  let renderedKey = "";
  let frames = new Set<number>();
  const annotationState = writable({ statuses, threads, catalog, allMode });
  $: annotationState.set({ statuses, threads, catalog, allMode });

  function scheduleFrame(callback: () => void) {
    const frame = requestAnimationFrame(() => {
      frames.delete(frame);
      callback();
    });
    frames.add(frame);
  }

  function cancelFrames() {
    for (const frame of frames) cancelAnimationFrame(frame);
    frames.clear();
  }

  $: activeFindings = findings.filter(
    (finding) =>
      finding.anchor &&
      (finding.anchor.file === file.path ||
        finding.anchor.file === file.summary.oldPath),
  );
  $: visibleFindings = (
    showDismissed
      ? activeFindings
      : activeFindings.filter((finding) => statuses[finding.id] !== "dismissed")
  );
  $: annotationTargets = findAnnotationTargets(visibleFindings, file.parsed as FileDiffMetadata | undefined);
  $: annotations = annotationTargets.annotations;
  $: fileFindings = annotationTargets.fileFindings;

  function findAnnotationTargets(items: ReviewFinding[], parsed: FileDiffMetadata | undefined) {
    const annotations: DiffLineAnnotation<AnnotationMeta>[] = [];
    const fileFindings: ReviewFinding[] = [];
    for (const finding of items) {
      const anchor = finding.anchor;
      if (!anchor || anchor.side === "file" || !parsed) {
        fileFindings.push(finding);
        continue;
      }
      const old = anchor.side === "old";
      let lineNumber = 0;
      for (const hunk of parsed.hunks) {
        const start = old ? hunk.deletionStart : hunk.additionStart;
        const count = old ? hunk.deletionCount : hunk.additionCount;
        const first = Math.max(anchor.startLine, start);
        const last = Math.min(anchor.endLine, start + count - 1);
        if (first <= last) lineNumber = Math.max(lineNumber, last);
      }
      if (!lineNumber) {
        fileFindings.push(finding);
        continue;
      }
      annotations.push({
        side: old ? "deletions" : "additions",
        lineNumber,
        metadata: { finding, personaName: finding.personaName ?? "" },
      });
    }
    return { annotations, fileFindings };
  }

  function renderAnnotation(
    annotation: DiffLineAnnotation<AnnotationMeta>,
  ): HTMLElement {
    const { finding, personaName } = annotation.metadata;
    const container = document.createElement("div");
    container.className = "finding-annotation";
    const component = mount(FindingCard, {
      target: container,
      props: {
        finding,
        personaName,
        api,
        annotationState: derived(annotationState, ({ statuses, threads, catalog, allMode }) => ({
          status: statuses[finding.id],
          thread: threads[finding.id],
          catalog,
          allMode,
        })),
        showActions: true,
        onOpenLocation,
        onDiscuss: () => onDiscuss(finding),
        onCollapse: () => onCollapse(finding),
        onExpand: () => onExpand(finding),
        onThreadChange: (patch: Partial<FindingThread>) => onThreadChange(finding, patch),
        onStatusChange: (status: FindingTriageStatus | null) =>
          onStatusChange(finding.id, status),
      },
    });
    annotationComponents.set(container, component);
    return container;
  }

  function clearAnnotationComponents() {
    for (const component of annotationComponents.values())
      void unmount(component);
    annotationComponents.clear();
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

  function highlightFindingLines(node: HTMLElement | null | undefined) {
    if (!node) return;
    const root = node.shadowRoot ?? node;
    for (const row of root.querySelectorAll<HTMLElement>("[data-line]")) {
      const line = Number(row.dataset.line);
      const type = row.dataset.lineType;
      const side =
        type === "change-deletion"
          ? "old"
          : type === "change-addition"
            ? "new"
            : "";
      const match = visibleFindings.find(
        (finding) =>
          finding.anchor &&
          finding.anchor.side === side &&
          line >= finding.anchor.startLine &&
          line <= finding.anchor.endLine,
      );
      if (!match) {
        row.style.removeProperty("box-shadow");
        row.style.removeProperty("background-color");
        continue;
      }
      const color =
        match.severity === "critical"
          ? "var(--rv-danger)"
          : match.severity === "warning"
            ? "var(--rv-amber)"
            : match.severity === "suggestion"
              ? "var(--rv-info)"
              : "var(--rv-faint)";
      row.style.boxShadow = `inset 3px 0 ${color}`;
      row.style.backgroundColor = `color-mix(in srgb, ${color} 7%, transparent)`;
    }
  }

  function scrollToRevealLine() {
    if (!revealLine || !host) return;
    const root = host.shadowRoot ?? host;
    const rows = [...root.querySelectorAll<HTMLElement>("[data-line]")].filter(
      (row) => row.dataset.lineType !== "change-deletion",
    );
    const match = rows.find((row) => Number(row.dataset.line) >= revealLine) ?? rows.at(-1);
    match?.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  async function mountDiff() {
    if (mounted || !host || !file.parsed) return;
    try {
      await preloadHighlighter({
        themes: ["github-light", "github-dark"],
        langs: ["java"],
      });
      if (!host) return;
      instance = new FileDiff<AnnotationMeta>({
        diffStyle,
        disableFileHeader: true,
        theme: { light: "github-light", dark: "github-dark" },
        renderAnnotation,
        onPostRender: (node) => highlightFindingLines(node),
        onTokenClick: (token, event) => {
          if (!event.metaKey && !event.ctrlKey && !inspectMode) return;
          event.preventDefault();
          const kind = token.side === "additions" ? "new" : "old";
          const targetPath = kind === "old" ? (file.summary.oldPath || file.path) : (file.summary.newPath || file.path);
          onSymbolClick(
            targetPath,
            token.lineNumber,
            tokenColumn(token),
            kind,
          );
        },
      });
      host.replaceChildren();
      instance.render({
        fileDiff: file.parsed as FileDiffMetadata,
        lineAnnotations: annotations,
        fileContainer: host,
      });
      scheduleFrame(() => highlightFindingLines(host));
      renderedKey = JSON.stringify({
        diffStyle,
        annotations,
      });
      mounted = true;
      scheduleFrame(() => {
        if (!host) return;
        scrollToRevealLine();
        onRendered(file.path);
      });
    } catch (reason) {
      error =
        reason instanceof Error ? reason.message : "Could not render diff";
    }
  }

  function observeWhenVisible() {
    if (!expanded || mounted || !sentinel) return;
    if (typeof IntersectionObserver === "undefined") {
      mountDiff();
      return;
    }
    observer?.disconnect();
    observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((entry) => entry.isIntersecting)) {
          mountDiff();
          observer?.disconnect();
        }
      },
      { rootMargin: "450px 0px" },
    );
    observer.observe(sentinel);
  }

  onMount(() => {
    observeWhenVisible();
  });

  $: if (expanded && !mounted && sentinel) observeWhenVisible();

  $: if (mounted && instance) {
    const nextKey = JSON.stringify({
      diffStyle,
      annotations,
    });
    if (nextKey !== renderedKey) {
      renderedKey = nextKey;
      instance.mergeOptions({ diffStyle });
      instance.render({
        fileDiff: file.parsed as FileDiffMetadata,
        lineAnnotations: annotations,
        forceRender: true,
        fileContainer: host,
      });
      scheduleFrame(() => {
        if (!host) return;
        highlightFindingLines(host);
        for (const [container, component] of annotationComponents) {
          if (container.isConnected) continue;
          void unmount(component);
          annotationComponents.delete(container);
        }
      });
    }
  }
  $: if (viewed) expanded = false;
  $: if (reveal > 0) {
    expanded = true;
    scheduleFrame(scrollToRevealLine);
  }

  onDestroy(() => {
    cancelFrames();
    observer?.disconnect();
    clearAnnotationComponents();
    instance?.cleanUp();
  });
</script>

<section
  class="diff-card"
  data-file={file.path}
  id={`diff-${encodeURIComponent(file.path)}`}
>
  <header class="file-header">
    <button
      class="collapse"
      type="button"
      aria-expanded={expanded}
      aria-label={expanded ? "Collapse diff" : "Expand diff"}
      onclick={() => (expanded = !expanded)}
    >
      {#if expanded}
        <ChevronDown size={15} strokeWidth={1.75} aria-hidden="true" />
      {:else}
        <ChevronRight size={15} strokeWidth={1.75} aria-hidden="true" />
      {/if}
    </button>
    <strong title={file.path}>{file.path}</strong>
    <span class="stats">
      <i>+{file.summary.additions}</i><b>−{file.summary.deletions}</b>
    </span>
    {#if visibleFindings.length}
      <span class="finding-count" title="Active findings">{visibleFindings.length}</span>
    {/if}
    <label>
      <input
        type="checkbox"
        checked={viewed}
        onchange={(event) =>
          onViewedChange(
            file.path,
            (event.currentTarget as HTMLInputElement).checked,
          )}
        aria-label="Viewed"
      /><span>Viewed</span>
    </label>
    <button
      type="button"
      class="open-file"
      aria-label="Open full file"
      title="Open full file"
      onclick={() =>
        onOpenLocation({
          file: file.summary.status === "deleted" ? (file.summary.oldPath || file.path) : file.path,
          startLine: 1,
          endLine: 1,
          label: "Full file",
          side: file.summary.status === "deleted" ? "base" : "head",
        })}
    >
      <FileText size={14} strokeWidth={1.75} aria-hidden="true" />
      <span>Open full file</span>
    </button>
  </header>
  {#if expanded}
    {#if error}<p class="error">{error}</p>{/if}
  {/if}
  {#if expanded}
    {#each fileFindings as finding (finding.id)}
      <FindingCard
        {finding}
        personaName={finding.personaName ?? ""}
        {allMode}
        status={statuses[finding.id]}
        thread={threads[finding.id]}
        {catalog}
        {api}
        onDiscuss={() => onDiscuss(finding)}
        onCollapse={() => onCollapse(finding)}
        onExpand={() => onExpand(finding)}
        onThreadChange={(patch) => onThreadChange(finding, patch)}
        {onOpenLocation}
        onStatusChange={(status) => onStatusChange(finding.id, status)}
      />
    {/each}
  {/if}
  <svelte:element
    this={"diffs-container"}
    bind:this={host}
    class="pierre-host"
    hidden={!expanded || !mounted}
  />
  {#if expanded && !mounted}<div
      bind:this={sentinel}
      class="diff-placeholder"
      aria-label="Diff loads when scrolled into view"
    >
      Diff will load as it approaches view…
    </div>{/if}
</section>

<style>
  .diff-card {
    min-width: 0;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    overflow: clip;
    margin: 0 0 12px;
    color: var(--rv-text);
    font: 12px var(--rv-sans);
    container-type: inline-size;
  }
  .file-header {
    position: sticky;
    top: 0;
    z-index: 1;
    height: 42px;
    display: flex;
    gap: 8px;
    align-items: center;
    padding: 0 9px;
    background: var(--rv-surface-soft);
    border-bottom: 1px solid var(--rv-line);
  }
  .file-header strong {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font: 600 12px var(--rv-mono);
  }
  .collapse,
  .open-file {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 4px;
    flex-shrink: 0;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    background: transparent;
    color: inherit;
    padding: 4px;
    cursor: pointer;
  }
  .collapse:hover,
  .open-file:hover {
    background: var(--rv-accent-soft);
  }
  .stats {
    display: flex;
    gap: 5px;
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .stats i {
    color: var(--rv-accent);
    font-style: normal;
  }
  .stats b {
    color: var(--rv-danger);
    font-weight: 500;
  }
  .finding-count {
    border-radius: 9px 2px;
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    padding: 2px 5px;
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .file-header label {
    display: flex;
    align-items: center;
    gap: 3px;
    font-size: 10px;
    color: var(--rv-muted);
    white-space: nowrap;
  }
  .file-header input {
    margin: 0;
    accent-color: var(--rv-accent);
  }
  .open-file {
    font: 600 11px var(--rv-sans);
    padding: 4px 6px;
    border-color: var(--rv-line);
    background: var(--rv-surface);
  }
  @container (max-width: 390px) {
    .file-header label span,
    .open-file span {
      display: none;
    }
  }
  .pierre-host {
    min-height: 20px;
  }
  .pierre-host[hidden] {
    display: none;
  }
  .diff-placeholder {
    padding: 18px;
    text-align: center;
    color: var(--rv-muted);
    background: var(--rv-bg);
  }
  .error {
    padding: 12px;
    color: var(--rv-danger);
  }
</style>
