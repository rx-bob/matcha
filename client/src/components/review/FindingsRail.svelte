<script lang="ts">
  import FindingCard from "./FindingCard.svelte";
  import type {
    PersonaReview,
    ReviewFinding,
    ReviewMode,
  } from "../../lib/reviewTypes.ts";

  export let mode: ReviewMode = "clean";
  export let reviews: PersonaReview[] = [];
  export let findings: ReviewFinding[] = [];
  export let currentId: string | null = null;
  export let statuses: Record<string, "flagged" | "dismissed"> = {};
  export let showDismissed = false;
  export let onJump: (finding: ReviewFinding) => void = () => {};
  export let onOpenLocation: (location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) => void = () => {};
  export let onStatusChange: (
    id: string,
    status: "flagged" | "dismissed" | null,
  ) => void = () => {};
  export let onShowDismissedChange: (value: boolean) => void = () => {};

  $: review = reviews.find((item) => item.personaId === mode);
  $: visibleFindings = findings.filter(
    (finding) => showDismissed || statuses[finding.id] !== "dismissed",
  );
</script>

{#if mode !== "clean"}
  <section class="findings-rail" aria-label="Findings">
    {#if mode !== "all" && review}
      <div class="summary">
        <h2>{review.personaName} summary</h2>
        <p>{review.summary || review.errorMessage || review.status}</p>
        {#if review.status !== "ok"}<span class="diagnostic">
            {review.status}: {review.errorMessage || "No diagnostic provided"}
          </span>{/if}
      </div>
    {:else if mode === "all"}
      <div class="summary">
        <h2>All findings</h2>
        <p>{findings.length} findings across {reviews.length} reviewers.</p>
      </div>
    {/if}
    {#if findings.some((finding) => finding.anchor === null)}
      <div class="global-findings">
        <h3>Repository-wide findings</h3>
        {#each visibleFindings.filter((finding) => finding.anchor === null) as finding}
          <FindingCard
            {finding}
            personaName={finding.personaName || ""}
            allMode={mode === "all"}
            status={statuses[finding.id]}
            {onOpenLocation}
            onStatusChange={(status) => onStatusChange(finding.id, status)}
          />
        {/each}
      </div>
    {/if}
    <div class="rail-heading">
      <h3>Findings <span>{visibleFindings.length}</span></h3>
      <label>
        <input
          type="checkbox"
          checked={showDismissed}
          onchange={(event) =>
            onShowDismissedChange(
              (event.currentTarget as HTMLInputElement).checked,
            )}
        /> Show dismissed
      </label>
    </div>
    <ol>
      {#each visibleFindings.filter((finding) => finding.anchor !== null) as finding}
        <li
          class:current={finding.id === currentId}
          class:dismissed={statuses[finding.id] === "dismissed"}
        >
          <button
            class="finding-link"
            type="button"
            onclick={() => onJump(finding)}
          >
            <span class={`severity-mark ${finding.severity}`}></span><span
              class="link-copy"
            >
              <strong>{finding.title}</strong><small>
                {finding.anchor?.file}:{finding.anchor?.startLine}
              </small>
            </span>
          </button>
          <FindingCard
            {finding}
            personaName={finding.personaName || ""}
            allMode={mode === "all"}
            status={statuses[finding.id]}
            {onOpenLocation}
            onStatusChange={(status) => onStatusChange(finding.id, status)}
          />
        </li>
      {/each}
      {#if !visibleFindings.length}<li class="empty">
          No findings in this selection.
        </li>{/if}
    </ol>
  </section>
{/if}

<style>
  .findings-rail {
    font: 12px system-ui;
    color: var(--review-ink, #252822);
  }
  .summary {
    padding: 11px 12px;
    margin: 10px 0;
    background: #f4f3ee;
    border-radius: 8px;
  }
  .summary h2,
  .rail-heading h3,
  .global-findings h3 {
    font-size: 12px;
    margin: 0 0 5px;
  }
  .summary p {
    margin: 0;
    line-height: 1.5;
    color: #575d55;
  }
  .diagnostic {
    display: block;
    color: #9c4936;
    margin-top: 6px;
    font-size: 11px;
  }
  .rail-heading {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin: 12px 0 6px;
  }
  .rail-heading h3 span {
    font-weight: 500;
    color: #777;
  }
  .rail-heading label {
    font-size: 10px;
    color: #666;
  }
  .findings-rail ol {
    list-style: none;
    padding: 0;
    margin: 0;
    max-height: 40vh;
    overflow: auto;
  }
  .findings-rail li {
    padding: 5px 0;
    border-bottom: 1px solid #eeede8;
  }
  .finding-link {
    width: 100%;
    display: flex;
    align-items: flex-start;
    gap: 7px;
    padding: 5px 2px;
    border: 0;
    background: transparent;
    text-align: left;
    color: inherit;
    cursor: pointer;
  }
  .current .finding-link {
    color: #4b6745;
  }
  .link-copy {
    display: flex;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
  }
  .link-copy strong {
    font-size: 11px;
  }
  .link-copy small {
    color: #858980;
    font:
      10px ui-monospace,
      monospace;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .severity-mark {
    width: 7px;
    height: 7px;
    margin-top: 4px;
    border-radius: 50%;
    background: #888;
  }
  .severity-mark.critical {
    background: #c93635;
  }
  .severity-mark.warning {
    background: #c17919;
  }
  .severity-mark.suggestion {
    background: #5279bd;
  }
  .global-findings {
    display: grid;
    gap: 6px;
  }
  .global-findings :global(.finding-card) {
    margin-bottom: 4px;
  }
  .empty {
    padding: 14px;
    color: #777;
  }
  .dismissed :global(.finding-card) {
    opacity: 0.45;
  }
</style>
