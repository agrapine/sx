# Video and audio

`ui/fluent` plays video and audio through a player that the host gives. On
iOS and macOS, the player is AVFoundation's. A video view draws the picture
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
