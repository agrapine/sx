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

static int kbts_sx_IsCursiveScript(kbts_u32 Script)
{
  switch(Script)
  {
  case KBTS_SCRIPT_ADLAM:
  case KBTS_SCRIPT_ARABIC:
  case KBTS_SCRIPT_CHORASMIAN:
  case KBTS_SCRIPT_HANIFI_ROHINGYA:
  case KBTS_SCRIPT_MANDAIC:
  case KBTS_SCRIPT_MANICHAEAN:
  case KBTS_SCRIPT_MONGOLIAN:
  case KBTS_SCRIPT_NKO:
  case KBTS_SCRIPT_OLD_UYGHUR:
  case KBTS_SCRIPT_PHAGS_PA:
  case KBTS_SCRIPT_PSALTER_PAHLAVI:
  case KBTS_SCRIPT_SOGDIAN:
  case KBTS_SCRIPT_SYRIAC:
    return 1;
  default:
    return 0;
  }
}

// Whether a codepoint is a letter of a cursive script, for
// modules/ui/paragraph.sx. Some letters, such as the Arabic hamza, join no
// neighbour.
int kbts_sx_IsCursiveLetter(unsigned int Codepoint)
{
  // KBTS_UNICODE_FLAG_PART_OF_WORD is not set on the letters of Adlam.
  kbts_u8 JoiningType = kbts__GetUnicodeJoiningType(Codepoint);
  if(JoiningType != KBTS_UNICODE_JOINING_TYPE_NONE && JoiningType != KBTS_UNICODE_JOINING_TYPE_TRANSPARENT)
  {
    return 1;
  }

  kbts_u8 LetterFlags = KBTS_UNICODE_FLAG_PART_OF_WORD | KBTS_UNICODE_FLAG_DECIMAL_DIGIT | KBTS_UNICODE_FLAG_NON_SPACING_MARK;
  if((kbts__GetUnicodeFlags(Codepoint) & LetterFlags) != KBTS_UNICODE_FLAG_PART_OF_WORD)
  {
    return 0;
  }

  // The offset of a codepoint of one script is the script.
  kbts_u16 Extension = kbts__GetUnicodeScriptExtension(Codepoint);
  kbts_un Count = kbts__ScriptExtensionCount(Extension);
  kbts_un Offset = kbts__ScriptExtensionOffset(Extension);
  if(Count < 2)
  {
    return kbts_sx_IsCursiveScript((kbts_u32)Offset);
  }
  for(kbts_un At = 0; At < Count; ++At)
  {
    if(kbts_sx_IsCursiveScript(kbts__ScriptExtensions[Offset + At]))
    {
      return 1;
    }
  }
  return 0;
}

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
