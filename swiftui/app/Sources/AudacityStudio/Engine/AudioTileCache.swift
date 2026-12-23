import Foundation
import CAudacityEngine

// ============================================================================
// Fixed Power-of-Two Multiresolution Audio Tile Cache (Waveform + Spectrogram)
// - Anchored to world-time tile indices so scrolling NEVER thrashes the cache
// - Byte-budgeted LRU eviction (<= 48 MB)
// - Returns deterministic `revision: UInt64` so Metal views never rely on fragile hashes
// ============================================================================

struct WaveformSliceResult {
    let peaks: [Float]          // interleaved [min, max, rms, ...]
    let revision: UInt64
}

struct SpectrogramSliceResult {
    let pixels: [Float]         // row-major [height * width], normalized 0..1
    let width: Int
    let height: Int
    let revision: UInt64
}

@MainActor
final class AudioTileCache {
    static let waveformTileColumns = 512
    static let baseTileDurationSec = 0.0625 // LOD 0: 62.5 ms per 512 cols (~8,192 cols/sec)
    static let maxLod = 15                  // LOD 15: 2048 s (~34 min) per 512 cols

    private struct WaveformTileKey: Hashable {
        let trackId: Int64
        let clipId: Int64
        let version: Int64
        let channel: Int
        let lod: Int
        let tileIndex: Int64
    }

    private struct SpectrogramTileKey: Hashable {
        let trackId: Int64
        let clipId: Int64
        let version: Int64
        let channel: Int
        let sampleRate: Double
        let fftSize: Int
        let scaleMode: Int
        let height: Int
        let lod: Int
        let tileIndex: Int64
    }

    private final class CachedBuffer {
        let data: [Float]
        let bytes: Int
        var lastAccessTick: UInt64

        init(data: [Float], tick: UInt64) {
            self.data = data
            self.bytes = data.count * MemoryLayout<Float>.stride
            self.lastAccessTick = tick
        }
    }

    private var waveTiles: [WaveformTileKey: CachedBuffer] = [:]
    private var specTiles: [SpectrogramTileKey: CachedBuffer] = [:]
    // Keep the most recent assembled texture for redraws of the same view.
    // A 1024 x 384 float image is at most 1.5 MiB within the cache budget.
    private var lastSpectrogram: SpectrogramSliceResult?
    private var totalBytes: Int = 0
    private let maxBytes: Int = 48 * 1024 * 1024 // 48 MB strict cap
    private var accessClock: UInt64 = 1
    private var cacheEpoch: UInt64 = 1

    func invalidateAll() {
        waveTiles.removeAll(keepingCapacity: true)
        specTiles.removeAll(keepingCapacity: true)
        lastSpectrogram = nil
        totalBytes = 0
        cacheEpoch &+= 1
    }

    // MARK: - Multiresolution Waveform Slicing

    /// Fetch `[min, max, rms]` triplets for `[t0, t1]` by stitching fixed power-of-two LOD tiles.
    /// Allows querying into trimmed clip handles `[clip.seqStart, clip.seqEnd]` for live un-trim & slip previews!
    func waveformSlice(
        trackId: Int64,
        clip: ClipModel,
        channel: Int,
        t0: Double,
        t1: Double,
        targetColumns: Int
    ) -> WaveformSliceResult {
        let minBound = min(clip.start, clip.seqStart)
        let maxBound = max(clip.end, clip.seqEnd)
        let q0 = max(minBound, t0)
        let q1 = min(maxBound, t1)
        let cols = max(16, min(2048, targetColumns))
        guard t0.isFinite, t1.isFinite, q1 > q0 + 1e-7, (q1 - q0).isFinite else {
            return WaveformSliceResult(peaks: [], revision: 0)
        }

        let span = q1 - q0
        let desiredColDur = span / Double(cols)
        let tileCols = Self.waveformTileColumns

        // Choose finest LOD whose column duration <= desiredColDur * 1.15
        let targetTileDur = desiredColDur * Double(tileCols)
        var lod = -6  // Keep individual samples visible at high zoom.
        while lod < Self.maxLod {
            let nextDur = Self.baseTileDurationSec * pow(2.0, Double(lod + 1))
            if nextDur <= targetTileDur * 1.15 {
                lod += 1
            } else {
                break
            }
        }

        let tileDur = Self.baseTileDurationSec * pow(2.0, Double(lod))
        let colDurInTile = tileDur / Double(tileCols)

        // Anchor tiles in sequence-relative time so moving/trimming handles stay aligned
        let origin = minBound
        let rel0 = max(0.0, q0 - origin)
        let rel1 = max(rel0 + 1e-7, q1 - origin)
        guard let firstTile = Int64(exactly: floor(rel0 / tileDur)),
              let lastTile = Int64(exactly: floor(rel1.nextDown / tileDur)),
              firstTile <= lastTile, lastTile - firstTile <= 1024 else {
            return WaveformSliceResult(peaks: [], revision: 0)
        }

        var tileBuffers: [(Int64, [Float])] = []
        tileBuffers.reserveCapacity(Int(max(1, lastTile - firstTile + 1)))

        var revHasher = Hasher()
        revHasher.combine(cacheEpoch)
        revHasher.combine(trackId)
        revHasher.combine(clip.id)
        revHasher.combine(clip.version)
        revHasher.combine(channel)
        revHasher.combine(lod)
        revHasher.combine(cols)
        revHasher.combine(q0)
        revHasher.combine(q1)

        for ti in firstTile...lastTile {
            let key = WaveformTileKey(
                trackId: trackId,
                clipId: clip.id,
                version: clip.version,
                channel: channel,
                lod: lod,
                tileIndex: ti
            )
            let buf: [Float]
            if let hit = waveTiles[key] {
                accessClock &+= 1
                hit.lastAccessTick = accessClock
                buf = hit.data
            } else {
                let tileT0 = origin + Double(ti) * tileDur
                let tileT1 = tileT0 + tileDur
                var fetched = [Float](repeating: 0, count: tileCols * 3)
                let ok = fetched.withUnsafeMutableBufferPointer { ptr in
                    au_waveform_get_peaks(
                        trackId,
                        clip.id,
                        Int32(channel),
                        tileT0,
                        tileT1,
                        Int32(tileCols),
                        ptr.baseAddress
                    )
                }
                if ok {
                    storeWaveTile(key: key, data: fetched)
                } else {
                    // A retry may return real samples for this same key.
                    revHasher.combine(false)
                }
                buf = fetched
            }
            tileBuffers.append((ti, buf))
            revHasher.combine(ti)
        }

        return stitchWaveformTiles(
            tileBuffers: tileBuffers,
            firstTile: firstTile,
            tileDur: tileDur,
            colDurInTile: colDurInTile,
            rel0: rel0,
            rel1: rel1,
            cols: cols,
            revHasher: &revHasher
        )
    }

    /// Fetch track-wide `[min, max, rms]` triplets spanning ALL clips on `track` (used by full-track Waveform Editor!).
    func trackWaveformSlice(
        track: TrackModel,
        channel: Int,
        t0: Double,
        t1: Double,
        targetColumns: Int,
        generation: Int
    ) -> WaveformSliceResult {
        let q0 = max(0.0, t0)
        let q1 = max(q0, t1)
        let cols = max(16, min(2048, targetColumns))
        guard t0.isFinite, t1.isFinite, q1 > q0 + 1e-7, (q1 - q0).isFinite else {
            return WaveformSliceResult(peaks: [], revision: 0)
        }

        var trackVerHasher = Hasher()
        trackVerHasher.combine(generation)
        for c in (track.clips ?? []) {
            trackVerHasher.combine(c.id)
            trackVerHasher.combine(c.version)
            trackVerHasher.combine(c.start)
            trackVerHasher.combine(c.end)
        }
        let trackVersion = Int64(trackVerHasher.finalize())

        let span = q1 - q0
        let desiredColDur = span / Double(cols)
        let tileCols = Self.waveformTileColumns
        let targetTileDur = desiredColDur * Double(tileCols)
        var lod = -6  // Keep individual samples visible at high zoom.
        while lod < Self.maxLod {
            let nextDur = Self.baseTileDurationSec * pow(2.0, Double(lod + 1))
            if nextDur <= targetTileDur * 1.15 {
                lod += 1
            } else {
                break
            }
        }

        let tileDur = Self.baseTileDurationSec * pow(2.0, Double(lod))
        let colDurInTile = tileDur / Double(tileCols)
        guard let firstTile = Int64(exactly: floor(q0 / tileDur)),
              let lastTile = Int64(exactly: floor(q1.nextDown / tileDur)),
              firstTile <= lastTile, lastTile - firstTile <= 1024 else {
            return WaveformSliceResult(peaks: [], revision: 0)
        }

        var tileBuffers: [(Int64, [Float])] = []
        tileBuffers.reserveCapacity(Int(max(1, lastTile - firstTile + 1)))

        var revHasher = Hasher()
        revHasher.combine(cacheEpoch)
        revHasher.combine(track.id)
        revHasher.combine(Int64(-1))
        revHasher.combine(trackVersion)
        revHasher.combine(channel)
        revHasher.combine(lod)
        revHasher.combine(cols)
        revHasher.combine(q0)
        revHasher.combine(q1)

        for ti in firstTile...lastTile {
            let key = WaveformTileKey(
                trackId: track.id,
                clipId: -1,
                version: trackVersion,
                channel: channel,
                lod: lod,
                tileIndex: ti
            )
            let buf: [Float]
            if let hit = waveTiles[key] {
                accessClock &+= 1
                hit.lastAccessTick = accessClock
                buf = hit.data
            } else {
                let tileT0 = Double(ti) * tileDur
                let tileT1 = tileT0 + tileDur
                var fetched = [Float](repeating: 0, count: tileCols * 3)
                let ok = fetched.withUnsafeMutableBufferPointer { ptr in
                    au_waveform_get_track_peaks(
                        track.id,
                        Int32(channel),
                        tileT0,
                        tileT1,
                        Int32(tileCols),
                        ptr.baseAddress
                    )
                }
                if ok {
                    storeWaveTile(key: key, data: fetched)
                } else {
                    revHasher.combine(false)
                }
                buf = fetched
            }
            tileBuffers.append((ti, buf))
            revHasher.combine(ti)
        }

        return stitchWaveformTiles(
            tileBuffers: tileBuffers,
            firstTile: firstTile,
            tileDur: tileDur,
            colDurInTile: colDurInTile,
            rel0: q0,
            rel1: q1,
            cols: cols,
            revHasher: &revHasher
        )
    }

    private func stitchWaveformTiles(
        tileBuffers: [(Int64, [Float])],
        firstTile: Int64,
        tileDur: Double,
        colDurInTile: Double,
        rel0: Double,
        rel1: Double,
        cols: Int,
        revHasher: inout Hasher
    ) -> WaveformSliceResult {
        let tileCols = Self.waveformTileColumns
        let span = max(1e-7, rel1 - rel0)
        var out = [Float](repeating: 0, count: cols * 3)
        let outColDur = span / Double(cols)

        for c in 0..<cols {
            let cStartRel = rel0 + Double(c) * outColDur
            let cEndRel = min(rel1, cStartRel + outColDur)

            var mn: Float = 1.0
            var mx: Float = -1.0
            var energy = 0.0
            var weight = 0.0
            var hasSample = false

            let tIdxStart = Int64(floor(cStartRel / tileDur))
            let tIdxEnd = Int64(floor(max(cStartRel, cEndRel - 1e-9) / tileDur))

            for ti in tIdxStart...tIdxEnd {
                let offsetIdx = Int(ti - firstTile)
                guard offsetIdx >= 0 && offsetIdx < tileBuffers.count else { continue }
                let buf = tileBuffers[offsetIdx].1
                let tileOrigin = Double(ti) * tileDur
                let localStart = max(0.0, cStartRel - tileOrigin)
                let localEnd = min(tileDur, cEndRel - tileOrigin)

                let s0 = max(0, min(tileCols - 1, Int(floor(localStart / colDurInTile))))
                let s1 = max(s0, min(tileCols - 1, Int(floor(max(localStart, localEnd - 1e-9) / colDurInTile))))

                for s in s0...s1 {
                    let base = s * 3
                    let vMin = buf[base]
                    let vMax = buf[base + 1]
                    // Peak values use extrema. RMS combines energy, including
                    // partial overlaps at the edges of a display column.
                    let overlap = min(localEnd, Double(s + 1) * colDurInTile)
                        - max(localStart, Double(s) * colDurInTile)
                    guard overlap > 0 else { continue }
                    let vRms = Double(buf[base + 2])
                    energy += vRms * vRms * overlap
                    weight += overlap
                    if !hasSample {
                        mn = vMin
                        mx = vMax
                        hasSample = true
                    } else {
                        if vMin < mn { mn = vMin }
                        if vMax > mx { mx = vMax }
                    }
                }
            }

            if hasSample {
                out[c * 3] = mn
                out[c * 3 + 1] = mx
                out[c * 3 + 2] = Float(sqrt(energy / weight))
            }
        }

        let revision = UInt64(bitPattern: Int64(revHasher.finalize()))
        return WaveformSliceResult(peaks: out, revision: revision == 0 ? 1 : revision)
    }

    // MARK: - Multiresolution Spectrogram Slicing (Stereo Combined-Power Capable)

    func spectrogramSlice(
        trackId: Int64,
        clip: ClipModel?,
        channel: Int = -1,
        t0: Double,
        t1: Double,
        width: Int,
        height: Int,
        fftSize: Int,
        scaleMode: Int,
        sampleRate: Double,
        generation: Int
    ) -> SpectrogramSliceResult {
        let w = max(32, min(1024, width))
        let h = max(48, min(384, height))
        guard t0.isFinite, t1.isFinite, (t1 - t0).isFinite,
              sampleRate.isFinite, sampleRate > 0, t1 > t0 + 1e-6 else {
            return SpectrogramSliceResult(pixels: [], width: 0, height: 0, revision: 0)
        }

        let tileW = 256
        let desiredColDur = (t1 - t0) / Double(w)
        let targetTileDur = desiredColDur * Double(tileW)
        var lod = -3
        while lod < Self.maxLod {
            let nextDur = 0.25 * pow(2.0, Double(lod + 1))
            if nextDur <= targetTileDur * 1.25 {
                lod += 1
            } else {
                break
            }
        }

        let tileDur = 0.25 * pow(2.0, Double(lod))
        let origin = clip?.start ?? 0.0
        let rel0 = max(0.0, t0 - origin)
        let rel1 = max(rel0 + 1e-6, t1 - origin)
        guard let firstTile = Int64(exactly: floor(rel0 / tileDur)),
              let lastTile = Int64(exactly: floor(rel1.nextDown / tileDur)),
              firstTile <= lastTile, lastTile - firstTile <= 64 else {
            return SpectrogramSliceResult(pixels: [], width: 0, height: 0, revision: 0)
        }
        let cid = clip?.id ?? -1
        let ver = clip?.version ?? Int64(generation)

        var tiles: [(Int64, [Float])] = []
        tiles.reserveCapacity(Int(max(1, lastTile - firstTile + 1)))

        var revHasher = Hasher()
        revHasher.combine(cacheEpoch)
        revHasher.combine(trackId)
        revHasher.combine(cid)
        revHasher.combine(ver)
        revHasher.combine(channel)
        revHasher.combine(fftSize)
        revHasher.combine(scaleMode)
        revHasher.combine(w)
        revHasher.combine(h)
        revHasher.combine(lod)
        revHasher.combine(sampleRate)
        revHasher.combine(t0)
        revHasher.combine(t1)
        revHasher.combine(origin)
        let hash = UInt64(bitPattern: Int64(revHasher.finalize()))
        let revision = hash == 0 ? 1 : hash
        if let hit = lastSpectrogram, hit.revision == revision { return hit }
        var complete = true

        for ti in firstTile...lastTile {
            let key = SpectrogramTileKey(
                trackId: trackId,
                clipId: cid,
                version: ver,
                channel: channel,
                sampleRate: sampleRate,
                fftSize: fftSize,
                scaleMode: scaleMode,
                height: h,
                lod: lod,
                tileIndex: ti
            )
            let buf: [Float]
            if let hit = specTiles[key] {
                accessClock &+= 1
                hit.lastAccessTick = accessClock
                buf = hit.data
            } else {
                let tileT0 = origin + Double(ti) * tileDur
                let tileT1 = tileT0 + tileDur
                var fetched = [Float](repeating: 0, count: tileW * h)
                let ok = fetched.withUnsafeMutableBufferPointer { ptr in
                    au_spectrogram_compute(
                        trackId,
                        cid,
                        Int32(channel),
                        tileT0,
                        tileT1,
                        Int32(tileW),
                        Int32(h),
                        Int32(fftSize),
                        3,
                        Int32(scaleMode),
                        20.0,
                        Float(max(4000.0, sampleRate) * 0.5),
                        -96.0,
                        0.0,
                        ptr.baseAddress
                    )
                }
                if ok {
                    storeSpecTile(key: key, data: fetched)
                } else {
                    complete = false
                }
                buf = fetched
            }
            tiles.append((ti, buf))
        }

        // For each output column, hold the maximum over every contributing
        // source column. Nearest-neighbor sampling can hide short transients.
        // Traverse rows contiguously instead of striding by an entire image.
        let scale = Double(tileW) / tileDur
        let start = (rel0 - Double(firstTile) * tileDur) * scale
        let step = (rel1 - rel0) * scale / Double(w)
        let finalColumn = tiles.count * tileW - 1
        var out = [Float](repeating: 0, count: w * h)
        for (index, tile) in tiles.enumerated() {
            let offset = index * tileW
            var ranges: [(x: Int, lower: Int, upper: Int)] = []
            for x in 0..<w {
                let a = start + Double(x) * step
                let b = start + Double(x + 1) * step
                let lo = min(finalColumn, max(0, Int(floor(a))))
                let hi = min(finalColumn, max(lo, Int(b.nextDown)))
                if hi < offset || lo >= offset + tileW { continue }
                ranges.append((x, max(0, lo - offset), min(tileW - 1, hi - offset)))
            }
            let pixels = tile.1
            for y in 0..<h {
                let src = y * tileW
                let dst = y * w
                for range in ranges {
                    var peak = pixels[src + range.lower]
                    if range.upper > range.lower {
                        for col in (range.lower + 1)...range.upper {
                            peak = max(peak, pixels[src + col])
                        }
                    }
                    out[dst + range.x] = max(out[dst + range.x], peak)
                }
            }
        }

        let result = SpectrogramSliceResult(pixels: out, width: w, height: h, revision: complete ? revision : 0)
        if complete {
            totalBytes -= (lastSpectrogram?.pixels.count ?? 0) * MemoryLayout<Float>.stride
            lastSpectrogram = result
            totalBytes += out.count * MemoryLayout<Float>.stride
            evictIfNeeded()
        }
        return result
    }

    // MARK: - Byte-Budgeted LRU Eviction

    private func storeWaveTile(key: WaveformTileKey, data: [Float]) {
        accessClock &+= 1
        if let old = waveTiles[key] {
            totalBytes -= old.bytes
        }
        let entry = CachedBuffer(data: data, tick: accessClock)
        waveTiles[key] = entry
        totalBytes += entry.bytes
        evictIfNeeded()
    }

    private func storeSpecTile(key: SpectrogramTileKey, data: [Float]) {
        accessClock &+= 1
        if let old = specTiles[key] {
            totalBytes -= old.bytes
        }
        let entry = CachedBuffer(data: data, tick: accessClock)
        specTiles[key] = entry
        totalBytes += entry.bytes
        evictIfNeeded()
    }

    private func evictIfNeeded() {
        guard totalBytes > maxBytes else { return }
        let targetBytes = (maxBytes * 3) / 4

        // Evict oldest tiles across both caches until under 75% budget
        enum EntryRef {
            case wave(WaveformTileKey, UInt64, Int)
            case spec(SpectrogramTileKey, UInt64, Int)
            var tick: UInt64 {
                switch self {
                case .wave(_, let t, _): return t
                case .spec(_, let t, _): return t
                }
            }
        }
        var all: [EntryRef] = []
        all.reserveCapacity(waveTiles.count + specTiles.count)
        for (k, v) in waveTiles { all.append(.wave(k, v.lastAccessTick, v.bytes)) }
        for (k, v) in specTiles { all.append(.spec(k, v.lastAccessTick, v.bytes)) }
        all.sort { $0.tick < $1.tick }

        for item in all {
            if totalBytes <= targetBytes { break }
            switch item {
            case .wave(let k, _, let b):
                waveTiles.removeValue(forKey: k)
                totalBytes -= b
            case .spec(let k, _, let b):
                specTiles.removeValue(forKey: k)
                totalBytes -= b
            }
        }
    }
}
