<script lang="ts">
  import { Ban, CheckCircle2, Circle, CircleDot, Copy } from "@lucide/svelte";
  import { readable, type Readable } from "svelte/store";
  import { copyText } from "../../lib/clipboard.ts";
  import { formatSignalMarkdown } from "../../lib/reviewSignals.ts";
  import { findingLifecycleState, type FindingTriageStatus } from "../../lib/reviewTriage.ts";
  import type { SignalItem } from "../../lib/reviewTypes.ts";

  export let signal: SignalItem;
  export let status: FindingTriageStatus | undefined = undefined;
  export let signalState: Readable<{ status?: FindingTriageStatus } | undefined> = readable(undefined);
  export let onStatusChange: (status: FindingTriageStatus | null) => void = () => {};

  const lifecycle = {
    in_progress: { label: "In progress", icon: CircleDot },
    open: { label: "Not started", icon: Circle },
    resolved: { label: "Resolved", icon: CheckCircle2 },
    dismissed: { label: "Dismissed", icon: Ban },
  };

  $: currentStatus = $signalState ? $signalState.status : status;
  $: state = findingLifecycleState(currentStatus);
  $: stateLabel = lifecycle[state].label;
  $: StatusIcon = lifecycle[state].icon;
</script>

<article
  class="signal-card severity-{signal.severity} lifecycle-{state}"
  data-signal-id={signal.id}
>
  <div class="signal-meta">
    <span class="leaf-badge">Signal</span>
    <span class="category">{signal.category.replaceAll("_", " ")}</span>
    <span class="severity">{signal.severity}</span>
    <span class="lifecycle">
      <svelte:component this={StatusIcon} size={12} strokeWidth={1.75} />
      {stateLabel}
    </span>
  </div>
  <h3>{signal.title}</h3>
  <p class="signal-reason">{signal.reason}</p>
  <div class="signal-actions">
    <button
      type="button"
      aria-pressed={currentStatus === "flagged"}
      onclick={() => onStatusChange(currentStatus === "flagged" ? null : "flagged")}>Flag</button
    >
    <button
      type="button"
      aria-pressed={currentStatus === "resolved"}
      onclick={() => onStatusChange(currentStatus === "resolved" ? null : "resolved")}>Resolve</button
    >
    <button
      type="button"
      aria-pressed={currentStatus === "dismissed"}
      onclick={() => onStatusChange(currentStatus === "dismissed" ? null : "dismissed")}>Dismiss</button
    >
    <button
      type="button"
      onclick={() => copyText(formatSignalMarkdown(signal), "Signal Markdown copied")}>
      <Copy size={13} strokeWidth={1.75} />
      Copy Markdown
    </button>
  </div>
</article>

<style>
  .signal-card {
    --signal-surface: var(--rv-surface);
    --signal-line: var(--rv-line);
    --lifecycle-ink: var(--rv-muted);
    --lifecycle-surface: var(--rv-surface-soft);
    box-sizing: border-box;
    min-width: 0;
    padding: 8px 11px;
    border: 1px solid var(--signal-line);
    border-radius: var(--rv-radius);
    background: var(--signal-surface);
    color: var(--rv-text);
    font: 12.5px/1.55 var(--rv-sans);
    overflow-wrap: anywhere;
  }
  .severity-critical {
    --signal-surface: color-mix(in srgb, var(--rv-danger-bg) 55%, var(--rv-surface));
    --signal-line: color-mix(in srgb, var(--rv-danger) 45%, var(--rv-line));
  }
  .severity-warning {
    --signal-surface: color-mix(in srgb, var(--rv-amber-bg) 55%, var(--rv-surface));
    --signal-line: color-mix(in srgb, var(--rv-amber) 40%, var(--rv-line));
  }
  .severity-suggestion {
    --signal-surface: color-mix(in srgb, var(--rv-info-bg) 55%, var(--rv-surface));
    --signal-line: color-mix(in srgb, var(--rv-info) 35%, var(--rv-line));
  }
  .lifecycle-resolved {
    --lifecycle-ink: var(--rv-accent);
    --lifecycle-surface: var(--rv-accent-soft);
  }
  .lifecycle-in_progress {
    --lifecycle-ink: var(--rv-amber);
    --lifecycle-surface: var(--rv-amber-bg);
  }
  .lifecycle-dismissed {
    --signal-surface: #f4f5ef;
    border-style: dashed;
    color: var(--rv-muted);
  }
  .lifecycle-dismissed h3 {
    text-decoration: line-through;
  }
  .signal-meta,
  .signal-actions {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 5px;
  }
  .leaf-badge {
    padding: 1px 7px;
    border-radius: 9px 2px;
    background: var(--rv-accent);
    color: var(--rv-surface);
    font: 700 10px var(--rv-sans);
  }
  .category,
  .severity,
  .lifecycle {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    padding: 1px 6px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 600 10px var(--rv-sans);
  }
  .category {
    text-transform: capitalize;
  }
  .severity {
    text-transform: uppercase;
  }
  .lifecycle {
    background: var(--lifecycle-surface);
    color: var(--lifecycle-ink);
  }
  h3 {
    margin: 4px 0 2px;
    font: 600 14px/1.3 var(--rv-display);
  }
  .signal-reason {
    margin: 0;
    color: var(--rv-muted);
  }
  .signal-actions {
    margin-top: 6px;
  }
  .signal-actions button {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    padding: 2px 6px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: inherit;
    font: inherit;
    font-size: 11px;
    text-align: start;
    cursor: pointer;
  }
  .signal-actions button:hover,
  .signal-actions button[aria-pressed="true"] {
    border-color: var(--rv-rule);
    background: var(--rv-accent-soft);
  }
</style>
