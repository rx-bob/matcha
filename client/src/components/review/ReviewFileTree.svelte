<script lang="ts">
  import type { DiffFileSummary } from "../../lib/reviewTypes.ts";

  export let files: DiffFileSummary[] = [];
  export let counts: Record<string, number> = {};
  export let viewedFiles: Record<string, boolean> = {};
  export let selectedPath = "";
  export let onlyWithFindings = false;
  export let search = "";
  export let totalViewed = 0;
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
</script>

<section class="file-tree" aria-label="Changed files">
  <div class="tree-heading">
    <strong>Files</strong><span>{totalViewed} / {files.length} viewed</span>
  </div>
  <input
    type="search"
    placeholder="Find file"
    aria-label="Search changed files"
    bind:value={search}
    oninput={(event) =>
      onSearchChange((event.currentTarget as HTMLInputElement).value)}
  />
  <label class="filter">
    <input
      type="checkbox"
      bind:checked={onlyWithFindings}
      onchange={(event) =>
        onOnlyWithFindingsChange(
          (event.currentTarget as HTMLInputElement).checked,
        )}
    /> Only files with findings
  </label>
  <div class="tree-scroll">{@render children(tree)}</div>
</section>

{#snippet children(directory: Directory)}
  <ul>
    {#each [...directory.directories.values()] as child (child.name)}
      <li class="directory">
        <details open>
          <summary>{child.name}</summary>
          {@render children(child)}
        </details>
      </li>
    {/each}
    {#each directory.files as file (displayPath(file))}
      {@const path = displayPath(file)}
      {@const count = counts[path] ?? counts[file.oldPath] ?? 0}
      <li>
        <button
          type="button"
          class:selected={selectedPath === path}
          class="file-row"
          onclick={() => onSelect(path)}
        >
          <span class="file-name" title={path}>{path.split("/").at(-1)}</span>
          <span class="file-stats">
            <i>+{file.additions}</i><b>−{file.deletions}</b>
          </span>
          {#if count}<span class="finding-count">{count}</span>{/if}
        </button>
        <label class="viewed" title="Mark file viewed">
          <input
            type="checkbox"
            checked={Boolean(viewedFiles[path] ?? viewedFiles[file.oldPath])}
            onchange={(event) =>
              onViewedChange(
                path,
                (event.currentTarget as HTMLInputElement).checked,
              )}
          /><span>Viewed</span>
        </label>
      </li>
    {/each}
  </ul>
{/snippet}

<style>
  .file-tree {
    font: 12px system-ui;
    color: var(--review-ink, #252822);
  }
  .tree-heading {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin: 0 0 9px;
  }
  .tree-heading span {
    font-size: 10px;
    color: #777d75;
  }
  .file-tree input[type="search"] {
    box-sizing: border-box;
    width: 100%;
    padding: 7px 9px;
    border: 1px solid #dddcd5;
    border-radius: 6px;
    background: #fff;
    font: inherit;
  }
  .filter {
    display: flex;
    gap: 6px;
    align-items: center;
    padding: 10px 0;
    color: #5d625d;
    font-size: 11px;
  }
  .tree-scroll {
    max-height: 33vh;
    overflow: auto;
  }
  ul {
    list-style: none;
    padding: 0;
    margin: 0;
  }
  ul ul {
    padding-left: 10px;
  }
  .directory {
    display: block;
  }
  summary {
    cursor: pointer;
    padding: 4px;
    font-weight: 600;
  }
  li:not(.directory) {
    position: relative;
    display: flex;
    align-items: center;
  }
  .file-row {
    min-width: 0;
    flex: 1;
    display: flex;
    align-items: center;
    gap: 6px;
    text-align: left;
    border: 0;
    background: transparent;
    padding: 6px 4px;
    font: inherit;
    color: inherit;
    border-radius: 5px;
    cursor: pointer;
  }
  .file-row:hover,
  .file-row.selected {
    background: #e9eee5;
  }
  .file-name {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    flex: 1;
  }
  .file-stats {
    display: flex;
    gap: 3px;
    font:
      10px ui-monospace,
      monospace;
  }
  .file-stats i {
    color: #31804e;
    font-style: normal;
  }
  .file-stats b {
    color: #a84a49;
    font-weight: 500;
  }
  .finding-count {
    background: #eee9d8;
    border-radius: 99px;
    padding: 2px 6px;
    font-size: 10px;
  }
  .viewed {
    display: flex;
    align-items: center;
    gap: 2px;
    color: #848980;
    font-size: 9px;
  }
  .viewed input {
    margin: 0;
  }
</style>
