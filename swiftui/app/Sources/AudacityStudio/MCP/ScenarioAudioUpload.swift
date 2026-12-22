import Foundation

/// Prepare only the upload requested by the user. A missing part or an
/// unfinished transfer must never launch a generation with an empty input.
struct ScenarioAudioUpload {
    struct Part {
        let url: URL
        let range: Range<Int>
    }
    let id: String
    let parts: [Part]

    static func project(_ original: [String: Any]) -> [String: String] {
        var ids: [String: String] = [:]
        for key in ["team_id", "project_id"] {
            if let id = original[key] as? String, !id.isEmpty { ids[key] = id }
        }
        return ids
    }

    init(_ reply: [String: Any], bytes: Int) throws {
        let invalid = MCPActionError("Scenario didn’t return a complete upload plan. Upload in Scenario and enter the asset ID instead.")
        guard bytes > 0, let upload = reply["upload_id"] as? String, !upload.isEmpty else { throw invalid }
        id = upload
        let raw = reply["parts"] ?? reply["upload_urls"] ?? reply["presigned_urls"]
        var rows = raw as? [[String: Any]] ?? []
        if let urls = raw as? [String] { rows = urls.map { ["url": $0] } }
        if rows.isEmpty, let url = reply["upload_url"] as? String { rows = [["url": url]] }
        let size = (reply["part_size"] ?? reply["part_size_bytes"]) as? Int
        var offset = 0
        var plan: [Part] = []
        for (index, row) in rows.enumerated() {
            guard let link = (row["url"] ?? row["upload_url"] ?? row["presigned_url"]) as? String,
                  let url = URL(string: link), url.scheme == "https", url.host != nil,
                  (row["part_number"] as? Int ?? index + 1) == index + 1 else { throw invalid }
            let remaining = bytes - offset
            let chunk = (row["size"] ?? row["size_bytes"]) as? Int ??
                (index == rows.count - 1 ? remaining : size ?? 0)
            guard chunk > 0, chunk <= remaining else { throw invalid }
            plan.append(Part(url: url, range: offset..<(offset + chunk)))
            offset += chunk
        }
        guard offset == bytes else { throw invalid }
        parts = plan
    }
}
