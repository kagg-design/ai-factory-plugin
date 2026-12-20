// Kept free of React, so the Node tests import it without console/node_modules.

// One read at a time: a load that arrives while one runs asks for one more after it,
// of the newest path, so an older answer never overwrites a newer one. `deliver`
// gets (path, { value }) or (path, { error }); a null path reads nothing.
export function serialLoader(read, deliver) {
    let running = false;
    let again = false;
    let target = null;
    return async function load(path) {
        target = path;
        if (running) { again = true; return; }
        running = true;
        try {
            do {
                again = false;
                const current = target;
                if (current === null) break;
                try {
                    deliver(current, { value: await read(current) });
                } catch (failure) {
                    deliver(current, { error: failure.message });
                }
            } while (again);
        } finally {
            running = false;
        }
    };
}
