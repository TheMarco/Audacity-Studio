import Foundation
import CAudacityEngine

struct InputAssignment: Identifiable, Equatable {
    let id = UUID()
    var track: Int64 = -1
    var first: Int
    var width = 1
    var channels: Range<Int> { first..<(first + width) }

    static func suggested(for tracks: [TrackModel]) -> [Self] {
        var next = 0
        return tracks.filter(\.isWave).map { t in
            let width = t.channels == 2 ? 2 : 1
            defer { next += width }
            return Self(track: t.id, first: next, width: width)
        }
    }
    static func ready(_ patch: [Self], inputs: Int, tracks: [TrackModel]) -> Bool {
        var destinations = Set<Int64>(), occupied = Set<Int>()
        guard !patch.isEmpty, patch.count <= 32 else { return false }
        for route in patch {
            guard (1...2).contains(route.width), route.first >= 0,
                  route.first <= min(32,inputs) - route.width else { return false }
            if route.track != -1 {
                guard destinations.insert(route.track).inserted,
                      tracks.contains(where: { $0.isWave && $0.id == route.track && $0.channels == route.width }) else { return false }
            }
            for ch in route.channels where !occupied.insert(ch).inserted { return false }
        }
        return true
    }
    static func capture(_ patch: [Self], at time: Double, overdub: Bool) -> Bool {
        let items = patch.map {
            AURecordingInput(track_id: $0.track, first_channel: Int32($0.first), channels: Int32($0.width))
        }
        return items.withUnsafeBufferPointer {
            au_transport_record_inputs(time, overdub, $0.baseAddress, Int32($0.count))
        }
    }
}

@MainActor extension StudioStore {
    var inputChannels: Int {
        let name = deviceConfig.recordingDevice
        let inputs = devices.inputs.filter { $0.host == deviceConfig.host || deviceConfig.host.isEmpty }
        if !name.isEmpty, let device = inputs.first(where: { $0.name == name }) {
            return min(32, max(0, device.channels))
        }
        // With the system default selected the OS chooses the active
        // interface. The driver validates the requested count at start.
        return min(32, max(2, inputs.map(\.channels).max() ?? 0))
    }

    func toggleArm(_ track: TrackModel) {
        guard !telemetry.hasRecordingTake else { return }
        if armedTrackIds.remove(track.id) == nil { armedTrackIds.insert(track.id) }
        if !recordInputs.isEmpty {
            recordInputs.removeAll { $0.track == track.id }
            if armedTrackIds.contains(track.id) {
                let used = Set(recordInputs.flatMap(\.channels))
                let width = track.channels == 2 ? 2 : 1
                let first = (0..<32).first { used.isDisjoint(with: $0..<($0 + width)) } ?? 32
                recordInputs.append(.init(track: track.id, first: first, width: width))
            }
        }
    }
    var armedInputs: [InputAssignment] {
        if !recordInputs.isEmpty { return recordInputs }
        return InputAssignment.suggested(for: snapshot.tracks.filter { armedTrackIds.contains($0.id) })
    }
    func setRecordInputs(_ patch: [InputAssignment]) {
        recordInputs = patch
        armedTrackIds = Set(patch.map(\.track).filter { $0 >= 0 })
        statusMessage = patch.isEmpty ? "Using standard recording settings" :
            "\(patch.count) recording lanes · \(patch.reduce(0) { $0 + $1.width }) inputs armed"
    }
}
