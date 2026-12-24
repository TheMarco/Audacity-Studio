#include "engine_internal.h"
#include "engine_native_import.h"
#include "au3-tags/Tags.h"

#include <QFile>
#include <QFileInfo>
#include <sys/stat.h>

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

namespace au_studio {
namespace {
bool unsupportedCodec(NSError* error) {
    return [error.domain isEqualToString:NSOSStatusErrorDomain]
        && (error.code == kAudioFileUnsupportedDataFormatError || error.code == kAudioCodecUnsupportedFormatError);
}

struct ContainerInfo {
    bool truncated = false;
    NSDictionary* fields = nil;
};

ContainerInfo inspectContainer(NSURL* url, SInt64 fileSize) {
    AudioFileID file = nullptr;
    if (AudioFileOpenURL((__bridge CFURLRef)url, kAudioFileReadPermission, 0, &file) != noErr) return {};
    // A partial download can still have an intact packet table. Some readers
    // return success after decoding just the available prefix of such files.
    SInt64 offset = 0;
    UInt64 bytes = 0;
    UInt32 offsetSize = sizeof(offset), byteSize = sizeof(bytes);
    ContainerInfo result;
    if (AudioFileGetProperty(file, kAudioFilePropertyDataOffset, &offsetSize, &offset) == noErr
        && AudioFileGetProperty(file, kAudioFilePropertyAudioDataByteCount, &byteSize, &bytes) == noErr
        && offset >= 0 && bytes > 0) {
        result.truncated = offset > fileSize || bytes > static_cast<UInt64>(fileSize - offset);
    }
    CFDictionaryRef info = nullptr;
    UInt32 size = sizeof(info);
    const auto status = AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &info);
    AudioFileClose(file);
    if (status == noErr && info) result.fields = CFBridgingRelease(info);
    return result;
}

// Preserve standard music tags without requiring the FFmpeg metadata reader.
void readTags(NSDictionary* fields, Tags& tags) {
    auto copy = [&](NSString* key, const wxString& name) {
        NSString* value = [fields[key] description];
        if (value.length) tags.SetTag(name, utf8ToWx(value.UTF8String));
    };
    copy(@kAFInfoDictionary_Title, TAG_TITLE);
    copy(@kAFInfoDictionary_Artist, TAG_ARTIST);
    copy(@kAFInfoDictionary_Album, TAG_ALBUM);
    copy(@kAFInfoDictionary_TrackNumber, TAG_TRACK);
    copy(@kAFInfoDictionary_Year, TAG_YEAR);
    copy(@kAFInfoDictionary_Genre, TAG_GENRE);
    copy(@kAFInfoDictionary_Comments, TAG_COMMENTS);
    copy(@kAFInfoDictionary_Copyright, TAG_COPYRIGHT);
}
}

NativeImport readNativeAudio(const char* path, WaveTrackFactory& factory, Tags& tags) {
    using Result = NativeImport::Result;
    // Leave missing files and iCloud placeholders to AU3's existing file checks.
    struct stat st{};
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || !st.st_size)
        return {Result::Other};
#ifdef SF_DATALESS
    if (st.st_flags & SF_DATALESS) return {Result::Other};
#else
    if (!st.st_blocks) return {Result::Other};
#endif
    QFile input(QString::fromUtf8(path));
    if (!input.open(QIODevice::ReadOnly)) return {Result::Other};
    const auto header = input.read(12);
    input.close();
    const auto box = header.mid(4, 4);
    const bool mp4 = box == "ftyp" || box == "moov" || box == "mdat" || box == "wide" || box == "free";
    const bool adts = header.size() >= 2 && uchar(header[0]) == 0xff && (uchar(header[1]) & 0xf6) == 0xf0;
    const auto ext = QFileInfo(input).suffix().toLower();
    const bool named = ext == "m4a" || ext == "m4b" || ext == "m4r" || ext == "mp4" || ext == "aac" || ext == "adts";
    // ID3 can precede ADTS as well as MP3. Let the system identify the codec.
    if (!mp4 && !adts && !header.startsWith("ID3") && !named) return {Result::Other};

    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        const auto info = mp4 ? inspectContainer(url, st.st_size) : ContainerInfo{};
        if (info.truncated) return {Result::ReadFailed};
        NSError* error = nil;
        AVAudioFile* file = [[AVAudioFile alloc] initForReading:url commonFormat:AVAudioPCMFormatFloat32
                                                    interleaved:NO error:&error];
        if (!file) {
            if (!mp4 && !adts) return {named ? Result::Unreadable : Result::Other};
            return {unsupportedCodec(error) ? Result::Unsupported : Result::Unreadable};
        }
        // A misleading suffix must not route PCM, MP3 or other formats away
        // from their own importers, which preserve their format-specific tags.
        const auto codec = file.fileFormat.streamDescription->mFormatID;
        if (!mp4 && !adts && codec != kAudioFormatMPEG4AAC && codec != kAudioFormatAppleLossless)
            return {named ? Result::Unreadable : Result::Other};
        AVAudioFormat* format = file.processingFormat;
        const auto channels = format.channelCount;
        if ((channels != 1 && channels != 2) || !validSampleRate(format.sampleRate))
            return {Result::Unsupported};
        auto track = factory.Create(channels, floatSample, format.sampleRate);
        AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:8192];
        if (!buffer || !buffer.floatChannelData) return {Result::ReadFailed};
        int64_t frames = 0;
        while (true) {
            @autoreleasepool {
                buffer.frameLength = 0;
                error = nil;
                const BOOL ok = [file readIntoBuffer:buffer error:&error];
                // macOS 27 can signal EOF as an NSError, older systems return zero frames.
                const bool eof = !ok && [error.domain isEqualToString:NSOSStatusErrorDomain]
                    && error.code == kAudioFileEndOfFileError;
                if (!ok && !eof) {
                    if (frames) return {Result::ReadFailed};
                    return {unsupportedCodec(error) ? Result::Unsupported : Result::Unreadable};
                }
                const auto count = buffer.frameLength;
                for (unsigned ch = 0; count && ch < channels; ++ch)
                    track->Append(ch, reinterpret_cast<constSamplePtr>(buffer.floatChannelData[ch]), floatSample, count);
                frames += count;
                if (!count || eof) break;
            }
        }
        if (!frames) return {Result::Unreadable};
        track->Flush();
        if (info.fields) readTags(info.fields, tags);
        return {Result::Decoded, std::move(track)};
    }
}
} // namespace au_studio
