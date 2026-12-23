// Text that the agent runtime injects into a user turn of a transcript, not
// text a person or a model wrote: reminders, the tool list kept across a
// summary and the caveat and output of a local slash command. The conversation
// shows it collapsed. The slash command itself (command-name and command-args)
// is what the operator typed, so it stays visible as their text. Only user
// turns are split: an assistant turn that quotes such tags keeps them as text.
// Plain functions without React, so the Node tests use them too.

const INJECTED_TAGS = ['system-reminder', 'tools-used-before-summary', 'local-command-caveat', 'local-command-stdout', 'local-command-stderr'];
const COMMAND_TAGS = ['command-name', 'command-message', 'command-args'];
const BLOCK = new RegExp(`<(${[...INJECTED_TAGS, ...COMMAND_TAGS].join('|')})>([\\s\\S]*?)</\\1>`, 'g');

const LABELS = {
    'system-reminder': 'System reminder', 'tools-used-before-summary': 'Tools used before a summary', 'local-command-caveat': 'Local command caveat',
    'local-command-stdout': 'Local command output', 'local-command-stderr': 'Local command error output',
};

// { visible, injected: [{ tag, label, text }], command }: the message text
// without its injected blocks, those blocks in their order, and the slash
// command the operator typed ("/factory go 123"), which leads the visible text.
// command-message repeats the command's name and is dropped. An unclosed tag
// stays text, and so does every tag outside a user turn.
export function splitInjected(text, role = 'user') {
    const source = typeof text === 'string' ? text : '';
    if (role !== 'user') return { visible: source, injected: [], command: null };
    const injected = [];
    const parts = { 'command-name': '', 'command-args': '' };
    let found = false;
    const rest = source.replace(BLOCK, (_, tag, inner) => {
        found = true;
        if (tag in parts) parts[tag] = parts[tag] || inner.trim();
        else if (!COMMAND_TAGS.includes(tag)) injected.push({ tag, label: LABELS[tag], text: inner.trim() });
        return '';
    });
    if (!found) return { visible: source, injected, command: null };
    const command = [parts['command-name'], parts['command-args']].filter(Boolean).join(' ') || null;
    const visible = [command, rest.replace(/\n{3,}/g, '\n\n').trim()].filter(Boolean).join('\n\n');
    return { visible, injected, command };
}

// The speaker label: 'tool' for a turn that only ran tools, 'system' for a
// user turn of injected text only, the session's role for its assistant turns,
// 'operator' for a person writing to an orchestrator and for a slash command
// the operator typed.
export function speakerOf(message) {
    const tools = message.tools ?? [];
    if (!message.text && tools.length) return 'tool';
    const { visible, injected, command } = splitInjected(message.text, message.role ?? '');
    if (command) return 'operator';
    if (!visible && injected.length) return tools.length ? 'tool' : 'system';
    if (message.role === 'assistant') return message.sessionRole ?? 'assistant';
    if (message.role === 'user') return message.sessionRole === 'orchestrator' ? 'operator' : 'user';
    return message.role ?? 'system';
}
