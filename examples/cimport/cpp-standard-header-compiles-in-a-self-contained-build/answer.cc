#include <array>
#include <cstring>
#include <numeric>

extern "C" int answer(void) {
    std::array<int, 3> parts{20, 18, static_cast<int>(std::strlen("four"))};
    return std::accumulate(parts.begin(), parts.end(), 0);
}
