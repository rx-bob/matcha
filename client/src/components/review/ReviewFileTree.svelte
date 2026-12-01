<script lang="ts">
  import { ChevronRight, File, Search } from "@lucide/svelte";
  import type { DiffFileSummary } from "../../lib/reviewTypes.ts";

  export let files: DiffFileSummary[] = [];
  export let counts: Record<string, number> = {};
  export let viewedFiles: Record<string, boolean> = {};
  export let selectedPath = "";
  export let onlyWithFindings = false;
  export let search = "";
  export let totalViewed = 0;
  export let totalFiles: number | undefined = undefined;
  export let onSelect: (file: string) => void = () => {};
  export let onViewedChange: (file: string, viewed: boolean) => void = () => {};
  export let onOnlyWithFindingsChange: (value: boolean) => void = () => {};
  export let onSearchChange: (value: string) => void = () => {};

  type Directory = { name: string; directories: Map<string, Directory>; files: DiffFileSummary[] };
  const displayPath = (file: DiffFileSummary) => file.newPath || file.oldPath;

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

  $: tree = buildTree(files);
  $: fileCount = totalFiles ?? files.length;
</script>

<section class="file-tree" aria-label="Changed files">
  <div class="tree-heading">
    <strong>Changed Files</strong><span>{totalViewed} / {fileCount} viewed</span>
  </div>
  <progress aria-label="Files viewed" value={totalViewed} max={Math.max(fileCount, 1)}></progress>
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
  <div class="tree-scroll">{@render children(tree, 0)}</div>
</section>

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
      <li class="file-entry" style:padding-inline-start={`${indent}px`}>
        <button
          type="button"
          class:selected={selectedPath === path}
          class="file-row"
          aria-current={selectedPath === path ? "true" : undefined}
          title={path}
          onclick={() => onSelect(path)}
        >
          <File size={12} strokeWidth={1.75} aria-hidden="true" />
          <span class="file-name">{path.split("/").at(-1)}</span>
          <span class="file-stats">
            <i>+{file.additions}</i><b>−{file.deletions}</b>
          </span>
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
    align-items: baseline;
    gap: 6px;
    margin-bottom: 6px;
  }
  .tree-heading strong {
    color: var(--rv-text);
    font: 500 17px var(--rv-display);
  }
  .tree-heading span {
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  progress {
    appearance: none;
    flex: 0 0 4px;
    width: 100%;
    height: 4px;
    border: 0;
    border-radius: var(--rv-radius);
    overflow: hidden;
    background: var(--rv-line);
    color: var(--rv-accent);
    margin-bottom: 10px;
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
  .file-name {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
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
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    border-radius: 9px 2px;
    padding: 2px 4px;
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .viewed {
    display: grid;
    place-items: center;
    padding: 0 3px;
    cursor: pointer;
  }
</style>
