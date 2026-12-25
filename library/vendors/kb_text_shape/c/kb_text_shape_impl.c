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

// How a codepoint joins its neighbours in a cursive script, a
// kbts_unicode_joining_type, for modules/ui/paragraph.sx.
int kbts_sx_JoiningType(unsigned int Codepoint) { return kbts__GetUnicodeJoiningType(Codepoint); }

// Sets Starts[I] to 1 where a grapheme cluster starts at Codepoints[I], for
// modules/ui/grapheme.sx. Both arrays hold Count items.
void kbts_sx_MarkGraphemes(const unsigned int *Codepoints, int Count, unsigned char *Starts)
{
  kbts_break_state State;
  kbts_BreakBegin(&State, KBTS_DIRECTION_DONT_KNOW, KBTS_JAPANESE_LINE_BREAK_STYLE_NORMAL, 0);
  for(int At = 0; At < Count; ++At)
  {
    kbts_BreakAddCodepoint(&State, (int)Codepoints[At], 1, At + 1 == Count);
    kbts_break Break;
    while(kbts_Break(&State, &Break))
    {
      if((Break.Flags & KBTS_BREAK_FLAG_GRAPHEME) && Break.Position < Count)
      {
        Starts[Break.Position] = 1;
      }
    }
  }
}
