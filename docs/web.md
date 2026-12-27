# Web pages

`ui` shows a web page in a web view that the host gives. On iOS and
macOS, the web view is WebKit's WKWebView. On Android, it is
`android.webkit.WebView`. On Linux, it is WebKitGTK. On Windows, it is
WebView2. The layout places each page as it places a view, and one screen can
show several pages. A page lays out at a size of its own and shows scaled to
the frame that the layout gives it, as a design canvas scales each board.

## The page

`ui/web.sx` declares `WebPage`, the interface that the app and the views work
a page through:

| Method | What it does |
|---|---|
| `loadHtml(html)` | shows `html`, a page with no URL |
| `loadUrl(source)` | shows the page at an `http`, `https` or `file` URL, or at a file path; false for a source that is no URL |
| `post(message)` | sends `message` to the page; a message sent while the page loads goes once it is ready |
| `received()` | the messages that the page sent since the last call, oldest first, which hold until the next call |
| `takeSnapshot()` | asks for the pixels of the page as the web view shows them |
| `snapshot()` | the `Bitmap` of the latest snapshot, null until the first is done |
| `webState()` | the phase, `.blank`, `.loading`, `.ready` or `.failed`, and whether a snapshot is not done |
| `surface()` | what shows the page: `.view`, the host's view, null until the host made it, or `.picture`, the pixels that the scene draws, null until the page drew the first |
| `close()` | gives the page and its web view back |

The phase is the phase of the latest load that the app asked for. A load
that fails, and a page whose process stops, give `.failed`.

## Messages

Before the scripts of each page run, the host defines
`window.sx.postMessage(message)`. It sends a string as it is, and another
value as its JSON text. The page hears what the app posts as the `data` of a
`message` event on `window`, as a frame hears what its parent posts:

```js
window.addEventListener('message', (e) => sx.postMessage('heard ' + e.data));
```

## The page has no access to the data of the app

- A page from a string has no URL. It reads no file and has no storage.
- A file page reads the files of its own folder alone.
- Each web view keeps its cookies, its storage and its cache in a store of
  its own, in memory. No other web view and no data of the app reach it. A
  page of `openStoredWebPage` keeps them in the folder that the app gives.

## Opening a page

`openWebPage(size, script)` of a `Platform` opens a page on iOS, Android,
macOS, Linux and Windows. A host with no web view raises
`PlatformErr.Unsupported`:

```sx
board := try platform.openWebPage(.{ width = 390.0, height = 844.0 }, script);
defer board.close();
board.loadHtml(html);
```

`openStoredWebPage(size, script, folder)` opens a page that keeps its cookies,
its storage and its cache in `folder`. The next page of that folder finds
them. An app keeps accounts apart with a folder for each. Windows alone has
it, and another host raises `PlatformErr.Unsupported`.

## WebKit

`platform/apple_web.sx` implements `WebPage` with WKWebView. A program with no
`Platform`, such as a pixel test, opens one itself:

```sx
@import "modules/platform/apple_web.sx";

board := AppleWebPage.open(.{ width = 390.0, height = 844.0 }, script);
defer board.close();
(board as ui.WebPage).loadUrl("assets/board.html");
```

`open(size, script)` makes a web view of `size` points. WebKit runs `script`
before the scripts of each page of the main frame, after the bridge that
defines `window.sx`. On iOS a page lays out at a width of 980 CSS pixels
unless its viewport meta tag sets `width=device-width`.

A page belongs to the main thread. WebKit reports loads, messages and
snapshots on the run loop of the main thread. In an app the run loop runs
between frames. A program with no app loop runs it with
`CFRunLoopRunInMode`.

## Android

`platform/android.sx` implements `WebPage` with `android.webkit.WebView`:

```sx
board := AndroidWebPage.open(gPlat, .{ width = 300.0, height = 200.0 }, script);
(board as ui.WebPage).loadHtml(html);
```

The app calls a page on the render thread. The WebView belongs to the UI
thread: the UI thread makes it, and runs each load, message, snapshot and
close that the render thread asks for, at its next wake. `surface()` holds
null until the UI thread made the WebView. `close()` asks the UI thread to
free the page, and the app does not use the page after.

- The WebView has no file access and no content access. A file URL and a
  file path fail.
- A page from an `http` or `https` URL loads only in an app that claims the
  permission `android.permission.INTERNET` at build time, with
  `@buildOptions().addAndroidPermission`. In an app with no such claim, the
  load fails.
- The WebView provider runs the bridge and then `script` before the scripts
  of each page, as the document start script of the WebView support library.
  They run in each frame of the page.
- The bridge posts through a JavaScript interface, `sxNative`. The app's
  messages reach the main frame through `evaluateJavascript`.
- The web views of an app share the cookies and the cache of the app's
  WebView, and a page has no DOM storage.
- A page lays out at its size in pixels of the surface: `size` times the
  scale of the platform.

`androidAppAttach` gives the platform the client, the visual state callback,
the bridge and the slot of each WebView, which
`modules/platform/android_app.sx` declares.
After Android makes the Activity again, the UI thread moves the WebViews
into the window of the new Activity at its next wake.

## Linux

`platform/linux_web.sx` implements `WebPage` with WebKitGTK 4.1, which an
`SdlPlatform` loads as it opens the first page. A host with no
`libwebkit2gtk-4.1.so.0`, or with no display that GTK can open, raises
`PlatformErr.Unsupported`.

WebKit draws each page in memory, and the scene of the app draws the pixels.
So a page has the order of its view: what the layout draws after it, and each
overlay, shows over it. The pointer and the wheel reach a page where no hit
region and no filled box of the app lies over it.

- The platform pumps WebKit as it polls the events of a frame, and while the
  app rests. A page ends the rest for a new picture where the last frame shows
  the page, and for a message, the end of a load and the end of a snapshot. A
  page that draws the same pixels again ends no rest.
- A page draws nothing while the window is minimized, hidden or covered.
- A page draws without the GPU, at the scale of the window. Its
  `devicePixelRatio` is 1.
- A press in a page gives it the keyboard, with the input method of the
  desktop. The app gets no key and no text until the user presses outside the
  page, the app shows its keyboard for a field, or the page hides or closes.
- A touchpad moves a page by the points that the fingers move, and WebKit
  coasts after the lift. A gesture stays to its end with the page or the app
  that it began over.
- What the user copies in a page goes to the clipboard of the desktop, and a
  paste comes from it, as plain text.
- A page opens no window of its own: no list of a `<select>`, no context
  menu, no dialog, no file chooser and no download. An HTML drag does not
  start.
- `close()` ends the web process of the page. The last page ends the network
  process too.

## Windows

`platform/windows_web.sx` implements `WebPage` with WebView2. The app ships no
file for it: the platform loads the runtime that is installed on the computer,
or the one in the folder that `WEBVIEW2_BROWSER_EXECUTABLE_FOLDER` names. With
no runtime, `openWebPage` raises `PlatformErr.Unsupported`. Windows 11 has the
runtime, and an installer of Microsoft adds it to Windows 10.

- Each page is a child window of the app's window, which clips it. The page
  lays out at its size in CSS pixels at each scale of the display, and draws
  at the pixels of its frame.
- WebView2 has one scale for both axes. In a frame with another aspect than the
  page, the page lays out at its own width and at the height that fills the
  frame.
- WebView2 makes the web view after `openWebPage` returns, and tells of loads,
  messages and snapshots as the platform polls the events of a frame. Each of
  them ends the rest of the app.
- A press in a page gives it the keyboard. The app gets no key and no text
  until the user presses outside the page, the Tab key leaves the last control
  of the page, the app shows its keyboard for a field, or the page hides or
  closes. A page that had the keyboard gets it again as the user comes back to
  the window.
- `script` runs in each frame of the page, also in a frame of another site, so
  it holds nothing that such a site must not read. The bridge is in the main
  frame only.
- The wheel and a touchpad scroll the page under the pointer. The app gets no
  scroll there, also at the end of the page.
- A page opens no window of its own, and starts no download.
- The pages of `openWebPage` have a browser of their own, with its files in a
  folder of the process in the temporary folder. `shutdown` removes it.

## The view

`ui.webView(page, pageSize, interactive)` places `page` in the frame that
the layout gives it. With a `pageSize`, the page lays out at that size and
shows scaled on each axis to fill the frame, but on Windows with the scale of
the width alone. With no `pageSize`, the page lays out at the size of the
frame. With a proposal on one axis only, the view takes the other axis from the
aspect of `pageSize`, and with no proposal it takes `pageSize`, or the size of
an HTML iframe, 300 by 150 points. A page that is not `interactive` takes no
pointer: the pointer reaches the views under it.

The view declares a `WebRegion` into `webList` of the committed snapshot: the
page, the frame, the size of the page, the clip in force, and the opacity. It
draws the pixels of a page with a `.picture` into the scene, and nothing of a
page with a `.view`. An overlay that takes input drops the regions of the
pages with a `.view`, because the web view lies over all that the scene
draws. A page with a `.picture` stays under the overlay, and takes no input.

`ui.Host` hands the regions of each commit to the platform. An app that runs a
`Platform` itself does so after the frame commits:

```sx
loop.frame(time.monoNs());
try platform.placeWebPages(root.snapshot.webList.items);
```

Where the host has a view for a page, `placeWebPages` lays the web view of
each region over what the GPU draws, in the order of the regions. The web view takes the size of its page and scales
to the frame, in a view that clips it to the clip of the region. A web view
of no region hides. On Linux, `placeWebPages` gives each page its size and
its input.

On macOS a web view that the user presses takes the keyboard. The app gets no
key and no text until the user presses the content, the app shows its
keyboard for a field, or the web view hides or closes.

## Snapshots

A render into an offscreen Metal target holds no pixels of a web view.
`ui.composeWebPages(*scene, regions)` draws the snapshot of each page
into the scene over all that it holds, at the frame and in the clip of its
region, so the render shows what the screen shows. A page with no snapshot
draws nothing, and neither does a page with a `.picture`, which the scene
holds. A pixel golden takes the snapshots, composes them and
renders:

```sx
board.takeSnapshot();
// ...the run loop runs until `webState().snapshotting` is false...
ui.composeWebPages(*gRoot.snapshot.scene, gRoot.snapshot.webList.items);
surface.render(*gRoot.snapshot.scene);
```

On Android, a WebView draws its page into a bitmap only after a draw on the
screen showed that page. `takeSnapshot` thus posts a `VisualStateCallback`
to the WebView. When a draw shows the state the page has at the ask, the UI
thread draws the WebView at the size of its page into a bitmap.
`snapshot()` gives the RGBA pixels of the bitmap on the render thread.

`examples/ui/web-pages-load-message-scale-and-snapshot-in-a-ui-layout.sx`
runs the pages, the messages, the layout and the golden on macOS.
`examples/platform/an-app-on-windows-shows-the-web-pages-of-two-accounts.sx`
shows two pages on Windows, each with the data of one account.
`examples/platform/an-android-app-shows-two-web-pages-side-by-side-at-half-scale.sx`
shows two WebViews at half scale on Android, sends a message each way, and
composes their snapshots into its render.
`library/modules/platform/android_web.test.sx` works the pages of an
`AndroidPlatform` through a fake JNI and composes their snapshots into a
GLES3 offscreen render, which a pixel golden holds.
`tests/ios_web_pages.sh` runs
`examples/platform/a-uikit-app-shows-web-pages-in-its-layout.sx` on an iPhone
simulator.
`examples/platform/an-app-on-linux-shows-web-pages-under-its-overlays.sx`
shows three pages on Linux, with a button and a dialog over them.
`tests/linux_web_pages.sh` runs its check of the pixels, the input, the
clipboard and the processes on a compositor with no screen.
