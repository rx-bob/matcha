<script lang="ts">
  import { Copy, Send, Square, ChevronUp } from "@lucide/svelte";
  import { onDestroy, tick } from "svelte";
  import { copyText } from "../../lib/clipboard.ts";
  import { renderReviewMarkdown } from "../../lib/reviewMarkdown.ts";
  import type { BackendCatalogEntry, createReviewApi } from "../../lib/reviewNav.ts";
  import { AGENT_BACKENDS, BACKEND_MODELS, formatDiscussionPrompt, saveAgentPreference, type AgentBackend, type FindingThread, type ThreadMessage } from "../../lib/reviewThreads.ts";
  import type { ReviewFinding } from "../../lib/reviewTypes.ts";

  export let finding: ReviewFinding;
  export let thread: FindingThread;
  export let catalog: BackendCatalogEntry[] = [];
  export let api: ReturnType<typeof createReviewApi> | undefined = undefined;
  export let onChange: (patch: Partial<FindingThread>) => void;
  export let onCollapse: () => void;

  let draft = "";
  let custom = false;
  let customModel = "";
  let request: AbortController | undefined;
  let issue = "";
  let pendingLabel = "";
  let messageList: HTMLDivElement;

  $: backend = catalog.find((entry) => entry.id === thread.backend);
  $: models = backend?.models.length ? backend.models : BACKEND_MODELS[thread.backend].map((id) => ({ id, name: id }));
  $: customSelected = custom || !models.some((model) => model.id === thread.model);
  $: model = custom ? customModel.trim() : thread.model;
  $: lastMessage = thread.messages.at(-1);
  $: canSendLive = Boolean(api?.online && backend?.available !== false && model);
  $: if (thread.messages.length && messageList) {
    const list = messageList;
    void tick().then(() => { list.scrollTop = list.scrollHeight; });
  }

  function chooseBackend(id: AgentBackend) {
    const next = catalog.find((entry) => entry.id === id)?.models[0]?.id ?? BACKEND_MODELS[id][0];
    chooseModel(next, id);
  }

  function chooseModel(next: string, id = thread.backend) {
    custom = false;
    customModel = "";
    saveAgentPreference(id, next);
    onChange({ backend: id, model: next, sessionId: undefined });
  }

  function updateCustom(value: string) {
    custom = true;
    customModel = value;
    if (!value.trim()) return;
    saveAgentPreference(thread.backend, value);
    onChange({ model: value.trim(), sessionId: undefined });
  }

  function makeMessage(role: "user" | "assistant", text: string): ThreadMessage {
    return { id: crypto.randomUUID?.() ?? `${Date.now()}-${Math.random()}`, role, text, createdAt: new Date().toISOString() };
  }

  async function send(retry = false) {
    if (!model || request) return;
    const question = draft.trim();
    if (retry ? lastMessage?.role !== "user" : !question) return;
    const messages = retry ? thread.messages : [...thread.messages, makeMessage("user", question)];
    if (!retry) {
      onChange({ messages });
      draft = "";
    }
    if (!api || !canSendLive) return;
    const selected = { backend: thread.backend, model };
    const controller = new AbortController();
    request = controller;
    pendingLabel = `${selected.backend} (${selected.model})`;
    issue = "";
    try {
      const result = await api.discussFinding({
        findingId: finding.id,
        title: finding.title,
        reason: finding.reason,
        severity: finding.severity,
        suggestedFix: finding.suggestedFix,
        anchor: finding.anchor,
        sessionId: thread.sessionId,
        ...selected,
        messages: messages.flatMap(({ role, text }) => role === "notice" ? [] : [{ role, text }]),
      }, controller.signal);
      if (controller.signal.aborted) return;
      if (!result.available || !result.reply) {
        issue = result.message ?? "The agent returned no reply.";
        return;
      }
      onChange({
        messages: [...messages, { ...makeMessage("assistant", result.reply), ...selected }],
        sessionId: result.sessionId ?? undefined,
      });
    } catch (error) {
      if (!controller.signal.aborted) issue = error instanceof Error ? error.message : "Unable to reach the agent.";
    } finally {
      if (request === controller) request = undefined;
    }
  }

  function stop() {
    request?.abort();
    request = undefined;
    issue = "Discussion stopped.";
  }

  function collapseOnEscape(form: HTMLFormElement) {
    const onKeydown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.repeat || document.querySelector(".source-drawer")) return;
      event.preventDefault();
      event.stopPropagation();
      onCollapse();
    };
    form.addEventListener("keydown", onKeydown);
    return { destroy: () => form.removeEventListener("keydown", onKeydown) };
  }

  function copyPrompt() {
    if (draft.trim()) {
      void copyText(formatDiscussionPrompt(finding, thread.messages, draft.trim()), "Discussion prompt copied");
      return;
    }
    const question = lastMessage?.role === "user" ? lastMessage.text : "Explain this finding and suggest how to address it.";
    const history = lastMessage?.role === "user" ? thread.messages.slice(0, -1) : thread.messages;
    void copyText(formatDiscussionPrompt(finding, history, question), "Discussion prompt copied");
  }

  onDestroy(() => request?.abort());
</script>

<section class="finding-thread" aria-label="Finding discussion">
  {#if thread.messages.length}
    <div class="thread-messages" bind:this={messageList} role="log" aria-label="Discussion messages">
      {#each thread.messages as message (message.id)}
        <div class="thread-message" class:user={message.role === "user"}>
          <strong>{message.role === "user" ? "You" : message.backend ?? "Agent"}</strong>
          {#if message.role === "assistant"}
            <div class="thread-markdown">{@html renderReviewMarkdown(message.text)}</div>
          {:else}
            <div class="thread-text">{message.text}</div>
          {/if}
        </div>
      {/each}
    </div>
  {/if}
  <form class="thread-composer" use:collapseOnEscape onsubmit={(event) => { event.preventDefault(); void send(); }}>
    <div class="thread-options">
      <label>Backend
        <select aria-label="Backend" value={thread.backend} disabled={Boolean(request)} onchange={(event) => chooseBackend(event.currentTarget.value as AgentBackend)}>
          {#each AGENT_BACKENDS as id}
            <option value={id}>{id}{catalog.some((entry) => entry.id === id && !entry.available) ? " (unavailable)" : ""}</option>
          {/each}
        </select>
      </label>
      <label>Model
        <select aria-label="Model" value={customSelected ? "" : thread.model} disabled={Boolean(request)} onchange={(event) => {
          const next = event.currentTarget.value;
          if (next) chooseModel(next);
          else { custom = true; customModel = ""; }
        }}>
          {#each models as entry (entry.id)}<option value={entry.id}>{entry.name}</option>{/each}
          <option value="">Custom…</option>
        </select>
      </label>
      {#if customSelected}
        <label>Custom model
          <input value={custom ? customModel : thread.model} disabled={Boolean(request)} oninput={(event) => updateCustom(event.currentTarget.value)} />
        </label>
      {/if}
    </div>
    <textarea aria-label="Discussion question" placeholder="Ask about this finding" rows="2" bind:value={draft} onkeydown={(event) => {
      if (event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return;
      event.preventDefault();
      void send();
    }}></textarea>
    {#if request}
      <div class="thread-status" role="status">Thinking with {pendingLabel}…</div>
    {:else if issue || !api?.online || backend?.available === false}
      <div class="thread-status" role="status">{issue || (!api?.online ? "Serve this review with matcha serve to send questions here." : `${thread.backend} is unavailable on this server.`)}</div>
    {/if}
    <div class="thread-actions">
      {#if request}
        <button type="button" onclick={stop}><Square size={13} strokeWidth={1.75} /> Stop</button>
      {:else}
        <button type="submit" class="primary" disabled={!model || !draft.trim()}><Send size={13} strokeWidth={1.75} /> Send</button>
        {#if canSendLive && lastMessage?.role === "user"}<button type="button" onclick={() => send(true)}>Retry</button>{/if}
        {#if !api?.online || backend?.available === false || issue || lastMessage?.role === "user"}
          <button type="button" onclick={copyPrompt}><Copy size={13} strokeWidth={1.75} /> {api?.online ? "Copy prompt" : `Copy prompt for ${thread.backend}`}</button>
        {/if}
      {/if}
      <button class="collapse-thread" type="button" onclick={onCollapse}><ChevronUp size={13} strokeWidth={1.75} /> Collapse</button>
    </div>
  </form>
</section>

<style>
  .finding-thread { margin-top: 10px; border-top: 1px solid var(--rv-line); min-width: 0; }
  .thread-messages { display: grid; gap: 6px; max-height: 320px; overflow-y: auto; overscroll-behavior: contain; padding: 8px 0; }
  .thread-message { min-width: 0; padding: 6px 8px; border: 1px solid var(--rv-line); border-radius: var(--rv-radius); background: var(--rv-surface); overflow-wrap: anywhere; }
  .thread-message.user { background: var(--rv-accent-soft); }
  .thread-message strong { color: var(--rv-muted); font-size: 11px; }
  .thread-text { white-space: pre-wrap; }
  .thread-markdown :global(p) { margin: 3px 0; }
  .thread-markdown :global(pre) { overflow: auto; }
  .thread-composer { display: grid; gap: 6px; padding: 8px; background: var(--rv-surface-soft); border-radius: var(--rv-radius); }
  .thread-options, .thread-actions { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; }
  label { display: grid; gap: 2px; max-width: 100%; font-size: 11px; font-weight: 650; }
  select, input, textarea, button { min-width: 0; max-width: 100%; border: 1px solid var(--rv-line); border-radius: var(--rv-radius); background: var(--rv-surface); color: inherit; font: inherit; padding: 3px 6px; }
  textarea { resize: vertical; box-sizing: border-box; width: 100%; }
  button { display: inline-flex; gap: 4px; align-items: center; cursor: pointer; }
  button.primary { color: var(--rv-surface); background: var(--rv-accent); border-color: var(--rv-accent); }
  button:disabled { opacity: 0.55; cursor: default; }
  .thread-status { color: var(--rv-amber); font-size: 12px; }
  .collapse-thread { margin-inline-start: auto; }
</style>
