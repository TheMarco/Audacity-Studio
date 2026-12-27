#pragma once

#include <memory>
#include <vector>

class Tags;
class WaveTrack;
class WaveTrackFactory;

namespace au_studio {
// The caller attaches tracks only after the entire file or stem group decodes.
struct NativeImport {
    enum Result { Other, Unreadable, Unsupported, ReadFailed, Decoded } result;
    std::vector<std::shared_ptr<WaveTrack>> tracks;
};

NativeImport readNativeAudio(const char* path, WaveTrackFactory& factory, Tags& tags);
}
