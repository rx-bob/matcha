<script lang="ts">
  import {
    Ban,
    CheckCircle2,
    ChevronDown,
    ChevronRight,
    ChevronUp,
    Circle,
    CircleCheck,
    CircleDot,
    Copy,
    Eye,
    EyeOff,
    Flag,
    MessageSquare,
    Radar,
    X,
  } from "@lucide/svelte";
  import { tick } from "svelte";
  import FindingCard from "./FindingCard.svelte";
  import { copyText } from "../../lib/clipboard.ts";
  import {
    countUnifiedLifecycle,
    filterUnifiedItems,
    unifiedReviewItems,
  } from "../../lib/reviewState.ts";
  import type { ReviewSourceFilter, UnifiedReviewItem } from "../../lib/reviewState.ts";
  import { formatSignalMarkdown, signalCategoryCounts, signalCategoryLabels } from "../../lib/reviewSignals.ts";
  import { findingLifecycleState, formatFindingMarkdown } from "../../lib/reviewTriage.ts";
  import type { FindingLifecycleState, FindingTriageStatus } from "../../lib/reviewTriage.ts";
  import type { BackendCatalogEntry, createReviewApi } from "../../lib/reviewNav.ts";
  import type { FindingThread, ReviewThreads } from "../../lib/reviewThreads.ts";
  import type {
    PersonaReview,
    ReviewDocument,
    ReviewFinding,
    ReviewSignalCategory,
    ReviewSignals,
  } from "../../lib/reviewTypes.ts";
  import { findingKey } from "../../lib/reviewTypes.ts";

  export let data: ReviewDocument;
  export let signals: ReviewSignals | null = null;
  export let findings: ReviewFinding[] = [];
  export let reviews: PersonaReview[] = [];
  export let statuses: Record<string, FindingTriageStatus> = {};
  export let threads: ReviewThreads = {};
  export let currentId: string | null = null;
  export let category: ReviewSignalCategory | null = null;
  export let source: ReviewSourceFilter = "all";
  export let showDismissed = false;
  export let api: ReturnType<typeof createReviewApi> | undefined = undefined;
  export let catalog: BackendCatalogEntry[] = [];
  export let onCategoryChange: (category: ReviewSignalCategory | null) => void = () => {};
  export let onSourceChange: (source: ReviewSourceFilter) => void = () => {};
  export let onJump: (path: string, line: number) => boolean = () => true;
  export let onStep: (direction: "next" | "prev") => void = () => {};
  export let onStatusChange: (id: string, status: FindingTriageStatus | null) => void = () => {};
  export let onShowDismissedChange: (value: boolean) => void = () => {};
  export let onDiscuss: (finding: ReviewFinding) => void = () => {};
  export let onCollapse: (id: string) => void = () => {};
  export let onExpand: (id: string) => void = () => {};
  export let onThreadChange: (id: string, patch: Partial<FindingThread>) => void = () => {};
  export let onOpenLocation: (location: {
    file: string;
    startLine: number;
    endLine: number;
    label: string;
  }) => void = () => {};

  const sources: { id: ReviewSourceFilter; label: string }[] = [
    { id: "all", label: "All" },
    { id: "signals", label: "Signals" },
    { id: "ai", label: "AI" },
  ];

  const buckets = [
    { id: "in_progress", label: "In Progress", icon: CircleDot, count: "inProgress" },
    { id: "open", label: "Not Started", icon: Circle, count: "open" },
    { id: "resolved", label: "Resolved", icon: CheckCircle2, count: "resolved" },
    { id: "dismissed", label: "Dismissed", icon: Ban, count: "dismissed" },
  ] as const;

  const progressOrder = [buckets[2], buckets[0], buckets[1], buckets[3]];

  let expanded: Record<"in_progress" | "open" | "resolved", boolean> = {
    in_progress: true,
    open: true,
    resolved: false,
  };
  let notice = "";

  $: hasReviews = reviews.length > 0;
  $: hasSignalItems = (signals?.items.length ?? 0) > 0;
  $: coChanges = signals?.summary.missingCoChanges ?? [];
  $: allClear = Boolean(signals) && !hasSignalItems && findings.length === 0 && coChanges.length === 0;
  $: messageCounts = Object.fromEntries(
    Object.entries(threads).map(([id, thread]) => [id, thread.messages.length]),
  );
  $: unified = unifiedReviewItems(signals, findings);
  $: scoped = filterUnifiedItems(unified, { source, category });
  $: active = filterUnifiedItems(unified, { source, category, statuses, showDismissed });
  $: counts = countUnifiedLifecycle(scoped, statuses, messageCounts);
  $: groups = groupItems(active, statuses, messageCounts);
  $: categoryCounts = signalCategoryCounts(signals?.items ?? [], statuses);
  $: signalById = new Map((signals?.items ?? []).map((item) => [item.id, item]));
  $: findingById = new Map(findings.map((finding) => [findingKey(finding), finding]));
  $: discussionFindings = findings.filter((finding) => {
    const thread = threads[findingKey(finding)];
    return Boolean(thread && (thread.open || thread.collapsed));
  });
  $: if (currentId) void revealItem(currentId);

  function groupItems(
    items: UnifiedReviewItem[],
    states: Record<string, FindingTriageStatus>,
    messages: Record<string, number>,
  ) {
    const grouped: Record<FindingLifecycleState, UnifiedReviewItem[]> = {
      in_progress: [],
      open: [],
      resolved: [],
      dismissed: [],
    };
    for (const item of items) {
      grouped[findingLifecycleState(states[item.id], messages[item.id])].push(item);
    }
    return grouped;
  }

  function toggleBucket(id: FindingLifecycleState, open: boolean) {
    if (id === "dismissed") {
      if (showDismissed !== open) onShowDismissedChange(open);
    } else if (expanded[id] !== open) {
      expanded = { ...expanded, [id]: open };
    }
  }

  function toggleCategory(next: ReviewSignalCategory) {
    onCategoryChange(category === next ? null : next);
  }

  function itemCategory(item: UnifiedReviewItem) {
    return item.category ? signalCategoryLabels[item.category] : "AI finding";
  }

  function jumpTo(path: string, line: number) {
    const navigable = onJump(path, line);
    notice = navigable ? "" : `${path} is not part of this diff; the item stays listed on Signals.`;
  }

  async function revealItem(id: string) {
    const item = unified.find((entry) => entry.id === id);
    if (!item) return;
    const state = findingLifecycleState(statuses[item.id], messageCounts[item.id]);
    if (state === "dismissed") {
      if (!showDismissed) onShowDismissedChange(true);
    } else if (!expanded[state]) {
      expanded = { ...expanded, [state]: true };
    }
    await tick();
    document
      .querySelector(`[data-unified-id="${CSS.escape(id)}"]`)
      ?.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  async function copyItem(item: UnifiedReviewItem) {
    const signal = signalById.get(item.id);
    if (signal) {
      await copyText(formatSignalMarkdown(signal), "Signal Markdown copied");
      return;
    }
    const finding = findingById.get(item.id);
    if (finding) await copyText(formatFindingMarkdown(finding, finding.personaName), "Finding copied");
  }
</script>

<article class="signals-view">
  <header class="hero">
    <p class="eyebrow">{data.project} · {data.source.kind === "pr" ? "pull request" : "commit range"}</p>
    <h1>{hasReviews ? "Signals & Findings" : "Signals"}</h1>
    {#if signals || hasReviews}
      <p class="lede">
        {#if signals}
          {counts.total} {counts.total === 1 ? "item" : "items"} promoted across {signals.files.length} changed {signals.files.length === 1 ? "file" : "files"}.
        {:else}
          Deterministic signals are not embedded in this review; AI findings are triaged here.
        {/if}
        {#if category}Filtered to {signalCategoryLabels[category]}.{/if}
      </p>
      <div
        class="triage-progress"
        role="img"
        aria-label={progressOrder.map((bucket) => `${bucket.label} ${counts[bucket.count]}`).join(", ")}
      >
        {#each progressOrder as bucket (bucket.id)}
          <span class={bucket.id} style:flex-grow={counts[bucket.count]}></span>
        {/each}
      </div>
      <div class="triage-legend">
        {#each progressOrder as bucket (bucket.id)}
          {@const Icon = bucket.icon}
          <span class={bucket.id}>
            <Icon size={14} strokeWidth={1.75} aria-hidden="true" />
            <span class="legend-label">{bucket.label}</span>
            <strong>{counts[bucket.count]}</strong>
          </span>
        {/each}
      </div>
    {:else}
      <p class="lede">Deterministic signals are not embedded in this review.</p>
    {/if}
  </header>

  {#if hasSignalItems || hasReviews}
    <div class="filter-bar">
      {#if hasReviews}
        <div class="segmented" role="group" aria-label="Signal source">
          {#each sources as entry (entry.id)}
            <button
              type="button"
              aria-pressed={source === entry.id}
              onclick={() => onSourceChange(entry.id)}
            >
              {entry.label}
            </button>
          {/each}
        </div>
      {/if}
      {#if categoryCounts.length}
        <div class="category-pills" role="group" aria-label="Filter by signal category">
          {#each categoryCounts as entry (entry.category)}
            <button
              type="button"
              class:active={category === entry.category}
              aria-pressed={category === entry.category}
              title={`Filter to ${entry.label}`}
              onclick={() => toggleCategory(entry.category)}
            >
              {entry.label}
              <span>{entry.count}</span>
            </button>
          {/each}
          {#if category}
            <button type="button" class="clear" onclick={() => onCategoryChange(null)}>Clear filter</button>
          {/if}
        </div>
      {/if}
      {#if counts.dismissed}
        <button
          class="dismissed-toggle"
          type="button"
          aria-pressed={showDismissed}
          onclick={() => onShowDismissedChange(!showDismissed)}
        >
          {#if showDismissed}
            <EyeOff size={13} strokeWidth={1.75} aria-hidden="true" />
            Hide dismissed
          {:else}
            <Eye size={13} strokeWidth={1.75} aria-hidden="true" />
            Show dismissed ({counts.dismissed})
          {/if}
        </button>
      {/if}
      {#if scoped.length}
        <div class="stepper" role="group" aria-label="Navigate items">
          <button type="button" aria-label="Previous item (K)" title="Previous item (K)" onclick={() => onStep("prev")}>
            <ChevronUp size={15} strokeWidth={1.75} aria-hidden="true" />
          </button>
          <button type="button" aria-label="Next item (J)" title="Next item (J)" onclick={() => onStep("next")}>
            <ChevronDown size={15} strokeWidth={1.75} aria-hidden="true" />
          </button>
        </div>
      {/if}
    </div>
    {#if notice}
      <p class="jump-notice" role="status">
        <span>{notice}</span>
        <button type="button" aria-label="Dismiss notice" onclick={() => (notice = "")}>
          <X size={13} strokeWidth={1.75} aria-hidden="true" />
        </button>
      </p>
    {/if}
  {/if}

  {#if coChanges.length}
    <section class="block co-change-block" aria-labelledby="signals-co-changes">
      <h2 id="signals-co-changes">Missing Co-Changes</h2>
      <ul class="co-change-list">
        {#each coChanges as coChange (coChange.changedPath + coChange.expectedPath)}
          <li>
            <button class="co-change-row" type="button" onclick={() => jumpTo(coChange.changedPath, 0)}>
              <span class="co-change-main">
                <span class="path">{coChange.changedPath}</span>
                <span class="detail">expected {coChange.expectedPath}</span>
              </span>
              <span class="co-change-meta">{coChange.confidencePct}% · {coChange.coChangeCount}/{coChange.totalTouches} co-changes</span>
              <ChevronRight size={14} strokeWidth={1.75} aria-hidden="true" />
            </button>
          </li>
        {/each}
      </ul>
    </section>
  {/if}

  {#if allClear}
    <section class="all-clear" aria-labelledby="signals-all-clear">
      <CircleCheck size={20} strokeWidth={1.75} aria-hidden="true" />
      <div>
        <h2 id="signals-all-clear">All clear · 0 promoted signals</h2>
        <p>
          {signals?.files.length ?? 0} changed {signals?.files.length === 1 ? "file" : "files"} analyzed with no threshold breaches.
          {#if !hasReviews}AI review is off for this run.{/if}
        </p>
      </div>
    </section>
  {:else if !signals && !hasReviews}
    <section class="all-clear quiet" aria-labelledby="signals-unavailable">
      <Radar size={20} strokeWidth={1.75} aria-hidden="true" />
      <div>
        <h2 id="signals-unavailable">Signals unavailable</h2>
        <p>This artifact predates deterministic signals. Regenerate it with matcha review to populate triage.</p>
      </div>
    </section>
  {:else if !unified.length}
    <p class="empty-state">
      {#if coChanges.length}
        No promoted signals or AI findings. The missing co-changes above are the only action items.
      {:else if !signals}
        No AI findings in this review.
      {:else}
        No promoted signals and no AI findings in this review.
      {/if}
    </p>
  {:else if !scoped.length}
    <p class="empty-state">
      No items match this filter.
      {#if category}
        <button type="button" onclick={() => onCategoryChange(null)}>Clear category filter</button>
      {/if}
      {#if source !== "all"}
        <button type="button" onclick={() => onSourceChange("all")}>Show all sources</button>
      {/if}
    </p>
  {:else}
    {#each buckets as bucket (bucket.id)}
      <details
        class="lifecycle-bucket {bucket.id}"
        open={bucket.id === "dismissed" ? showDismissed : expanded[bucket.id]}
        ontoggle={(event) => toggleBucket(bucket.id, event.currentTarget.open)}
      >
        <summary>
          <ChevronRight size={15} strokeWidth={1.75} aria-hidden="true" />
          <span class="bucket-label">{bucket.label}</span>
          <span class="bucket-count">{counts[bucket.count]}</span>
        </summary>
        {#if !groups[bucket.id].length}
          <p class="bucket-empty">
            {#if bucket.id === "dismissed"}
              {showDismissed ? "No dismissed items yet." : `No dismissed items shown. Show dismissed (${counts.dismissed}) to review them.`}
            {:else}
              Nothing here.
            {/if}
          </p>
        {:else}
          <ol>
            {#each groups[bucket.id] as item (item.id)}
              <li
                class="item-row"
                class:current={item.id === currentId}
                class:signal={item.kind === "signal"}
                data-unified-id={item.id}
              >
                <div class="item-head">
                  <span class="leaf-badge" class:persona={item.kind === "finding"}>
                    {item.kind === "signal" ? "Signal" : item.personaName ?? "AI"}
                  </span>
                  <span class="severity {item.severity}">{item.severity}</span>
                  <span class="category">{itemCategory(item)}</span>
                  {#if item.anchor}
                    <button
                      class="jump"
                      type="button"
                      title={`Open ${item.anchor.file}:${item.anchor.startLine} in Diff`}
                      onclick={() => jumpTo(item.anchor!.file, item.anchor!.startLine)}
                    >
                      {item.anchor.file}:{item.anchor.startLine}
                    </button>
                  {:else}
                    <span class="repo-wide">Repo-wide</span>
                  {/if}
                </div>
                <strong class="item-title">{item.title}</strong>
                <p class="item-reason">{item.reason}</p>
                <div class="item-actions">
                  <button
                    type="button"
                    aria-pressed={statuses[item.id] === "flagged"}
                    onclick={() => onStatusChange(item.id, statuses[item.id] === "flagged" ? null : "flagged")}
                  >
                    <Flag size={13} strokeWidth={1.75} aria-hidden="true" />
                    Flag
                  </button>
                  <button
                    type="button"
                    aria-pressed={statuses[item.id] === "resolved"}
                    onclick={() => onStatusChange(item.id, statuses[item.id] === "resolved" ? null : "resolved")}
                  >
                    <CheckCircle2 size={13} strokeWidth={1.75} aria-hidden="true" />
                    Resolve
                  </button>
                  <button
                    type="button"
                    aria-pressed={statuses[item.id] === "dismissed"}
                    onclick={() => onStatusChange(item.id, statuses[item.id] === "dismissed" ? null : "dismissed")}
                  >
                    <Ban size={13} strokeWidth={1.75} aria-hidden="true" />
                    Dismiss
                  </button>
                  <button type="button" onclick={() => void copyItem(item)}>
                    <Copy size={13} strokeWidth={1.75} aria-hidden="true" />
                    Copy Markdown
                  </button>
                  {#if item.kind === "finding" && api?.online}
                    {@const finding = findingById.get(item.id)}
                    {#if finding}
                      <button type="button" onclick={() => onDiscuss(finding)}>
                        <MessageSquare size={13} strokeWidth={1.75} aria-hidden="true" />
                        Discuss
                        {#if messageCounts[item.id]}<span class="msg-count">{messageCounts[item.id]}</span>{/if}
                      </button>
                    {/if}
                  {/if}
                </div>
              </li>
            {/each}
          </ol>
        {/if}
      </details>
    {/each}
  {/if}

  {#if discussionFindings.length}
    <section class="block discussions" aria-labelledby="signals-discussions">
      <h2 id="signals-discussions">AI Discussions</h2>
      <div class="discussion-cards">
        {#each discussionFindings as finding (findingKey(finding))}
          <FindingCard
            {finding}
            personaName={finding.personaName || ""}
            allMode={false}
            status={statuses[findingKey(finding)]}
            thread={threads[findingKey(finding)]}
            {api}
            {catalog}
            {onOpenLocation}
            onStatusChange={(status) => onStatusChange(findingKey(finding), status)}
            onDiscuss={() => onDiscuss(finding)}
            onCollapse={() => onCollapse(findingKey(finding))}
            onExpand={() => onExpand(findingKey(finding))}
            onThreadChange={(patch) => onThreadChange(findingKey(finding), patch)}
          />
        {/each}
      </div>
    </section>
  {/if}
</article>

<style>
  .signals-view {
    max-width: 980px;
    margin: 0 auto;
    padding: 40px clamp(16px, 3vw, 32px) 72px;
  }
  .hero {
    padding-bottom: 22px;
    border-bottom: 1px solid var(--rv-line);
  }
  .eyebrow {
    margin: 0 0 8px;
    color: var(--rv-faint);
    font: 600 10px var(--rv-mono);
    letter-spacing: 0.09em;
    text-transform: uppercase;
  }
  .hero h1 {
    margin: 0 0 10px;
    font: 38px/1.14 var(--rv-display);
    letter-spacing: -0.03em;
  }
  .lede {
    max-width: 70ch;
    margin: 0 0 16px;
    color: var(--rv-muted);
    font-size: 13px;
    line-height: 1.5;
  }
  .triage-progress {
    display: flex;
    height: 10px;
    overflow: hidden;
    border: 1px solid var(--rv-line);
    border-radius: 5px;
    background: var(--rv-surface-soft);
  }
  .triage-progress span {
    min-width: 0;
    flex-basis: 0;
  }
  .triage-progress .in_progress {
    background: var(--rv-progress);
  }
  .triage-progress .open {
    background: var(--rv-line);
  }
  .triage-progress .resolved {
    background: var(--rv-accent);
  }
  .triage-progress .dismissed {
    background: var(--rv-dismissed);
  }
  .triage-legend {
    display: grid;
    grid-template-columns: repeat(4, minmax(0, 1fr));
    gap: 6px;
    margin-top: 9px;
    font: 11px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .triage-legend > span {
    display: flex;
    align-items: center;
    gap: 5px;
    padding: 4px 7px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
  }
  .triage-legend strong {
    margin-left: auto;
  }
  .triage-legend .in_progress {
    --state-ink: var(--rv-amber);
  }
  .triage-legend .open {
    --state-ink: var(--rv-rail-text);
  }
  .triage-legend .resolved {
    --state-ink: var(--rv-accent);
  }
  .triage-legend .dismissed {
    --state-ink: var(--rv-faint);
  }
  .triage-legend > span {
    color: var(--state-ink);
  }
  .legend-label {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    font-family: var(--rv-sans);
    font-weight: 600;
  }
  .filter-bar {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 8px 12px;
    padding: 14px 0;
    border-bottom: 1px solid var(--rv-line);
  }
  .segmented {
    display: flex;
    gap: 0;
    padding: 2px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface-soft);
  }
  .segmented button {
    padding: 4px 11px;
    border: 1px solid transparent;
    border-radius: var(--rv-radius);
    background: transparent;
    color: var(--rv-rail-text);
    font: 600 12px var(--rv-sans);
    cursor: pointer;
  }
  .segmented button:hover {
    color: var(--rv-accent);
  }
  .segmented button[aria-pressed="true"] {
    border-color: var(--rv-line);
    background: var(--rv-surface);
    color: var(--rv-accent);
  }
  .category-pills {
    display: flex;
    flex-wrap: wrap;
    gap: 5px;
  }
  .category-pills button {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 3px 9px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-rail-text);
    font: 600 11px var(--rv-sans);
    cursor: pointer;
  }
  .category-pills button:hover {
    background: var(--rv-surface-soft);
  }
  .category-pills button.active {
    border-color: var(--rv-accent);
    background: var(--rv-accent);
    color: var(--rv-surface);
  }
  .category-pills button span {
    padding: 0 4px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-accent);
    font: 600 10px var(--rv-mono);
  }
  .category-pills button.active span {
    background: var(--rv-accent-soft);
  }
  .category-pills button.clear {
    border-style: dashed;
    background: transparent;
    color: var(--rv-muted);
  }
  .stepper {
    display: flex;
    gap: 3px;
    margin-left: auto;
  }
  .stepper button {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 26px;
    height: 24px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
    cursor: pointer;
  }
  .stepper button:hover {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .dismissed-toggle {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 3px 9px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-muted);
    font: 600 11px var(--rv-sans);
    cursor: pointer;
  }
  .dismissed-toggle:hover,
  .dismissed-toggle[aria-pressed="true"] {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .jump-notice {
    display: flex;
    align-items: center;
    gap: 10px;
    margin: 12px 0 0;
    padding: 8px 12px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
    font-size: 12px;
    line-height: 1.45;
  }
  .jump-notice span {
    flex: 1;
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .jump-notice button {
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
  .block {
    margin-top: 16px;
    padding: 16px 14px 10px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
  }
  .block h2 {
    margin: 0 0 10px;
    padding-inline: 4px;
    font: 20px/1.2 var(--rv-display);
    letter-spacing: -0.02em;
  }
  .co-change-list {
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .co-change-list li + li {
    border-top: 1px solid var(--rv-line);
  }
  .co-change-row {
    display: flex;
    align-items: center;
    gap: 12px;
    width: 100%;
    padding: 10px 6px;
    border: 0;
    border-radius: var(--rv-radius);
    background: transparent;
    color: var(--rv-text);
    text-align: left;
    font: inherit;
    cursor: pointer;
  }
  .co-change-row:hover {
    background: var(--rv-surface-soft);
  }
  .co-change-main {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 4px 8px;
    min-width: 0;
    flex: 1;
  }
  .path {
    overflow-wrap: anywhere;
    font: 600 12px var(--rv-mono);
  }
  .detail {
    color: var(--rv-muted);
    font-size: 11px;
  }
  .co-change-meta {
    flex: 0 0 auto;
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .all-clear {
    display: flex;
    align-items: flex-start;
    gap: 12px;
    margin-top: 16px;
    padding: 16px;
    border: 1px solid var(--rv-accent);
    border-radius: var(--rv-radius);
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .all-clear.quiet {
    border-color: var(--rv-line);
    background: var(--rv-surface);
    color: var(--rv-muted);
  }
  .all-clear h2 {
    margin: 0 0 4px;
    font: 20px/1.2 var(--rv-display);
    letter-spacing: -0.02em;
  }
  .all-clear p {
    margin: 0;
    font-size: 12px;
    line-height: 1.5;
  }
  .empty-state {
    display: flex;
    align-items: center;
    gap: 10px;
    margin-top: 16px;
    padding: 14px 16px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
    font-size: 13px;
  }
  .empty-state button {
    padding: 3px 8px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-accent);
    font: 600 11px var(--rv-sans);
    cursor: pointer;
  }
  .lifecycle-bucket {
    --state-ink: var(--rv-rail-text);
    --state-surface: var(--rv-surface-soft);
    margin-top: 10px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    overflow: hidden;
  }
  .lifecycle-bucket.in_progress {
    --state-ink: var(--rv-amber);
    --state-surface: var(--rv-amber-bg);
  }
  .lifecycle-bucket.resolved {
    --state-ink: var(--rv-accent);
    --state-surface: var(--rv-accent-soft);
  }
  .lifecycle-bucket.dismissed {
    --state-ink: var(--rv-faint);
    --state-surface: var(--rv-code);
  }
  summary {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 9px 12px;
    list-style: none;
    background: var(--state-surface);
    color: var(--state-ink);
    cursor: pointer;
  }
  summary::-webkit-details-marker {
    display: none;
  }
  details[open] summary :global(svg) {
    transform: rotate(90deg);
  }
  .bucket-label {
    font: 600 13px var(--rv-sans);
  }
  .bucket-count {
    margin-left: auto;
    font: 600 11px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .bucket-empty {
    margin: 0;
    padding: 10px 14px;
    color: var(--rv-muted);
    font-size: 12px;
  }
  ol {
    display: grid;
    gap: 6px;
    margin: 0;
    padding: 10px 12px 12px;
    list-style: none;
  }
  .item-row {
    padding: 10px 12px 11px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
  }
  .item-row.signal {
    background: color-mix(in srgb, var(--state-surface) 34%, var(--rv-surface));
  }
  .item-row.current {
    border-color: var(--rv-accent);
    box-shadow: 0 0 0 2px var(--rv-accent-soft);
  }
  .dismissed .item-row {
    border-style: dashed;
  }
  .dismissed .item-title {
    text-decoration: line-through;
  }
  .item-head {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 5px;
    margin-bottom: 5px;
  }
  .leaf-badge {
    padding: 1px 7px;
    border-radius: 9px 2px;
    background: var(--rv-accent);
    color: var(--rv-surface);
    font: 700 10px var(--rv-sans);
  }
  .leaf-badge.persona {
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .severity,
  .category {
    display: inline-flex;
    align-items: center;
    padding: 1px 6px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-muted);
    font: 600 10px var(--rv-sans);
    text-transform: uppercase;
  }
  .category {
    text-transform: none;
  }
  .severity.critical {
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  .severity.warning {
    background: var(--rv-amber-bg);
    color: var(--rv-amber);
  }
  .severity.suggestion {
    background: var(--rv-info-bg);
    color: var(--rv-info);
  }
  .jump {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    max-width: 100%;
    padding: 1px 6px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-accent);
    font: 10px var(--rv-mono);
    overflow-wrap: anywhere;
    text-align: left;
    cursor: pointer;
  }
  .jump:hover {
    background: var(--rv-accent-soft);
  }
  .repo-wide {
    padding: 1px 6px;
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-faint);
    font: 10px var(--rv-mono);
  }
  .item-title {
    display: block;
    margin-bottom: 2px;
    font: 600 14px/1.35 var(--rv-display);
  }
  .item-reason {
    margin: 0;
    color: var(--rv-muted);
    font-size: 12.5px;
    line-height: 1.55;
    overflow-wrap: anywhere;
  }
  .item-actions {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 5px;
    margin-top: 8px;
  }
  .item-actions button {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    padding: 2px 7px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
    font: 600 11px var(--rv-sans);
    cursor: pointer;
  }
  .item-actions button:hover,
  .item-actions button[aria-pressed="true"] {
    border-color: var(--rv-rule);
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
  }
  .msg-count {
    padding: 1px 4px;
    border-radius: 9px 2px;
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    font: 600 10px var(--rv-mono);
  }
  .discussion-cards {
    display: grid;
    gap: 8px;
    padding-inline: 4px;
  }
  @media (max-width: 760px) {
    .signals-view {
      padding: 28px 16px 56px;
    }
    .hero h1 {
      font-size: 30px;
    }
    .triage-legend {
      grid-template-columns: repeat(2, minmax(0, 1fr));
    }
    .co-change-row {
      flex-wrap: wrap;
    }
  }
</style>
