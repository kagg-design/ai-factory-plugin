import { useState } from 'react';
import { speakerOf, splitInjected } from '../message-text.js';

// One message of a task conversation: who spoke, when (UTC, shown in local
// time) and what. Long text and tool steps start collapsed.
const LONG_CHARS = 700;
const LONG_LINES = 10;

const SPEAKER_STYLES = {
    orchestrator: 'bg-info-surface text-info',
    worker: 'bg-success-surface text-success',
    operator: 'bg-caution-surface text-caution',
    user: 'bg-muted text-foreground',
    tool: 'bg-muted text-muted-foreground',
    system: 'bg-muted text-muted-foreground',
};

// The speaker label lives with the text rules, so the Node tests check it.
export { speakerOf };

export function localTime(timestamp) {
    const time = timestamp ? new Date(timestamp) : null;
    return time && !Number.isNaN(time.getTime()) ? time.toLocaleString([], { dateStyle: 'medium', timeStyle: 'medium' }) : 'no time';
}

const plural = (count, word) => `${count} ${word}${count === 1 ? '' : 's'}`;

function MessageText({ text }) {
    const lines = text.split('\n');
    const long = text.length > LONG_CHARS || lines.length > LONG_LINES;
    const [open, setOpen] = useState(false);
    const shown = long && !open ? `${lines.slice(0, LONG_LINES).join('\n').slice(0, LONG_CHARS)}...` : text;
    return (
        <div>
            <p className="whitespace-pre-wrap break-words text-sm">{shown}</p>
            {long && (
                <button type="button" className="mt-1 text-xs font-medium text-primary hover:underline" aria-expanded={open} onClick={() => setOpen(!open)}>
                    {open ? 'Show less' : `Show all (${plural(text.length, 'character')})`}
                </button>
            )}
        </div>
    );
}

// Injected runtime text, collapsed: what it is, and its text on demand. It is
// open when a search link points at this message, so a match inside it shows.
function InjectedText({ blocks, open }) {
    const labels = [...new Set(blocks.map((block) => block.label))];
    return (
        <details open={open} className="mt-1 rounded-md border border-border bg-muted/40 text-xs text-muted-foreground" data-testid="injected-text">
            <summary className="cursor-pointer select-none px-3 py-2">Injected system text: {labels.join(', ')}</summary>
            <div className="space-y-2 border-t border-border px-3 py-2">
                {blocks.map((block, index) => (
                    <div key={index}>
                        <span className="font-semibold">{block.label}</span>
                        <p className="whitespace-pre-wrap break-words">{block.text}</p>
                    </div>
                ))}
            </div>
        </details>
    );
}

function ToolSteps({ tools }) {
    const [open, setOpen] = useState(false);
    const names = [...new Set(tools.map((tool) => tool.name || 'tool'))];
    const output = tools.reduce((sum, tool) => sum + (Number.isInteger(tool.outputLength) ? tool.outputLength : 0), 0);
    return (
        <div className="mt-1 rounded-md border border-border bg-muted/40 text-xs">
            <button type="button" className="flex w-full items-center gap-2 px-3 py-2 text-left" aria-expanded={open} onClick={() => setOpen(!open)}>
                <span className={`inline-block text-muted-foreground transition-transform ${open ? 'rotate-90' : ''}`} aria-hidden="true">&#9654;</span>
                <span className="min-w-0 flex-1 truncate">{plural(tools.length, 'tool step')}: {names.slice(0, 4).join(', ')}{names.length > 4 ? ', ...' : ''}</span>
                <span className="flex-shrink-0 text-muted-foreground">{plural(output, 'output character')}</span>
            </button>
            {open && (
                <ol className="space-y-1 border-t border-border px-3 py-2">
                    {tools.map((tool, index) => (
                        <li key={index} className="min-w-0">
                            <span className="font-semibold">{tool.name || 'tool'}</span>
                            {tool.input && <code className="ms-2 break-all font-mono text-muted-foreground">{tool.input}</code>}
                            <span className="ms-2 text-muted-foreground">({Number.isInteger(tool.outputLength) ? plural(tool.outputLength, 'output character') : 'no output'}; output is not shown)</span>
                        </li>
                    ))}
                </ol>
            )}
        </div>
    );
}

export default function MessageItem({ message, highlighted }) {
    const speaker = speakerOf(message);
    const tools = message.tools ?? [];
    const { visible, injected } = splitInjected(message.text, message.role ?? '');
    return (
        <li id={`message-${message.anchor}`} data-anchor={message.anchor}
            className={`scroll-mt-24 rounded-lg px-3 py-2 ${highlighted ? 'bg-primary-surface ring-2 ring-primary' : ''}`}>
            <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs">
                <span className={`inline-flex items-center rounded-full px-2 py-0.5 font-medium ${SPEAKER_STYLES[speaker] ?? SPEAKER_STYLES.system}`}>{speaker}</span>
                <time dateTime={message.timestamp ?? undefined} title={message.timestamp ? `${message.timestamp} (UTC)` : undefined} className="text-muted-foreground">{localTime(message.timestamp)}</time>
                <span className="min-w-0 truncate text-muted-foreground">{message.sessionRole ?? 'session'} {message.sessionId}{message.attempt ? `, attempt ${message.attempt}` : ''}</span>
            </div>
            {visible && <div className="mt-1"><MessageText text={visible} /></div>}
            {injected.length > 0 && <InjectedText blocks={injected} open={Boolean(highlighted)} />}
            {tools.length > 0 && <ToolSteps tools={tools} />}
        </li>
    );
}
