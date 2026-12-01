<script lang="ts">
  import { Ban, CheckCircle2, ChevronRight, Circle, CircleDot, Copy, Flag, MessageSquare } from "@lucide/svelte";
  import FindingCard from "./FindingCard.svelte";
  import type { PersonaReview, ReviewFinding, ReviewMode } from "../../lib/reviewTypes.ts";
  import { countLifecycleStates, findingLifecycleState, formatFindingMarkdown } from "../../lib/reviewTriage.ts";
  import type { FindingTriageStatus, FindingLifecycleState } from "../../lib/reviewTriage.ts";
  import type { FindingThread, ReviewThreads } from "../../lib/reviewThreads.ts";
  import type { BackendCatalogEntry, createReviewApi } from "../../lib/reviewNav.ts";
  import { copyText } from "../../lib/clipboard.ts";

  export let mode: ReviewMode = "clean";
  export let reviews: PersonaReview[] = [];
  export let findings: ReviewFinding[] = [];
  export let currentId: string | null = null;
  export let diffPaths: Set<string>;
  export let showDismissed = false;
  export let statuses: Record<string, FindingTriageStatus> = {};
  export let threads: ReviewThreads = {};
  export let api: ReturnType<typeof createReviewApi>;
  export let catalog: BackendCatalogEntry[] = [];
  export let onJump: (finding: ReviewFinding) => void;
  export let onDiscuss: (finding: ReviewFinding) => void;
  export let onCollapse: (id: string) => void;
  export let onExpand: (id: string) => void;
  export let onThreadChange: (id: string, patch: Partial<FindingThread>) => void;
  export let onOpenLocation: (location: { file: string; startLine: number; endLine: number; label: string }) => void;
  export let onStatusChange: (id: string, status: FindingTriageStatus | null) => void;
  export let onShowDismissedChange: (value: boolean) => void;

  const buckets = [
    { id: "in_progress", label: "In Progress", icon: CircleDot, count: "inProgress" },
    { id: "open", label: "Not Started", icon: Circle, count: "open" },
    { id: "resolved", label: "Resolved", icon: CheckCircle2, count: "resolved" },
    { id: "dismissed", label: "Dismissed", icon: Ban, count: "dismissed" },
  ] as const;

  const progressOrder = [buckets[2], buckets[0], buckets[1], buckets[3]];
  let expanded = { in_progress: true, open: true, resolved: false };

  $: unplaced = findings.filter(({ anchor, id }) =>
    (!anchor || !diffPaths.has(anchor.file)) &&
    (id === currentId || threads[id]?.open || threads[id]?.collapsed) &&
    (showDismissed || statuses[id] !== "dismissed"),
  );

  $: reviewer = reviews.find((review) => review.personaId === mode);
  $: messageCounts = Object.fromEntries(Object.entries(threads).map(([id, thread]) => [id, thread.messages.length]));
  $: counts = countLifecycleStates(findings, statuses, messageCounts);
  $: groups = groupFindings(findings, statuses, messageCounts);

  function groupFindings(items: ReviewFinding[], states: Record<string, FindingTriageStatus>, messages: Record<string, number>) {
    const grouped: Record<FindingLifecycleState, ReviewFinding[]> = { in_progress: [], open: [], resolved: [], dismissed: [] };
    for (const finding of items) grouped[findingLifecycleState(states[finding.id], messages[finding.id])].push(finding);
    return grouped;
  }

  function toggleBucket(id: FindingLifecycleState, open: boolean) {
    if (id === "dismissed") {
      if (showDismissed !== open) onShowDismissedChange(open);
    } else if (expanded[id] !== open) {
      expanded = { ...expanded, [id]: open };
    }
  }

  async function copyFinding(finding: ReviewFinding) {
    await copyText(formatFindingMarkdown(finding), "Finding copied");
  }
</script>

<section class="findings-rail" aria-label={mode === "clean" ? "Reviewer summaries" : "Findings"}>
  {#if mode === "clean"}
    <h2>Reviewer summaries</h2>
    {#each reviews as review (review.personaId)}
      <article class="reviewer-summary">
        <div><strong>{review.personaName}</strong><span class:failed={review.status !== "ok"}>{review.status}</span></div>
        <p>{review.summary || review.errorMessage || "No summary provided."}</p>
      </article>
    {/each}
  {:else}
    <header>
      <h2>{reviewer ? reviewer.personaName : "All findings"}</h2>
      <p>{reviewer ? reviewer.summary || reviewer.errorMessage || reviewer.status : `${findings.length} findings across ${reviews.length} reviewers`}</p>
    </header>
    <div class="triage-progress" role="img" aria-label={progressOrder.map((bucket) => `${bucket.label} ${counts[bucket.count]}`).join(", ")}>
      {#each progressOrder as bucket (bucket.id)}
        <span class={bucket.id} style:flex-grow={counts[bucket.count]}></span>
      {/each}
    </div>
    <div class="triage-legend">
      {#each progressOrder as bucket (bucket.id)}
        <span class={bucket.id} title={bucket.label}><svelte:component this={bucket.icon} size={14} strokeWidth={1.75} />{counts[bucket.count]}</span>
      {/each}
    </div>
    {#each buckets as bucket (bucket.id)}
      <details class="lifecycle-bucket {bucket.id}" open={bucket.id === "dismissed" ? showDismissed : expanded[bucket.id]} ontoggle={(event) => toggleBucket(bucket.id, event.currentTarget.open)}>
        <summary>
          <ChevronRight size={14} strokeWidth={1.75} />
          {bucket.label}
          <span>{counts[bucket.count]}</span>
        </summary>
        <ol>
          {#each groups[bucket.id] as finding (finding.id)}
            <li class="finding-row" class:current={finding.id === currentId}>
              <button class="finding-link" type="button" aria-current={finding.id === currentId ? "true" : undefined} onclick={() => onJump(finding)}>
                <svelte:component this={bucket.icon} size={16} strokeWidth={1.75} />
                <span class="link-copy">
                  <strong>{finding.title}</strong>
                  {#if finding.anchor}
                    <small title={finding.anchor.file}>{finding.anchor.file}:{finding.anchor.startLine}</small>
                  {:else}
                    <small title="Repository-wide">Repo-wide</small>
                  {/if}
                </span>
                <span class="severity {finding.severity}">{finding.severity}</span>
              </button>
              <div class="finding-actions">
                <button type="button" aria-label="Flag" title="Flag" aria-pressed={statuses[finding.id] === "flagged"} onclick={() => onStatusChange(finding.id, statuses[finding.id] === "flagged" ? null : "flagged")}><Flag size={14} strokeWidth={1.75} /></button>
                <button type="button" aria-label="Resolve" title="Resolve" aria-pressed={statuses[finding.id] === "resolved"} onclick={() => onStatusChange(finding.id, statuses[finding.id] === "resolved" ? null : "resolved")}><CheckCircle2 size={14} strokeWidth={1.75} /></button>
                <button type="button" aria-label="Dismiss" title="Dismiss" aria-pressed={statuses[finding.id] === "dismissed"} onclick={() => onStatusChange(finding.id, statuses[finding.id] === "dismissed" ? null : "dismissed")}><Ban size={14} strokeWidth={1.75} /></button>
                <button type="button" aria-label="Discuss" title="Discuss" onclick={() => onDiscuss(finding)}><MessageSquare size={14} strokeWidth={1.75} />{#if messageCounts[finding.id]}<span>{messageCounts[finding.id]}</span>{/if}</button>
                <button type="button" aria-label="Copy Markdown" title="Copy Markdown" onclick={() => void copyFinding(finding)}><Copy size={14} strokeWidth={1.75} /></button>
              </div>
            </li>
          {/each}
        </ol>
      </details>
    {/each}
    {#each unplaced as finding (finding.id)}
      <FindingCard
        {finding}
        personaName={finding.personaName || ""}
        allMode={mode === "all"}
        status={statuses[finding.id]}
        thread={threads[finding.id]}
        {api}
        {catalog}
        {onOpenLocation}
        onStatusChange={(status) => onStatusChange(finding.id, status)}
        onDiscuss={() => onDiscuss(finding)}
        onCollapse={() => onCollapse(finding.id)}
        onExpand={() => onExpand(finding.id)}
        onThreadChange={(patch) => onThreadChange(finding.id, patch)}
      />
    {/each}
  {/if}
</section>

<style>
  .findings-rail { padding: 12px; }
  h2 {
    margin: 0;
    font: 22px/1.2 var(--rv-display);
    letter-spacing: -.025em;
  }
  p { margin: 5px 0 0; color: var(--rv-muted); font-size: 13px; overflow-wrap: anywhere; }
  .reviewer-summary {
    padding: 10px 0;
    border-bottom: 1px solid var(--rv-line);
  }
  .reviewer-summary div { display: flex; align-items: baseline; justify-content: space-between; gap: 6px; }
  .reviewer-summary strong { font-size: 14px; }
  .reviewer-summary span { color: var(--rv-accent); font: 11px var(--rv-mono); }
  .reviewer-summary span.failed { color: var(--rv-danger); }
  .triage-progress {
    display: flex;
    height: 8px;
    margin-top: 12px;
    border-radius: 4px;
    overflow: hidden;
    background: var(--rv-surface-soft);
  }
  .triage-progress .in_progress { background: var(--rv-progress); }
  .triage-progress .open { background: var(--rv-line); }
  .triage-progress .resolved { background: var(--rv-accent); }
  .triage-progress .dismissed { background: var(--rv-dismissed); }
  .triage-legend {
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    margin: 8px 0 13px;
    font: 11px var(--rv-mono);
  }
  .triage-legend span { display: flex; gap: 5px; align-items: center; justify-content: center; }
  .lifecycle-bucket { margin-bottom: 7px; }
  .in_progress { --state-ink: var(--rv-amber); --state-surface: var(--rv-amber-bg); }
  .open { --state-ink: var(--rv-rail-text); --state-surface: var(--rv-surface-soft); }
  .resolved { --state-ink: var(--rv-accent); --state-surface: var(--rv-accent-soft); }
  .dismissed { --state-ink: var(--rv-faint); --state-surface: var(--rv-code); }
  .triage-legend span, summary { color: var(--state-ink); }
  summary {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 5px 7px;
    list-style: none;
    background: var(--state-surface);
    border-radius: var(--rv-radius);
    cursor: pointer;
    font-size: 13px;
    font-weight: 650;
  }
  summary::-webkit-details-marker { display: none; }
  details[open] summary :global(svg) { transform: rotate(90deg); }
  summary span { margin-left: auto; font: 11px var(--rv-mono); }
  ol { display: grid; list-style: none; gap: 4px; margin: 5px 0 0; padding: 0; }
  .finding-row {
    padding: 4px 6px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: color-mix(in srgb, var(--state-surface) 35%, var(--rv-surface));
  }
  .finding-row.current {
    border-color: var(--rv-accent);
    box-shadow: 0 0 0 2px var(--rv-accent-soft);
  }
  .dismissed .finding-row { border-style: dashed; }
  .dismissed .link-copy strong { text-decoration: line-through; }
  .finding-link {
    display: grid;
    grid-template-columns: 16px minmax(0, 1fr) auto;
    align-items: start;
    text-align: left;
    gap: 6px;
    width: 100%;
    padding: 2px 0;
    border: 0;
    background: transparent;
    color: var(--state-ink);
    cursor: pointer;
  }
  .link-copy { display: grid; min-width: 0; gap: 3px; }
  .link-copy strong { color: var(--rv-text); font: 650 13px/1.2 var(--rv-sans); }
  .link-copy small {
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .severity {
    padding: 2px 5px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 650 11px var(--rv-sans);
  }
  .severity.critical { background: var(--rv-danger-bg); color: var(--rv-danger); }
  .severity.warning { background: var(--rv-amber-bg); color: var(--rv-amber); }
  .severity.suggestion { background: var(--rv-info-bg); color: var(--rv-info); }
  .finding-actions { display: flex; gap: 3px; margin: 1px 0 0 20px; }
  .finding-actions button {
    display: inline-flex;
    align-items: center;
    gap: 3px;
    min-width: 23px;
    min-height: 22px;
    padding: 2px 4px;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    color: var(--rv-muted);
    background: transparent;
    cursor: pointer;
  }
  .finding-actions button:hover, .finding-actions button[aria-pressed="true"] {
    border-color: var(--rv-line);
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .finding-actions button span {
    padding: 1px 4px;
    border-radius: 9px 2px;
    font: 10px var(--rv-mono);
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
</style>
