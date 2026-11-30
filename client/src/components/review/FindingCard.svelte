<script lang="ts">
  import { renderReviewMarkdown } from "../../lib/reviewMarkdown.ts";
  import { copyText } from "../../lib/clipboard.ts";
  import { formatFindingMarkdown } from "../../lib/reviewTriage.ts";
  import type { ReviewFinding } from "../../lib/reviewTypes.ts";

  export let finding: ReviewFinding;
  export let personaName = "";
  export let allMode = false;
  export let status: "flagged" | "dismissed" | undefined = undefined;
  export let showActions = true;
  export let onOpenLocation: (location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) => void = () => {};
  export let onStatusChange: (
    status: "flagged" | "dismissed" | null,
  ) => void = () => {};

  let fixOpen = false;
  $: label = personaName || finding.personaName || "Reviewer";
  $: reasonHtml = renderReviewMarkdown(finding.reason);
</script>

<article
  class:dimmed={status === "dismissed"}
  class="finding-card severity-{finding.severity}"
  data-finding-id={finding.id}
>
  <div class="finding-meta">
    <span class="severity">{finding.severity}</span>
    {#if allMode}<span class="persona">{label}</span>{/if}
    {#if status === "flagged"}<span class="flag-label">Flagged</span>{/if}
  </div>
  <h3>{finding.title}</h3>
  <div class="finding-reason">{@html reasonHtml}</div>
  {#if finding.suggestedFix}
    <details bind:open={fixOpen} class="suggested-fix">
      <summary>Suggested fix</summary>
      <pre><code>{finding.suggestedFix}</code></pre>
    </details>
  {/if}
  {#if finding.relatedLocations.length}
    <div class="related-locations" aria-label="Related locations">
      {#each finding.relatedLocations as location}
        <button
          type="button"
          class="location-chip"
          onclick={() => onOpenLocation(location)}
        >
          {location.label}: {location.file}:{location.startLine}
        </button>
      {/each}
    </div>
  {/if}
  {#if showActions}
    <div class="finding-actions">
      <button
        type="button"
        aria-pressed={status === "flagged"}
        onclick={() => onStatusChange(status === "flagged" ? null : "flagged")}
      >
        Flag
      </button>
      <button
        type="button"
        aria-pressed={status === "dismissed"}
        onclick={() =>
          onStatusChange(status === "dismissed" ? null : "dismissed")}
      >
        Dismiss
      </button>
      <button
        type="button"
        onclick={() =>
          copyText(
            formatFindingMarkdown(finding, label),
            "Finding Markdown copied",
          )}
      >
        Copy Markdown
      </button>
    </div>
  {/if}
</article>

<style>
  .finding-card {
    padding: 14px 16px;
    border: 1px solid var(--review-line, #dedbd1);
    border-left: 3px solid var(--severity-color, #8b8f98);
    border-radius: 10px;
    background: var(--review-card, #fff);
    color: var(--review-ink, #252822);
    font:
      13px/1.55 system-ui,
      sans-serif;
  }
  .severity-critical {
    --severity-color: #c93635;
  }
  .severity-warning {
    --severity-color: #c17919;
  }
  .severity-suggestion {
    --severity-color: #5279bd;
  }
  .severity-nit {
    --severity-color: #868a8e;
  }
  .dimmed {
    opacity: 0.58;
  }
  .finding-meta,
  .finding-actions,
  .related-locations {
    display: flex;
    gap: 7px;
    align-items: center;
    flex-wrap: wrap;
  }
  .finding-meta {
    margin-bottom: 5px;
  }
  .severity,
  .persona,
  .flag-label {
    font-size: 10px;
    font-weight: 750;
    text-transform: uppercase;
    letter-spacing: 0.05em;
    padding: 2px 7px;
    border-radius: 999px;
    background: color-mix(in srgb, var(--severity-color) 13%, white);
    color: var(--severity-color);
  }
  .persona {
    --severity-color: #596b55;
  }
  .flag-label {
    --severity-color: #a45e19;
  }
  .finding-card h3 {
    font-size: 14px;
    line-height: 1.35;
    margin: 0 0 6px;
  }
  .finding-reason :global(p) {
    margin: 5px 0;
  }
  .finding-reason :global(code) {
    background: #f1f0eb;
    padding: 1px 4px;
    border-radius: 3px;
  }
  .suggested-fix {
    margin-top: 9px;
  }
  .suggested-fix summary {
    cursor: pointer;
    font-weight: 650;
  }
  .suggested-fix pre {
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    background: #f4f3ef;
    padding: 9px;
    border-radius: 6px;
  }
  .related-locations {
    margin-top: 9px;
  }
  .location-chip,
  .finding-actions button {
    font: inherit;
    color: inherit;
    border: 1px solid var(--review-line, #dedbd1);
    border-radius: 6px;
    padding: 5px 8px;
    background: transparent;
    cursor: pointer;
  }
  .location-chip {
    font-size: 11px;
  }
  .finding-actions {
    margin-top: 10px;
  }
  .finding-actions button {
    font-size: 11px;
  }
  .finding-actions button[aria-pressed="true"] {
    background: #e8eee5;
    border-color: #8c9a83;
  }
</style>
