// Sets the theme class before the first paint, so a dark page never flashes white.
// The same key and rule as src/theme.js; change one, change the other.
(function () {
    var stored = null;
    try { stored = window.localStorage.getItem('theme'); } catch (error) { stored = null; }
    var dark = stored === 'dark' || (stored !== 'light' && window.matchMedia('(prefers-color-scheme: dark)').matches);
    document.documentElement.classList.toggle('dark', dark);
})();