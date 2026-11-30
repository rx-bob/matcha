<script lang="ts">
  import { tick } from "svelte";
  import type {
    ReviewDocument,
    ReviewFinding,
    ReviewMode,
    ReviewFileDiff,
  } from "./lib/reviewTypes.ts";
  import { parseReviewData, parsePatchReviewFiles } from "./lib/reviewTypes.ts";
  import {
    activeFindings,
    fileFindingCounts,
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
  import { showToast } from "./lib/toast.ts";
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

  $: if (data && !files.length && data.diff.rawPatch) {
    try {
      files = parsePatchReviewFiles(data.diff.rawPatch, data.diff.files);
    } catch {
      files = [];
    }
  }
  $: findings = data ? activeFindings(data.reviews, mode) : [];
  $: visibleFindings = findings.filter(
    (finding) =>
      showDismissed || triage.findingStatus[finding.id] !== "dismissed",
  );
  $: findingCounts = fileFindingCounts(data?.reviews ?? [], mode);
  $: activeCounts = Object.fromEntries(
    Object.entries(findingCounts).map(([file, count]) => [
      file,
      Math.max(
        0,
        count -
          findings.filter(
            (finding) =>
              finding.anchor?.file === file &&
              triage.findingStatus[finding.id] === "dismissed",
          ).length,
      ),
    ]),
  );
  $: filteredSummaries = filterReviewFiles(
    data?.diff.files ?? [],
    activeCounts,
    { onlyWithFindings, search },
  );
  $: visibleFiles = files.filter((file) =>
    filteredSummaries.some(
      (summary) => (summary.newPath || summary.oldPath) === file.path,
    ),
  );
  $: viewedCount = Object.values(triage.viewedFiles).filter(Boolean).length;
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

  function setStatus(id: string, status: "flagged" | "dismissed" | null) {
    triage = setFindingStatus(triage, id, status);
    persist();
  }

  let revealSequence = 0;

  function selectFile(path: string) {
    selectedPath = path;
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

  async function jumpToFinding(finding: ReviewFinding) {
    currentFindingId = finding.id;
    const path = finding.anchor?.file;
    if (!path) return;
    const file = files.find(
      (item) => item.path === path || item.summary.oldPath === path,
    );
    if (!file) return;
    selectFile(file.path);
    await tick();
    requestAnimationFrame(() => diffRendered(file.path));
  }

  function openLocation(location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) {
    drawerOpen = true;
    void tick().then(() => drawer?.openLocation(location));
  }

  function symbolClick(
    path: string,
    line: number,
    col: number,
    kind: "new" | "old" = "new",
    token?: string,
  ) {
    if (kind === "old") {
      showToast(
        "Live navigation is unavailable for removed lines in this checkout",
      );
      return;
    }
    drawerOpen = true;
    void tick().then(() => drawer?.openSymbol(path, line, col, kind, token));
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
    if (
      !target ||
      target.isContentEditable ||
      target.closest("input,textarea,select,button,[contenteditable=true]")
    )
      return;
    if (event.key === "Escape") {
      if (!drawerOpen) mode = "clean";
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

  function visibleDiffFindings(path: string): ReviewFinding[] {
    return findings.filter(
      (finding) =>
        finding.anchor?.file === path ||
        finding.anchor?.file ===
          files.find((file) => file.path === path)?.summary.oldPath,
    );
  }
</script>

<svelte:window on:keydown={onKeydown} />

{#if loadError || !data}
  <main class="review-error">
    <h1>Review could not be loaded</h1>
    <p>{loadError || "Review document is missing."}</p>
  </main>
{:else}
  <main class="review-app" class:drawer-open={drawerOpen}>
    <header class="review-header">
      <div class="title-row">
        <div>
          <p class="project">{data.project} <span>·</span> {sourceLabel}</p>
          <h1>{data.title}</h1>
          <p class="source-ref">
            {data.source.baseRef} ({data.source.baseSha.slice(0, 8)}) → {data
              .source.headRef} ({data.source.headSha.slice(0, 8)}) · {data.diff
              .files.length} changed files
          </p>
        </div>
        <div class="header-actions">
          <button
            type="button"
            class:active={diffStyle === "unified"}
            onclick={() => (diffStyle = "unified")}
          >
            Unified
          </button><button
            type="button"
            class:active={diffStyle === "split"}
            onclick={() => (diffStyle = "split")}
          >
            Split
          </button><button
            type="button"
            class:active={inspectMode}
            aria-pressed={inspectMode}
            onclick={() => (inspectMode = !inspectMode)}
          >
            Inspect symbols
          </button>
        </div>
      </div>
      <PersonaMenu
        reviews={data.reviews}
        {mode}
        onSelect={(selected) => {
          mode = selected;
          currentFindingId = null;
        }}
      />
      {#if !api.online}<div class="offline-banner">
          Serve with matcha serve for live source &amp; LSP navigation. Diffs
          and review data remain available offline.
        </div>{/if}
    </header>
    <div class="review-layout">
      <aside class="review-sidebar">
        <ReviewFileTree
          files={filteredSummaries}
          counts={activeCounts}
          viewedFiles={triage.viewedFiles}
          {selectedPath}
          {onlyWithFindings}
          {search}
          totalViewed={viewedCount}
          onSelect={selectFile}
          onViewedChange={setViewed}
          onOnlyWithFindingsChange={(value) => (onlyWithFindings = value)}
          onSearchChange={(value) => (search = value)}
        />
        <FindingsRail
          {mode}
          reviews={data.reviews}
          {findings}
          currentId={currentFindingId}
          statuses={triage.findingStatus}
          {showDismissed}
          onJump={jumpToFinding}
          onOpenLocation={openLocation}
          onStatusChange={setStatus}
          onShowDismissedChange={(value) => (showDismissed = value)}
        />
        {#if mode === "clean"}
          <section class="reviewer-overview">
            <h2>Reviewer summaries</h2>
            {#each data.reviews as reviewer}<article>
                <strong>{reviewer.personaName}</strong><span
                  class:failed={reviewer.status !== "ok"}
                >
                  {reviewer.status}
                </span>
                <p>
                  {reviewer.summary ||
                    reviewer.errorMessage ||
                    "No summary provided."}
                </p>
              </article>{/each}
          </section>
        {/if}
      </aside>
      <section class="diff-column" aria-label="Changed code">
        {#if !visibleFiles.length}<div class="empty-diff">
            No changed files match this filter.
          </div>{/if}
        {#each visibleFiles as file (file.path)}
          <PierreDiffView
            {file}
            findings={visibleDiffFindings(file.path)}
            {diffStyle}
            allMode={mode === "all"}
            {inspectMode}
            reveal={selectedPath === file.path ? revealSequence : 0}
            onRendered={diffRendered}
            viewed={Boolean(
              triage.viewedFiles[file.path] ??
              triage.viewedFiles[file.summary.oldPath],
            )}
            statuses={triage.findingStatus}
            {showDismissed}
            onViewedChange={setViewed}
            onOpenLocation={openLocation}
            onSymbolClick={(path, line, col, kind) =>
              symbolClick(path, line, col, kind)}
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
          onSymbolClick={(path, line, col, kind, token) =>
            symbolClick(path, line, col, kind, token)}
        />
      {/if}
    </div>
    <div
      id="toast"
      class="review-toast"
      hidden
      aria-live="polite"
      role="status"
    ></div>
  </main>
{/if}

<style>
  :global(*) {
    box-sizing: border-box;
  }
  .review-app {
    min-height: 100vh;
    background: #f8f8f5;
    color: #252822;
    font-family:
      Inter,
      ui-sans-serif,
      system-ui,
      -apple-system,
      sans-serif;
  }
  .review-header {
    position: sticky;
    top: 0;
    z-index: 4;
    background: #fbfbf8;
    border-bottom: 1px solid #deddd5;
    padding: 12px 22px 8px;
  }
  .title-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 18px;
    margin: 0 0 10px;
  }
  .project {
    margin: 0 0 3px;
    color: #6b7169;
    font-size: 11px;
    font-weight: 600;
  }
  .project span {
    padding: 0 4px;
    color: #a5a79f;
  }
  .title-row h1 {
    margin: 0;
    font-size: 19px;
    line-height: 1.3;
    font-weight: 680;
    letter-spacing: -0.02em;
  }
  .source-ref {
    margin: 4px 0 0;
    color: #858980;
    font:
      10px ui-monospace,
      monospace;
  }
  .header-actions {
    display: flex;
    gap: 4px;
  }
  .header-actions button {
    padding: 6px 9px;
    border: 1px solid #dcdcd4;
    background: #fff;
    border-radius: 6px;
    color: #52594f;
    font: 600 11px system-ui;
    cursor: pointer;
  }
  .header-actions button.active {
    background: #e8eee5;
    border-color: #bbc9b4;
    color: #42583f;
  }
  .offline-banner {
    padding: 6px 9px;
    margin-top: 6px;
    border-radius: 5px;
    background: #f3eee0;
    color: #7c6940;
    font-size: 10px;
  }
  .review-layout {
    display: flex;
    align-items: flex-start;
    min-height: calc(100vh - 91px);
  }
  .review-sidebar {
    position: sticky;
    top: 111px;
    width: 320px;
    max-height: calc(100vh - 112px);
    overflow-y: auto;
    flex: none;
    padding: 15px 12px 24px 17px;
    border-right: 1px solid #e2e1da;
    background: #fbfbf8;
  }
  .diff-column {
    flex: 1;
    min-width: 0;
    max-width: 1600px;
    margin: 0 auto;
    padding: 18px clamp(12px, 2vw, 30px);
  }
  .drawer-open .diff-column {
    max-width: none;
  }
  .empty-diff {
    margin: 12vh auto;
    text-align: center;
    color: #777d74;
    font-size: 13px;
  }
  .reviewer-overview {
    margin-top: 20px;
  }
  .reviewer-overview h2 {
    font-size: 12px;
    margin: 0 0 7px;
  }
  .reviewer-overview article {
    padding: 8px 9px;
    border-bottom: 1px solid #e8e7e0;
  }
  .reviewer-overview article strong {
    font-size: 11px;
  }
  .reviewer-overview article span {
    float: right;
    font-size: 9px;
    color: #67745e;
  }
  .reviewer-overview article span.failed {
    color: #a34c3a;
  }
  .reviewer-overview article p {
    margin: 5px 0 0;
    color: #70756e;
    font-size: 10px;
    line-height: 1.4;
  }
  .review-error {
    max-width: 650px;
    margin: 12vh auto;
    padding: 24px;
    border: 1px solid #deddd5;
    border-radius: 10px;
    background: #fff;
    color: #302e2c;
    font-family: system-ui;
  }
  .review-error h1 {
    font-size: 20px;
  }
  .review-error p {
    color: #73736c;
  }
  .review-toast {
    position: fixed;
    bottom: 20px;
    left: 50%;
    z-index: 20;
    transform: translateX(-50%);
    padding: 9px 14px;
    border-radius: 8px;
    background: #2c342b;
    color: #fff;
    font: 12px system-ui;
    box-shadow: 0 5px 18px #0002;
  }
  .review-toast[hidden] {
    display: none;
  }
</style>
