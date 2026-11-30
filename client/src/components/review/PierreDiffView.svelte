<script lang="ts">
  import { mount, onMount, onDestroy, unmount } from "svelte";
  import {
    FileDiff,
    preloadHighlighter,
    type DiffLineAnnotation,
    type FileDiffMetadata,
  } from "@pierre/diffs";
  import FindingCard from "./FindingCard.svelte";
  import type { ReviewFinding, ReviewFileDiff } from "../../lib/reviewTypes.ts";

  export let file: ReviewFileDiff;
  export let findings: ReviewFinding[] = [];
  export let diffStyle: "split" | "unified" = "unified";
  export let expanded = true;
  export let viewed = false;
  export let reveal = 0;
  export let inspectMode = false;
  export let onRendered: (file: string) => void = () => {};
  export let statuses: Record<string, "flagged" | "dismissed"> = {};
  export let showDismissed = false;
  export let allMode = false;
  export let onViewedChange: (file: string, viewed: boolean) => void = () => {};
  export let onOpenLocation: (location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) => void = () => {};
  export let onSymbolClick: (
    file: string,
    line: number,
    col: number,
    kind: "new" | "old",
  ) => void = () => {};
  export let onStatusChange: (
    id: string,
    status: "flagged" | "dismissed" | null,
  ) => void = () => {};

  type AnnotationMeta = {
    finding: ReviewFinding;
    personaName: string;
    status: "flagged" | "dismissed" | undefined;
    allMode: boolean;
  };

  let host: HTMLElement;
  let sentinel: HTMLDivElement;
  let mounted = false;
  let instance: FileDiff<AnnotationMeta> | undefined;
  let observer: IntersectionObserver | undefined;
  let error = "";
  let annotationComponents = new Map<HTMLElement, Record<string, unknown>>();
  let renderedKey = "";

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
  $: annotations = visibleFindings.filter((finding) => finding.anchor?.side !== "file").map((finding) => ({
    side:
      finding.anchor?.side === "old"
        ? ("deletions" as const)
        : ("additions" as const),
    lineNumber: finding.anchor?.endLine ?? 0,
    metadata: {
      finding,
      personaName: finding.personaName ?? "",
      status: statuses[finding.id],
      allMode,
    },
  }));

  function renderAnnotation(
    annotation: DiffLineAnnotation<AnnotationMeta>,
  ): HTMLElement {
    const { finding, personaName, status, allMode } = annotation.metadata;
    const container = document.createElement("div");
    container.className = "finding-annotation";
    const component = mount(FindingCard, {
      target: container,
      props: {
        finding,
        personaName,
        allMode,
        status,
        showActions: true,
        onOpenLocation,
        onStatusChange: (status: "flagged" | "dismissed" | null) =>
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

  function highlightFindingLines(node: HTMLElement) {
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
          ? "#c93635"
          : match.severity === "warning"
            ? "#c17919"
            : match.severity === "suggestion"
              ? "#5279bd"
              : "#858980";
      row.style.boxShadow = `inset 3px 0 ${color}`;
      row.style.backgroundColor = `${color}12`;
    }
  }

  async function mountDiff() {
    if (mounted || !host || !file.parsed) return;
    try {
      await preloadHighlighter({
        themes: ["github-light", "github-dark"],
        langs: ["java"],
      });
      instance = new FileDiff<AnnotationMeta>({
        diffStyle,
        disableFileHeader: true,
        theme: { light: "github-light", dark: "github-dark" },
        renderAnnotation,
        onPostRender: (node) => highlightFindingLines(node),
        onTokenClick: (token, event) => {
          if (!event.metaKey && !event.ctrlKey && !inspectMode) return;
          event.preventDefault();
          onSymbolClick(
            file.path,
            token.lineNumber,
            tokenColumn(token),
            token.side === "additions" ? "new" : "old",
          );
        },
      });
      host.replaceChildren();
      instance.render({
        fileDiff: file.parsed as FileDiffMetadata,
        lineAnnotations: annotations,
        fileContainer: host,
      });
      requestAnimationFrame(() => highlightFindingLines(host));
      renderedKey = JSON.stringify({
        diffStyle,
        annotations,
        statuses,
        allMode,
      });
      mounted = true;
      requestAnimationFrame(() => onRendered(file.path));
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
      statuses,
      allMode,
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
      requestAnimationFrame(() => {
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
  $: if (reveal > 0) expanded = true;

  onDestroy(() => {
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
      onclick={() => (expanded = !expanded)}
    >
      {expanded ? "▾" : "▸"}
    </button>
    <strong title={file.path}>{file.path}</strong>
    <span class="stats">
      <i>+{file.summary.additions}</i><b>−{file.summary.deletions}</b>
    </span>
    <label>
      <input
        type="checkbox"
        checked={viewed}
        onchange={(event) =>
          onViewedChange(
            file.path,
            (event.currentTarget as HTMLInputElement).checked,
          )}
      /> Viewed
    </label>
    <button
      type="button"
      class="open-file"
      onclick={() =>
        onOpenLocation({
          file: file.path,
          startLine: 1,
          endLine: 1,
          label: "Full file",
        })}
    >
      Open full file
    </button>
  </header>
  {#if expanded}
    {#if error}<p class="error">{error}</p>{/if}
  {/if}
  {#if expanded}
    {#each visibleFindings.filter((finding) => finding.anchor?.side === "file") as finding (finding.id)}
      <FindingCard
        {finding}
        personaName={finding.personaName ?? ""}
        {allMode}
        status={statuses[finding.id]}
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
    border: 1px solid var(--review-line, #dedbd1);
    border-radius: 9px;
    background: #fff;
    overflow: hidden;
    margin: 0 0 15px;
    color: #252822;
    font: 12px system-ui;
  }
  .file-header {
    height: 42px;
    display: flex;
    gap: 9px;
    align-items: center;
    padding: 0 12px;
    background: #f4f3ef;
    border-bottom: 1px solid #dedbd1;
  }
  .file-header strong {
    flex: 1;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font:
      600 12px ui-monospace,
      monospace;
  }
  .collapse,
  .open-file {
    border: 0;
    background: transparent;
    color: inherit;
    cursor: pointer;
  }
  .stats {
    display: flex;
    gap: 5px;
    font:
      10px ui-monospace,
      monospace;
  }
  .stats i {
    color: #32804e;
    font-style: normal;
  }
  .stats b {
    color: #a84a49;
    font-weight: 500;
  }
  .file-header label {
    font-size: 10px;
    color: #6a7068;
    white-space: nowrap;
  }
  .open-file {
    font: 600 10px system-ui;
    padding: 5px 7px;
    border: 1px solid #d9d8d1;
    border-radius: 5px;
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
    color: #858980;
    background: #faf9f6;
  }
  .error {
    padding: 12px;
    color: #a43c35;
  }
</style>
