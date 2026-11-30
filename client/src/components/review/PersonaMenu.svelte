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
    onclick={() => onSelect("all")}
  >
    All <span class="count">{allCount}</span>
  </button>
  {#each reviews as review, index}
    {@const count = review.findings.length}
    {@const severity = highestSeverity(review.findings)}
    <button
      type="button"
      class:active={mode === review.personaId}
      aria-pressed={mode === review.personaId}
      title={review.status === "ok"
        ? review.description
        : review.errorMessage || `${review.status}: ${review.personaName}`}
      onclick={() => onSelect(review.personaId)}
    >
      <span
        class="severity-dot"
        class:critical={severity === "critical"}
        class:warning={severity === "warning"}
        class:suggestion={severity === "suggestion"}
        class:nit={severity === "nit"}
      ></span>
      {review.personaName} <span class="count">{count}</span>
      {#if review.status !== "ok"}<span
          class="state"
          aria-label={review.status}
        >
          {review.status === "timed_out" ? "TIME" : review.status.toUpperCase()}
        </span>{/if}
      <span class="sr-only">{index + 1}</span>
    </button>
  {/each}
</nav>

<style>
  .persona-menu {
    display: flex;
    gap: 5px;
    align-items: center;
    overflow-x: auto;
  }
  .persona-menu button {
    white-space: nowrap;
    border: 1px solid transparent;
    border-radius: 7px;
    background: transparent;
    padding: 8px 10px;
    color: inherit;
    font: 600 12px system-ui;
    cursor: pointer;
  }
  .persona-menu button:hover,
  .persona-menu button.active {
    background: #e9eee5;
    border-color: #d7dfd1;
  }
  .count {
    display: inline-grid;
    place-items: center;
    min-width: 19px;
    height: 19px;
    margin-left: 3px;
    border-radius: 99px;
    background: #f0efe9;
    font-size: 10px;
  }
  .state {
    font-size: 9px;
    color: #a04b34;
    margin-left: 3px;
  }
  .severity-dot {
    display: inline-block;
    width: 7px;
    height: 7px;
    border-radius: 50%;
    background: #a0a29f;
    margin-right: 4px;
  }
  .severity-dot.critical {
    background: #c93635;
  }
  .severity-dot.warning {
    background: #c17919;
  }
  .severity-dot.suggestion {
    background: #5279bd;
  }
  .sr-only {
    position: absolute;
    width: 1px;
    height: 1px;
    padding: 0;
    margin: -1px;
    overflow: hidden;
    clip: rect(0, 0, 0, 0);
    white-space: nowrap;
    border: 0;
  }
</style>
