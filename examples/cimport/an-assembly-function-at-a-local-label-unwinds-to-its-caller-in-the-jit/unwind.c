#include <stdint.h>
#include <unwind.h>

struct search {
    uintptr_t ip;
    int frames;
    int found;
};

static _Unwind_Reason_Code visit(struct _Unwind_Context *context, void *arg)
{
    struct search *search = arg;
    if (_Unwind_GetIP(context) == search->ip) {
        search->found = 1;
        return _URC_END_OF_STACK;
    }
    /* A wrong unwind entry can give the same frame again and again. */
    return ++search->frames < 64 ? _URC_NO_REASON : _URC_END_OF_STACK;
}

/* 1 when the unwind from the caller reaches a frame that resumes at `ip`. */
int64_t unwinds_to(uintptr_t ip)
{
    struct search search = {ip, 0, 0};
    _Unwind_Backtrace(visit, &search);
    return search.found;
}
