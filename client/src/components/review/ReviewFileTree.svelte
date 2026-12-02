<script lang="ts">
  import { ChevronRight, File, Search } from "@lucide/svelte";
  import type { DiffFileSummary, FileSignals, ReviewRiskTier } from "../../lib/reviewTypes.ts";
  import {
    compactReasonTags,
    formatRiskTooltip,
    riskTierBadge,
    type ReviewSortMode,
  } from "../../lib/reviewSignals.ts";

  export let files: DiffFileSummary[] = [];
  export let counts: Record<string, number> = {};
  export let viewedFiles: Record<string, boolean> = {};
  export let selectedPath = "";
  export let onlyWithFindings = false;
  export let search = "";
  export let totalViewed = 0;
  export let totalFiles: number | undefined = undefined;
  export let fileSignals: Record<string, FileSignals> = {};
  export let hasSignals = false;
  export let sortMode: ReviewSortMode = "risk";
  export let onSelect: (file: string) => void = () => {};
  export let onViewedChange: (file: string, viewed: boolean) => void = () => {};
  export let onOnlyWithFindingsChange: (value: boolean) => void = () => {};
  export let onSearchChange: (value: string) => void = () => {};
  export let onSortModeChange: (mode: ReviewSortMode) => void = () => {};

  type Directory = { name: string; directories: Map<string, Directory>; files: DiffFileSummary[] };
  const displayPath = (file: DiffFileSummary) => file.newPath || file.oldPath;
  const baseName = (path: string) => path.split("/").at(-1) ?? path;
  const parentDir = (path: string) => path.split("/").slice(0, -1).join("/") || ".";

  function buildTree(files: DiffFileSummary[]): Directory {
    const root: Directory = { name: "", directories: new Map(), files: [] };
    for (const file of [...files].sort((a, b) => displayPath(a).localeCompare(displayPath(b)))) {
      let directory = root;
      for (const name of displayPath(file).split("/").slice(0, -1)) {
        let child = directory.directories.get(name);
        if (!child) {
          child = { name, directories: new Map(), files: [] };
          directory.directories.set(name, child);
        }
        directory = child;
      }
      directory.files.push(file);
    }
    return root;
  }

  function signalsFor(file: DiffFileSummary): FileSignals | null {
    return fileSignals[displayPath(file)] ?? fileSignals[file.oldPath] ?? null;
  }

  function tierFor(file: DiffFileSummary): ReviewRiskTier {
    return signalsFor(file)?.riskTier ?? "low";
  }

  $: noiseFiles = files.filter((file) => tierFor(file) === "noise");
  $: substantiveFiles = files.filter((file) => tierFor(file) !== "noise");
  $: tree = buildTree(substantiveFiles);
  $: fileCount = totalFiles ?? files.length;
</script>

<section class="file-tree" aria-label="Changed files">
  <div class="tree-heading">
    <strong>Changed Files</strong>
    {#if hasSignals}
      <div class="sort-toggle" role="group" aria-label="File sorting">
        <button
          type="button"
          aria-pressed={sortMode === "risk"}
          class:active={sortMode === "risk"}
          onclick={() => onSortModeChange("risk")}>Risk</button
        >
        <button
          type="button"
          aria-pressed={sortMode === "tree"}
          class:active={sortMode === "tree"}
          onclick={() => onSortModeChange("tree")}>Tree</button
        >
      </div>
    {/if}
  </div>
  <div class="tree-progress">
    <progress aria-label="Files viewed" value={totalViewed} max={Math.max(fileCount, 1)}></progress>
    <span>{totalViewed} / {fileCount} viewed</span>
  </div>
  <label class="search">
    <Search size={14} strokeWidth={1.75} aria-hidden="true" />
    <input
      type="search"
      placeholder={`Filter ${fileCount} files…`}
      aria-label="Search changed files"
      bind:value={search}
      oninput={(event) => onSearchChange(event.currentTarget.value)}
    />
  </label>
  <label class="filter">
    <input
      type="checkbox"
      bind:checked={onlyWithFindings}
      onchange={(event) => onOnlyWithFindingsChange(event.currentTarget.checked)}
    /> Only files with findings
  </label>
  <div class="tree-scroll">
    {#if sortMode === "risk" && hasSignals}
      <ul class="risk-list">{@render riskRows(substantiveFiles)}</ul>
    {:else}
      {@render children(tree, 0)}
    {/if}
    {#if noiseFiles.length}
      <details class="noise-fold">
        <summary>Noise ({noiseFiles.length})</summary>
        <ul class="noise-list">
          {#each noiseFiles as file (displayPath(file))}
            {@const path = displayPath(file)}
            {@const signals = signalsFor(file)}
            <li>
              <button
                type="button"
                class="noise-row"
                class:selected={selectedPath === path}
                title={formatRiskTooltip(signals) || path}
                onclick={() => onSelect(path)}
              >
                <span class="noise-name">{baseName(path)}</span>
                {#if signals?.noiseKind}<span class="noise-kind">{signals.noiseKind.replaceAll("_", " ")}</span>{/if}
                <span class="file-stats"><i>+{file.additions}</i><b>−{file.deletions}</b></span>
              </button>
            </li>
          {/each}
        </ul>
      </details>
    {/if}
  </div>
</section>

{#snippet riskRows(entries: DiffFileSummary[])}
  {#each entries as file (displayPath(file))}
    {@const path = displayPath(file)}
    {@const signals = signalsFor(file)}
    {@const tier = signals?.riskTier ?? "low"}
    {@const count = counts[path] ?? counts[file.oldPath] ?? 0}
    {@const tags = compactReasonTags(signals?.riskReasons ?? [])}
    <li class="risk-entry">
      <button
        type="button"
        class="file-row risk-row"
        class:selected={selectedPath === path}
        aria-current={selectedPath === path ? "true" : undefined}
        title={hasSignals ? `${path} · ${formatRiskTooltip(signals) || "no threshold breaches"}` : path}
        onclick={() => onSelect(path)}
      >
        <span class="risk-line">
          {#if hasSignals}
            <span class="risk-pill {tier}" title={`${tier} risk`}>{riskTierBadge[tier]}</span>
          {/if}
          <span class="file-name">{baseName(path)}</span>
          {#if count}<span class="finding-count" title="Active signals and findings">{count}</span>{/if}
        </span>
        <span class="risk-line secondary">
          <span class="parent-dir">{parentDir(path)}</span>
          {#if tags.length}
            <span class="reason-tags">
              {#each tags as tag}<span class="reason-tag">{tag}</span>{/each}
            </span>
          {/if}
          <span class="file-stats"><i>+{file.additions}</i><b>−{file.deletions}</b></span>
        </span>
      </button>
      <label class="viewed" title="Mark file viewed">
        <input
          type="checkbox"
          aria-label={`Mark ${path} viewed`}
          checked={Boolean(viewedFiles[path] ?? viewedFiles[file.oldPath])}
          onchange={(event) => onViewedChange(path, event.currentTarget.checked)}
        />
      </label>
    </li>
  {/each}
{/snippet}

{#snippet children(directory: Directory, depth: number)}
  {@const indent = Math.min(depth, 4) * 6}
  <ul>
    {#each [...directory.directories.values()] as child (child.name)}
      <li class="directory">
        <details open>
          <summary style:padding-inline-start={`${indent + 4}px`} title={child.name}>
            <ChevronRight size={13} strokeWidth={1.75} aria-hidden="true" />
            <span>{child.name}</span>
          </summary>
          {@render children(child, depth + 1)}
        </details>
      </li>
    {/each}
    {#each directory.files as file (displayPath(file))}
      {@const path = displayPath(file)}
      {@const count = counts[path] ?? counts[file.oldPath] ?? 0}
      {@const tier = tierFor(file)}
      <li class="file-entry" style:padding-inline-start={`${indent}px`}>
        <button
          type="button"
          class:selected={selectedPath === path}
          class="file-row"
          aria-current={selectedPath === path ? "true" : undefined}
          title={hasSignals ? `${path} · ${formatRiskTooltip(signalsFor(file)) || "no threshold breaches"}` : path}
          onclick={() => onSelect(path)}
        >
          {#if hasSignals}
            <span class="risk-pill {tier}" title={`${tier} risk`}>{riskTierBadge[tier]}</span>
          {/if}
          <File size={12} strokeWidth={1.75} aria-hidden="true" />
          <span class="file-name">{baseName(path)}</span>
          <span class="file-stats"><i>+{file.additions}</i><b>−{file.deletions}</b></span>
          {#if count}<span class="finding-count">{count}</span>{/if}
        </button>
        <label class="viewed" title="Mark file viewed">
          <input
            type="checkbox"
            aria-label={`Mark ${path} viewed`}
            checked={Boolean(viewedFiles[path] ?? viewedFiles[file.oldPath])}
            onchange={(event) => onViewedChange(path, event.currentTarget.checked)}
          />
        </label>
      </li>
    {/each}
  </ul>
{/snippet}

<style>
  .file-tree {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    min-width: 0;
    font: 12px var(--rv-sans);
    color: var(--rv-rail-text);
  }
  .tree-heading {
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 6px;
    margin-bottom: 6px;
  }
  .tree-heading strong {
    color: var(--rv-text);
    font: 500 17px var(--rv-display);
  }
  .sort-toggle {
    display: flex;
    padding: 1px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
  }
  .sort-toggle button {
    padding: 1px 7px;
    border: 0;
    border-radius: 4px;
    background: transparent;
    color: var(--rv-muted);
    font: 600 10px var(--rv-sans);
    cursor: pointer;
  }
  .sort-toggle button.active {
    background: var(--rv-accent);
    color: var(--rv-surface);
  }
  .tree-progress {
    display: grid;
    gap: 4px;
    margin-bottom: 8px;
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  progress {
    appearance: none;
    width: 100%;
    height: 4px;
    border: 0;
    border-radius: var(--rv-radius);
    overflow: hidden;
    background: var(--rv-line);
    color: var(--rv-accent);
  }
  progress::-webkit-progress-bar {
    background: var(--rv-line);
  }
  progress::-webkit-progress-value {
    background: var(--rv-accent);
  }
  progress::-moz-progress-bar {
    background: var(--rv-accent);
  }
  .search {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 0 7px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
  }
  .search input {
    min-width: 0;
    width: 100%;
    padding: 7px 0;
    border: 0;
    background: transparent;
    color: var(--rv-text);
    font: inherit;
  }
  .filter {
    display: flex;
    gap: 6px;
    align-items: center;
    padding-block: 8px;
    color: var(--rv-muted);
    font-size: 11px;
  }
  input[type="checkbox"] {
    margin: 0;
    accent-color: var(--rv-accent);
  }
  .tree-scroll {
    flex: 1;
    min-height: 0;
    overflow: auto;
    padding: 2px;
  }
  ul {
    list-style: none;
    padding: 0;
    margin: 0;
  }
  summary {
    display: flex;
    align-items: center;
    gap: 4px;
    cursor: pointer;
    padding-block: 4px;
    font-weight: 600;
    list-style: none;
  }
  summary::-webkit-details-marker {
    display: none;
  }
  details[open] > summary :global(svg) {
    rotate: 90deg;
  }
  summary span,
  .file-name,
  .noise-name,
  .parent-dir {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .risk-entry,
  .file-entry {
    display: flex;
    align-items: stretch;
  }
  .file-row {
    min-width: 0;
    flex: 1;
    display: flex;
    align-items: center;
    gap: 4px;
    text-align: left;
    border: 0;
    background: transparent;
    padding: 5px 4px;
    font: inherit;
    color: inherit;
    border-radius: var(--rv-radius);
    cursor: pointer;
  }
  .risk-row {
    display: grid;
    gap: 1px;
    padding: 5px 5px;
  }
  .risk-line {
    display: flex;
    align-items: center;
    gap: 5px;
    min-width: 0;
  }
  .risk-line.secondary {
    gap: 6px;
    color: var(--rv-faint);
    font: 10px var(--rv-mono);
  }
  .file-row :global(svg),
  summary :global(svg) {
    flex-shrink: 0;
  }
  .file-row:hover {
    background: var(--rv-accent-soft);
  }
  .file-row.selected {
    background: var(--rv-accent);
    color: var(--rv-surface);
  }
  .file-name {
    flex: 1;
    font-weight: 700;
  }
  .parent-dir {
    flex: 1;
    color: var(--rv-faint);
  }
  .risk-line.secondary .file-stats {
    flex: none;
  }
  .reason-tags {
    display: flex;
    flex: none;
    gap: 3px;
  }
  .reason-tag {
    padding: 0 5px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-rail-text);
    font: 9.5px var(--rv-mono);
  }
  .selected .reason-tag {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .risk-pill {
    display: grid;
    place-items: center;
    flex: none;
    width: 16px;
    height: 16px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 700 9.5px var(--rv-mono);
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
  .selected .risk-pill {
    background: var(--rv-surface);
    color: var(--rv-accent);
  }
  .file-stats {
    display: flex;
    gap: 3px;
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .file-stats i {
    color: var(--rv-accent);
    font-style: normal;
  }
  .file-stats b {
    color: var(--rv-danger);
    font-weight: 500;
  }
  .selected .file-stats i {
    color: var(--rv-lime);
  }
  .selected .file-stats b {
    color: var(--rv-deletion-light);
  }
  .finding-count {
    flex: none;
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    border-radius: 9px 2px;
    padding: 2px 4px;
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .selected .finding-count {
    background: var(--rv-surface);
  }
  .viewed {
    display: grid;
    place-items: center;
    padding: 0 3px;
    cursor: pointer;
  }
  .noise-fold {
    margin-top: 8px;
    padding-top: 4px;
    border-top: 1px solid var(--rv-line);
    color: var(--rv-muted);
    font-size: 11px;
  }
  .noise-fold summary {
    font: 600 11px var(--rv-sans);
  }
  .noise-row {
    display: flex;
    align-items: center;
    gap: 5px;
    width: 100%;
    padding: 3px 4px;
    border: 0;
    border-radius: var(--rv-radius);
    background: transparent;
    color: inherit;
    font: 11px var(--rv-sans);
    text-align: left;
    cursor: pointer;
  }
  .noise-row:hover,
  .noise-row.selected {
    background: var(--rv-accent-soft);
  }
  .noise-name {
    flex: 1;
    font-family: var(--rv-mono);
    font-size: 10.5px;
  }
  .noise-kind {
    flex: none;
    padding: 0 5px;
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-faint);
    font: 9.5px var(--rv-mono);
  }
</style>
