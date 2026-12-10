# Video and audio

`ui/fluent` plays video and audio through a player that the host gives. On
iOS and macOS, the player is AVFoundation's, and on Android it is
`android.media.MediaPlayer`. A video view draws the picture
of a player in the frame that the layout gives it, and a bar of controls
plays, pauses, seeks and mutes the player, as the controls of an HTML media
element do.

## The player

`ui/media.sx` declares `MediaPlayer`, the interface that the views read and
work a player through. `mediaState()` gives a `MediaState`:

| Field | What it holds |
|---|---|
| `phase` | `.loading`, `.ready`, or `.failed` when the host cannot read or decode the source |
| `time` | the position in seconds |
| `duration` | the length in seconds, null while the player loads and for a live stream |
| `playing` | whether the player plays |
| `waiting` | whether the player waits for data to play on |
| `ended` | whether the player stopped at the end of the source |
| `muted` | whether the player is muted |
| `videoSize` | the size of the picture in pixels, null for a source with no video |

`play()` plays from the position, and from the start once the player ended.
`seek(seconds)` moves the position. Until the move is done, `time` is the
position that the seek goes to. `videoFrame()` gives the picture to show now
as a `Bitmap`. Each new picture has a bitmap id of its own, so the renderer
makes a texture for it.

## AVFoundation

`platform/apple_media.sx` implements `MediaPlayer` with `AVPlayer`:

```sx
@import "modules/platform/apple_media.sx";

clip := AppleMediaPlayer.open("assets/clip.mp4") ?? return;
defer clip.close();
```

`open` takes an `http`, `https` or `file` URL, or a file path. A relative
path starts at the working directory, which is the bundle in an iOS app.
`open` gives null for a source that is not a URL. A source that the player
cannot read or decode gives the phase `.failed`.

An `AVPlayerItemVideoOutput` gives the decoded frames of a video, and vImage
turns each frame into RGBA pixels. When the video track has a transform that
turns the frames by a quarter turn, as a video from a phone camera has, the
picture turns with it. On iOS, the first player sets the audio session to
playback, so the player sounds while the ring switch is on silent.

A player belongs to the main thread. AVFoundation completes a seek on the
main thread, and the state follows the run loop of the main thread. In an
app the run loop runs between frames. A program with no app loop runs it
with `CFRunLoopRunInMode`.

## Android

`platform/android.sx` implements `MediaPlayer` with
`android.media.MediaPlayer`:

```sx
clip := AndroidMediaPlayer.open(plat, "assets/clip.mp4") ?? return;
defer clip.close();
```

`open` takes an `http`, `https` or `file` URL, or an absolute file path. A
relative path names the asset that the APK holds at that path, as
`assets.read` reads it: `addAssetDir(src, "assets")` puts the files of `src`
under `assets/`. The APK stores its media assets with no compression, so the
player opens them through a file descriptor. `open` gives null for an empty
source. An app that plays a URL asks for the permission
`android.permission.INTERNET` through `addAndroidPermission`, and Android
plays a cleartext `http` URL only where the network security configuration of
the app lets it.

The player belongs to the render thread, as a web page does. The UI thread
makes the `MediaPlayer` at its next wake and does each play, pause, seek and
mute that the render thread asks. The `MediaPlayer` reports to the listener
that `androidAppAttach` makes, on the UI thread. While the player plays, the
time runs on from the position that the UI thread read last, and each state
that the render thread reads asks the UI thread for the position again. A
play or a seek before the player is ready waits for it.

From API 26, the decoder renders the frames into an `AImageReader` in YUV
4:2:0, and the render thread changes each new frame into RGBA pixels: BT.709
for a picture 720 pixels high or more, and BT.601 below that. Once the
player is ready, a video seeks to its start, which shows its first frame. A
thread of the player reads the rotation of the video track through a
`MediaExtractor`, and the frames wait until it knows the rotation. Before API
26, a player plays the sound of a video, with no picture.

The player plays the containers and codecs that `MediaPlayer` plays on the
device. These include the MP4 and M4A files (H.264 and AAC) that AVFoundation
plays, and Ogg.

## Audio output

`std/audio.sx` opens the output that `audio.openOutput` gives with CoreAudio
on macOS, and with an AAudio stream on Android from API 26. The AAudio stream
plays float frames at a low latency, and its buffer holds the bursts that
make up the `bufferFrames` that the app asked for. `bufferFrames` of the
output is the burst, the frames that a callback usually gets. When Android
disconnects the stream, as when the user removes headphones, a thread of the
output opens a stream again on the device that plays now. Before API 26,
`openOutput` gives `Unsupported`.

## QOA

`std/audio/qoa.sx` encodes and decodes QOA, the "Quite OK Audio" format, in
sx. QOA stores 16-bit PCM at 3.2 bits a sample, for 1 to 8 channels. Each
frame of a QOA stream holds 5120 sample frames and the predictor state that
starts them, so a frame decodes without the frames before it.

```sx
@import "modules/std/audio/qoa.sx";

clip := try qoa.decode(f32, bytes);  // interleaved f32 samples
defer clip.deinit();
encoded := try qoa.encode(clip.samples, clip.channels, clip.rate);
```

`qoa.Decoder` reads a stream from bytes in memory. `read` fills a slice of
whole sample frames of `i16` or `f32` samples, and `nextFrame` gives the
samples to the end of the current frame. `seek` finds the frame of a sample
frame from the frame size, and decodes only that frame. `extract` gives a
span of sample frames as a new slice. `qoa.Encoder` takes samples in chunks
of any size and writes each full frame to a `Writer`. `finish` writes the
last frame. Without a total at `init`, the encoder writes a streaming file,
whose header gives no total. The decoder and the encoder take their buffers
at `init`, and allocate nothing more until `deinit`, so an audio callback can
read a decoder.

The encoder writes the bytes of the reference encoder (`qoa.h`), and the
decoder gives the samples of the reference decoder.

## Mixer

`std/audio/mixer.sx` is a real-time software mixer in sx, and `std/audio.sx`
gives it as `audio.mixer`. One control thread calls the methods of a
`mixer.Mixer`, and the audio callback calls `mixIntoF32` or `mixIntoI16`.
The control methods put commands into a lock-free ring of one producer and
one consumer, and the render call takes them at the start of its block. The
render calls take no lock, decode nothing and allocate nothing. `init`
takes every buffer from `context.allocator`, and `deinit` gives each back.

```sx
@import "modules/std/audio.sx";

m := try audio.mixer.Mixer.init(.{ rate = 48000 });
defer m.deinit();
source := audio.mixer.QoaSource{ decoder = *decoder };
try m.load(0, source, .{ id = 1, tempo = audio.mixer.Tempo{ bpm = 120.0 } });
try m.startWorker();
try m.play(0);
fill := |samples: []f32, channels: i32|_{ m } {
    m.mixIntoF32(samples, samples.len / channels as i64, channels as i64, time.monoNs() as u64);
};
out := try audio.openOutput(48000, 2, *fill);
```

- Buses: each bus (`mixer.music`, `mixer.sfx` and `mixer.instrument` by
  default) has a smoothed gain, a mute ramp, an enable ramp and an
  equal-power pan. A muted bus is silent and its sources play on. A
  disabled bus fades out, and then its sources hold. The master has a gain
  and a soft-clip limiter. `silentFrames` counts the silent frames at the
  end of the output, so that a host can pause an idle device.
- Stream slots: `load` puts a `StreamSource` (`readFrames`, `seek`,
  `sampleRate`, `channels`) into one of up to three slots and fills its
  ring of stereo frames, 300 ms by default. `QoaSource` and `OpusSource`
  adapt `qoa.Decoder` and `opus.Stream`. `pump`, or the thread of
  `startWorker`, refills the rings. The audio thread reads a ring with
  linear resampling, and a ring that runs dry fades out over 5 ms and fades
  in again once it holds frames.
- Crossfades: `crossfade` fades the lead slot out and a loaded slot in with
  equal power, now or on the next beat or bar of the lead track. A low-pass
  sweeps down over the outgoing slot, and a high-pass sweeps down over the
  incoming slot. Each filter blends into and out of the signal over 20 ms.
  A fade-out that interrupts a fade-in, from `stop` or from a second
  crossfade, starts at the gain of the fade-in, and the high-pass of the
  slot holds. The mixer keeps the last song frame of each track, and
  `load` with `.resume` seeks to it less the pre-roll of `Config`.
- Ducking: `setDucking` lets the envelope of one bus, with attack and
  release times, lower another bus with a peaking cut in the mid band and a
  broadband gain.
- Voices: `playClip` plays a clip of `f32` or `i16` samples, mono or
  stereo, with linear resampling to the output rate, a loop, a gain, a pan
  and a voice limit for each clip. `stopVoice` fades a voice out.
  `playSynth` renders a `Synth` into a bus on the audio thread. A voice and
  a synth can start on any frame of a block (`at`).
- Clock: each render call publishes the lead track, its song frame, the mix
  frame and the host time under a seqlock. `position` reads them, and
  `extrapolateSongTime(now_ns)` gives the song time that plays at `now_ns`
  after `setOutputLatency`. Within one track it never goes back.

## The views

| View | What it shows |
|---|---|
| `fluent.videoView(player, fit, label)` | the picture, fitted into the frame by `.fit` or `.fill` |
| `fluent.mediaControls(player)` | the bar of controls, 44 points high and as wide as the layout offers |
| `fluent.videoPlayer(player, fit, label)` | the picture, with the controls on a dark bar over its bottom edge |
| `fluent.audioPlayer(player)` | the controls on a surface with round ends |

Until the first picture, a video view draws a placeholder in the palette's
`surface`. With a proposal on one axis only, the view takes the other axis
from the aspect of the picture. Before the player knows the size of the
picture, the view takes the size of an HTML video element that knows none,
300 by 150 points. With a `label`, the view says the label to assistive
technology as an image.

The bar holds the play button, the time, the seek bar, the duration and the
mute button:

- A tap on the play button plays or pauses the player. While the player
  waits for data, the button shows a spinner.
- A tap on the seek bar moves the position to the point of the tap.
- A drag on the seek bar pauses the player and moves the position with the
  pointer. At the release, the player plays again if it played before the
  drag.
- A tap on the mute button mutes or unmutes the player.

A source with no duration has no seek bar. The bar of a failed player is
faint, and it does nothing. The bar says its play button as a button, its
mute button as a switch, and its times as text. `playLabel`, `pauseLabel`
and `muteLabel` hold what the buttons say.
