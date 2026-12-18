#include "framework/global/types/string.h"

namespace muse {
String::String(const char16_t* str)
    : m_data(std::make_shared<std::u16string>(str ? str : u""))
{
}
} // namespace muse
