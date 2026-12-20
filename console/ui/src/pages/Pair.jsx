import { useEffect, useState } from 'react';
import { Card } from '../components/base.jsx';
import GapBanner from '../components/GapBanner.jsx';
import { pairWith } from '../live.js';
import { paths } from '../routes.js';

// #/pair?code=<code>, the link `factory console pair` prints: exchanges the
// one-time code for this browser's paired cookie, then opens the inbox.
export default function Pair({ code }) {
    const [error, setError] = useState(null);
    useEffect(() => {
        // The code leaves the address bar and the history entry at once.
        window.history.replaceState(null, '', paths.pair());
        if (!code) return setError('This link has no pairing code.');
        pairWith(code).then(() => { window.location.hash = paths.inbox(); }, (failure) => setError(failure.message));
    }, [code]);

    return (
        <Card className="space-y-3 p-4">
            <h1 className="text-lg font-semibold text-foreground">Pair this browser</h1>
            {!error && <p className="text-sm text-muted-foreground">Pairing...</p>}
            {error && (
                <GapBanner tone="danger" title="This browser was not paired">
                    {error.includes('factory console pair') ? error : `${error} On the laptop, run 'factory console pair' (or 'factory console pair --phone' for your phone) in PowerShell and open the new link it prints.`}
                </GapBanner>
            )}
        </Card>
    );
}
