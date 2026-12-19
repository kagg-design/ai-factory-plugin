import { useEffect, useState } from 'react';

// The same key and rule as public/theme.js, which sets the class before the first paint.
// `system` is stored as the absence of a value.
const STORAGE_KEY = 'theme';
const CHANGE_EVENT = 'console:theme';
const DARK_QUERY = '(prefers-color-scheme: dark)';

export function readThemePreference() {
    try {
        const stored = window.localStorage.getItem(STORAGE_KEY);
        return stored === 'light' || stored === 'dark' ? stored : 'system';
    } catch {
        return 'system';
    }
}

export function resolveTheme(preference) {
    if (preference !== 'system') return preference;
    return window.matchMedia(DARK_QUERY).matches ? 'dark' : 'light';
}

export function setThemePreference(preference) {
    try {
        if (preference === 'system') window.localStorage.removeItem(STORAGE_KEY);
        else window.localStorage.setItem(STORAGE_KEY, preference);
    } catch {
        // Not remembered, but still applied to this page.
    }
    document.documentElement.classList.toggle('dark', resolveTheme(preference) === 'dark');
    window.dispatchEvent(new CustomEvent(CHANGE_EVENT));
}

export function useTheme() {
    const [preference, setPreference] = useState(readThemePreference);
    useEffect(() => {
        const media = window.matchMedia(DARK_QUERY);
        const sync = () => {
            const current = readThemePreference();
            setPreference(current);
            document.documentElement.classList.toggle('dark', resolveTheme(current) === 'dark');
        };
        window.addEventListener(CHANGE_EVENT, sync);
        window.addEventListener('storage', sync);
        media.addEventListener('change', sync);
        return () => {
            window.removeEventListener(CHANGE_EVENT, sync);
            window.removeEventListener('storage', sync);
            media.removeEventListener('change', sync);
        };
    }, []);
    return { preference, setPreference: setThemePreference };
}
