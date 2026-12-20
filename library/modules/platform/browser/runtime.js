function consoleStream(output) {
    const decoder = new TextDecoder();
    let pending = "";
    let scheduled = false;
    return bytes => {
        pending += decoder.decode(bytes, {stream: true});
        const lines = pending.split("\n");
        pending = lines.pop();
        for (const line of lines) output(line);
        if (!scheduled && pending) {
            scheduled = true;
            queueMicrotask(() => {
                scheduled = false;
                if (pending) output(pending);
                pending = "";
            });
        }
    };
}

export function runtime(host) {
    const stdout = consoleStream(line => console.log(line));
    const stderr = consoleStream(line => console.error(line));
    const env = {
        sx_clock_ms: real => real ? Date.now() : performance.now(),
        sx_console_write(fd, ptr, len) {
            const out = fd === 2 ? stderr : stdout;
            out(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0));
        },
        sx_random_bytes(ptr, len) {
            const bytes = new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0);
            // getRandomValues accepts at most 64 KiB per call.
            for (let at = 0; at < bytes.length; at += 65536) {
                crypto.getRandomValues(bytes.subarray(at, at + 65536));
            }
        },
        exp2: x => 2 ** x,
        fmod: (x, y) => x % y,
        // C rounds negative ties away from zero.
        round: x => x < 0 ? -Math.round(-x) : Math.round(x),
    };
    for (const name of ["exp2", "fmod", "round"]) env[name + "f"] = env[name];
    for (const name of ["acos", "asin", "atan", "atan2", "cos", "exp", "log", "log2", "log10", "pow", "sin", "tan"]) {
        env[name] = env[name + "f"] = Math[name];
    }
    return env;
}
