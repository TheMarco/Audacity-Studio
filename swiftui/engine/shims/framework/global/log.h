#pragma once
#include <iostream>
#include <sstream>

namespace muse_shim {
struct NullLog {
    template<typename T>
    NullLog& operator<<(const T&) { return *this; }
};
} // namespace muse_shim

#define LOGE() muse_shim::NullLog()
#define LOGW() muse_shim::NullLog()
#define LOGI() muse_shim::NullLog()
#define LOGD() muse_shim::NullLog()
#define IF_ASSERT_FAILED(cond) if (!(cond))
#define UNUSED(x) (void)(x)
#define DO_ASSERT(cond) ((void)(cond))
#define MU_FALLTHROUGH() [[fallthrough]]
