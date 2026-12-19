// Server-sent events. Every message gets an ID `<instance>-<n>` and stays in
// a ring buffer, so a client that reconnects with Last-Event-ID receives what
// it missed. A client whose ID is from another console instance, or older
// than the buffer, gets one `resync` message and reloads its snapshot.

export class SseHub {
    constructor({ instanceId, bufferSize = 500, heartbeatMs = 15_000, retryMs = 3_000, onClientsChanged = () => {} }) {
        Object.assign(this, { instanceId, bufferSize, heartbeatMs, retryMs, onClientsChanged });
        this.sequence = 0;
        this.buffer = [];
        this.clients = new Set();
        this.heartbeat = null;
    }

    static frame({ id, type, data }) {
        const lines = id ? [`id: ${id}`] : [];
        lines.push(`event: ${type}`);
        for (const line of JSON.stringify(data).split('\n')) lines.push(`data: ${line}`);
        return `${lines.join('\n')}\n\n`;
    }

    publish(type, data) {
        const message = { id: `${this.instanceId}-${++this.sequence}`, type, data };
        this.buffer.push(message);
        if (this.buffer.length > this.bufferSize) this.buffer.shift();
        const text = SseHub.frame(message);
        for (const client of this.clients) client.write(text);
        return message.id;
    }

    // The messages after `lastEventId`, or null when they cannot be replayed.
    missedSince(lastEventId) {
        const match = /^(.+)-(\d+)$/.exec(String(lastEventId ?? ''));
        if (!match || match[1] !== this.instanceId) return null;
        const seen = Number(match[2]);
        if (seen > this.sequence) return null;
        if (seen === this.sequence) return [];
        const first = this.buffer[0];
        const firstSeen = first ? Number(first.id.slice(this.instanceId.length + 1)) : this.sequence + 1;
        if (seen + 1 < firstSeen) return null;
        return this.buffer.filter((message) => Number(message.id.slice(this.instanceId.length + 1)) > seen);
    }

    subscribe(request, response) {
        response.writeHead(200, {
            'Content-Type': 'text/event-stream; charset=utf-8',
            'Cache-Control': 'no-store',
            Connection: 'keep-alive',
            'X-Accel-Buffering': 'no',
        });
        response.write(`retry: ${this.retryMs}\n\n`);
        const lastEventId = request.headers['last-event-id'];
        const hello = { instanceId: this.instanceId, lastId: this.sequence ? `${this.instanceId}-${this.sequence}` : null };
        response.write(SseHub.frame({ type: 'hello', data: hello }));
        if (lastEventId !== undefined && lastEventId !== '') {
            const missed = this.missedSince(lastEventId);
            if (missed === null) {
                response.write(SseHub.frame({ type: 'resync', data: { reason: 'Last-Event-ID is from another console run or older than the replay buffer.' } }));
            } else {
                for (const message of missed) response.write(SseHub.frame(message));
            }
        }
        const client = { write: (text) => response.write(text), end: () => response.end() };
        this.clients.add(client);
        this.startHeartbeat();
        this.onClientsChanged(this.clients.size);
        request.on('close', () => {
            this.clients.delete(client);
            if (this.clients.size === 0) this.stopHeartbeat();
            this.onClientsChanged(this.clients.size);
        });
    }

    startHeartbeat() {
        if (this.heartbeat) return;
        this.heartbeat = setInterval(() => { for (const client of this.clients) client.write(': ping\n\n'); }, this.heartbeatMs);
        this.heartbeat.unref?.();
    }

    stopHeartbeat() {
        clearInterval(this.heartbeat);
        this.heartbeat = null;
    }

    close() {
        this.stopHeartbeat();
        for (const client of this.clients) client.end();
        this.clients.clear();
    }
}
