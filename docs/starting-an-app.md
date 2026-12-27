# Starting an app

An app has two parts:

- `app.sx`, which every system shares: the state of the app, its pages and one
  function, `start`.
- A small main file for each system, with classes of the app's own where the
  system has them.

## The shared part

```sx
// app.sx
@import "modules/std.sx";
@import "modules/ui.sx";

App :: struct {
    count: i64 = 0;
    note: string = "";

    // What the system tells the app.
    hear :: (self: *App, e: ui.PlatformEvent) {
        match e {
            case .openUrl: |url| { self.note = context.allocator.clone(url); }
            case .background: { self.note = "It went to the background."; }
            else: {}
        }
    }
}

// The pages and their handlers read the app from here.
@context.extend app: *App = null;

start :: () -> *ui.Host @export("ui_start") {
    app := context.allocator.make(App{});
    ui.Host.make(.{ title = "Counter", size = .{ width = 420, height = 720 } }, |host: *ui.Host|_{ app } {
        push .{ app = app, uiFontSize = 17.0 } {
            for e in host.events() { app.hear(e); }
            host.show(page);
        }
    })
}

page :: () -> ui.View {
    safe := context.uiSafeInsets;
    ui.vstack(12.0) {
        ui.text(format("Pressed {} times", context.app.count), 28);
        ui.button("Press", || { context.app.count += 1; });
        ui.text(context.app.note);
        ui.spacer();
    }.pad(24, top = safe.top + 24).fill(ui.palette().background)
}
```

`ui.Host.make` opens the window, the GPU and the keyboard, loads the fonts of
the system, and takes the function of the app. The host calls that function in
each frame, and whenever there are events, also while there is nothing to draw
on. So an app always hears that it goes to the background.

`host.show(page)` hands the page what the user did, then builds the page and
draws it. It takes a page each time, so the app can show another one in the
next frame. The page, its handlers and the work of `ui.post` run inside
`host.show`: put all that they need inside the `push`.

A start that fails stops the program with its error on standard error.

`ui.HostOptions` holds the title, and for the window of a desktop its size, its
title bar and the region that drags it. Without a size the window takes three
quarters of the display. On iOS it also holds the background fetch.

`host.platform` has the features of the system: the file picker, dictation, the
share sheet, notifications. `host.glyphs.addFace(path, family)` adds a font of
the app's own.

### Reaching the app from elsewhere

`context.app` is null in a method that the system calls, and on another thread.
From there, `ui.post` is the way to the app:

```sx
ui.post(|| { context.app.count += 1; });
```

The work runs in the next frame, inside `host.show`. It can come from any thread
and before the host is there.

### Rest

An app draws a frame when something happens or when something it shows asks for
one, and rests in between: `host.wait()` sleeps on a desktop, the display link of
iOS is paused, the render thread of Android waits, and a browser is asked for no
frame. A resting app takes no CPU time.

What the toolkit moves asks for its frames itself: a scroll that coasts, a page that
slides, a spinner, a tooltip that waits, a video. A view of your own asks while it
draws or builds:

```sx
if self.moves(context.uiFrameNs) { ui.frameNow(); }     // the next refresh of the display
ui.frameAt(self.shownNs + 3_000_000_000);               // then, and not before
```

So does a build that changes a state which it has shown already, such as one that
`ui.sized` sets for a heading over it.

An app that changes something elsewhere, on another thread or as an answer comes,
uses `ui.post`, or changes it and calls `host.wake()`. Without one of them the change
shows with the next frame that something else asks for.

`host.shownFrames()` tells when the display showed the frames since the last call:
`f.frame` counts them, `f.input` is the time of the first input that the frame
handled, and `f.at` is when it showed, null for a frame that never did. So `f.at -
f.input` is how long the user waited. It is null where the system does not tell: only
Metal does, on a Mac and on a device of iOS.

## macOS

The app runs its own loop. A delegate is optional.

```sx
// main_mac.sx
@import "modules/std.sx";
@import "modules/ffi/objc.sx";
@import "modules/ui.sx";
@import "app.sx";

AppDelegate :: @ObjcClass("AppDelegate", extends = ui.MacAppDelegate) @export() {
    applicationDidUnhide :: (self: *Self, note: *NSObject) {
        ui.post(|| { context.app.note = "It is back."; });
    }
}

main :: () -> i32 {
    host := start();
    ui.appkitDelegate(AppDelegate);
    while host.open() {
        host.frame();
        host.wait();
    }
    host.close();
    0
}
```

```sh
sx build main_mac.sx -o counter
./counter
```

The host draws with Metal in a window of SDL 3, which the linker finds where
Homebrew puts it. The window draws while the user resizes it.

Quitting does not come through the delegate. The app hears `.quit`, and
`host.open()` is false from then on.

## iOS

The classes of the app extend `ui.AppDelegate` and `ui.SceneDelegate`. Add any
method of `UIApplicationDelegate` or `UIWindowSceneDelegate`, and call `super`
where the class overrides one that the library has.

```sx
// main_ios.sx
@import "modules/std.sx";
@import "modules/ffi/objc.sx";
@import "modules/platform/uikit.sx";
@import "modules/ui.sx";
@import "app.sx";

AppDelegate :: @ObjcClass("AppDelegate", extends = ui.AppDelegate) @export() {
    application_didFinishLaunchingWithOptions :: (self: *Self, app: *UIApplication, options: ?*NSDictionary) -> BOOL {
        launched := super.application_didFinishLaunchingWithOptions(app, options);
        ui.post(|| { context.app.note = "It launched."; });
        launched
    }
}

SceneDelegate :: @ObjcClass("SceneDelegate", extends = ui.SceneDelegate) @export() {
    sceneDidBecomeActive :: (self: *Self, scene: *UIWindowScene) {
        super.sceneDidBecomeActive(scene);
        // your own work
    }
}

main :: () -> i32 { ui.uikitMain(AppDelegate, scene = SceneDelegate) }
```

```sh
sx build --target ios-sim main_ios.sx -o counter-ios --bundle Counter.app --bundle-id com.example.counter
codesign --force --sign - --timestamp=none Counter.app
xcrun simctl install booted Counter.app
xcrun simctl launch booted com.example.counter
```

iOS tells the application delegate of the launch and of pushes. It tells the
scene delegate that the app becomes active, goes to the background and opens a
link. The build writes the name of the scene class into the Info.plist, so the
class has one name in SX and in Objective-C. Leave `scene =` out for the class
of the library.

## Android

The class of the app extends `ui.Activity`, which is in a module of its own. It
gives the host the window, the touches, the links, the picked files, the answers
to permissions and the moves to the background, and it opens the secure store,
the locale and the assets. A point is one dp of the display.

```sx
// main_android.sx
@import "modules/std.sx";
@import "modules/platform/android.sx";
@import "modules/ui.sx";
@import "modules/ui/activity.sx";
@import "app.sx";

MainActivity :: @JniClass("com/example/counter/MainActivity", extends = ui.Activity, main = true) @export() {
    onResume :: (self: *Self) {
        super.onResume();
        ui.post(|| { context.app.note = "It resumed."; });
    }
}

main :: () -> i32 { 0 }
```

```sh
export JAVA_HOME=… ANDROID_HOME=… ANDROID_NDK_HOME=…
sx build --target android main_android.sx -o libcounter.so --apk counter.apk --bundle-id com.example.counter
adb install -r counter.apk
adb shell am start -n com.example.counter/com.example.counter.MainActivity
```

The build takes the newest platform and build tools that the SDK holds, and needs the
platform of Android 14 or newer. The app runs from API 21 on.

Android starts the Activity itself, so `main` does nothing. It calls the
Activity on its UI thread, and the app runs on a thread of its own: post what
the Activity has for the app.

Back, by the button or by the gesture, closes the keyboard, then the overlay on top,
then moves the page of a `ui.router`, and leaves the app from its first page. An app
with something else to go back from writes `.onBack(act, on = …)` on the view that
shows it, in the part that every system shares. Android alone has a Back.

An app sets what only Android has on `gAndroidPlat` of
`modules/platform/android_app.sx`, after `super.onCreate`: the JobService of its
background fetch, and its push service.

## Linux and Windows

These systems have no class for an app. The main file is the loop, and one file
serves both.

```sx
// main_desktop.sx
@import "modules/std.sx";
@import "modules/ui.sx";
@import "app.sx";

main :: () -> i32 {
    host := start();
    while host.open() {
        host.frame();
        host.wait();
    }
    host.close();
    0
}
```

```sh
sx build main_desktop.sx -o counter
./counter
```

The host draws with OpenGL in a window of SDL 3. From a Mac, build for Linux
with `SX_ZIG=$(command -v zig) sx build --target aarch64-linux-gnu`, and give
the linker a folder that holds `libSDL3.so` of that Linux with `--lflags -L…`.

From any host with `zig`, build for Windows with the folder of the `SDL3.dll` that
the SDL project publishes for MinGW, and ship that file beside the program:

```sh
sx build main_desktop.sx --target win64-gnu --self-contained --opt performance --lflags -Lsdl/bin -o counter.exe
```

`--target win64` links with the tools of Visual Studio and takes `SDL3.lib`.
A window has its size in points on Windows too, at the scale of the display that
it is on, and keeps that size as it moves to a display of another scale.

The icon of the program is a resource that the linker takes. Write
`1 ICON "app.ico"` to `app.rc`:

```sh
zig rc app.rc app.res
sx build main_desktop.sx --target win64-gnu --self-contained --opt performance --lflags -Lsdl/bin --lflags app.res -o counter.exe
```

Notifications show that icon and the title of the window. The first one writes
what Windows needs to start the app at a click, so an uninstaller removes it:

- the keys `sx.…` in `HKEY_CURRENT_USER\Software\Classes\AppUserModelId`, whose
  `DisplayName` is the title, and the key in `Software\Classes\CLSID` that its
  `CustomActivator` names
- the icon `sx.….png` in `%LOCALAPPDATA%\sx\notifications`

Windows knows the program by its path, so a copy in another folder is another app.

### A package for Linux

With `--bundle` the build also writes a package, a folder that holds the app and
the shared libraries it needs:

```sx
configure :: () {
    opts := @buildOptions();
    opts.icon = "icon.svg";
    opts.addUrlScheme("counter");
    opts.addAssetDir("assets", "assets");
}
@run configure();
```

```sh
sx build main_desktop.sx --opt performance -o counter --bundle counter-linux --bundle-id com.example.counter
./counter-linux/install
gio open counter://open/42
~/.local/lib/com.example.counter/uninstall
```

`install` puts the app in `~/.local/lib/<bundle id>` and its icon and desktop
entry in `~/.local/share`, for the user that runs it. It also replaces an older
version. The links need the tool `update-desktop-database` of the package
`desktop-file-utils`.

- The icon is a square SVG, or a square PNG, best of 512 by 512 pixels.
- glibc, the C and C++ runtimes of the compiler (`libgcc_s` and `libstdc++`),
  the libraries of the display server and those of the GPU driver stay the
  system's. The build looks for the others in the folders of `--lflags -L…`,
  then in those of the system.
- The app starts in the folder of its assets.
- A packaged app runs one time for each user. A link, or another start, goes to
  the app that runs: it hears `.openUrl`, and its window comes to the front. The
  second process ends in `ui.Host.make`, so do work that must run one time after
  that call.
- On GNOME, a click on a notification of the installed app starts it, through a
  service file that `install` writes to `~/.local/share/dbus-1/services`. The
  bundle id is the name of the app on the session bus: two or more parts with
  `.` between them, none of which starts with a digit.

### A package for Windows

With a `--bundle` that ends in `.msi` the build also writes an installer:

```sx
configure :: () {
    opts := @buildOptions();
    opts.icon = "icon.svg";
    opts.appVersion = "1.2.0";
    opts.publisher = "Example Ltd";
    opts.addUrlScheme("counter");
    opts.addAssetDir("assets", "assets");
}
@run configure();
```

```sh
sx build main_desktop.sx --target win64-gnu --self-contained --opt performance --lflags -Lsdl/bin \
    -o counter.exe --bundle counter.msi --bundle-id com.example.counter
```

On Windows, in a command prompt:

```bat
msiexec /i counter.msi /passive
start counter://open/42
msiexec /x counter.msi /passive
```

The first command installs the app for the current user, without the rights of an
administrator. The app is then in the Start menu, and in the list of installed
apps in the Settings, which can also remove it. The last command removes the app
and its scheme. Data that the app wrote elsewhere stays. The package puts the app
in `%LOCALAPPDATA%\Programs\<bundle id>`, and it replaces any other version of
the app.

- The icon is a square SVG, or a square PNG, best of 256 by 256 pixels or more.
  The build stops at an SVG that the icon cannot show, and the error names what
  that is. Give such an icon as a PNG. The build draws what
  [`parseSvg`](images.md#svg-icons) reads, but not these:
  - text, an image, a mask, a filter, a pattern, a marker, a `switch`, a
    `foreignObject`, an animation or a reference to another file
  - a style sheet, a transform or a size in CSS (but the `width` and the `height`
    of the outer `svg`), a comment in a declaration, and any property that
    `parseSvg` does not read and that can change the image, such as `background` or
    `border-radius`
  - a value that `parseSvg` does not read, such as `hsl()`, `calc()`, a length in
    `em`, an opacity with a unit or a `preserveAspectRatio` of only `xMin`
  - a negative size or a negative `stroke-miterlimit`
  - markup that is not XML, an XML entity that stands for more than a character, a
    DOCTYPE with an `ATTLIST`, a prefix on the names of the elements, or an `href`
    with a prefix other than `xlink`
  - `systemLanguage` or `requiredExtensions`
  - an opacity below 1 on what has more than one fill or stroke
  - a gradient that repeats, has a focus, mixes in linear colours or has a
    `gradientTransform` that makes it flat
  - a gradient with a colour beside it, as in `url(#a) red`, that paints nothing
  - a gradient in the units of the box of a path that ends in a move or has a part
    of no length
  - a clip path in the units of what it clips, of a CSS shape, of the outer `svg`,
    of an inner `svg` or of a `symbol`
  - a gradient or a clip path that is in a hidden element, or in one that is not a
    group, a `defs` or another container
  - a clip path with a length in percent or a `use`, in a `symbol` or an inner
    `svg`
  - a gradient with a length in percent of the view, which a `symbol` or an inner
    `svg` holds or uses
  - a stroke with a length in percent around a `symbol` or an inner `svg`
  - a stroke under an uneven scale, or edges that are not smooth
  - a dash of no length with round or square ends, or dashes with a `pathLength`
  - a stroke more than 10 times as wide as the icon, or one with more than 1000
    dashes in its length or its offset
  - a point more than 1000 times the size of the icon away from its corner, or a
    `viewBox` with a side below 0.000001 or above 1,000,000,000
  - a `refX` or a `refY` on a `symbol`, a `use` of an `svg` that has a `transform`,
    or references more than 8 deep
  - an outer `svg` that is hidden or has no area, that a transform moves, or whose
    `width` and `height` have another shape than its `viewBox`. One that a
    transform turns, flips or scales does so about its centre.
- `counter.exe` has the icon, the version and a manifest, which gives the app the
  pixels of each display. It opens no console.
- The version starts with up to three numbers, no higher than 255.255.65535. The
  build number is the fourth number of the version that the file shows.
- The package holds the DLLs that the app needs. The build takes them from the
  folders of `--lflags -L…`, and from the folder `bin` beside each of them. It
  stops at a DLL that is in none of them and that Windows does not have.
- The app starts in the folder of its assets.
- A packaged app runs one time for each user, as on Linux. A link, or another
  start, goes to the app that runs: it hears `.openUrl`, and its window comes to
  the front. The second process ends in `ui.Host.make`.

The build runs the compiler for its host a second time, to draw the icon and to
write the installer, and needs no other tool. The compiler itself runs on Linux,
macOS and Windows.

#### Signing

Windows warns about a download that nobody signed. `windowsSignCommand` is the
command that signs a file in place. The build runs it for `counter.exe`, then for
`counter.msi`, with the quoted path for `{file}`:

```sx
opts.windowsSignCommand = "./sign {file}";
```

```sh
#!/bin/sh
# sign
osslsigncode sign -pkcs12 "$CERTIFICATE" -readpass "$PASSWORD_FILE" -h sha256 \
    -ts http://timestamp.digicert.com -in "$1" -out "$1.signed" && mv "$1.signed" "$1"
```

On Windows, `signtool verify /pa counter.msi` checks the signature.

An app outside a package also hears `.openUrl` for each link on its command
line, on Linux and on Windows, and each start opens a window.

## In a browser

The browser asks for each frame, so there is no loop. What the app owns here is
the page around its canvas.

```sx
// main_web.sx
@import "modules/std.sx";
@import "modules/ui.sx";
@import "app.sx";

main :: () -> i32 { ui.browserMain() }
```

```html
<!-- index.html -->
<!doctype html>
<meta charset="utf-8">
<nav>My own page</nav>
<canvas tabindex="0" style="width: 420px; height: 720px"></canvas>
<script type="module">
  import {start} from "./host.js";
  await start(document.querySelector("canvas"));
</script>
```

```js
// build.mjs
import {copyFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
const {build} = await import(pathToFileURL(process.env.SX_STDLIB_PATH + "/modules/platform/browser/build.mjs"));
build({sx: "sx", main: "main_web.sx", out: "site", assets: "assets"});
copyFileSync("index.html", "site/index.html");
```

```sh
node build.mjs
python3 -m http.server --directory site
```

`SX_STDLIB_PATH` is the `library` folder of SX. A browser gives an app no font,
so the host loads `assets/font.ttf` of the app. The terminal view is not a part
of a browser build.

## Without classes of your own

```sx
// main.sx
@import "modules/ui.sx";
@import "modules/ui/basic_app.sx";
@import "app.sx";

main :: () -> i32 { ui.basicMain() }
```

`basic_app.sx` has a ready-made delegate, Activity and loop, so one main file
serves every system. On Android the Activity is
`co.swipelab.sx.SxBasicActivity`. The line with `main` is needed because SX
takes `main` only from the file that it builds.

## Examples

`examples/platform/chat` is a chat, with a main file for each system beside it:
`a-chat-with-its-own-app-delegate-runs-on-macos.sx`,
`a-chat-with-its-own-app-and-scene-delegates-runs-on-ios.sx`,
`a-chat-with-its-own-activity-runs-on-android.sx`,
`a-chat-runs-its-own-loop-on-linux.sx` and
`a-chat-in-a-page-of-its-own-runs-in-a-browser.sx`.
