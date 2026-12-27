# Third-party notices

## miniz 3.1.2

The dependency-free compression, PNG, and ZIP implementation in SX stdlib is
derived from miniz 3.1.2, commit
`77d0dce8627735138c51770d1799a1ef48f2117d`:

<https://github.com/richgel999/miniz>

Copyright 2013-2014 RAD Game Tools and Valve Software  
Copyright 2010-2014 Rich Geldreich and Tenacious Software LLC

All Rights Reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## VP8 reference decoder (RFC 6386)

The VP8 key-frame decoder in `library/modules/std/codecs/internal/vp8.sx`
follows the reference decoder that RFC 6386 publishes, and its probability
and quantizer tables are copied from it:

<https://www.rfc-editor.org/rfc/rfc6386>

Copyright (c) 2010, 2011, Google Inc.  All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

- Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer.
- Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.
- Neither the name of Google nor the names of its contributors may be used to
  endorse or promote products derived from this software without specific
  prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## Opus (RFC 6716) and libopus 1.5.2

The Opus decoder and encoder in `library/modules/std/audio/opus.sx` and
`library/modules/std/audio/opus/` (`range.sx`, `celt.sx`, `celt_tables.sx`,
`silk.sx`, `silk_tables.sx` and `silk_encoder.sx`) follow the reference
implementation that RFC 6716 publishes, and their tables are those of
libopus. The vendored libopus 1.5.2 has the same license text beside it, in
`library/vendors/opus/LICENSE`:

<https://www.rfc-editor.org/rfc/rfc6716>  
<https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz>

Copyright 2001-2023 Xiph.Org, Skype Limited, Octasic,  
Jean-Marc Valin, Timothy B. Terriberry,  
CSIRO, Gregory Maxwell, Mark Borgerding,  
Erik de Castro Lopo, Mozilla, Amazon

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
  notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
  notice, this list of conditions and the following disclaimer in the
  documentation and/or other materials provided with the distribution.

- Neither the name of Internet Society, IETF or IETF Trust, nor the
  names of specific contributors, may be used to endorse or promote
  products derived from this software without specific prior written
  permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

Opus is subject to the royalty-free patent licenses which are
specified at:

Xiph.Org Foundation:  
<https://datatracker.ietf.org/ipr/1524/>

Microsoft Corporation:  
<https://datatracker.ietf.org/ipr/1914/>

Broadcom Corporation:  
<https://datatracker.ietf.org/ipr/1526/>

## ngtcp2 1.26.0, nghttp3 1.19.0 and sfparse

The QUIC and HTTP/3 engine of `library/modules/std/http/h3.sx` is the
vendored ngtcp2 1.26.0 (`library/vendors/ngtcp2`) and nghttp3 1.19.0
(`library/vendors/nghttp3`), with the sfparse of the nghttp3 tree. All three
are under the MIT License:

<https://github.com/ngtcp2/ngtcp2>  
<https://github.com/ngtcp2/nghttp3>

Copyright (c) 2016 ngtcp2 contributors  
Copyright (c) 2019 nghttp3 contributors  
Copyright (c) 2023 sfparse contributors

The full license texts are `library/vendors/ngtcp2/LICENSE`,
`library/vendors/nghttp3/LICENSE` and
`library/vendors/nghttp3/c/lib/sfparse/COPYING`.

## Roboto

`examples/ui/fonts/roboto-variable-subset.ttf` is a subset of the variable
font `Roboto-Regular.ttf` (roboto-classic 3.005) of the Android 14 system
image: its glyphs of "Add a stock é".
`examples/ui/fonts/roboto-variable-subset-without-hvar.ttf` is the same
subset with no `HVAR` table. `examples/ui/fonts/roboto-700-subset.ttf` is the
static instance of the subset at wght 700, and
`examples/ui/fonts/roboto-wght-300-wdth-75-subset.ttf` is the static instance
of the subset at wght 300 and wdth 75. fontTools made the four files.
`examples/ui/fonts/roboto-700-subset-twice.ttc` is a collection of
`roboto-700-subset.ttf` twice, whose second font shares each table of the
first. Roboto is under the Apache License, Version 2.0:

<https://github.com/googlefonts/roboto-classic>

Copyright 2011 Google Inc. All Rights Reserved.

The full license text is `examples/ui/fonts/LICENSE`.
