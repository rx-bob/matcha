<script lang="ts">
  import {
    ArrowRight,
    ChevronRight,
    CircleCheck,
    FlaskConical,
    GitCommitHorizontal,
    History,
    Radar,
    ShieldAlert,
    TriangleAlert,
  } from "@lucide/svelte"
  import type {
    FileSignals,
    ReviewDocument,
    ReviewSignalCategory,
    ReviewSignals,
  } from "../../lib/reviewTypes.ts"
  import {
    diffFilePath,
    formatFunctionMetricChips,
    recommendedStartFile,
    topStructuralSpikes,
    type StructuralSpike,
  } from "../../lib/reviewSignals.ts"

  export let data: ReviewDocument
  export let signals: ReviewSignals | null = null
  export let signalsMap: Map<string, FileSignals> = new Map()
  export let viewedFiles: Record<string, boolean> = {}
  export let onOpenFile: (path: string, line?: number) => void = () => {}
  export let onOpenSignals: (category: ReviewSignalCategory) => void = () => {}

  const baseName = (path: string) => path.split("/").at(-1) ?? path
  const sourceLabel = (id: string) => id.slice(0, 7)

  $: summary = signals?.summary ?? null
  $: breachCount = summary ? summary.highRiskFiles + summary.mediumRiskFiles : 0
  $: allClear = Boolean(summary) && breachCount === 0 && (signals?.items.length ?? 0) === 0
  $: recommended = recommendedStartFile(data.diff.files, signalsMap)
  $: recommendedPath = recommended ? diffFilePath(recommended) : ""
  $: recommendedReasons = recommendedPath ? signalsMap.get(recommendedPath)?.riskReasons ?? [] : []
  $: spikes = topStructuralSpikes(signals, 5)
  $: totalViewed = data.diff.files.filter((file) => viewedFiles[diffFilePath(file)] ?? viewedFiles[file.oldPath]).length
  $: safety = summary
    ? [
        { category: "test_gap" as const, label: "Files without a matching test change", count: summary.untestedFiles, icon: FlaskConical },
        { category: "weakened_test" as const, label: "Weakened tests", count: summary.weakenedTests, icon: TriangleAlert },
        { category: "escape_hatch" as const, label: "Escape hatches added", count: summary.escapeHatches, icon: ShieldAlert },
        { category: "high_risk_path" as const, label: "High-risk paths touched", count: summary.highRiskPaths, icon: Radar },
      ].filter((row) => row.count > 0)
    : []

  function spikeChips(spike: StructuralSpike) {
    const fanIn = signalsMap.get(spike.path)?.changedSymbols.find(
      (symbol) => symbol.line >= spike.fn.startLine && symbol.line <= spike.fn.endLine,
    ) ?? null
    return formatFunctionMetricChips(spike.fn, fanIn)
  }
</script>

<article class="overview">
  <header class="hero">
    <p class="eyebrow">{data.project} · {data.source.kind === "pr" ? "pull request" : "commit range"}</p>
    <h1>{data.title}</h1>
    <div class="source-line">
      {#if data.source.prUrl && /^https?:\/\//i.test(data.source.prUrl)}
        <a class="source-link" href={data.source.prUrl} target="_blank" rel="noreferrer">
          {data.source.prNumber ? `PR #${data.source.prNumber}` : "Pull request"}
        </a>
      {:else}
        <span class="branch">{data.source.baseRef} → {data.source.headRef}</span>
      {/if}
      <span class="sha">{sourceLabel(data.source.baseSha)} → {sourceLabel(data.source.headSha)}</span>
    </div>
    <div class="viewed">
      <div class="viewed-copy">
        <span>{totalViewed} / {data.diff.files.length} viewed</span>
        <progress aria-label="Files viewed" value={totalViewed} max={Math.max(data.diff.files.length, 1)}></progress>
      </div>
      {#if data.source.commits.length}
        <details class="commits">
          <summary>
            <GitCommitHorizontal size={14} strokeWidth={1.75} aria-hidden="true" />
            {data.source.commits.length} {data.source.commits.length === 1 ? "commit" : "commits"}
            <ChevronRight size={13} strokeWidth={1.75} aria-hidden="true" />
          </summary>
          <ol>
            {#each data.source.commits as commit (commit.sha)}
              <li><code>{sourceLabel(commit.sha)}</code><span>{commit.subject}</span></li>
            {/each}
          </ol>
        </details>
      {/if}
    </div>
  </header>

  <div class="card-grid">
    <section class="card" aria-labelledby="risk-breakdown">
      <h2 id="risk-breakdown">Risk Breakdown</h2>
      {#if summary}
        {#if allClear}
          <p class="all-clear"><CircleCheck size={18} strokeWidth={1.75} aria-hidden="true" /> All clear · 0 threshold breaches</p>
        {:else}
          <div class="risk-counts">
            <div class="risk-count high"><strong>{summary.highRiskFiles}</strong><span>High</span></div>
            <div class="risk-count medium"><strong>{summary.mediumRiskFiles}</strong><span>Medium</span></div>
            <div class="risk-count low"><strong>{summary.lowRiskFiles}</strong><span>Low</span></div>
            <div class="risk-count noise"><strong>{summary.noiseFiles}</strong><span>Noise</span></div>
          </div>
        {/if}
        <div class="chips">
          {#if allClear}
            <span class="pill">{summary.lowRiskFiles} low</span>
            <span class="pill">{summary.noiseFiles} noise</span>
          {:else if signals?.items.length}
            <span class="pill">{signals.items.length} signals</span>
          {/if}
          <span class="pill">{summary.complexitySpikes} complexity spikes</span>
          <span class="pill">{summary.untestedFiles} untested</span>
          <span class="pill">{summary.escapeHatches} escape hatches</span>
          <span class="pill">{summary.highRiskPaths} high-risk paths</span>
        </div>
        {#if !summary.historyAvailable}
          <p class="history-note"><History size={14} strokeWidth={1.75} aria-hidden="true" /> Shallow clone · git history skipped</p>
        {/if}
      {:else}
        <p class="quiet-state">Deterministic signals are not embedded in this review.</p>
        <p class="history-note">Risk scoring, co-change history, and structural spikes appear when signals are available.</p>
      {/if}
    </section>

    <section class="card start-card" aria-labelledby="recommended-start">
      <h2 id="recommended-start">Recommended Start</h2>
      {#if recommended}
        <p class="start-file" title={recommendedPath}>{recommendedPath}</p>
        {#if recommendedReasons.length}
          <ul class="reason-list">
            {#each recommendedReasons as reason}
              <li>{reason}</li>
            {/each}
          </ul>
        {:else}
          <p class="quiet-state">No threshold breaches in this file. It is the largest substantive change.</p>
        {/if}
        <button class="primary" type="button" onclick={() => onOpenFile(recommendedPath)}>
          Open {baseName(recommendedPath)} in Diff
          <ArrowRight size={15} strokeWidth={1.75} aria-hidden="true" />
        </button>
      {:else}
        <p class="quiet-state">
          {data.diff.files.length
            ? "No substantive files: every change here is noise."
            : "No changed files to review."}
        </p>
      {/if}
    </section>
  </div>

  {#if summary?.missingCoChanges.length}
    <section class="block" aria-labelledby="missing-co-changes">
      <h2 id="missing-co-changes">Missing Co-Changes</h2>
      <ul class="row-list">
        {#each summary.missingCoChanges as coChange (coChange.changedPath + coChange.expectedPath)}
          <li>
            <button class="row" type="button" onclick={() => onOpenFile(coChange.changedPath)}>
              <span class="row-main">
                <span class="row-path">{coChange.changedPath}</span>
                <span class="row-detail">expected {coChange.expectedPath}</span>
              </span>
              <span class="row-meta">{coChange.confidencePct}% · {coChange.coChangeCount}/{coChange.totalTouches} co-changes</span>
              <ChevronRight size={14} strokeWidth={1.75} aria-hidden="true" />
            </button>
          </li>
        {/each}
      </ul>
    </section>
  {/if}

  {#if spikes.length}
    <section class="block" aria-labelledby="structural-spikes">
      <h2 id="structural-spikes">Top Structural Spikes</h2>
      <ul class="row-list">
        {#each spikes as spike (spike.path + spike.fn.name + spike.fn.startLine)}
          {@const chips = spikeChips(spike)}
          <li>
            <button class="row" type="button" onclick={() => onOpenFile(spike.path, spike.fn.startLine)}>
              <span class="row-main">
                <span class="row-path">{spike.path}</span>
                <span class="row-detail mono">{spike.fn.name}() · line {spike.fn.startLine}</span>
              </span>
              <span class="chips">
                {#each chips as chip}
                  <span class="pill mono">{chip}</span>
                {/each}
              </span>
              <ChevronRight size={14} strokeWidth={1.75} aria-hidden="true" />
            </button>
          </li>
        {/each}
      </ul>
    </section>
  {/if}

  {#if safety.length}
    <section class="block" aria-labelledby="test-gaps">
      <h2 id="test-gaps">Test Gaps &amp; Safety</h2>
      <ul class="row-list">
        {#each safety as row (row.category)}
          {@const Icon = row.icon}
          <li>
            <button class="row" type="button" onclick={() => onOpenSignals(row.category)}>
              <span class="row-main">
                <Icon size={15} strokeWidth={1.75} aria-hidden="true" />
                <span class="row-path">{row.label}</span>
              </span>
              <span class="row-meta">{row.count}</span>
              <ChevronRight size={14} strokeWidth={1.75} aria-hidden="true" />
            </button>
          </li>
        {/each}
      </ul>
    </section>
  {/if}

  {#if data.reviews.length}
    <section class="block" aria-labelledby="reviewer-summaries">
      <h2 id="reviewer-summaries">AI Reviewer Summaries</h2>
      <div class="reviewer-grid">
        {#each data.reviews as review (review.personaId)}
          <article class="reviewer-card">
            <header>
              <strong>{review.personaName}</strong>
              <span class="status" class:failed={review.status !== "ok"}>{review.status}</span>
            </header>
            <p>{review.summary || review.errorMessage || "No summary provided."}</p>
            {#if review.findings.length}
              <span class="pill">{review.findings.length} findings</span>
            {/if}
          </article>
        {/each}
      </div>
    </section>
  {/if}
</article>

<style>
  .overview {
    max-width: 980px;
    margin: 0 auto;
    padding: 40px clamp(16px, 3vw, 32px) 72px;
  }
  .hero {
    padding-bottom: 26px;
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
    margin: 0 0 12px;
    max-width: 22ch;
    font: 38px/1.14 var(--rv-display);
    letter-spacing: -0.03em;
  }
  .source-line {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 8px;
    margin-bottom: 18px;
    font: 11px var(--rv-mono);
    color: var(--rv-muted);
  }
  .source-link,
  .branch {
    padding: 4px 8px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-accent);
    text-decoration: none;
  }
  .source-link:hover {
    background: var(--rv-accent-soft);
  }
  .sha {
    letter-spacing: 0.02em;
  }
  .viewed {
    display: grid;
    gap: 10px;
  }
  .viewed-copy {
    display: grid;
    gap: 5px;
    color: var(--rv-muted);
    font: 11px var(--rv-mono);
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
  .commits summary {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 4px 8px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    color: var(--rv-muted);
    font: 600 11px var(--rv-sans);
    cursor: pointer;
    list-style: none;
  }
  .commits summary::-webkit-details-marker {
    display: none;
  }
  .commits[open] summary :global(svg:last-child) {
    rotate: 90deg;
  }
  .commits ol {
    margin: 8px 0 0;
    padding: 8px 10px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
    list-style: none;
    max-height: 220px;
    overflow: auto;
  }
  .commits li {
    display: flex;
    gap: 10px;
    padding: 4px 0;
    color: var(--rv-text);
    font-size: 12px;
  }
  .commits code {
    flex: 0 0 auto;
    color: var(--rv-accent);
    font: 10px var(--rv-mono);
  }
  .card-grid {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 14px;
    margin-top: 22px;
  }
  .card,
  .block {
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
  }
  .card {
    padding: 18px 18px 16px;
    background: var(--rv-surface);
  }
  .card h2,
  .block h2 {
    margin: 0 0 12px;
    font: 20px/1.2 var(--rv-display);
    letter-spacing: -0.02em;
  }
  .all-clear {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: 0 0 12px;
    padding: 10px 12px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-accent-soft);
    color: var(--rv-accent);
    font: 600 13px var(--rv-sans);
  }
  .risk-counts {
    display: grid;
    grid-template-columns: repeat(4, minmax(0, 1fr));
    gap: 8px;
    margin-bottom: 12px;
  }
  .risk-count {
    display: grid;
    gap: 2px;
    padding: 9px 10px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface-soft);
  }
  .risk-count strong {
    font: 23px/1 var(--rv-display);
    font-variant-numeric: tabular-nums;
  }
  .risk-count span {
    color: var(--rv-muted);
    font: 600 10px var(--rv-sans);
    letter-spacing: 0.04em;
    text-transform: uppercase;
  }
  .risk-count.high strong {
    color: var(--rv-danger);
  }
  .risk-count.medium strong {
    color: var(--rv-amber);
  }
  .risk-count.low strong {
    color: var(--rv-info);
  }
  .risk-count.noise strong {
    color: var(--rv-faint);
  }
  .chips {
    display: flex;
    flex-wrap: wrap;
    gap: 5px;
  }
  .pill {
    display: inline-flex;
    align-items: center;
    min-height: 19px;
    padding: 2px 8px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-rail-text);
    font: 600 10px var(--rv-sans);
    white-space: nowrap;
  }
  .pill.mono {
    font-family: var(--rv-mono);
    font-variant-numeric: tabular-nums;
    letter-spacing: 0;
  }
  .history-note {
    display: flex;
    align-items: center;
    gap: 6px;
    margin: 12px 0 0;
    color: var(--rv-faint);
    font-size: 11px;
  }
  .quiet-state {
    margin: 0;
    color: var(--rv-muted);
    font-size: 13px;
  }
  .start-card {
    background: var(--rv-surface-soft);
  }
  .start-file {
    margin: 0 0 8px;
    overflow-wrap: anywhere;
    color: var(--rv-text);
    font: 600 12px var(--rv-mono);
  }
  .reason-list {
    display: flex;
    flex-wrap: wrap;
    gap: 5px;
    margin: 0 0 14px;
    padding: 0;
    list-style: none;
  }
  .reason-list li {
    padding: 2px 8px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface);
    color: var(--rv-rail-text);
    font: 600 10px var(--rv-sans);
  }
  .primary {
    display: inline-flex;
    align-items: center;
    gap: 7px;
    max-width: 100%;
    padding: 8px 13px;
    border: 1px solid var(--rv-accent);
    border-radius: var(--rv-radius);
    background: var(--rv-accent);
    color: var(--rv-surface);
    font: 600 12px var(--rv-sans);
    cursor: pointer;
  }
  .primary:hover {
    background: #1f482d;
  }
  .block {
    margin-top: 14px;
    padding: 16px 14px 10px;
    background: var(--rv-surface);
  }
  .block h2 {
    padding-inline: 4px;
  }
  .row-list {
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .row-list li + li {
    border-top: 1px solid var(--rv-line);
  }
  .row {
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
  .row:hover {
    background: var(--rv-surface-soft);
  }
  .row-main {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 4px 8px;
    min-width: 0;
    flex: 1;
  }
  .row-path {
    overflow-wrap: anywhere;
    font: 600 12px var(--rv-mono);
  }
  .row-detail {
    color: var(--rv-muted);
    font-size: 11px;
  }
  .row-detail.mono {
    font-family: var(--rv-mono);
  }
  .row-meta {
    flex: 0 0 auto;
    color: var(--rv-muted);
    font: 10px var(--rv-mono);
    font-variant-numeric: tabular-nums;
  }
  .row .chips {
    flex: 0 1 auto;
  }
  .reviewer-grid {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 10px;
    padding-inline: 4px;
    padding-bottom: 6px;
  }
  .reviewer-card {
    padding: 12px;
    border: 1px solid var(--rv-line);
    border-radius: var(--rv-radius);
    background: var(--rv-surface);
  }
  .reviewer-card header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    margin-bottom: 6px;
  }
  .reviewer-card strong {
    font: 600 13px var(--rv-sans);
  }
  .reviewer-card p {
    margin: 0 0 8px;
    color: var(--rv-muted);
    font-size: 12px;
    line-height: 1.45;
  }
  .status {
    padding: 2px 7px;
    border: 1px solid var(--rv-line);
    border-radius: 9px 2px;
    background: var(--rv-surface-soft);
    color: var(--rv-accent);
    font: 600 10px var(--rv-mono);
  }
  .status.failed {
    background: var(--rv-danger-bg);
    color: var(--rv-danger);
  }
  @media (max-width: 760px) {
    .overview {
      padding: 28px 16px 56px;
    }
    .hero h1 {
      font-size: 30px;
    }
    .card-grid,
    .reviewer-grid {
      grid-template-columns: minmax(0, 1fr);
    }
    .risk-counts {
      grid-template-columns: repeat(2, minmax(0, 1fr));
    }
    .row {
      flex-wrap: wrap;
    }
  }
</style>
