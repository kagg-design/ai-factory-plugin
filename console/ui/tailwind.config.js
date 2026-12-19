import forms from '@tailwindcss/forms';
import defaultTheme from 'tailwindcss/defaultTheme';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));

/**
 * One design-system token as a Tailwind colour. The value lives in a CSS variable in
 * src/styles/app.css and changes with the theme; `color-mix` with `transparent` lets the
 * opacity modifier work on it (`bg-primary/90`), since Tailwind cannot split a variable
 * into channels.
 */
const token = (name) => `color-mix(in oklab, var(--${name}) calc(<alpha-value> * 100%), transparent)`;

/** @type {import('tailwindcss').Config} */
export default {
    // The dark theme is a class on <html>, set before the first paint by public/theme.js.
    darkMode: 'class',
    content: [path.join(here, 'index.html'), path.join(here, 'src/**/*.{js,jsx}')],
    theme: {
        extend: {
            fontFamily: {
                sans: ['Inter', ...defaultTheme.fontFamily.sans],
            },
            // The design system's colour tokens under their own names: a component names what a
            // colour is for, and the dark theme swaps the values instead of adding `dark:` classes.
            colors: {
                background: token('background'),
                'app-background': token('app-background'),
                card: token('card'),
                foreground: token('foreground'),
                muted: { DEFAULT: token('muted'), foreground: token('muted-foreground') },
                border: token('border'),
                input: token('input'),
                primary: {
                    DEFAULT: token('primary'),
                    foreground: token('primary-foreground'),
                    strong: token('primary-strong'),
                    surface: token('primary-surface'),
                },
                secondary: { DEFAULT: token('secondary'), foreground: token('secondary-foreground') },
                danger: { DEFAULT: token('danger'), surface: token('danger-surface') },
                count: token('count'),
                'on-count': token('on-count'),
                success: { DEFAULT: token('success'), surface: token('success-surface') },
                info: { DEFAULT: token('info'), surface: token('info-surface'), line: token('info-line') },
                caution: { DEFAULT: token('caution'), icon: token('caution-icon'), surface: token('caution-surface') },
                warning: { DEFAULT: token('warning'), surface: token('warning-surface') },
                emphasis: { DEFAULT: token('emphasis'), surface: token('emphasis-surface') },
            },
            borderColor: { DEFAULT: 'var(--border)' },
            ringColor: { DEFAULT: 'var(--primary)' },
            ringOffsetColor: { DEFAULT: 'var(--background)' },
            boxShadow: { card: 'var(--card-ring)', xs: 'var(--shadow-xs)' },
        },
    },
    plugins: [forms],
};
