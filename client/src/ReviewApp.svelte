<script lang="ts">
  import { onMount, tick } from "svelte";
  import {
    Activity,
    ChevronDown,
    ChevronUp,
    Eye,
    EyeOff,
    FileDiff,
    Files,
    LayoutGrid,
    ListCollapse,
    ListTree,
    ScanLine,
    X,
  } from "@lucide/svelte";
  import mascot from "../../assets/mascot.svg?inline";
  import { createFindingThread, loadAgentPreference, loadThreads, saveThreads } from "./lib/reviewThreads.ts";
  import type { FindingThread, ReviewThreads } from "./lib/reviewThreads.ts";
  import type { BackendCatalogEntry, NavSide } from "./lib/reviewNav.ts";
  import type { FindingTriageStatus } from "./lib/reviewTriage.ts";
  import type {
    FileSignals,
    ReviewDocument,
    ReviewFinding,
    ReviewMode,
    ReviewFileDiff,
    ReviewSignalCategory,
  } from "./lib/reviewTypes.ts";
  import { findingKey, parseReviewData, parsePatchReviewFiles } from "./lib/reviewTypes.ts";
  import {
    activeFindings,
    defaultReviewView,
    filterReviewFiles,
    filterUnifiedItems,
    nextFinding,
    parseReviewHash,
    prevFinding,
    serializeReviewHash,
    unifiedReviewItems,
    unifiedSteppingPool,
  } from "./lib/reviewState.ts";
  import type { ReviewRoute, ReviewSourceFilter, ReviewViewId } from "./lib/reviewState.ts";
  import { fileSignalsMap, orderFilesForMode, orderReviewFileDiffs, signalItemsForPath } from "./lib/reviewSignals.ts";
  import type { ReviewSortMode } from "./lib/reviewSignals.ts";
  import {
    loadTriage,
    saveTriage,
    setFileViewed,
    setFindingStatus,
  } from "./lib/reviewTriage.ts";
  import { createReviewApi, reviewArtifactFromPath } from "./lib/reviewNav.ts";
  import CopyDialog from "./components/dialogs/CopyDialog.svelte";
  import PersonaMenu from "./components/review/PersonaMenu.svelte";
  import ReviewFileTree from "./components/review/ReviewFileTree.svelte";
  import ReviewOverview from "./components/review/ReviewOverview.svelte";
  import ReviewSignalsView from "./components/review/ReviewSignalsView.svelte";
  import ReviewFilesView from "./components/review/ReviewFilesView.svelte";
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
  let selectedLine = 0;
  let currentItemId: string | null = null;
  let showDismissed = false;
  let inspectMode = false;
  let drawerOpen = false;
  let drawer: SourceDrawer;
  let filesOpen = false;
  let sortMode: ReviewSortMode = data?.signals?.files.length ? "risk" : "tree";
  let routeNotice = "";
  let threads: ReviewThreads = Object.create(null);
  if (data) {
    for (const [id, thread] of Object.entries(loadThreads(data.id))) {
      threads[id] = { ...thread, open: false };
    }
  }
  let catalog: BackendCatalogEntry[] = [];
  let catalogRequested = false;

  const initialRoute = parseReviewHash(
    typeof location === "undefined" ? "" : location.hash,
    defaultReviewView(Boolean(data?.signals)),
  );
  let route: ReviewRoute = initialRoute;
  let view: ReviewViewId = initialRoute.view;
  let signalCategory: ReviewSignalCategory | null = initialRoute.category;
  let workbenchSource: ReviewSourceFilter = "all";
  let lastAppliedHash = typeof location === "undefined" ? "" : location.hash;

  $: signals = data?.signals ?? null;
  $: signalsMap = fileSignalsMap(signals);
  $: hasReviews = Boolean(data?.reviews.length);
  $: activeSignalCount = (signals?.items ?? []).filter(
    (item) => triage.findingStatus[item.id] !== "dismissed",
  ).length;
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
  $: unifiedItems = unifiedReviewItems(signals, findings);
  $: activeItems = filterUnifiedItems(unifiedItems, {
    statuses: triage.findingStatus,
    showDismissed,
  });
  $: dismissedCount = unifiedItems.filter(
    (item) => triage.findingStatus[item.id] === "dismissed",
  ).length;
  $: if (!hasReviews && workbenchSource !== "all") workbenchSource = "all";
  $: workbenchFindings = data ? activeFindings(data.reviews, "all") : [];
  $: workbenchActive = unifiedSteppingPool(signals, workbenchFindings, {
    source: workbenchSource,
    category: signalCategory,
    statuses: triage.findingStatus,
    showDismissed,
  });
  $: navigablePaths = files.length
    ? new Set(files.flatMap((file) => [file.path, file.summary.oldPath]).filter(Boolean))
    : new Set((data?.diff.files ?? []).flatMap((file) => [file.newPath, file.oldPath]).filter(Boolean));
  $: inlineDiffPaths = new Set(
    files.flatMap((file) => [file.path, file.summary.oldPath]).filter(Boolean),
  );
  $: diffStepPool = unifiedSteppingPool(signals, findings, {
    statuses: triage.findingStatus,
    showDismissed,
    anchorPaths: navigablePaths,
  });
  $: activeCounts = countActiveFiles(findings, triage.findingStatus);

  function countActiveFiles(items: ReviewFinding[], statuses: Record<string, FindingTriageStatus>) {
    const counts: Record<string, number> = Object.create(null);
    for (const finding of items) {
      const path = finding.anchor?.file;
      if (path && statuses[findingKey(finding)] !== "dismissed") counts[path] = (counts[path] ?? 0) + 1;
    }
    return counts;
  }

  $: signalCounts = (signals?.items ?? []).reduce<Record<string, number>>((counts, item) => {
    const path = item.anchor?.file;
    if (path && triage.findingStatus[item.id] !== "dismissed") counts[path] = (counts[path] ?? 0) + 1;
    return counts;
  }, Object.create(null));
  $: railCounts = Object.entries(signalCounts).reduce<Record<string, number>>((counts, [path, count]) => {
    counts[path] = (counts[path] ?? 0) + count;
    return counts;
  }, { ...activeCounts });
  $: signalRecords = Object.fromEntries(signalsMap) as Record<string, FileSignals>;
  $: filteredSummaries = filterReviewFiles(data?.diff.files ?? [], activeCounts, { onlyWithFindings, search });
  $: railFiles = orderFilesForMode(filteredSummaries, signalsMap, sortMode);
  $: visiblePaths = new Set(filteredSummaries.map((summary) => summary.newPath || summary.oldPath));
  $: visibleFiles = orderReviewFileDiffs(
    files.filter((file) => visiblePaths.has(file.path)),
    signalsMap,
    sortMode,
  );
  $: viewedCount = (data?.diff.files ?? []).filter((file) => triage.viewedFiles[file.newPath || file.oldPath] ?? triage.viewedFiles[file.oldPath]).length;
  $: findingsByFile = findings.reduce<Record<string, ReviewFinding[]>>((groups, finding) => {
    if (finding.anchor) (groups[finding.anchor.file] ??= []).push(finding);
    return groups;
  }, Object.create(null));
  $: visibleSignalItems = (signals?.items ?? []).filter(
    (item) => showDismissed || triage.findingStatus[item.id] !== "dismissed",
  );
  $: api = createReviewApi(
    typeof window === "undefined"
      ? null
      : reviewArtifactFromPath(window.location.pathname),
  );
  $: sourceLabel = data?.source.prUrl
    ? `PR #${data.source.prNumber ?? ""}`
    : `${data?.source.baseRef ?? ""} → ${data?.source.headRef ?? ""}`;
  $: sectionTitle = view === "overview" ? "Overview" : view === "signals" ? "Signals" : view === "files" ? "Files" : "Diff";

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
  let pendingFocus = "";
  const settleDelays = [0, 60, 140, 260, 450, 750, 1100, 1600, 2200];

  function findFile(path: string) {
    return files.find((item) => item.path === path || item.summary.oldPath === path);
  }

  function selectFile(path: string, line = 0) {
    selectedPath = path;
    selectedLine = line;
    filesOpen = false;
    revealSequence += 1;
    const hash = serializeReviewHash({ view: "diff", file: path, line, category: null });
    if (typeof location !== "undefined" && location.hash !== hash) {
      history.pushState(null, "", hash);
      lastAppliedHash = hash;
    }
    focusCard(path);
  }

  function focusCard(path: string) {
    pendingFocus = path;
    void tick().then(() => settleCard(path, 0));
  }

  function settleCard(path: string, attempt: number) {
    if (pendingFocus !== path) return;
    const card = document.getElementById(`diff-${encodeURIComponent(path)}`);
    const column = card?.closest(".diff-column");
    if (!card || !column) return;
    const box = card.getBoundingClientRect();
    const columnBox = column.getBoundingClientRect();
    const atTop = Math.abs(box.top - columnBox.top) <= 4;
    const fullyVisible = box.top >= columnBox.top - 4 && box.bottom <= columnBox.bottom - 4;
    if (!atTop && !fullyVisible) card.scrollIntoView({ behavior: "auto", block: "start" });
    const next = settleDelays[attempt + 1];
    if (next === undefined) return;
    setTimeout(() => settleCard(path, attempt + 1), next);
  }

  async function revealFile(path: string, line: number) {
    if (!files.length) await tick();
    const file = findFile(path);
    if (!file) return false;
    if (!visiblePaths.has(file.path)) {
      search = "";
      onlyWithFindings = false;
      await tick();
    }
    selectFile(file.path, line);
    return true;
  }

  function applyRoute(next: ReviewRoute) {
    view = next.view;
    signalCategory = next.view === "signals" ? next.category : null;
    filesOpen = false;
    if (next.view === "diff" && next.file) void revealFile(next.file, next.line);
  }

  function navigate(next: Partial<ReviewRoute>) {
    const full: ReviewRoute = { view: "overview", file: "", line: 0, category: null, ...next };
    const hash = serializeReviewHash(full);
    if (typeof location !== "undefined" && location.hash !== hash) {
      history.pushState(null, "", hash);
      lastAppliedHash = hash;
    }
    applyRoute(full);
  }

  function openFile(path: string, line = 0, category: ReviewSignalCategory | null = null): boolean {
    if (!findFile(path)) {
      routeNotice = `${path} has no inline diff in this review; showing its anchored signals instead.`;
      navigate({ view: "signals", category });
      return false;
    }
    navigate({ view: "diff", file: path, line });
    return true;
  }

  function canonicalizeRoute(next: ReviewRoute) {
    if (typeof location === "undefined") return;
    const hash = serializeReviewHash(next);
    if (location.hash === hash) return;
    history.replaceState(null, "", hash);
    lastAppliedHash = hash;
  }

  function syncFromLocation() {
    if (typeof location === "undefined" || location.hash === lastAppliedHash) return;
    lastAppliedHash = location.hash;
    const next = parseReviewHash(location.hash, defaultReviewView(Boolean(signals)));
    applyRoute(next);
    canonicalizeRoute(next);
  }

  function releaseFocus() {
    pendingFocus = "";
  }

  onMount(() => {
    if (typeof location !== "undefined" && !location.hash) {
      const hash = serializeReviewHash(route);
      history.replaceState(null, "", hash);
      lastAppliedHash = hash;
    }
    applyRoute(route);
    canonicalizeRoute(route);
    window.addEventListener("hashchange", syncFromLocation);
    window.addEventListener("popstate", syncFromLocation);
    window.addEventListener("wheel", releaseFocus, { passive: true });
    window.addEventListener("pointerdown", releaseFocus, { passive: true });
    return () => {
      window.removeEventListener("hashchange", syncFromLocation);
      window.removeEventListener("popstate", syncFromLocation);
      window.removeEventListener("wheel", releaseFocus);
      window.removeEventListener("pointerdown", releaseFocus);
    };
  });

  function diffRendered(path: string) {
    if (pendingFocus) settleCard(pendingFocus, 0);
    if (!currentItemId || selectedPath !== path) return;
    const card = document.getElementById(`diff-${encodeURIComponent(path)}`);
    card
      ?.querySelector(
        `[data-finding-id="${CSS.escape(currentItemId)}"], [data-signal-id="${CSS.escape(currentItemId)}"]`,
      )
      ?.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  async function jumpToItem(item: { id: string; anchor: { file: string; startLine: number } | null }) {
    currentItemId = item.id;
    const path = item.anchor?.file;
    const file = path ? files.find((entry) => entry.path === path || entry.summary.oldPath === path) : undefined;
    if (!file) return;
    if (!visiblePaths.has(file.path)) {
      search = "";
      onlyWithFindings = false;
      await tick();
    }
    selectFile(file.path, item.anchor?.startLine ?? 0);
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

  function stepItem(direction: "next" | "prev") {
    const pool = view === "diff" ? diffStepPool : workbenchActive;
    const item =
      direction === "next"
        ? nextFinding(pool, currentItemId)
        : prevFinding(pool, currentItemId);
    if (!item) return;
    if (view === "signals") {
      currentItemId = item.id;
      return;
    }
    void jumpToItem(item);
  }

  function onKeydown(event: KeyboardEvent) {
    const target = event.target as HTMLElement | null;
    if (event.key === "Escape" && filesOpen) {
      filesOpen = false;
      document.querySelector<HTMLButtonElement>(".files-toggle")?.focus();
      return;
    }
    if (event.defaultPrevented || !data || !target) return;
    if (target.isContentEditable || target.closest("input,textarea,select,dialog,[contenteditable=true]")) return;
    if (event.key === "Escape") {
      if (drawerOpen) return;
      if (currentItemId && threads[currentItemId]?.open && !threads[currentItemId].collapsed) {
        updateThread(currentItemId, { collapsed: true });
      } else {
        mode = "clean";
      }
      return;
    }
    if (event.key.toLowerCase() === "j") {
      event.preventDefault();
      stepItem("next");
      return;
    }
    if (event.key.toLowerCase() === "k") {
      event.preventDefault();
      stepItem("prev");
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
      <nav class="section-nav" aria-label="Review sections">
        <a
          href="#overview"
          class:active={view === "overview"}
          aria-current={view === "overview" ? "page" : undefined}
          onclick={(event) => {
            event.preventDefault();
            navigate({ view: "overview" });
          }}
        >
          <LayoutGrid size={16} strokeWidth={1.75} aria-hidden="true" />
          <span>Overview</span>
        </a>
        <a
          href="#diff"
          class:active={view === "diff"}
          aria-current={view === "diff" ? "page" : undefined}
          onclick={(event) => {
            event.preventDefault();
            navigate({ view: "diff" });
          }}
        >
          <FileDiff size={16} strokeWidth={1.75} aria-hidden="true" />
          <span>Diff</span>
          <span class="nav-count">{data.diff.files.length}</span>
        </a>
        <a
          href="#signals"
          class:active={view === "signals"}
          aria-current={view === "signals" ? "page" : undefined}
          onclick={(event) => {
            event.preventDefault();
            navigate({ view: "signals" });
          }}
        >
          <Activity size={16} strokeWidth={1.75} aria-hidden="true" />
          <span>Signals</span>
          {#if activeSignalCount}<span class="nav-count">{activeSignalCount}</span>{/if}
        </a>
        <a
          href="#files"
          class:active={view === "files"}
          aria-current={view === "files" ? "page" : undefined}
          onclick={(event) => {
            event.preventDefault();
            navigate({ view: "files" });
          }}
        >
          <Files size={16} strokeWidth={1.75} aria-hidden="true" />
          <span>Files</span>
          <span class="nav-count">{data.diff.files.length}</span>
        </a>
      </nav>
      {#if view === "diff"}
        <div class="rail-divider" aria-hidden="true"></div>
        {#if hasReviews}
          <PersonaMenu
            reviews={data.reviews}
            {mode}
            onSelect={(selected) => {
              mode = selected;
              currentItemId = null;
            }}
          />
        {/if}
        <ReviewFileTree
          files={railFiles}
          counts={railCounts}
          viewedFiles={triage.viewedFiles}
          fileSignals={signalRecords}
          hasSignals={Boolean(signals?.files.length)}
          {sortMode}
          {selectedPath}
          {onlyWithFindings}
          {search}
          totalViewed={viewedCount}
          totalFiles={data.diff.files.length}
          onSelect={(path) => selectFile(path)}
          onViewedChange={setViewed}
          onOnlyWithFindingsChange={(value) => (onlyWithFindings = value)}
          onSearchChange={(value) => (search = value)}
          onSortModeChange={(value) => (sortMode = value)}
        />
      {/if}
    </aside>
    <div class="review-workspace">
      <header class="review-header">
        <button class="files-toggle icon-button" type="button" aria-label="Changed files" aria-expanded={filesOpen} aria-controls="review-files" onclick={() => (filesOpen = !filesOpen)}>
          <ListTree size={17} strokeWidth={1.75} />
        </button>
        {#if view === "diff"}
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
            {#if dismissedCount}
              <button
                class="icon-button"
                type="button"
                aria-pressed={showDismissed}
                title={showDismissed ? "Hide dismissed items" : `Show ${dismissedCount} dismissed`}
                onclick={() => (showDismissed = !showDismissed)}
              >
                {#if showDismissed}<EyeOff size={16} strokeWidth={1.75} /><span class="action-label">Hide dismissed</span>{:else}<Eye size={16} strokeWidth={1.75} /><span class="action-label">Show dismissed ({dismissedCount})</span>{/if}
              </button>
            {/if}
            {#if activeItems.length}
              <div class="stepper" role="group" aria-label="Navigate findings">
                <button class="icon-button" type="button" title="Previous finding (K)" aria-label="Previous finding" onclick={() => stepItem("prev")}><ChevronUp size={16} strokeWidth={1.75} /></button>
                <button class="icon-button" type="button" title="Next finding (J)" aria-label="Next finding" onclick={() => stepItem("next")}><ChevronDown size={16} strokeWidth={1.75} /></button>
              </div>
            {/if}
            {#if hasReviews && threadIds.length}
              <button class="icon-button" type="button" title={allCollapsed ? "Expand all threads" : "Collapse all threads"} aria-label={allCollapsed ? "Expand all threads" : "Collapse all threads"} onclick={toggleAllThreads}>
                <ListCollapse size={16} strokeWidth={1.75} /><span class="action-label">{allCollapsed ? "Expand all threads" : "Collapse all threads"}</span>
              </button>
            {/if}
          </div>
        {:else}
          <div class="review-heading quiet">
            <span class="section-label">{sectionTitle}</span>
            <span class="source-ref" title={sourceLabel}>{sourceLabel} · {data.diff.files.length} files</span>
          </div>
        {/if}
      </header>
      {#if routeNotice}
        <div class="route-notice" role="status">
          <span>{routeNotice}</span>
          <button type="button" aria-label="Dismiss notice" onclick={() => (routeNotice = "")}>
            <X size={14} strokeWidth={1.75} />
          </button>
        </div>
      {/if}
      {#if view === "diff"}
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
              {@const fileSignal = signalsMap.get(file.path) ?? signalsMap.get(file.summary.oldPath) ?? null}
              {@const fileSignalItems = signalItemsForPath(visibleSignalItems, file.path).concat(
                file.summary.oldPath && file.summary.oldPath !== file.path
                  ? signalItemsForPath(visibleSignalItems, file.summary.oldPath)
                  : [],
              )}
              <PierreDiffView
                {file}
                findings={visibleDiffFindings(file, findingsByFile)}
                fileSignals={fileSignal}
                signalItems={fileSignalItems}
                defaultExpanded={fileSignal?.riskTier !== "noise"}
                {diffStyle}
                allMode={mode === "all"}
                {inspectMode}
                reveal={selectedPath === file.path ? revealSequence : 0}
                revealLine={selectedPath === file.path ? selectedLine : 0}
                onRendered={diffRendered}
                viewed={Boolean(triage.viewedFiles[file.path] ?? triage.viewedFiles[file.summary.oldPath])}
                statuses={triage.findingStatus}
                {showDismissed}
                {threads}
                {api}
                {catalog}
                onDiscuss={(finding) => openThread(findingKey(finding))}
                onCollapse={(finding) => updateThread(findingKey(finding), { collapsed: true })}
                onExpand={(finding) => collapseThread(findingKey(finding))}
                onThreadChange={(finding, patch) => updateThread(findingKey(finding), patch)}
                onViewedChange={setViewed}
                onOpenLocation={openLocation}
                onSymbolClick={(path, line, col, kind) => symbolClick(path, line, col, kind === "old" ? "base" : "head")}
                onStatusChange={setStatus}
              />
            {/each}
          </section>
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
      {:else if view === "overview"}
        <div class="section-scroll">
          <ReviewOverview
            {data}
            {signals}
            signalsMap={signalsMap}
            viewedFiles={triage.viewedFiles}
            onOpenFile={(path, line) => openFile(path, line)}
            onOpenSignals={(category) => navigate({ view: "signals", category })}
          />
        </div>
      {:else if view === "signals"}
        <div class="section-scroll">
          <ReviewSignalsView
            {data}
            {signals}
            findings={workbenchFindings}
            reviews={data.reviews}
            statuses={triage.findingStatus}
            {threads}
            currentId={currentItemId}
            category={signalCategory}
            source={workbenchSource}
            {showDismissed}
            {api}
            {catalog}
            onCategoryChange={(next) => navigate({ view: "signals", category: next })}
            onSourceChange={(next) => (workbenchSource = next)}
            onJump={(path, line) => openFile(path, line, signalCategory)}
            onStep={stepItem}
            onStatusChange={setStatus}
            onShowDismissedChange={(value) => (showDismissed = value)}
            onDiscuss={(finding) => openThread(findingKey(finding))}
            onCollapse={(id) => updateThread(id, { collapsed: true })}
            onExpand={(id) => collapseThread(id)}
            onThreadChange={(id, patch) => updateThread(id, patch)}
            onOpenLocation={openLocation}
          />
        </div>
      {:else}
        <div class="section-scroll">
          <ReviewFilesView
            {data}
            {signals}
            files={data.diff.files}
            {signalsMap}
            {inlineDiffPaths}
            viewedFiles={triage.viewedFiles}
            counts={railCounts}
            {search}
            {sortMode}
            {selectedPath}
            totalViewed={viewedCount}
            onSearchChange={(value) => (search = value)}
            onSortModeChange={(value) => (sortMode = value)}
            onOpenFile={(path) => openFile(path)}
            onViewedChange={setViewed}
          />
        </div>
      {/if}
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
    gap: 12px;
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
  .section-nav {
    display: grid;
    gap: 3px;
    padding: 0 5px;
  }
  .section-nav a {
    display: flex;
    align-items: center;
    gap: 8px;
    min-height: 34px;
    padding: 0 8px;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    color: var(--rv-rail-text);
    text-decoration: none;
    font: 600 13px var(--rv-sans);
  }
  .section-nav a:hover {
    border-color: var(--rv-line);
    background: var(--rv-surface);
  }
  .section-nav a.active {
    border-color: var(--rv-accent);
    background: var(--rv-accent);
    color: var(--rv-surface);
  }
  .nav-count {
    margin-left: auto;
    padding: 1px 6px;
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-muted);
    font: 600 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .section-nav a.active .nav-count {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .rail-divider {
    margin: 0 8px;
    border-top: 1px solid var(--rv-line);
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
  .review-heading.quiet {
    gap: 10px;
  }
  .section-label {
    color: var(--rv-muted);
    font: 600 11px var(--rv-mono);
    letter-spacing: 0.09em;
    text-transform: uppercase;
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
  .route-notice {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 7px 14px;
    border-bottom: 1px solid var(--rv-line);
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    font-size: 12px;
    line-height: 1.45;
  }
  .route-notice span {
    flex: 1;
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .route-notice button {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 22px;
    height: 22px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-amber);
    cursor: pointer;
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
  .section-scroll {
    flex: 1;
    min-height: 0;
    overflow: auto;
    overscroll-behavior: contain;
    background: var(--rv-bg);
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
    .review-header { gap: 4px; padding-inline: 6px; }
    .header-actions { gap: 2px; }
    .review-heading { display: block; }
    .review-heading h1 { font-size: 18px; }
    .source-ref { display: block; max-width: 100%; padding: 0; background: transparent; }
    .review-header button { padding-inline: 4px; }
    .stepper { gap: 0; }
  }
</style>
