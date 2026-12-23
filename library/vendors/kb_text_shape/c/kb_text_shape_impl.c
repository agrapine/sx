#if defined(__wasm32__) && !__STDC_HOSTED__
#include <assert.h>
#include <stdlib.h>
#define KB_TEXT_SHAPE_NO_CRT
#define KBTS_MALLOC(data, size) malloc(size)
#define KBTS_FREE(data, ptr) free(ptr)
#define KBTS_ASSERT(cond) assert(cond)
#endif
#define KB_TEXT_SHAPE_IMPLEMENTATION
#include "kb/kb_text_shape.h"

// The Unicode properties of a codepoint that modules/ui/bidi.sx reads from
// the header's tables, which it keeps static.
int kbts_sx_BidirectionalClass(unsigned int Codepoint) { return kbts__GetUnicodeBidirectionalClass(Codepoint); }
int kbts_sx_UnicodeFlags(unsigned int Codepoint) { return kbts__GetUnicodeFlags(Codepoint); }
unsigned int kbts_sx_MirrorCodepoint(unsigned int Codepoint) { return kbts__GetUnicodeMirrorCodepoint(Codepoint); }
