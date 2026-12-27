# Images

The library decodes PNG, JPEG, WebP and GIF files in SX, with no C library.
`ui` shows a decoded image in a view, through a cache that decodes on
threads of its own, and zooms it in a viewer. `ui` reads the SVG icons that a
web page draws inline and draws them on a canvas.

## Decoders

Each decoder is a scope of its own module. The JPEG, WebP and GIF decoders
give RGBA pixels, 8 bits a channel with straight alpha, rows top-down and
tightly packed, from `context.allocator`. A `gif.Image` and an `image.Bitmap`
keep the allocator that their pixels come from, and `deinit` frees the pixels
through it.

| Module | Decodes |
|---|---|
| `std/codecs/png.sx` | PNG of every color type and bit depth, Adam7 interlace, and `tRNS` transparency |
| `std/codecs/jpeg.sx` | baseline, extended and progressive JPEG with Huffman coding and 8-bit samples: grayscale, YCbCr, RGB, CMYK and YCCK, at any sampling, with restart intervals |
| `std/codecs/webp.sx` | lossy (VP8) and lossless (VP8L) WebP, the alpha of a lossy image, and the first frame of an animation |
| `std/codecs/gif.sx` | GIF87a and GIF89a: every frame composed on the logical screen, with its delay, its disposal, transparency and interlace |

`png.decode` keeps the channels of the file (gray, gray and alpha, RGB or
RGBA), and gives them at 8 bits a sample. A palette expands to RGB, and a
`tRNS` chunk adds alpha. `jpeg.decode` gives the EXIF orientation it reads as
`orientation`, and gives the pixels as they are stored. The lossy WebP output is the same, byte for
byte, as the output of libwebp's `dwebp`. `gif.decode(data, most = n)` stops
after `n` frames, and reads no more of the file.

`std/codecs/image.sx` reads any of the four formats:

```sx
@import "modules/std/codecs/image.sx";

b := try image.decode(data);   // an image.Bitmap
defer b.deinit();
```

`image.sniff(data)` gives the format that the signature of the file shows.
`image.decode` gives the first frame of an animation, and composes no frame
after it. It turns a JPEG upright by its EXIF orientation. A file in no
format of the four fails with `.UnknownFormat`. A file that is cut short or
not valid fails with `.InvalidData`, or with `.UnsupportedFormat` for a
feature the decoders do not read (for example an arithmetic-coded JPEG or a
lossless JPEG).

## The image cache and the image view

An `ImageCache` decodes image files on its own threads, and keeps the decoded
pixels within a budget of bytes. Its workers keep its address, so set it up
where it stays until `deinit`:

```sx
cache := mem.make(context.allocator, ui.ImageCache{});
try cache.setup(64 << 20, 2);   // 64 MiB of pixels, two threads
```

In a build or a handler `setup` takes the memory of the root, not that of the
frame.

`cache.load(key, data)` gives the `ImageEntry` of `key`. The first time the
cache sees a key, it copies `data` and decodes it on one of its threads.
`load` does not decode on the thread that calls it: while the queue of the
threads is full, the entry waits in the cache until a thread is free. The
phase of an entry is `.decoding`, `.ready` or `.failed`. Each frame that loads
from the cache lets go of decoded images until the pixels fit the budget. The
image that was drawn longest ago goes first. An image drawn in one of the last
three frames stays, and an image that is still decoding stays.
`cache.settle()` waits until each decode that the cache started is done.

`ui.image(cache, key, data, fit, says)` draws the image fitted into
its frame: `.fit` shows all of the image, `.fill` covers the frame. Until the
decode is done, and when it fails, the view draws a placeholder in the
palette's `surface`. The view gives `says` to assistive technology as an
image. With a proposal on one axis only, the view takes the other axis from
the aspect of the image.

`ui.zoomImage(cache, key, data, label)` is an image viewer. Its
`ImageZoom` state keeps the scale between `least` and `most`, and keeps the
image over the frame:

- A pinch scales the image about its midpoint.
- A scroll scales the image about the centre of the frame.
- A drag moves the image.
- A double tap zooms to twice the scale at the tap, or back to no zoom.

A render node of type `.image` that holds a `bitmap` draws through a texture
that the renderer makes the first time that it draws the bitmap. The renderer
keeps one texture for each bitmap `id`. A texture that a frame did not draw
goes at the next frame. `nextBitmapId()` in `ui/render.sx` gives an id that
no other bitmap of the process holds, and the cache takes the id of each
image from it.

## SVG icons

`parseSvg(text)` in `ui/svg.sx` reads an icon into an `SvgIcon` of paths. It
reads these elements: `svg`, `g`, `a`, `path`, `rect` (with `rx` and `ry`),
`circle`, `ellipse`, `line`, `polyline`, `polygon`, and `use` with what it names,
a `symbol` included. An inner `svg` and a `symbol` have the place, the size, the
`viewBox` and the `preserveAspectRatio` that they give. Lengths are in pixels, `%`, `in`, `cm`, `mm`,
`pt` or `pc`. It reads these properties, as attributes and in `style`:

- `transform`, as an attribute alone. That of the outer `svg` is about its centre
- `fill` and `stroke`: a hex colour, `rgb()`, a basic colour name, `none`, `currentColor` or
  the `url(#…)` of a `linearGradient` or a `radialGradient`
- `color`, which `currentColor` takes
- `clip-path`: the `url(#…)` of a `clipPath`, on any element but an `svg` or a `symbol`,
  and `clip-rule` in it
- `display`, `visibility` and `overflow`
- `fill-opacity`, `stroke-opacity` and `opacity`
- `fill-rule`
- `stroke-width`, `stroke-linecap`, `stroke-linejoin` and `stroke-miterlimit`
- `stroke-dasharray` and `stroke-dashoffset`

Path data takes every command, arcs included.

`icon.leftOut` names the first thing that the text has and the paths do not show,
such as `a mask`. It is null for an icon that they show whole. A property that is
not read and that can change the image counts, as does a value that is not read
and markup that is not XML. [The icon of a Windows package](starting-an-app.md#a-package-for-windows)
has the whole list.

An `SvgIcon` keeps the allocator of the parse, and `icon.deinit()` frees the
icon through it. `icon.draw(dc, frame, color)` draws the view box fitted into
`frame` and centred in it. A `currentColor` that the icon does not set is `color`. It draws no clip path. `ui.icon(svg, size,
color, label)` is a view that draws an icon `size` points square.
