const decode = new TextDecoder("utf-8", {fatal: true});
const encode = new TextEncoder();

export function io(host) {
    // All views are local to one call. memory.grow can detach them between calls.
    function text(ptr, n) {
        return decode.decode(new Uint8Array(host.memory.buffer, ptr >>> 0, n >>> 0));
    }
    function writeSize(ptr, size) {
        new DataView(host.memory.buffer).setUint32(ptr >>> 0, size, true);
    }
    return {
        sx_asset_size(path, len, size) {
            const bytes = host.assets.get(text(path, len));
            if (!bytes) return false;
            writeSize(size, bytes.length);
            return true;
        },
        sx_asset_read(path, len, dest, size) {
            const bytes = host.assets.get(text(path, len));
            if (!bytes || bytes.length !== (size >>> 0)) return false;
            new Uint8Array(host.memory.buffer, dest >>> 0, bytes.length).set(bytes);
            return true;
        },
        sx_storage_get(key, len, dest, capacity, size) {
            try {
                const value = localStorage.getItem(text(key, len));
                if (value === null || value.length > capacity) return false;
                const bytes = encode.encode(value);
                if (bytes.length > capacity) return false;
                if (dest) new Uint8Array(host.memory.buffer, dest >>> 0, bytes.length).set(bytes);
                writeSize(size, bytes.length);
                return true;
            } catch {
                return false;
            }
        },
        sx_storage_set(key, len, data, size) {
            try {
                localStorage.setItem(text(key, len), text(data, size));
                return true;
            } catch {
                return false;
            }
        },
    };
}
