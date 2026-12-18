#pragma once
#include <ostream>
#include <string>

namespace muse::logger {
struct Stream {
    template<typename T>
    Stream& operator<<(const T&) { return *this; }
};
} // namespace muse::logger
