#pragma once

#include <memory>

class Tags;
class WaveTrack;
class WaveTrackFactory;

namespace au_studio {
// The caller attaches a track only after the entire file or stem group decodes.
struct NativeImport {
    enum Result { Other, Unreadable, Unsupported, ReadFailed, Decoded } result;
    std::shared_ptr<WaveTrack> track;
};

NativeImport readNativeAudio(const char* path, WaveTrackFactory& factory, Tags& tags);
}
