<script lang="ts">
  import { ChevronRight, File, Search } from "@lucide/svelte";
  import type { DiffFileSummary, FileSignals, ReviewDocument, ReviewSignals } from "../../lib/reviewTypes.ts";
  import {
    diffFilePath,
    fileMatrixFilter,
    fileMatrixFilterCounts,
    fileMatrixRows,
    formatModifiedFunctions,
    formatRiskTooltip,
    matrixReasonChips,
    noiseGroups,
    riskTierBadge,
  } from "../../lib/reviewSignals.ts";
  import type {
    FileMatrixFilter,
    FileMatrixRow,
    NoiseGroup,
    ReviewSortMode,
  } from "../../lib/reviewSignals.ts";

  export let data: ReviewDocument;
  export let signals: ReviewSignals | null = null;
  export let files: DiffFileSummary[] = [];
  export let signalsMap: Map<string, FileSignals> = new Map();
  export let inlineDiffPaths: Set<string> = new Set();
  export let viewedFiles: Record<string, boolean> = {};
  export let counts: Record<string, number> = {};
  export let search = "";
  export let sortMode: ReviewSortMode = "risk";
  export let selectedPath = "";
  export let totalViewed = 0;
  export let onSearchChange: (value: string) => void = () => {};
  export let onSortModeChange: (mode: ReviewSortMode) => void = () => {};
  export let onOpenFile: (path: string) => void = () => {};
  export let onViewedChange: (path: string, viewed: boolean) => void = () => {};

  type Directory = { name: string; directories: Map<string, Directory>; rows: FileMatrixRow[] };

  const allFilters: Array<{ id: FileMatrixFilter; label: string }> = [
    { id: "all", label: "All" },
    { id: "high", label: "High" },
    { id: "medium", label: "Medium" },
    { id: "low", label: "Low" },
    { id: "unviewed", label: "Unviewed" },
  ];

  let filter: FileMatrixFilter = "all";

  $: hasSignals = (signals?.files.length ?? 0) > 0;
  $: rows = fileMatrixRows(files, signalsMap, viewedFiles);
  $: substantive = rows.filter((row) => row.tier !== "noise");
  $: searched = fileMatrixFilter(substantive, "all", search);
  $: filterCounts = fileMatrixFilterCounts(searched);
  $: visibleRows = fileMatrixFilter(substantive, filter, search);
  $: filterChips = hasSignals
    ? allFilters
    : allFilters.filter((entry) => entry.id === "all" || entry.id === "unviewed");
  $: if (!hasSignals && filter !== "all" && filter !== "unviewed") filter = "all";
  $: noise = noiseGroups(files, signalsMap);
  $: noiseCount = noise.reduce((total, group) => total + group.files.length, 0);
  $: tree = buildTree([...visibleRows].sort((a, b) => diffFilePath(a.file).localeCompare(diffFilePath(b.file))));
  $: empty = visibleRows.length === 0;

  function buildTree(entries: FileMatrixRow[]): Directory {
    const root: Directory = { name: "", directories: new Map(), rows: [] };
    for (const row of entries) {
      let directory = root;
      for (const name of diffFilePath(row.file).split("/").slice(0, -1)) {
        let child = directory.directories.get(name);
        if (!child) {
          child = { name, directories: new Map(), rows: [] };
          directory.directories.set(name, child);
        }
        directory = child;
      }
      directory.rows.push(row);
    }
    return root;
  }

  function baseName(path: string): string {
    return path.split("/").at(-1) ?? path;
  }

  function activeCount(row: FileMatrixRow): number {
    return counts[diffFilePath(row.file)] ?? counts[row.file.oldPath] ?? 0;
  }

  function chipsFor(row: FileMatrixRow): string[] {
    return matrixReasonChips(row.signals?.riskReasons ?? []);
  }

  function hasInlineDiff(row: FileMatrixRow): boolean {
    return inlineDiffPaths.has(diffFilePath(row.file)) || inlineDiffPaths.has(row.file.oldPath);
  }

  function tooltipFor(row: FileMatrixRow): string {
    const path = diffFilePath(row.file);
    const reasons = formatRiskTooltip(row.signals);
    return reasons ? `${path} · ${reasons}` : `${path} · no threshold breaches`;
  }
</script>

<article class="files-view">
  <header class="hero">
    <p class="eyebrow">{data.project} · {data.source.kind === "pr" ? "pull request" : "commit range"}</p>
    <h1>Files</h1>
    <p class="lede">
      {substantive.length} substantive {substantive.length === 1 ? "file" : "files"}
      {#if hasSignals}
        ranked by risk{noiseCount ? ` · ${noiseCount} noise ${noiseCount === 1 ? "file" : "files"} folded below` : ""}.
      {:else}
        in this review.
      {/if}
    </p>
    <div class="view-bar">
      <label class="search">
        <Search size={15} strokeWidth={1.75} aria-hidden="true" />
        <input
          type="search"
          placeholder={`Filter ${substantive.length} files…`}
          aria-label="Search files"
          value={search}
          oninput={(event) => onSearchChange(event.currentTarget.value)}
        />
      </label>
      <div class="sort-toggle" role="group" aria-label="File matrix mode">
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
      <span class="viewed-count">{totalViewed} / {files.length} viewed</span>
    </div>
    <div class="filter-chips" role="group" aria-label="Filter files by risk">
      {#each filterChips as entry (entry.id)}
        <button
          type="button"
          class:active={filter === entry.id}
          aria-pressed={filter === entry.id}
          onclick={() => (filter = entry.id)}
        >
          {entry.label}
          <span>{filterCounts[entry.id]}</span>
        </button>
      {/each}
    </div>
  </header>

  {#if empty}
    <p class="empty-state">No files match this filter.</p>
  {:else if sortMode === "risk"}
    <table class="matrix">
      <thead>
        <tr>
          {#if hasSignals}<th class="risk-col">Risk</th>{/if}
          <th>File</th>
          {#if hasSignals}<th>Reasons</th><th>Functions</th>{/if}
          <th class="churn-col">Churn</th>
          {#if hasSignals}<th class="items-col">Items</th>{/if}
          <th class="viewed-col">Viewed</th>
        </tr>
      </thead>
      <tbody>
        {#each visibleRows as row (diffFilePath(row.file))}
          {@const path = diffFilePath(row.file)}
          {@const chips = chipsFor(row)}
          {@const active = activeCount(row)}
          <tr
            class="matrix-row"
            class:selected={selectedPath === path}
            data-path={path}
            title={tooltipFor(row)}
            onclick={(event) => {
              if ((event.target as HTMLElement | null)?.closest(".viewed")) return;
              onOpenFile(path);
            }}
          >
            {#if hasSignals}
              <td class="risk-col" data-label="Risk">
                <span class="risk-pill {row.tier}" title={`${row.tier} risk`}>{riskTierBadge[row.tier]}</span>
              </td>
            {/if}
            <td class="file-col" data-label="File">
              <button class="path-link" type="button" title={tooltipFor(row)}>
                <span class="dir">{path.split("/").slice(0, -1).join("/")}</span>
                <span class="name">{baseName(path)}</span>
                {#if !hasInlineDiff(row)}
                  <span class="no-diff" title="No inline patch for this file — opening it lists its anchored signals">no inline diff</span>
                {/if}
              </button>
            </td>
            {#if hasSignals}
              <td class="reasons-col" data-label="Reasons">
                {#if chips.length}
                  <span class="reason-chips">
                    {#each chips as chip}<span class="reason-chip">{chip}</span>{/each}
                  </span>
                {:else}
                  <span class="dash">—</span>
                {/if}
              </td>
              <td class="functions-col mono" data-label="Functions">{formatModifiedFunctions(row.signals?.functions ?? [])}</td>
            {/if}
            <td class="churn-col mono" data-label="Churn">
              <span class="file-stats"><i>+{row.file.additions}</i><b>−{row.file.deletions}</b></span>
            </td>
            {#if hasSignals}
              <td class="items-col mono" data-label="Items">
                {#if active}<span class="item-count">{active}</span>{:else}<span class="dash">—</span>{/if}
              </td>
            {/if}
            <td class="viewed-col" data-label="Viewed">
              <label class="viewed" title="Mark file viewed">
                <input
                  type="checkbox"
                  aria-label={`Mark ${path} viewed`}
                  checked={row.viewed}
                  onchange={(event) => onViewedChange(path, event.currentTarget.checked)}
                />
              </label>
            </td>
          </tr>
        {/each}
      </tbody>
    </table>
  {:else}
    <div class="tree-panel">
      {@render treeNode(tree, 0)}
    </div>
  {/if}

  {#if hasSignals && noiseCount}
    <details class="noise-fold">
      <summary>Noise ({noiseCount})</summary>
      <div class="noise-groups">
        {#each noise as group (group.label)}
          <table class="noise-table" aria-label={`${group.label} noise files`}>
            <thead>
              <tr>
                <th>Kind</th>
                <th>File</th>
                <th class="churn-col">Churn</th>
              </tr>
            </thead>
            <tbody>
              {#each group.files as file (diffFilePath(file))}
                {@const path = diffFilePath(file)}
                <tr
                  class="noise-row"
                  data-path={path}
                  title={`${path} · ${formatRiskTooltip(signalsMap.get(path)) || "noise"}`}
                  onclick={() => onOpenFile(path)}
                >
                  <td data-label="Kind">
                    {#if group.kind}<span class="noise-kind">{group.label}</span>{:else}<span class="dash">—</span>{/if}
                  </td>
                  <td class="file-col" data-label="File">
                    <button class="path-link" type="button">
                      <span class="dir">{path.split("/").slice(0, -1).join("/")}</span>
                      <span class="name">{baseName(path)}</span>
                      <ChevronRight size={13} strokeWidth={1.75} aria-hidden="true" />
                    </button>
                  </td>
                  <td class="churn-col mono" data-label="Churn">
                    <span class="file-stats"><i>+{file.additions}</i><b>−{file.deletions}</b></span>
                  </td>
                </tr>
              {/each}
            </tbody>
          </table>
        {/each}
      </div>
    </details>
  {/if}
</article>

{#snippet treeNode(directory: Directory, depth: number)}
  {@const indent = Math.min(depth, 6) * 14}
  <ul class="tree">
    {#each [...directory.directories.values()] as child (child.name)}
      <li class="tree-directory">
        <details open>
          <summary style:padding-inline-start={`${indent + 4}px`} title={child.name}>
            <ChevronRight size={13} strokeWidth={1.75} aria-hidden="true" />
            <span>{child.name}</span>
          </summary>
          {@render treeNode(child, depth + 1)}
        </details>
      </li>
    {/each}
    {#each directory.rows as row (diffFilePath(row.file))}
      {@const path = diffFilePath(row.file)}
      {@const active = activeCount(row)}
      <li class="tree-file" style:padding-inline-start={`${indent}px`}>
        <button
          type="button"
          class="tree-row"
          class:selected={selectedPath === path}
          title={tooltipFor(row)}
          onclick={() => onOpenFile(path)}
        >
          {#if row.signals}<span class="risk-pill {row.tier}" title={`${row.tier} risk`}>{riskTierBadge[row.tier]}</span>{/if}
          <File size={13} strokeWidth={1.75} aria-hidden="true" />
          <span class="name">{baseName(path)}</span>
          {#if !hasInlineDiff(row)}
            <span class="no-diff" title="No inline patch for this file — opening it lists its anchored signals">no inline diff</span>
          {/if}
          {#if active}<span class="item-count">{active}</span>{/if}
          {#if chipsFor(row).length}
            <span class="reason-chips">
              {#each chipsFor(row) as chip}<span class="reason-chip">{chip}</span>{/each}
            </span>
          {/if}
          <span class="file-stats"><i>+{row.file.additions}</i><b>−{row.file.deletions}</b></span>
        </button>
        <label class="viewed" title="Mark file viewed">
          <input
            type="checkbox"
            aria-label={`Mark ${path} viewed`}
            checked={row.viewed}
            onchange={(event) => onViewedChange(path, event.currentTarget.checked)}
          />
        </label>
      </li>
    {/each}
  </ul>
{/snippet}

<style>
  .files-view {
    max-width: 1120px;
    margin: 0 auto;
    padding: 40px clamp(16px, 3vw, 32px) 72px;
  }
  .hero {
    padding-bottom: 20px;
    border-bottom: 1px solid var(--rv-line);
  }
  .eyebrow {
    margin: 0 0 8px;
    color: var(--rv-faint);
    font: 600 10px var(--rv-mono);
    letter-spacing: 0.09em;
    text-transform: uppercase;
  }
  h1 {
    margin: 0 0 10px;
    font: 38px/1.14 var(--rv-display);
    letter-spacing: -0.03em;
  }
  .lede {
    margin: 0 0 16px;
    color: var(--rv-muted);
    font-size: 13px;
    line-height: 1.5;
  }
  .view-bar {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 10px 12px;
  }
  .search {
    display: flex;
    align-items: center;
    gap: 7px;
    flex: 1 1 240px;
    min-width: 0;
    padding: 6px 10px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
  }
  .search input {
    flex: 1;
    min-width: 0;
    border: 0;
    background: transparent;
    color: var(--rv-text);
    font: 12px var(--rv-mono);
    outline: none;
  }
  .sort-toggle {
    display: flex;
    gap: 0;
    padding: 2px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface-soft);
  }
  .sort-toggle button {
    padding: 4px 12px;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    background: transparent;
    color: var(--rv-rail-text);
    font: 600 12px var(--rv-sans);
    cursor: pointer;
  }
  .sort-toggle button:hover {
    color: var(--rv-accent);
  }
  .sort-toggle button.active {
    border-color: var(--rv-line);
    background: var(--rv-surface);
    color: var(--rv-accent);
  }
  .viewed-count {
    margin-left: auto;
    color: var(--rv-muted);
    font: 11px var(--rv-mono);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .filter-chips {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
    margin-top: 12px;
  }
  .filter-chips button {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 3px 10px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-rail-text);
    font: 600 11px var(--rv-sans);
    cursor: pointer;
  }
  .filter-chips button:hover {
    background: var(--rv-surface-soft);
  }
  .filter-chips button.active {
    border-color: var(--rv-accent);
    background: var(--rv-accent);
    color: var(--rv-surface);
  }
  .filter-chips button span {
    padding: 0 4px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-accent);
    font: 600 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .filter-chips button.active span {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .empty-state {
    margin-top: 18px;
    padding: 14px 16px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
    font-size: 13px;
  }
  .matrix {
    width: 100%;
    margin-top: 18px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    border-collapse: separate;
    border-spacing: 0;
    background: var(--rv-surface);
    table-layout: fixed;
  }
  .matrix th {
    padding: 8px 10px;
    border-bottom: 1px solid var(--rv-line);
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    text-align: left;
    font: 600 10px var(--rv-mono);
    letter-spacing: 0.07em;
    text-transform: uppercase;
  }
  .matrix td {
    padding: 9px 10px;
    border-bottom: 1px solid var(--rv-line);
    vertical-align: middle;
    min-width: 0;
  }
  .matrix tbody tr:last-child td {
    border-bottom: 0;
  }
  .matrix-row {
    cursor: pointer;
  }
  .matrix-row:hover {
    background: var(--rv-surface-soft);
  }
  .matrix-row.selected {
    background: var(--rv-accent-soft);
  }
  .risk-col {
    width: 54px;
  }
  .churn-col {
    width: 92px;
  }
  .items-col {
    width: 66px;
  }
  .viewed-col {
    width: 68px;
  }
  .functions-col {
    width: 148px;
    color: var(--rv-muted);
    font-size: 11px;
    white-space: nowrap;
  }
  .risk-pill {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-width: 18px;
    padding: 1px 6px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 700 10px var(--rv-mono);
  }
  .risk-pill.high {
    border-color: var(--rv-danger);
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  .risk-pill.medium {
    border-color: var(--rv-amber);
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
  }
  .risk-pill.low {
    border-color: var(--rv-line);
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
  }
  .path-link {
    display: flex;
    align-items: baseline;
    flex-wrap: wrap;
    gap: 5px;
    min-width: 0;
    max-width: 100%;
    padding: 0;
    border: 0;
    background: transparent;
    color: var(--rv-text);
    text-align: left;
    font: 12px var(--rv-mono);
    cursor: pointer;
  }
  .dir {
    flex: 0 1 auto;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    color: var(--rv-faint);
    font-size: 11px;
  }
  .name {
    flex: 0 1 auto;
    min-width: 0;
    font-weight: 600;
    overflow-wrap: anywhere;
  }
  .no-diff {
    flex: 0 0 auto;
    padding: 1px 6px;
    border: 1px dashed var(--rv-rule);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 10px var(--rv-sans);
  }
  .reason-chips {
    display: flex;
    flex-wrap: wrap;
    gap: 4px;
    min-width: 0;
  }
  .reason-chip {
    padding: 1px 6px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: transparent;
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
    white-space: nowrap;
  }
  .mono {
    font-variant-numeric: tabular-nums;
    font-family: var(--rv-mono);
  }
  .file-stats {
    display: inline-flex;
    gap: 5px;
    font: 600 11px var(--rv-mono);
  }
  .file-stats i {
    color: var(--rv-accent);
    font-style: normal;
  }
  .file-stats b {
    color: var(--rv-danger);
    font-weight: 600;
  }
  .item-count {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-width: 17px;
    padding: 1px 5px;
    border-radius: 9px 2px;
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    font: 600 10px var(--rv-mono);
  }
  .dash {
    color: var(--rv-faint);
  }
  .viewed {
    display: inline-flex;
    align-items: center;
    cursor: pointer;
  }
  .tree-panel {
    margin-top: 18px;
    padding: 6px 4px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    overflow: hidden;
  }
  .tree {
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .tree-directory > details > summary {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 4px 8px;
    list-style: none;
    color: var(--rv-muted);
    font: 600 12px var(--rv-mono);
    cursor: pointer;
  }
  .tree-directory > details > summary::-webkit-details-marker {
    display: none;
  }
  .tree-directory > details[open] > summary :global(svg) {
    transform: rotate(90deg);
  }
  .tree-file {
    display: flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
    padding-block: 1px;
  }
  .tree-row {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 6px;
    flex: 1;
    min-width: 0;
    padding: 4px 8px;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    background: transparent;
    color: var(--rv-text);
    text-align: left;
    font: 12px var(--rv-mono);
    cursor: pointer;
  }
  .tree-row:hover {
    border-color: var(--rv-line);
    background: var(--rv-surface-soft);
  }
  .tree-row.selected {
    border-color: var(--rv-accent);
    background: var(--rv-accent-soft);
  }
  .noise-fold {
    margin-top: 20px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    overflow: hidden;
  }
  .noise-fold > summary {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 9px 12px;
    list-style: none;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 600 12px var(--rv-sans);
    cursor: pointer;
  }
  .noise-fold > summary::-webkit-details-marker {
    display: none;
  }
  .noise-groups {
    display: grid;
    gap: 10px;
    padding: 12px 12px 14px;
  }
  .noise-table {
    width: 100%;
    border-collapse: collapse;
    table-layout: fixed;
  }
  .noise-table th {
    padding: 4px 8px;
    border-bottom: 1px solid var(--rv-line);
    color: var(--rv-faint);
    text-align: left;
    font: 600 10px var(--rv-mono);
    letter-spacing: 0.07em;
    text-transform: uppercase;
  }
  .noise-table td {
    padding: 6px 8px;
    border-bottom: 1px dashed var(--rv-line);
    min-width: 0;
  }
  .noise-table tbody tr:last-child td {
    border-bottom: 0;
  }
  .noise-row {
    cursor: pointer;
  }
  .noise-row:hover {
    background: var(--rv-surface-soft);
  }
  .noise-kind {
    display: inline-block;
    padding: 1px 6px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-faint);
    font: 10px var(--rv-mono);
  }
  @media (max-width: 760px) {
    .files-view {
      padding: 28px 16px 56px;
    }
    h1 {
      font-size: 30px;
    }
    .viewed-count {
      margin-left: 0;
    }
    .matrix {
      border: 0;
      border-spacing: 0;
      background: transparent;
    }
    .matrix thead {
      display: none;
    }
    .matrix,
    .matrix tbody,
    .matrix tr,
    .matrix td {
      display: block;
      width: auto;
    }
    .matrix td {
      padding: 3px 10px;
      border: 0;
    }
    .matrix-row {
      margin-bottom: 8px;
      padding: 8px 2px;
      border: 1px solid var(--rv-line);
      border-radius: var(--rv-radius);
      background: var(--rv-surface);
      overflow-wrap: anywhere;
    }
    .matrix-row.selected {
      border-color: var(--rv-accent);
    }
    .matrix td[data-label]::before {
      content: attr(data-label);
      display: block;
      color: var(--rv-faint);
      font: 600 9px var(--rv-mono);
      letter-spacing: 0.08em;
      text-transform: uppercase;
    }
    .path-link {
      display: block;
      flex-wrap: wrap;
      overflow-wrap: anywhere;
    }
    .dir {
      display: block;
      white-space: normal;
    }
    .functions-col {
      white-space: normal;
    }
    .noise-table,
    .noise-table tbody,
    .noise-table tr,
    .noise-table td {
      display: block;
      width: auto;
    }
    .noise-table thead {
      display: none;
    }
    .noise-table td {
      padding: 3px 6px;
      border: 0;
    }
    .noise-row {
      margin-bottom: 6px;
      padding: 6px 2px;
      border: 1px solid var(--rv-line);
      border-radius: var(--rv-radius);
      background: var(--rv-surface);
      overflow-wrap: anywhere;
    }
    .noise-table td[data-label]::before {
      content: attr(data-label);
      display: block;
      color: var(--rv-faint);
      font: 600 9px var(--rv-mono);
      letter-spacing: 0.08em;
      text-transform: uppercase;
    }
    .tree-row {
      overflow-wrap: anywhere;
    }
  }
</style>
