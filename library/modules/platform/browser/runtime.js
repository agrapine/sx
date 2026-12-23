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
    // `host.files` holds each file by its path, as its bytes and the time it
    // changed. An open file keeps its bytes when its path goes.
    const open = new Map();
    let lastHandle = 0;
    const path = (ptr, len) => new TextDecoder().decode(new Uint8Array(host.memory.buffer, ptr >>> 0, len >>> 0));
    function read(handle, dest, len, at) {
        const part = open.get(handle).bytes.subarray(at, at + (len >>> 0));
        new Uint8Array(host.memory.buffer, dest >>> 0, part.length).set(part);
        return part.length;
    }
    const env = {
        sx_file_open(ptr, len, handle) {
            const file = host.files.get(path(ptr, len));
            if (!file) return false;
            open.set(++lastHandle, {...file, cursor: 0});
            new DataView(host.memory.buffer).setUint32(handle >>> 0, lastHandle, true);
            return true;
        },
        sx_file_length: handle => BigInt(open.get(handle).bytes.length),
        sx_file_changed_ms: handle => open.get(handle).changed,
        sx_file_read: (handle, dest, len, offset) => read(handle, dest, len, Number(offset)),
        sx_file_next(handle, dest, len) {
            const file = open.get(handle), n = read(handle, dest, len, file.cursor);
            file.cursor += n;
            return n;
        },
        sx_file_close: handle => { open.delete(handle); },
        sx_file_exists: (ptr, len) => host.files.has(path(ptr, len)),
        sx_file_rename(from, fromLen, to, toLen) {
            const old = path(from, fromLen), file = host.files.get(old);
            if (!file) return false;
            host.files.delete(old);
            host.files.set(path(to, toLen), file);
            return true;
        },
        sx_file_delete: (ptr, len) => host.files.delete(path(ptr, len)),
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
