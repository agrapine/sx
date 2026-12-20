// The SX callback supplies interleaved stereo floats. Its timestamp is the
// time until the first frame in that block reaches the speakers.
export function audio(host) {
    let context, timer, rate, frames, next = 0;
    let visible = true, paused = false, open = false;

    function fill() {
        if (context?.state !== "running" || paused || !visible) return;
        const now = context.currentTime;
        next = Math.max(next, now);
        const latency = (context.outputLatency || 0) + (context.baseLatency || 0);
        const duration = frames / rate;
        while (next < now + 3 * duration) {
            const ptr = host.exports.sx_audio_render(next - now + latency);
            const samples = new Float32Array(host.memory.buffer, ptr >>> 0, frames * 2);
            const buffer = context.createBuffer(2, frames, rate);
            const left = buffer.getChannelData(0), right = buffer.getChannelData(1);
            for (let i = 0; i < frames; i++) {
                left[i] = samples[2 * i];
                right[i] = samples[2 * i + 1];
            }
            const node = context.createBufferSource();
            node.buffer = buffer;
            node.connect(context.destination);
            node.start(next);
            next += duration;
        }
    }

    function sync() {
        if (!context) return;
        if (paused || !visible) {
            clearInterval(timer);
            timer = undefined;
            context.suspend().catch(console.warn);
        } else {
            if (context.state !== "running") context.resume().then(fill).catch(console.warn);
            if (timer === undefined) timer = setInterval(fill, 1000 * frames / rate / 2);
        }
    }

    function close() {
        open = false;
        clearInterval(timer);
        timer = undefined;
        context?.close().catch(console.warn);
        context = undefined;
        next = 0;
    }

    host.onGesture = () => {
        if (!open || paused || !visible) return;
        context ??= new AudioContext({latencyHint: "interactive"});
        sync();
    };
    host.onVisibility = value => { visible = value; sync(); };
    host.onShutdown = close;

    return {
        sx_audio_open(sampleRate, blockFrames) {
            if (!globalThis.AudioContext) return false;
            rate = sampleRate;
            frames = blockFrames;
            paused = false;
            open = true;
            return true;
        },
        sx_audio_pause() { paused = true; sync(); },
        sx_audio_resume() { paused = false; sync(); },
        sx_audio_close: close,
    };
}
