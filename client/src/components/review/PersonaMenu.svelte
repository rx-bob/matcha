<script lang="ts">
  import {
    findingsForReviews,
    type PersonaReview,
    type ReviewMode,
  } from "../../lib/reviewTypes.ts";
  import { highestSeverity } from "../../lib/reviewState.ts";

  export let reviews: PersonaReview[] = [];
  export let mode: ReviewMode = "clean";
  export let onSelect: (mode: ReviewMode) => void = () => {};

  $: allCount = findingsForReviews(reviews, "all").length;
</script>

<nav class="persona-menu" aria-label="Review persona">
  <button
    type="button"
    class:active={mode === "clean"}
    aria-pressed={mode === "clean"}
    onclick={() => onSelect("clean")}
  >
    Clean diff
  </button>
  <button
    type="button"
    class:active={mode === "all"}
    aria-pressed={mode === "all"}
    aria-label={`All ${allCount}`}
    onclick={() => onSelect("all")}
  >
    <span>All</span><span class="count">{allCount}</span>
  </button>
  {#each reviews as review (review.personaId)}
    {@const count = review.findings.length}
    {@const severity = highestSeverity(review.findings)}
    <button
      type="button"
      class="reviewer"
      class:active={mode === review.personaId}
      aria-pressed={mode === review.personaId}
      aria-label={`${review.personaName} ${count}`}
      title={review.status === "ok"
        ? review.description
        : review.errorMessage || `${review.status}: ${review.personaName}`}
      onclick={() => onSelect(review.personaId)}
    >
      {#if severity}
        <span class={`severity-dot ${severity}`} aria-hidden="true"></span>
      {/if}
      <span class="persona-name">{review.personaName}</span>
      <span class="count">{count}</span>
      {#if review.status !== "ok"}
        <span class="state">
          {review.status === "timed_out" ? "TIME" : review.status === "failed" ? "ERR" : "SKIP"}
        </span>
      {/if}
    </button>
  {/each}
</nav>

<style>
  .persona-menu {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 5px;
    max-height: 180px;
    overflow-y: auto;
    padding: 3px;
    flex-shrink: 0;
  }
  .persona-menu button {
    display: flex;
    align-items: center;
    gap: 4px;
    min-width: 0;
    min-height: 28px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    padding: 3px 5px;
    color: var(--rv-rail-text);
    font: 600 12px / 1.1 var(--rv-sans);
    text-align: left;
    cursor: pointer;
  }
  .persona-menu button:hover {
    background: var(--rv-accent-soft);
  }
  .persona-menu button.active {
    background: var(--rv-accent);
    border-color: var(--rv-accent);
    color: var(--rv-surface);
  }
  .persona-menu button.reviewer {
    display: grid;
    grid-template-columns: 5px minmax(0, 1fr) auto;
    column-gap: 3px;
    row-gap: 2px;
  }
  .persona-name {
    grid-column: 2;
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .count,
  .state {
    display: inline-grid;
    place-items: center;
    flex-shrink: 0;
    padding: 2px 4px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-rail-text);
    font: 600 10px / 1 var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .count {
    min-width: 13px;
    margin-inline-start: auto;
  }
  .reviewer .count {
    grid-column: 3;
    padding-inline: 3px;
  }
  .active .count {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .state {
    grid-column: 2 / 4;
    justify-self: start;
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  .severity-dot {
    grid-column: 1;
    width: 5px;
    height: 5px;
    border-radius: 50%;
    background: var(--rv-faint);
  }
  .severity-dot.critical {
    background: var(--rv-danger);
  }
  .severity-dot.warning {
    background: var(--rv-amber);
  }
  .severity-dot.suggestion {
    background: var(--rv-info);
  }
  .active .severity-dot {
    box-shadow: 0 0 0 1px var(--rv-surface);
  }
</style>
