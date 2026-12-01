<script lang="ts">
  import { tick } from "svelte";
  import { ChevronDown, ChevronUp, ListCollapse, ListTree, PanelRight, ScanLine } from "@lucide/svelte";
  import mascot from "../../assets/mascot.svg?inline";
  import { createFindingThread, loadAgentPreference, loadThreads, saveThreads } from "./lib/reviewThreads.ts";
  import type { FindingThread, ReviewThreads } from "./lib/reviewThreads.ts";
  import type { BackendCatalogEntry, NavSide } from "./lib/reviewNav.ts";
  import type { FindingTriageStatus } from "./lib/reviewTriage.ts";
  import type {
    ReviewDocument,
    ReviewFinding,
    ReviewMode,
    ReviewFileDiff,
  } from "./lib/reviewTypes.ts";
  import { parseReviewData, parsePatchReviewFiles } from "./lib/reviewTypes.ts";
  import {
    activeFindings,
    filterReviewFiles,
    nextFinding,
    prevFinding,
  } from "./lib/reviewState.ts";
  import {
    loadTriage,
    saveTriage,
    setFileViewed,
    setFindingStatus,
  } from "./lib/reviewTriage.ts";
  import { createReviewApi, reviewArtifactFromPath } from "./lib/reviewNav.ts";
  import CopyDialog from "./components/dialogs/CopyDialog.svelte";
  import PersonaMenu from "./components/review/PersonaMenu.svelte";
  import FindingsRail from "./components/review/FindingsRail.svelte";
  import ReviewFileTree from "./components/review/ReviewFileTree.svelte";
  import PierreDiffView from "./components/review/PierreDiffView.svelte";
  import SourceDrawer from "./components/review/SourceDrawer.svelte";

  export let review: unknown;

  let data: ReviewDocument;
  let loadError = "";
  try {
    data = parseReviewData(review);
  } catch (error) {
    loadError =
      error instanceof Error ? error.message : "Invalid review document";
  }
  let mode: ReviewMode = "clean";
  let diffStyle: "split" | "unified" = "unified";
  let files: ReviewFileDiff[] = [];
  let triage = data
    ? loadTriage(data.id)
    : { viewedFiles: {}, findingStatus: {} };
  let onlyWithFindings = false;
  let search = "";
  let selectedPath = "";
  let currentFindingId: string | null = null;
  let showDismissed = false;
  let inspectMode = false;
  let drawerOpen = false;
  let drawer: SourceDrawer;
  let filesOpen = false;
  let inspectorOpen = !window.matchMedia("(max-width: 760px)").matches;
  let threads: ReviewThreads = Object.create(null);
  if (data) {
    for (const [id, thread] of Object.entries(loadThreads(data.id))) {
      threads[id] = { ...thread, open: false };
    }
  }
  let catalog: BackendCatalogEntry[] = [];
  let catalogRequested = false;
  $: threadIds = mode === "clean" ? [] : Object.keys(threads).filter((id) => {
    const thread = threads[id];
    return thread.open || thread.collapsed;
  });
  $: allCollapsed = threadIds.length > 0 && threadIds.every((id) => threads[id]?.collapsed);

  $: if (data && !files.length && data.diff.rawPatch) {
    try {
      files = parsePatchReviewFiles(data.diff.rawPatch, data.diff.files);
    } catch {
      files = [];
    }
  }
  $: findings = data ? activeFindings(data.reviews, mode) : [];
  $: visibleFindings = findings.filter(
    (finding) => showDismissed || triage.findingStatus[finding.id] !== "dismissed",
  );
  $: activeCounts = countActiveFiles(findings, triage.findingStatus);

  function countActiveFiles(items: ReviewFinding[], statuses: Record<string, FindingTriageStatus>) {
    const counts: Record<string, number> = Object.create(null);
    for (const finding of items) {
      const path = finding.anchor?.file;
      if (path && statuses[finding.id] !== "dismissed") counts[path] = (counts[path] ?? 0) + 1;
    }
    return counts;
  }
  $: filteredSummaries = filterReviewFiles(data?.diff.files ?? [], activeCounts, { onlyWithFindings, search });
  $: visiblePaths = new Set(filteredSummaries.map((summary) => summary.newPath || summary.oldPath));
  $: visibleFiles = files.filter((file) => visiblePaths.has(file.path));
  $: diffPaths = new Set(files.flatMap((file) => [file.path, file.summary.oldPath]).filter(Boolean));
  $: viewedCount = (data?.diff.files ?? []).filter((file) => triage.viewedFiles[file.newPath || file.oldPath] ?? triage.viewedFiles[file.oldPath]).length;
  $: findingsByFile = findings.reduce<Record<string, ReviewFinding[]>>((groups, finding) => {
    if (finding.anchor) (groups[finding.anchor.file] ??= []).push(finding);
    return groups;
  }, Object.create(null));
  $: api = createReviewApi(
    typeof window === "undefined"
      ? null
      : reviewArtifactFromPath(window.location.pathname),
  );
  $: sourceLabel = data?.source.prUrl
    ? `PR #${data.source.prNumber ?? ""}`
    : `${data?.source.baseRef ?? ""} → ${data?.source.headRef ?? ""}`;

  function persist() {
    if (data) saveTriage(data.id, triage);
  }

  function setViewed(file: string, viewed: boolean) {
    triage = setFileViewed(triage, file, viewed);
    persist();
  }

  function updateThread(id: string, patch: Partial<FindingThread>) {
    let thread = threads[id];
    if (!thread) {
      const { backend, model } = loadAgentPreference();
      thread = { ...createFindingThread(id, backend, model), open: false };
    }
    threads[id] = { ...thread, ...patch };
    saveThreads(data.id, threads);
  }

  function openThread(id: string) {
    updateThread(id, { open: true, collapsed: false });
    void loadBackendCatalog();
  }

  async function loadBackendCatalog() {
    if (!api.online || catalogRequested) return;
    catalogRequested = true;
    const result = await api.fetchBackends();
    if (result.available) catalog = result.backends;
    else catalogRequested = false;
  }

  function collapseThread(id: string) {
    if (threads[id]?.collapsed) {
      if (threads[id].messages.length || threads[id].open) openThread(id);
      else updateThread(id, { collapsed: false });
    } else {
      updateThread(id, { collapsed: true });
    }
  }

  function toggleAllThreads() {
    const collapsed = !allCollapsed;
    for (const id of threadIds) {
      const thread = threads[id];
      threads[id] = { ...thread, collapsed, open: thread.open || (!collapsed && thread.messages.length > 0) };
    }
    saveThreads(data.id, threads);
    if (!collapsed && threadIds.some((id) => threads[id].open)) void loadBackendCatalog();
  }

  function setStatus(id: string, status: FindingTriageStatus | null) {
    triage = setFindingStatus(triage, id, status);
    if (status === "resolved") updateThread(id, { collapsed: true });
    persist();
  }

  let revealSequence = 0;

  function selectFile(path: string) {
    selectedPath = path;
    filesOpen = false;
    revealSequence += 1;
    document
      .getElementById(`diff-${encodeURIComponent(path)}`)
      ?.scrollIntoView({ behavior: "smooth", block: "start" });
  }

  function diffRendered(path: string) {
    const finding = findings.find((item) => item.id === currentFindingId);
    if (!finding || selectedPath !== path) return;
    const card = document.getElementById(`diff-${encodeURIComponent(path)}`);
    card
      ?.querySelector(`[data-finding-id="${CSS.escape(finding.id)}"]`)
      ?.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  async function jumpToFinding(finding: ReviewFinding, closeInspector = false) {
    currentFindingId = finding.id;
    const path = finding.anchor?.file;
    const file = path ? files.find((item) => item.path === path || item.summary.oldPath === path) : undefined;
    if (!file) {
      inspectorOpen = true;
      await tick();
      document.querySelector(`#review-inspector [data-finding-id="${CSS.escape(finding.id)}"]`)
        ?.scrollIntoView({ behavior: "smooth", block: "nearest" });
      return;
    }
    if (closeInspector && window.matchMedia("(max-width: 760px)").matches) inspectorOpen = false;
    if (!visiblePaths.has(file.path)) {
      search = "";
      onlyWithFindings = false;
      await tick();
    }
    selectFile(file.path);
    await tick();
    requestAnimationFrame(() => diffRendered(file.path));
  }

  function openLocation(location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
    side?: NavSide;
  }) {
    drawerOpen = true;
    void tick().then(() => drawer?.openLocation(location));
  }

  function symbolClick(
    path: string,
    line: number,
    col: number,
    side: NavSide = "head",
  ) {
    drawerOpen = true;
    void tick().then(() => drawer?.openSymbol(path, line, col, side));
  }

  function stepFinding(direction: "next" | "prev") {
    const finding =
      direction === "next"
        ? nextFinding(visibleFindings, currentFindingId)
        : prevFinding(visibleFindings, currentFindingId);
    if (finding) void jumpToFinding(finding);
  }

  function onKeydown(event: KeyboardEvent) {
    const target = event.target as HTMLElement | null;
    if (event.key === "Escape" && filesOpen) {
      filesOpen = false;
      document.querySelector<HTMLButtonElement>(".files-toggle")?.focus();
      return;
    }
    if (event.defaultPrevented || !data || !target || target.isContentEditable || target.closest("input,textarea,select,button,[contenteditable=true]")) return;
    if (event.key === "Escape") {
      if (drawerOpen) return;
      if (currentFindingId && threads[currentFindingId]?.open && !threads[currentFindingId].collapsed) {
        updateThread(currentFindingId, { collapsed: true });
      } else {
        mode = "clean";
      }
      return;
    }
    if (event.key.toLowerCase() === "j") {
      event.preventDefault();
      stepFinding("next");
      return;
    }
    if (event.key.toLowerCase() === "k") {
      event.preventDefault();
      stepFinding("prev");
      return;
    }
    if (event.key === "0") {
      mode = "clean";
      return;
    }
    if (/^[1-9]$/.test(event.key)) {
      const review = data.reviews[Number(event.key) - 1];
      if (review) mode = review.personaId;
    }
  }

  function visibleDiffFindings(file: ReviewFileDiff, groups: typeof findingsByFile): ReviewFinding[] {
    const oldPath = file.summary.oldPath;
    return [...(groups[file.path] ?? []), ...(oldPath && oldPath !== file.path ? groups[oldPath] ?? [] : [])];
  }
</script>

<svelte:window onkeydown={onKeydown} />

{#if loadError || !data}
  <main class="review-error">
    <h1>Review could not be loaded</h1>
    <p>{loadError || "Review document is missing."}</p>
  </main>
{:else}
  <main class="review-app">
    {#if filesOpen}
      <button class="rail-backdrop" type="button" aria-label="Close changed files" onclick={() => (filesOpen = false)}></button>
    {/if}
    <aside class="review-sidebar" class:files-open={filesOpen} id="review-files" aria-label="Review navigation">
      <div class="brand">
        <img src={mascot} alt="" width="32" height="32" />
        <span class="wordmark">Matcha</span>
        <span class="review-badge">review</span>
        <span class="project" title={data.project}>{data.project}</span>
      </div>
      <PersonaMenu
        reviews={data.reviews}
        {mode}
        onSelect={(selected) => {
          mode = selected;
          currentFindingId = null;
        }}
      />
      <ReviewFileTree
        files={filteredSummaries}
        counts={activeCounts}
        viewedFiles={triage.viewedFiles}
        {selectedPath}
        {onlyWithFindings}
        {search}
        totalViewed={viewedCount}
        totalFiles={data.diff.files.length}
        onSelect={selectFile}
        onViewedChange={setViewed}
        onOnlyWithFindingsChange={(value) => (onlyWithFindings = value)}
        onSearchChange={(value) => (search = value)}
      />
    </aside>
    <div class="review-workspace">
      <header class="review-header">
        <button class="files-toggle icon-button" type="button" aria-label="Changed files" aria-expanded={filesOpen} aria-controls="review-files" onclick={() => (filesOpen = !filesOpen)}>
          <ListTree size={17} strokeWidth={1.75} />
        </button>
        <div class="review-heading">
          <h1 title={data.title}>{data.title}</h1>
          {#if data.source.prUrl && /^https?:\/\//i.test(data.source.prUrl)}
            <a class="source-ref" href={data.source.prUrl}>{sourceLabel} · {data.diff.files.length} files</a>
          {:else}
            <span class="source-ref" title={sourceLabel}>{sourceLabel} · {data.diff.files.length} files</span>
          {/if}
        </div>
        <div class="header-actions">
          <div class="segmented" role="group" aria-label="Diff view">
            <button type="button" aria-pressed={diffStyle === "unified"} onclick={() => (diffStyle = "unified")}>Unified</button>
            <button type="button" aria-pressed={diffStyle === "split"} onclick={() => (diffStyle = "split")}>Split</button>
          </div>
          <button
            class="icon-button"
            type="button"
            title={api.navAvailable ? "Inspect symbols" : "Embed SCIP navigation or run matcha serve to inspect symbols"}
            aria-label="Inspect symbols"
            aria-pressed={inspectMode}
            disabled={!api.navAvailable}
            onclick={() => (inspectMode = !inspectMode)}
          >
            <ScanLine size={16} strokeWidth={1.75} /><span class="action-label">Inspect symbols</span>
          </button>
          {#if visibleFindings.length}
            <div class="stepper" role="group" aria-label="Navigate findings">
              <button class="icon-button" type="button" title="Previous finding (K)" aria-label="Previous finding" onclick={() => stepFinding("prev")}><ChevronUp size={16} strokeWidth={1.75} /></button>
              <button class="icon-button" type="button" title="Next finding (J)" aria-label="Next finding" onclick={() => stepFinding("next")}><ChevronDown size={16} strokeWidth={1.75} /></button>
            </div>
          {/if}
          {#if threadIds.length}
            <button class="icon-button" type="button" title={allCollapsed ? "Expand all threads" : "Collapse all threads"} aria-label={allCollapsed ? "Expand all threads" : "Collapse all threads"} onclick={toggleAllThreads}>
              <ListCollapse size={16} strokeWidth={1.75} /><span class="action-label">{allCollapsed ? "Expand all threads" : "Collapse all threads"}</span>
            </button>
          {/if}
          <button class="icon-button" type="button" title="Findings inspector" aria-label="Findings inspector" aria-expanded={inspectorOpen} aria-controls="review-inspector" onclick={() => (inspectorOpen = !inspectorOpen)}>
            <PanelRight size={17} strokeWidth={1.75} />
          </button>
        </div>
      </header>
      {#if !api.online}
        <div class="offline-banner">
          {#if api.embedded}
            Offline review — embedded code navigation is active; run matcha serve for full-repo fallback and agent discussion.
          {:else}
            Serve with matcha serve for live source navigation and agent discussion.
          {/if}
        </div>
      {/if}
      <div class="review-layout">
        <section class="diff-column" aria-label="Changed code">
          {#if !visibleFiles.length}<div class="empty-diff">No changed files match this filter.</div>{/if}
          {#each visibleFiles as file (file.path)}
            <PierreDiffView
              {file}
              findings={visibleDiffFindings(file, findingsByFile)}
              {diffStyle}
              allMode={mode === "all"}
              {inspectMode}
              reveal={selectedPath === file.path ? revealSequence : 0}
              onRendered={diffRendered}
              viewed={Boolean(triage.viewedFiles[file.path] ?? triage.viewedFiles[file.summary.oldPath])}
              statuses={triage.findingStatus}
              {showDismissed}
              {threads}
              {api}
              {catalog}
              onDiscuss={(finding) => openThread(finding.id)}
              onCollapse={(finding) => updateThread(finding.id, { collapsed: true })}
              onExpand={(finding) => collapseThread(finding.id)}
              onThreadChange={(finding, patch) => updateThread(finding.id, patch)}
              onViewedChange={setViewed}
              onOpenLocation={openLocation}
              onSymbolClick={(path, line, col, kind) => symbolClick(path, line, col, kind === "old" ? "base" : "head")}
              onStatusChange={setStatus}
            />
          {/each}
        </section>
        <aside class="review-inspector" id="review-inspector" aria-label="Findings and reviewer summaries" hidden={!inspectorOpen}>
          <FindingsRail
            {mode}
            reviews={data.reviews}
            {findings}
            {diffPaths}
            {showDismissed}
            currentId={currentFindingId}
            statuses={triage.findingStatus}
            {threads}
            {api}
            {catalog}
            onJump={(finding) => {
              if (threads[finding.id]?.collapsed) collapseThread(finding.id);
              else openThread(finding.id);
              void jumpToFinding(finding, true);
            }}
            onDiscuss={(finding) => {
              openThread(finding.id);
              void jumpToFinding(finding, true);
            }}
            onCollapse={(id) => updateThread(id, { collapsed: true })}
            onExpand={collapseThread}
            onThreadChange={updateThread}
            onOpenLocation={openLocation}
            onStatusChange={setStatus}
            onShowDismissedChange={(value) => (showDismissed = value)}
          />
        </aside>
        {#if drawerOpen}
          <SourceDrawer
            bind:this={drawer}
            open={drawerOpen}
            {api}
            {inspectMode}
            onClose={() => (drawerOpen = false)}
            onSymbolClick={(path, line, col, side) => symbolClick(path, line, col, side)}
          />
        {/if}
      </div>
    </div>
    <CopyDialog />
    <div id="toast" class="review-toast" hidden aria-live="polite" role="status"></div>
  </main>
{/if}

<style>
  .review-app {
    position: fixed;
    inset: 0;
    display: grid;
    grid-template-columns: 256px minmax(0, 1fr);
    overflow: hidden;
    background: var(--rv-bg);
  }
  .review-sidebar {
    display: flex;
    min-height: 0;
    flex-direction: column;
    gap: 17px;
    padding: 14px 10px 8px;
    border-right: 1px solid var(--rv-line);
    color: var(--rv-rail-text);
    background: var(--rv-rail);
  }
  .brand {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 4px 8px;
    padding: 0 5px;
  }
  .wordmark {
    font: 25px/1 var(--rv-display);
    color: var(--rv-text);
    letter-spacing: -.035em;
  }
  .review-badge {
    padding: 2px 7px;
    border-radius: 9px 2px;
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    font: 600 12px var(--rv-sans);
  }
  .project {
    flex-basis: 100%;
    margin-left: 40px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font: 11px var(--rv-mono);
  }
  .review-workspace {
    display: flex;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
  }
  .review-header {
    display: flex;
    flex: 0 0 56px;
    align-items: center;
    gap: 12px;
    min-width: 0;
    padding: 0 14px;
    border-bottom: 1px solid var(--rv-line);
    background: var(--rv-surface);
    z-index: 3;
  }
  .review-heading {
    flex: 1;
    display: flex;
    align-items: center;
    gap: 12px;
    min-width: 0;
  }
  h1 {
    margin: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    font: 23px/1.18 var(--rv-display);
    letter-spacing: -.025em;
  }
  .source-ref {
    max-width: 40%;
    padding: 4px 6px;
    border-radius: var(--rv-radius);
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    color: var(--rv-accent);
    background: var(--rv-surface-soft);
    font: 10px var(--rv-mono);
  }
  .header-actions, .stepper, .segmented {
    display: flex;
    align-items: center;
    gap: 3px;
  }
  .header-actions { gap: 7px; }
  .segmented {
    gap: 0;
    padding: 2px;
    background: var(--rv-surface-soft);
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
  }
  .review-header button {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    gap: 5px;
    min-height: 30px;
    padding: 3px 7px;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    color: var(--rv-text);
    background: transparent;
    font: 600 12px var(--rv-sans);
    white-space: nowrap;
    cursor: pointer;
  }
  .review-header button:enabled:hover, .review-header button[aria-pressed="true"], .review-header button[aria-expanded="true"] {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .review-header button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  .segmented button[aria-pressed="true"] {
    border-color: var(--rv-line);
    background: var(--rv-surface);
  }
  .review-header .files-toggle, .rail-backdrop { display: none; }
  .offline-banner {
    padding: 4px 14px;
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    font-size: 12px;
  }
  .review-layout {
    position: relative;
    flex: 1;
    display: flex;
    min-height: 0;
    min-width: 0;
  }
  .diff-column {
    flex: 1;
    min-width: 0;
    padding: 14px clamp(8px, 1.4vw, 24px) 40px;
    overflow: auto;
    overscroll-behavior: contain;
  }
  .review-inspector {
    flex: 0 0 340px;
    width: 340px;
    min-width: 0;
    overflow: auto;
    overscroll-behavior: contain;
    border-left: 1px solid var(--rv-line);
    border-top: 4px double var(--rv-rule);
    background: var(--rv-surface);
  }
  .empty-diff {
    margin: 12vh auto;
    text-align: center;
    color: var(--rv-muted);
    font-size: 14px;
  }
  .review-error {
    max-width: 650px;
    margin: 12vh auto;
    padding: 24px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
  }
  .review-error h1 { white-space: normal; }
  .review-toast {
    position: fixed;
    bottom: 20px;
    left: 50%;
    z-index: 30;
    transform: translateX(-50%);
    padding: 9px 14px;
    border-radius: var(--rv-radius);
    background: var(--rv-text);
    color: var(--rv-surface);
    font-size: 13px;
    box-shadow: var(--rv-shadow);
  }
  .review-toast[hidden] { display: none; }
  .review-app :global(.copy-dialog) {
    width: min(500px, calc(100vw - 24px));
    padding: 16px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    color: var(--rv-text);
    background: var(--rv-surface);
    box-shadow: var(--rv-shadow);
  }
  .review-app :global(.copy-dialog::backdrop) { background: #203c2d45; }
  .review-app :global(.copy-dialog h2) { margin: 0; font: 22px var(--rv-display); }
  .review-app :global(.copy-dialog textarea) {
    display: block;
    width: 100%;
    min-height: 135px;
    margin-bottom: 9px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    padding: 8px;
    color: var(--rv-text);
    background: var(--rv-bg);
    font: 12px var(--rv-mono);
  }
  .review-app :global(.copy-dialog button) {
    border: 1px solid var(--rv-accent);
    border-radius: var(--rv-radius);
    padding: 4px 10px;
    color: var(--rv-surface);
    background: var(--rv-accent);
    font: inherit;
    cursor: pointer;
  }
  @media (max-width: 1250px) {
    .action-label { display: none; }
  }
  @media (max-width: 1024px) {
    .review-app { grid-template-columns: minmax(0, 1fr); }
    .review-sidebar {
      position: absolute;
      z-index: 12;
      inset: 0 auto 0 0;
      width: 256px;
      max-width: 85vw;
      visibility: hidden;
      transform: translateX(-100%);
      transition: transform 180ms ease, visibility 180ms;
    }
    .review-sidebar.files-open { visibility: visible; transform: translateX(0); }
    .review-header .files-toggle { display: inline-flex; }
    .rail-backdrop {
      display: block;
      position: absolute;
      inset: 0;
      z-index: 11;
      border: 0;
      background: #203c2d45;
    }
  }
  @media (max-width: 760px) {
    .review-inspector {
      position: absolute;
      inset: 0 0 0 auto;
      z-index: 5;
      width: min(340px, 90vw);
      box-shadow: var(--rv-shadow);
    }
    .review-header { gap: 4px; padding-inline: 6px; }
    .header-actions { gap: 2px; }
    .review-heading { display: block; }
    .review-heading h1 { font-size: 18px; }
    .source-ref { display: block; max-width: 100%; padding: 0; background: transparent; }
    .review-header button { padding-inline: 4px; }
    .stepper { gap: 0; }
  }
</style>
