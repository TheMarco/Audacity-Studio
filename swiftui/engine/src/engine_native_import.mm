#include "engine_internal.h"
#include "engine_native_import.h"
#include "au3-tags/Tags.h"

#include <QFile>
#include <QFileInfo>
#include <QScopeGuard>
#include <sys/stat.h>

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>

namespace au_studio {
namespace {
bool unsupportedCodec(NSError* error) {
    return [error.domain isEqualToString:NSOSStatusErrorDomain]
        && (error.code == kAudioFileUnsupportedDataFormatError || error.code == kAudioCodecUnsupportedFormatError);
}

struct ContainerInfo {
    bool truncated = false;
    bool defaultPriming = false;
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
    AudioFilePacketTableInfo table{};
    UInt32 tableSize = sizeof(table);
    if (AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &tableSize, &table) == noErr)
        result.defaultPriming = table.mPrimingFrames == 2112 && table.mRemainderFrames == 0;
    CFDictionaryRef info = nullptr;
    UInt32 size = sizeof(info);
    const auto status = AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &info);
    AudioFileClose(file);
    if (status == noErr && info) result.fields = CFBridgingRelease(info);
    return result;
}

// Core Audio assumes 2,112 frames of encoder delay for fragmented AAC
// without gapless information. Some encoders prime with only 1,024. Decode
// the physical packets in this case, as for ADTS, keeping any padding rather
// than losing the actual attack. Ordinary M4A still honors its edit list.
bool readAacPackets(NSURL* url, AVAudioFile* audio, AVAudioPCMBuffer* output, WaveTrack& track) {
    AudioFileID file = nullptr;
    if (AudioFileOpenURL((__bridge CFURLRef)url, kAudioFileReadPermission, 0, &file) != noErr) return false;
    const auto close = qScopeGuard([&] { AudioFileClose(file); });
    UInt32 maxPacket = 0, size = sizeof(maxPacket);
    if (AudioFileGetProperty(file, kAudioFilePropertyMaximumPacketSize, &size, &maxPacket) != noErr
        || !maxPacket || maxPacket > 65536) return false;
    AVAudioConverter* converter = [[AVAudioConverter alloc] initFromFormat:audio.fileFormat
                                                                 toFormat:audio.processingFormat];
    AVAudioCompressedBuffer* input = [[AVAudioCompressedBuffer alloc] initWithFormat:audio.fileFormat
        packetCapacity:32 maximumPacketSize:maxPacket];
    if (!converter || !input) return false;
    __block SInt64 packet = 0;
    __block bool failed = false;
    AVAudioConverterInputBlock supply = ^AVAudioBuffer*(AVAudioPacketCount requested, AVAudioConverterInputStatus* status) {
        UInt32 bytes = input.byteCapacity, count = std::min(requested, input.packetCapacity);
        const auto code = AudioFileReadPacketData(file, NO, &bytes, input.packetDescriptions, packet, &count, input.data);
        if (code != noErr && code != kAudioFileEndOfFileError) failed = true;
        if (failed || !count) {
            *status = AVAudioConverterInputStatus_EndOfStream;
            return nil;
        }
        input.packetCount = count;
        input.byteLength = bytes;
        packet += count;
        *status = AVAudioConverterInputStatus_HaveData;
        return input;
    };
    bool received = false;
    while (true) {
        @autoreleasepool {
            output.frameLength = 0;
            const auto status = [converter convertToBuffer:output error:nullptr withInputFromBlock:supply];
            if (failed || status == AVAudioConverterOutputStatus_Error) return false;
            if (output.frameLength) {
                for (unsigned ch = 0; ch < track.NChannels(); ++ch)
                    track.Append(ch, reinterpret_cast<constSamplePtr>(output.floatChannelData[ch]), floatSample, output.frameLength);
                received = true;
            }
            if (status == AVAudioConverterOutputStatus_EndOfStream) return received;
            if (!output.frameLength) return false;
        }
    }
}

// AVAudioFile exposes only the first stream and can skip a leading empty
// edit (e.g. dialogue recorded after the camera started). The asset reader
// applies the movie's edit list, including silence, to each stream.
NativeImport readMovie(AVAsset* asset, NSArray<AVAssetTrack*>* streams, WaveTrackFactory& factory) {
    using Result = NativeImport::Result;
    NativeImport result{Result::Decoded};
    for (AVAssetTrack* stream in streams) {
        AVAssetReader* reader = [[AVAssetReader alloc] initWithAsset:asset error:nil];
        AVAssetReaderTrackOutput* output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:stream
            outputSettings:@{AVFormatIDKey:@(kAudioFormatLinearPCM), AVLinearPCMIsFloatKey:@YES,
                             AVLinearPCMBitDepthKey:@32, AVLinearPCMIsNonInterleaved:@NO,
                             AVLinearPCMIsBigEndianKey:@NO}];
        if (!reader || !output || ![reader canAddOutput:output]) return {Result::Unsupported};
        [reader addOutput:output];
        if (![reader startReading]) return {Result::Unsupported};
        std::shared_ptr<WaveTrack> track;
        std::vector<float> samples;
        while (true) {
            @autoreleasepool {
                const auto buffer = [output copyNextSampleBuffer];
                if (!buffer) break;
                const auto release = qScopeGuard([&] { CFRelease(buffer); });
                const auto count = CMSampleBufferGetNumSamples(buffer);
                if (!count) continue;
                const auto desc = CMSampleBufferGetFormatDescription(buffer);
                const auto format = desc ? CMAudioFormatDescriptionGetStreamBasicDescription(desc) : nullptr;
                if (!format || !validSampleRate(format->mSampleRate)) return {Result::Unsupported};
                const auto channels = format->mChannelsPerFrame;
                if ((channels != 1 && channels != 2) || format->mBytesPerFrame != channels * sizeof(float))
                    return {Result::Unsupported};
                if (!track) track = factory.Create(channels, floatSample, format->mSampleRate);
                if (track->NChannels() != channels || track->GetRate() != format->mSampleRate)
                    return {Result::Unsupported};
                const auto data = CMSampleBufferGetDataBuffer(buffer);
                if (!data || count < 0 || CMBlockBufferGetDataLength(data) != size_t(count) * format->mBytesPerFrame)
                    return {Result::ReadFailed};
                samples.resize(count * channels);
                if (CMBlockBufferCopyDataBytes(data, 0, CMBlockBufferGetDataLength(data), samples.data()) != noErr)
                    return {Result::ReadFailed};
                for (unsigned ch = 0; ch < channels; ++ch)
                    track->Append(ch, reinterpret_cast<constSamplePtr>(samples.data() + ch), floatSample, count, channels);
            }
        }
        if (!track) return {Result::Unsupported};
        if (reader.status != AVAssetReaderStatusCompleted) return {Result::ReadFailed};
        track->Flush();
        result.tracks.push_back(std::move(track));
    }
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
        bool keepPackets = false;
        if (mp4) {
            AVURLAsset* asset = [AVURLAsset URLAssetWithURL:url options:nil];
            NSArray<AVAssetTrack*>* streams = [asset tracksWithMediaType:AVMediaTypeAudio];
            if (streams.count > 1 || streams.firstObject.segments.count > 1) {
                auto movie = readMovie(asset, streams, factory);
                if (movie.result == Result::Decoded && info.fields) readTags(info.fields, tags);
                return movie;
            }
            keepPackets = info.defaultPriming && asset.containsFragments && streams.count == 1
                && ![asset tracksWithMediaType:AVMediaTypeVideo].count;
        }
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
        if (keepPackets && codec == kAudioFormatMPEG4AAC) {
            if (!readAacPackets(url, file, buffer, *track)) return {Result::Unsupported};
            track->Flush();
            if (info.fields) readTags(info.fields, tags);
            return {Result::Decoded, {std::move(track)}};
        }
        int64_t frames = 0;
        while (true) {
            @autoreleasepool {
                buffer.frameLength = 0;
                error = nil;
                const BOOL ok = [file readIntoBuffer:buffer error:&error];
                // Depending on the host SDK, AVAudioFile can return NO at
                // EOF with either -39 or no NSError. Accept the latter only
                // if the decoder actually delivered the stated frame count.
                const bool eof = !ok && (([error.domain isEqualToString:NSOSStatusErrorDomain]
                    && error.code == kAudioFileEndOfFileError)
                    || (!error && frames > 0 && frames + buffer.frameLength == file.length));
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
        return {Result::Decoded, {std::move(track)}};
    }
}
} // namespace au_studio
