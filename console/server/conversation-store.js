// Whole task conversations for search and message links. They are read only
// through `factory sessions` pages and kept in memory, bounded by age and
// size; nothing here writes to disk.

export const QUERY_MAX = 200;
export const SNIPPET_RADIUS = 60;
export const FULL_PAGE = 1000;
// At most this many `factory sessions` pages for one task.
export const MAX_MESSAGES = 10_000;

const textOf = (value) => (typeof value === 'string' ? value : '');

// One compact copy of a message: no field the console does not show.
function compact(message) {
    return {
        anchor: textOf(message?.anchor), sessionId: message?.sessionId ?? null, sessionRole: message?.sessionRole ?? null,
        engine: message?.engine ?? null, attempt: message?.attempt ?? null, role: message?.role ?? null,
        timestamp: message?.timestamp ?? null, text: textOf(message?.text),
        tools: (Array.isArray(message?.tools) ? message.tools : []).map((tool) => ({ name: textOf(tool?.name), input: textOf(tool?.input), outputLength: tool?.outputLength ?? null })),
    };
}

function sizeOf(messages) {
    let size = 0;
    for (const message of messages) {
        size += 200 + 2 * (message.anchor.length + message.text.length);
        for (const tool of message.tools) size += 64 + 2 * (tool.name.length + tool.input.length);
    }
    return size;
}

// Every page of one conversation, from offset 0 until nextOffset is null.
// A transcript that grows meanwhile can repeat a message; its anchor keeps one.
// first: the page at offset 0 when the caller has already read it.
export async function readWholeConversation(readPage, { maxMessages = MAX_MESSAGES, first = null } = {}) {
    const messages = [];
    const seen = new Set();
    let offset = 0;
    let page = null;
    let truncated = false;
    for (;;) {
        page = offset === 0 && first ? first : await readPage({ offset, limit: FULL_PAGE });
        for (const message of Array.isArray(page?.messages) ? page.messages : []) {
            const item = compact(message);
            if (item.anchor && seen.has(item.anchor)) continue;
            seen.add(item.anchor);
            messages.push(item);
        }
        const next = page?.paging?.nextOffset;
        if (!Number.isInteger(next) || next <= offset) break;
        if (messages.length >= maxMessages) { truncated = true; break; }
        offset = next;
    }
    const { messages: _last, paging, ...meta } = page ?? {};
    const indexTotal = Number.isInteger(paging?.total) ? paging.total : messages.length;
    return { meta, messages, total: messages.length, indexTotal, truncated };
}

// Whether a page can be cut from a whole read: it holds at least one message,
// and in a truncated read the whole page lies within what was read. A page at
// or past the end is read live, so new messages are seen.
export function pageFits(whole, offset, limit) {
    if (offset >= whole.total) return false;
    return !whole.truncated || offset + limit <= whole.total;
}

// One page in the `factory sessions` shape, cut from a whole read.
export function pageOf(whole, offset, limit) {
    const messages = whole.messages.slice(offset, offset + limit);
    const total = whole.truncated ? Math.max(whole.indexTotal, whole.total) : whole.total;
    const next = offset + messages.length;
    return { ...whole.meta, messages, paging: { offset, limit, returned: messages.length, total, nextOffset: next < total ? next : null } };
}

// Case-insensitive literal match: the query is never compiled as a pattern.
function findIn(text, needle) {
    if (!text) return -1;
    return text.toLowerCase().indexOf(needle);
}

export function snippetAround(text, index, length, radius = SNIPPET_RADIUS) {
    const flat = (value) => value.replace(/\s+/g, ' ');
    // Lower-casing can change a string's length; then the match position is unknown.
    if (index < 0 || text.toLowerCase().length !== text.length) return flat(text.slice(0, 2 * radius)) + (text.length > 2 * radius ? '...' : '');
    const start = Math.max(0, index - radius);
    const end = Math.min(text.length, index + length + radius);
    return `${start > 0 ? '...' : ''}${flat(text.slice(start, end))}${end < text.length ? '...' : ''}`;
}

const toolText = (tool) => `${tool.name} ${tool.input}`;

// One match per matching message, its text first, then its tool steps; only
// positions, so a search builds snippets for the results it returns.
export function findMatches(messages, query) {
    const needle = query.toLowerCase();
    const matches = [];
    messages.forEach((message, index) => {
        let at = findIn(message.text, needle);
        if (at >= 0) return matches.push({ index, field: 'text', tool: -1, at });
        const tool = message.tools.findIndex((step) => (at = findIn(toolText(step), needle)) >= 0);
        if (tool >= 0) matches.push({ index, field: 'tool', tool, at });
    });
    return matches;
}

// The result a match gives: its message, where it is and a snippet.
export function describeMatch(messages, match, query) {
    const message = messages[match.index];
    const text = match.field === 'text' ? message.text : toolText(message.tools[match.tool]);
    return {
        index: match.index, anchor: message.anchor, sessionId: message.sessionId, sessionRole: message.sessionRole, role: message.role,
        timestamp: message.timestamp, field: match.field, snippet: snippetAround(text, match.at, query.length),
    };
}

export function searchMessages(messages, query) {
    return findMatches(messages, query).map((match) => describeMatch(messages, match, query));
}

// The message a link names: an anchor, or a session at a time (an event's
// session: its last message at or before the time, else its first one).
export function locateMessage(messages, target) {
    if (target?.anchor) return messages.findIndex((message) => message.anchor === target.anchor);
    if (!target?.session) return -1;
    const at = target.at ? Date.parse(target.at) : NaN;
    let first = -1;
    let before = -1;
    messages.forEach((message, index) => {
        if (message.sessionId !== target.session) return;
        if (first < 0) first = index;
        const time = Date.parse(message.timestamp ?? '');
        if (!Number.isNaN(at) && !Number.isNaN(time) && time <= at) before = index;
    });
    return before >= 0 ? before : first;
}

// Least recently used entries go first when the size bound is reached. Reads
// run one at a time, so a search over many tasks never starts many children;
// an urgent read (a message link) goes ahead of the queued ones.
export class ConversationStore {
    constructor({ ttlMs = 30_000, maxBytes = 32 * 1024 * 1024, maxMessages = MAX_MESSAGES, concurrency = 1, now = Date.now } = {}) {
        Object.assign(this, { ttlMs, maxBytes, maxMessages, concurrency, now });
        this.entries = new Map();
        this.pending = new Map();
        this.waiting = new Map();
        this.bytes = 0;
        this.active = 0;
        this.queue = [];
    }

    // A fresh whole read, or null; never starts one.
    peek(key) { return this.fresh(key); }

    fresh(key) {
        const entry = this.entries.get(key);
        if (!entry) return null;
        if (this.now() - entry.at >= this.ttlMs) { this.drop(key); return null; }
        this.entries.delete(key);
        this.entries.set(key, entry);
        return entry.value;
    }

    drop(key) {
        const entry = this.entries.get(key);
        if (!entry) return;
        this.bytes -= entry.size;
        this.entries.delete(key);
    }

    keep(key, value) {
        this.drop(key);
        const size = sizeOf(value.messages);
        if (size > this.maxBytes) return;
        while (this.bytes + size > this.maxBytes && this.entries.size) this.drop(this.entries.keys().next().value);
        this.entries.set(key, { at: this.now(), size, value });
        this.bytes += size;
    }

    run(key, job, urgent) {
        return new Promise((resolve, reject) => {
            const start = () => {
                this.waiting.delete(key);
                this.active++;
                job().then(resolve, reject).finally(() => { this.active--; this.queue.shift()?.(); });
            };
            if (this.active < this.concurrency) return start();
            this.waiting.set(key, start);
            if (urgent) this.queue.unshift(start);
            else this.queue.push(start);
        });
    }

    // A queued read that an urgent caller now waits for moves to the front.
    promote(key) {
        const start = this.waiting.get(key);
        const at = start ? this.queue.indexOf(start) : -1;
        if (at > 0) this.queue.unshift(...this.queue.splice(at, 1));
    }

    // Concurrent callers for one key share one read; a failed read is not kept.
    whole(key, readPage, { urgent = false } = {}) {
        const cached = this.fresh(key);
        if (cached) return Promise.resolve(cached);
        if (this.pending.has(key)) {
            if (urgent) this.promote(key);
            return this.pending.get(key);
        }
        const pending = this.run(key, () => readWholeConversation(readPage, { maxMessages: this.maxMessages }), urgent)
            .then((value) => { this.keep(key, value); return value; })
            .finally(() => this.pending.delete(key));
        this.pending.set(key, pending);
        return pending;
    }
}
