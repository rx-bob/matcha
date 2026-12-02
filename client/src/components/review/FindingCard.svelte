<script lang="ts">
  import { Ban, CheckCircle2, Circle, CircleDot, Copy, FileCode2, MessageSquare } from "@lucide/svelte";
  import { readable, type Readable } from "svelte/store";
  import FindingThreadView from "./FindingThread.svelte";
  import { renderReviewMarkdown } from "../../lib/reviewMarkdown.ts";
  import { copyText } from "../../lib/clipboard.ts";
  import { findingLifecycleState, formatFindingMarkdown, type FindingTriageStatus } from "../../lib/reviewTriage.ts";
  import type { BackendCatalogEntry, createReviewApi } from "../../lib/reviewNav.ts";
  import type { FindingThread } from "../../lib/reviewThreads.ts";
  import type { ReviewFinding } from "../../lib/reviewTypes.ts";
  import { findingKey } from "../../lib/reviewTypes.ts";

  export let finding: ReviewFinding;
  export let personaName = "";
  export let allMode = false;
  export let status: FindingTriageStatus | undefined = undefined;
  export let showActions = true;
  export let thread: FindingThread | undefined = undefined;
  export let catalog: BackendCatalogEntry[] = [];
  export let api: ReturnType<typeof createReviewApi> | undefined = undefined;
  export let annotationState: Readable<{ status?: FindingTriageStatus; thread?: FindingThread; catalog: BackendCatalogEntry[]; allMode: boolean } | undefined> = readable(undefined);
  export let onDiscuss: (() => void) | undefined = undefined;
  export let onCollapse: () => void = () => {};
  export let onExpand: () => void = () => {};
  export let onThreadChange: (patch: Partial<FindingThread>) => void = () => {};
  export let onOpenLocation: (location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) => void = () => {};
  export let onStatusChange: (status: FindingTriageStatus | null) => void = () => {};

  const lifecycle = {
    in_progress: { label: "In progress", icon: CircleDot },
    open: { label: "Not started", icon: Circle },
    resolved: { label: "Resolved", icon: CheckCircle2 },
    dismissed: { label: "Dismissed", icon: Ban },
  };
  $: currentStatus = $annotationState ? $annotationState.status : status;
  $: currentThread = $annotationState ? $annotationState.thread : thread;
  $: currentCatalog = $annotationState?.catalog ?? catalog;
  $: currentAllMode = $annotationState?.allMode ?? allMode;
  $: messageCount = currentThread?.messages.length ?? 0;
  $: state = findingLifecycleState(currentStatus, messageCount);
  $: stateLabel = lifecycle[state].label;
  $: StatusIcon = lifecycle[state].icon;
  $: label = personaName || finding.personaName || "Reviewer";
  $: reasonHtml = currentThread?.collapsed ? "" : renderReviewMarkdown(finding.reason);

  function discussFromBody(event: MouseEvent) {
    if (event.target instanceof Element && !event.target.closest("a,button,details,input,textarea,select,label") && !window.getSelection()?.toString()) onDiscuss?.();
  }
</script>

<article class="finding-card severity-{finding.severity} lifecycle-{state}" class:collapsed={currentThread?.collapsed} class:discussing={currentThread?.open} class:dimmed={state === "dismissed"} data-finding-id={findingKey(finding)}>
  {#if currentThread?.collapsed}
    <div class="thread-summary collapsed-thread">
      <svelte:component this={StatusIcon} size={15} strokeWidth={1.75} />
      <strong title={finding.title}>{finding.title}</strong>
      <span>{state === "resolved" || state === "dismissed" ? stateLabel : "Collapsed"} · {messageCount} msgs{messageCount ? ` · ${currentThread.backend}` : ""}</span>
      <button type="button" onclick={onExpand}>Expand</button>
    </div>
  {:else}
    <div role="presentation" onclick={discussFromBody}>
      <div class="finding-meta">
        <span class="severity">{finding.severity}</span>
        {#if currentAllMode}<span class="persona">{label}</span>{/if}
        <span class="lifecycle"><svelte:component this={StatusIcon} size={12} strokeWidth={1.75} /> {stateLabel}</span>
      </div>
      <h3>{finding.title}</h3>
      <div class="finding-reason">{@html reasonHtml}</div>
      {#if finding.suggestedFix}
        {@const fix = finding.suggestedFix}
        <details class="suggested-fix">
          <summary>Suggested fix</summary>
          <pre><code>{fix}</code></pre>
          <button type="button" onclick={() => copyText(fix, "Suggested fix copied")}><Copy size={13} strokeWidth={1.75} /> Copy fix</button>
        </details>
      {/if}
      {#if finding.relatedLocations.length}
        <div class="related-locations" aria-label="Related locations">
          {#each finding.relatedLocations as location}
            <button type="button" class="location-chip" onclick={() => onOpenLocation(location)}>
              <FileCode2 size={13} strokeWidth={1.75} /> {location.label}: {location.file}:{location.startLine}
            </button>
          {/each}
        </div>
      {/if}
      {#if showActions}
        <div class="finding-actions">
          <button type="button" aria-pressed={currentStatus === "flagged"} onclick={() => onStatusChange(currentStatus === "flagged" ? null : "flagged")}>Flag</button>
          <button type="button" aria-pressed={currentStatus === "resolved"} onclick={() => onStatusChange(currentStatus === "resolved" ? null : "resolved")}>Resolve</button>
          <button type="button" aria-pressed={currentStatus === "dismissed"} onclick={() => onStatusChange(currentStatus === "dismissed" ? null : "dismissed")}>Dismiss</button>
          {#if onDiscuss && !currentThread?.open}
            <button type="button" onclick={onDiscuss}><MessageSquare size={13} strokeWidth={1.75} /> Discuss</button>
          {/if}
          <button type="button" onclick={() => copyText(formatFindingMarkdown(finding, label), "Finding Markdown copied")}><Copy size={13} strokeWidth={1.75} /> Copy Markdown</button>
        </div>
      {/if}
    </div>
    {#if currentThread?.open}
      <FindingThreadView {finding} thread={currentThread} catalog={currentCatalog} {api} onChange={onThreadChange} {onCollapse} />
    {/if}
  {/if}
</article>

<style>
  .finding-card {
    --finding-surface: var(--rv-surface);
    --finding-line: var(--rv-line);
    --lifecycle-ink: var(--rv-muted);
    --lifecycle-surface: var(--rv-surface-soft);
    box-sizing: border-box;
    min-width: 0;
    padding: 10px 12px;
    border: 1px solid var(--finding-line);
    border-radius: var(--rv-radius);
    background: var(--finding-surface);
    color: var(--rv-text);
    font: 13px/1.6 var(--rv-sans);
    overflow-wrap: anywhere;
  }
  .lifecycle-in_progress {
    --finding-surface: #fdf8ee;
    --finding-line: #dfc496;
    --lifecycle-ink: var(--rv-amber);
    --lifecycle-surface: var(--rv-amber-bg);
  }
  .lifecycle-in_progress, .discussing { border-top: 4px double var(--rv-rule); }
  .lifecycle-resolved {
    --finding-surface: #f4f8ed;
    --finding-line: #b8cca4;
    --lifecycle-ink: var(--rv-accent);
    --lifecycle-surface: var(--rv-accent-soft);
  }
  .lifecycle-dismissed { --finding-surface: #f4f5ef; border-style: dashed; color: var(--rv-muted); }
  .lifecycle-dismissed h3, .lifecycle-dismissed .thread-summary strong { text-decoration: line-through; }
  .finding-meta, .finding-actions, .related-locations { display: flex; gap: 5px; align-items: center; flex-wrap: wrap; }
  .finding-meta { margin-bottom: 4px; }
  .severity, .persona, .lifecycle { display: inline-flex; gap: 4px; align-items: center; padding: 1px 6px; border-radius: 9px 2px; font-size: 10px; font-weight: 700; }
  .severity { background: var(--severity-surface, var(--rv-surface-soft)); color: var(--severity-ink, var(--rv-muted)); text-transform: uppercase; }
  .severity-critical { --severity-surface: var(--rv-danger-bg); --severity-ink: var(--rv-danger); }
  .severity-warning { --severity-surface: var(--rv-amber-bg); --severity-ink: var(--rv-amber); }
  .severity-suggestion { --severity-surface: var(--rv-info-bg); --severity-ink: var(--rv-info); }
  .persona { background: var(--rv-accent-soft); color: var(--rv-accent); }
  .lifecycle { background: var(--lifecycle-surface); color: var(--lifecycle-ink); }
  h3 { font: 600 15px/1.3 var(--rv-display); margin: 0 0 4px; }
  .finding-reason :global(p) { margin: 4px 0; }
  .finding-reason :global(code) { padding: 1px 4px; border-radius: 3px; background: var(--rv-code); font-family: var(--rv-mono); }
  .finding-reason :global(pre) { overflow: auto; }
  .suggested-fix { padding: 4px 7px; margin-top: 7px; border-radius: var(--rv-radius); background: var(--rv-code); }
  .suggested-fix summary { cursor: pointer; font-weight: 650; }
  .suggested-fix pre { margin: 4px 0; white-space: pre-wrap; overflow-wrap: anywhere; }
  .related-locations, .finding-actions { margin-top: 6px; }
  button { display: inline-flex; gap: 4px; align-items: center; font: inherit; font-size: 11px; color: inherit; border: 1px solid var(--rv-line); border-radius: var(--rv-radius); padding: 2px 6px; background: var(--rv-surface); cursor: pointer; overflow-wrap: anywhere; text-align: start; }
  button:hover, button[aria-pressed="true"] { background: var(--rv-accent-soft); border-color: var(--rv-rule); }
  .finding-card.collapsed { padding: 0 8px; height: 34px; border-top: 1px solid var(--finding-line); background: var(--rv-surface-soft); }
  .finding-card.collapsed.lifecycle-resolved { background: var(--rv-accent-soft); }
  .thread-summary { height: 100%; display: flex; gap: 6px; align-items: center; color: var(--lifecycle-ink); }
  .thread-summary strong { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .thread-summary span { font: 10px var(--rv-mono); white-space: nowrap; }
</style>
