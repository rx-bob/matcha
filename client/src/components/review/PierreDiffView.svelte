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
  import FunctionMetricBar from "./FunctionMetricBar.svelte";
  import SignalCard from "./SignalCard.svelte";
  import type { BackendCatalogEntry, NavSide, createReviewApi } from "../../lib/reviewNav.ts";
  import type { FindingThread, ReviewThreads } from "../../lib/reviewThreads.ts";
  import type { FindingTriageStatus } from "../../lib/reviewTriage.ts";
  import type {
    FileSignals,
    ReviewAnchor,
    ReviewFinding,
    ReviewFileDiff,
    SignalItem,
  } from "../../lib/reviewTypes.ts";
  import { findingKey } from "../../lib/reviewTypes.ts";
  import {
    functionMetricBars,
    riskTierBadge,
    type DiffHunkRange,
    type FunctionMetricBar as FunctionMetricBarData,
  } from "../../lib/reviewSignals.ts";

  export let file: ReviewFileDiff;
  export let findings: ReviewFinding[] = [];
  export let fileSignals: FileSignals | null = null;
  export let signalItems: SignalItem[] = [];
  export let diffStyle: "split" | "unified" = "unified";
  export let defaultExpanded = true;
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

  type AnnotationMeta =
    | { kind: "finding"; finding: ReviewFinding; personaName: string }
    | { kind: "signal"; signal: SignalItem }
    | { kind: "metric"; metric: FunctionMetricBarData };

  let host: HTMLElement;
  let sentinel: HTMLDivElement;
  let mounted = false;
  let expanded = defaultExpanded;
  let instance: FileDiff<AnnotationMeta> | undefined;
  let observer: IntersectionObserver | undefined;
  let error = "";
  let annotationComponents = new Map<HTMLElement, Record<string, unknown>>();
  let renderedKey = "";
  let frames = new Set<number>();
  const annotationState = writable({ statuses, threads, catalog, allMode });
  $: annotationState.set({ statuses, threads, catalog, allMode });
  $: parsedDiff = file.parsed as FileDiffMetadata | undefined;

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
      : activeFindings.filter((finding) => statuses[findingKey(finding)] !== "dismissed")
  );
  $: visibleSignals = (
    showDismissed
      ? signalItems
      : signalItems.filter((signal) => statuses[signal.id] !== "dismissed")
  );
  $: metricBars = functionMetricBars(
    fileSignals?.functions ?? [],
    parsedDiff ? hunkRanges(parsedDiff) : [],
    fileSignals?.changedSymbols ?? [],
  );
  $: annotationTargets = findAnnotationTargets(visibleFindings, visibleSignals, metricBars, parsedDiff);
  $: annotations = annotationTargets.annotations;
  $: fileFindings = annotationTargets.fileFindings;
  $: fileLevelSignals = annotationTargets.fileSignals;

  function hunkRanges(parsed: FileDiffMetadata): DiffHunkRange[] {
    return parsed.hunks.map((hunk) => {
      let line = hunk.additionStart;
      for (const block of hunk.hunkContent) {
        if (block.type === "context") line += block.lines;
        else if (block.additions > 0) break;
      }
      return {
        additionStart: hunk.additionStart,
        additionCount: hunk.additionCount,
        firstAdditionLine: line,
      };
    });
  }

  function anchorLine(anchor: ReviewAnchor, parsed: FileDiffMetadata): number {
    const old = anchor.side === "old";
    let lineNumber = 0;
    for (const hunk of parsed.hunks) {
      const start = old ? hunk.deletionStart : hunk.additionStart;
      const count = old ? hunk.deletionCount : hunk.additionCount;
      const first = Math.max(anchor.startLine, start);
      const last = Math.min(anchor.endLine, start + count - 1);
      if (first <= last) lineNumber = Math.max(lineNumber, last);
    }
    return lineNumber;
  }

  function findAnnotationTargets(
    items: ReviewFinding[],
    signals: SignalItem[],
    metrics: FunctionMetricBarData[],
    parsed: FileDiffMetadata | undefined,
  ) {
    const annotations: DiffLineAnnotation<AnnotationMeta>[] = [];
    const fileFindings: ReviewFinding[] = [];
    const fileSignals: SignalItem[] = [];
    for (const metric of metrics) {
      annotations.push({
        side: "additions",
        lineNumber: metric.line,
        metadata: { kind: "metric", metric },
      });
    }
    for (const signal of signals) {
      const anchor = signal.anchor;
      if (!anchor || anchor.side === "file" || !parsed) {
        fileSignals.push(signal);
        continue;
      }
      const lineNumber = anchorLine(anchor, parsed);
      if (!lineNumber) {
        fileSignals.push(signal);
        continue;
      }
      annotations.push({
        side: anchor.side === "old" ? "deletions" : "additions",
        lineNumber,
        metadata: { kind: "signal", signal },
      });
    }
    for (const finding of items) {
      const anchor = finding.anchor;
      if (!anchor || anchor.side === "file" || !parsed) {
        fileFindings.push(finding);
        continue;
      }
      const lineNumber = anchorLine(anchor, parsed);
      if (!lineNumber) {
        fileFindings.push(finding);
        continue;
      }
      annotations.push({
        side: anchor.side === "old" ? "deletions" : "additions",
        lineNumber,
        metadata: { kind: "finding", finding, personaName: finding.personaName ?? "" },
      });
    }
    const rank = { metric: 0, signal: 1, finding: 2 };
    annotations.sort((a, b) => {
      if (a.side !== b.side) return a.side === "additions" ? -1 : 1;
      if (a.lineNumber !== b.lineNumber) return a.lineNumber - b.lineNumber;
      return rank[a.metadata.kind] - rank[b.metadata.kind];
    });
    return { annotations, fileFindings, fileSignals };
  }

  function renderAnnotation(
    annotation: DiffLineAnnotation<AnnotationMeta>,
  ): HTMLElement {
    const meta = annotation.metadata;
    if (meta.kind === "metric") return renderMetricBar(meta.metric);
    if (meta.kind === "signal") return renderSignalCard(meta.signal);
    return renderFindingCard(meta.finding, meta.personaName);
  }

  function renderMetricBar(metric: FunctionMetricBarData): HTMLElement {
    const container = document.createElement("div");
    container.className = "metric-annotation";
    const component = mount(FunctionMetricBar, {
      target: container,
      props: { label: metric.label, chips: metric.chips, clamped: metric.clamped },
    });
    annotationComponents.set(container, component);
    return container;
  }

  function renderSignalCard(signal: SignalItem): HTMLElement {
    const container = document.createElement("div");
    container.className = "signal-annotation";
    const component = mount(SignalCard, {
      target: container,
      props: {
        signal,
        signalState: derived(annotationState, ({ statuses: current }) => ({
          status: current[signal.id],
        })),
        onStatusChange: (status: FindingTriageStatus | null) =>
          onStatusChange(signal.id, status),
      },
    });
    annotationComponents.set(container, component);
    return container;
  }

  function renderFindingCard(finding: ReviewFinding, personaName: string): HTMLElement {
    const container = document.createElement("div");
    container.className = "finding-annotation";
    const component = mount(FindingCard, {
      target: container,
      props: {
        finding,
        personaName,
        api,
        annotationState: derived(annotationState, ({ statuses, threads, catalog, allMode }) => ({
          status: statuses[findingKey(finding)],
          thread: threads[findingKey(finding)],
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
          onStatusChange(findingKey(finding), status),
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
    if (!expanded || mounted || !sentinel || !file.parsed) return;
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
    {#if fileSignals}
      <span class="risk-pill {fileSignals.riskTier}" title={`${fileSignals.riskTier} risk`}>{riskTierBadge[fileSignals.riskTier]}</span>
    {/if}
    <strong title={file.path}>{file.path}</strong>
    {#if fileSignals}
      <div class="file-badges">
        {#if fileSignals.isHotspot}
          <span class="badge">Hotspot: {fileSignals.churnTouches} touches</span>
        {/if}
        {#if fileSignals.maxFanIn}
          <span class="badge">Max fan-in: {fileSignals.maxFanIn} callers</span>
        {/if}
        {#if fileSignals.hasMatchingTestChange === false}
          <span class="badge">No test change</span>
        {/if}
        {#if fileSignals.highRiskPathCategory}
          <span class="badge danger">High-risk: {fileSignals.highRiskPathCategory}</span>
        {/if}
        {#if fileSignals.noiseKind}
          <span class="badge">Noise: {fileSignals.noiseKind.replaceAll("_", " ")}</span>
        {/if}
      </div>
    {/if}
    <span class="stats">
      <i>+{file.summary.additions}</i><b>−{file.summary.deletions}</b>
    </span>
    {#if visibleSignals.length}
      <span class="signal-count" title="Active signals">{visibleSignals.length}</span>
    {/if}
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
    {#each fileLevelSignals as signal (signal.id)}
      <div class="file-signal">
        <SignalCard
          {signal}
          status={statuses[signal.id]}
          onStatusChange={(status) => onStatusChange(signal.id, status)}
        />
      </div>
    {/each}
    {#each fileFindings as finding (findingKey(finding))}
      <FindingCard
        {finding}
        personaName={finding.personaName ?? ""}
        {allMode}
        status={statuses[findingKey(finding)]}
        thread={threads[findingKey(finding)]}
        {catalog}
        {api}
        onDiscuss={() => onDiscuss(finding)}
        onCollapse={() => onCollapse(finding)}
        onExpand={() => onExpand(finding)}
        onThreadChange={(patch) => onThreadChange(finding, patch)}
        {onOpenLocation}
        onStatusChange={(status) => onStatusChange(findingKey(finding), status)}
      />
    {/each}
  {/if}
  <svelte:element
    this={"diffs-container"}
    bind:this={host}
    class="pierre-host"
    hidden={!expanded || !mounted}
  />
  {#if expanded && !mounted}
    {#if file.parsed}
      <div
        bind:this={sentinel}
        class="diff-placeholder"
        aria-label="Diff loads when scrolled into view"
      >
        Diff will load as it approaches view…
      </div>
    {:else}
      <div class="diff-placeholder">No inline patch for this file.</div>
    {/if}
  {/if}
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
    flex: 0 1 auto;
    min-width: 0;
    max-width: 46%;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font: 600 12px var(--rv-mono);
  }
  .risk-pill {
    display: grid;
    place-items: center;
    flex: none;
    width: 18px;
    height: 18px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 700 10px var(--rv-mono);
  }
  .risk-pill.high {
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  .risk-pill.medium {
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
  }
  .risk-pill.low {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .risk-pill.noise {
    background: var(--rv-surface-soft);
    color: var(--rv-faint);
  }
  .file-badges {
    display: flex;
    flex: 0 1 auto;
    align-items: center;
    gap: 4px;
    min-width: 0;
    overflow: hidden;
  }
  .badge {
    flex: none;
    padding: 1px 6px;
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-muted);
    font: 600 10px var(--rv-sans);
    white-space: nowrap;
  }
  .badge.danger {
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  .signal-count {
    flex: none;
    padding: 2px 5px;
    border-radius: 9px 2px;
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .file-signal {
    padding: 6px 8px;
    background: var(--rv-bg);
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
  @container (max-width: 820px) {
    .file-badges {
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
