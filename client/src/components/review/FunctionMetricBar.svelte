<script lang="ts">
  export let label: string;
  export let chips: string[] = [];
  export let clamped = false;
</script>

<div class="metric-bar" class:clamped data-metric-bar={label}>
  <span class="metric-fn">{label}{clamped ? " ·" : ""}</span>
  {#each chips as chip}
    <span class="metric-chip">{chip}</span>
  {/each}
</div>

<style>
  .metric-bar {
    box-sizing: border-box;
    display: flex;
    align-items: center;
    gap: 9px;
    width: 100%;
    min-width: 0;
    padding: 3px 9px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 10.5px/1.5 var(--rv-mono);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .metric-fn {
    flex: none;
    color: var(--rv-accent);
    font-weight: 700;
    letter-spacing: -0.01em;
  }
  .metric-chip {
    flex: none;
    padding: 0 6px;
    border-radius: 9px 2px;
    background: var(--rv-accent-soft);
    color: var(--rv-rail-text);
  }
  .clamped .metric-fn {
    color: var(--rv-text);
  }
</style>
