import Foundation

/// The latest snapshot stays at the original path. Rotate it only on the
/// first checkpoint of a different call. Call keys never leave memory.
public final class VoiceDiagnosticArchive: Sendable {
    private let queue = DispatchQueue(label: "watch.voice.diagnostics", qos: .utility)
    private let latest: URL
    private let history: URL
    // Accessed only on queue, including while handling a burst of checkpoints.
    nonisolated(unsafe) private var current: UUID?

    nonisolated(unsafe) private var currentPreparation: UUID?

    public init(directory: URL) {
        latest = directory.appendingPathComponent("voice-diagnostics.json")
        history = directory.appendingPathComponent("VoiceDiagnostics/history.json")
    }

    public func save(_ snapshot: Data, for call: UUID) {
        queue.async { [self] in
            if call != current {
                try? rotate(latest: latest, history: history)
            }
            do {
                try CompanionStorage.write(snapshot, to: latest)
                current = call
                var file = latest, values = URLResourceValues()
                values.isExcludedFromBackup = true
                try file.setResourceValues(values)
            } catch {
                // Diagnostics are best effort. Never delay or fail a voice call.
            }
        }
    }

    /// Preparations have their own bounded history, including unused tickets.
    public func savePreparation(_ snapshot: Data, for attempt: UUID = UUID()) {
        queue.async { [self] in
            do {
                let directory = history.deletingLastPathComponent()
                try CompanionStorage.prepare(directory)
                var file = directory.appendingPathComponent("preparation.json")
                if currentPreparation != attempt {
                    try? rotate(latest: file, history: directory.appendingPathComponent("preparation-history.json"))
                }
                try CompanionStorage.write(snapshot, to: file)
                currentPreparation = attempt
                var values = URLResourceValues(); values.isExcludedFromBackup = true
                try file.setResourceValues(values)
            } catch { /* Diagnostic failures cannot delay call cleanup. */ }
        }
    }

    private func rotate(latest: URL, history: URL) throws {
        guard let data = try? Data(contentsOf: latest),
              let previous = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              // Older schemas could contain raw HTTP error text. Do not copy it.
              previous["schema"] as? Int == 6 else { return }
        try CompanionStorage.prepare(history.deletingLastPathComponent())
        var older: [[String: Any]] = []
        if let stored = try? Data(contentsOf: history),
           let records = try? JSONSerialization.jsonObject(with: stored) as? [[String: Any]] {
            older = records.filter { $0["schema"] as? Int == 6 }
        }
        // A write interrupted between the history and latest replacements can
        // leave the same snapshot at both paths. Avoid counting it twice.
        if let first = older.first, NSDictionary(dictionary: first).isEqual(to: previous) { return }
        let records = [previous] + older.prefix(8)
        try CompanionStorage.write(JSONSerialization.data(withJSONObject: Array(records), options: .sortedKeys), to: history)
    }

    /// Only an interruption of an unused reservation newer than the last
    /// actual call qualifies. This supplies no authorization or STOP target.
    public func interruptedUnusedPreparation() -> Bool {
        queue.sync {
            func snapshot(_ file: URL) -> [String: Any]? {
                guard let data = try? Data(contentsOf: file),
                      let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      row["schema"] as? Int == 6 else { return nil }
                return row
            }
            let file = history.deletingLastPathComponent().appendingPathComponent("preparation.json")
            guard let row = snapshot(file),
                  row["voice_route"] as? String == "edge", row["session_owner"] as? String == "watch",
                  row["stop_outcome"] as? String == "none", row["active"] as? Bool == false,
                  row["audio_released"] as? Bool == true,
                  row["sent_rtp_packets"] as? Int == 0, row["received_rtp_packets"] as? Int == 0,
                  let steps = row["latency_milestones_ms"] as? [String: Int],
                  steps["tap_prepare"] != nil, steps["edge_prepared"] != nil,
                  steps["tap_call"] == nil, steps["edge_activate_start"] == nil,
                  steps["edge_bootstrap_sent"] == nil, steps["server_stop_done"] == nil,
                  steps["waiting_refresh_start"] == nil || steps["waiting_refresh_done"] != nil,
                  let timestamp = row["started_at"] as? String else { return false }
            switch row["phase"] as? String {
            case "stopping":
                guard steps["tap_end"] != nil else { return false }
            case "edge_prepared":
                // An update can replace a suspended process before its idle
                // timer fires. Only a pristine, never-activated ticket qualifies.
                guard row["reservation_outcome"] as? String == "waiting",
                      row["waiting_renewal"] as? String == "not_needed",
                      row["end_source"] as? String == "none",
                      row["failure"] is NSNull, row["release_failure"] is NSNull,
                      (row["ticket_remaining_ms"] as? Int ?? 0) > 0,
                      row["captured_frames"] as? Int == 0,
                      row["edge_attachment_observed"] as? Bool == false,
                      (row["audio_startup_steps"] as? [Any])?.isEmpty == true,
                      (row["release_attempts"] as? [Any])?.isEmpty == true,
                      let system = row["callkit"] as? [String: Any],
                      system["released"] as? Bool == true, system["call_open"] as? Bool == false,
                      system["start_pending"] as? Bool == false, system["audio_active"] as? Bool == false,
                      let transport = row["transport"] as? [String: Any],
                      transport["connection_state"] as? String == "uninitialized",
                      steps["allocate_done"] != nil, steps["waiting_refresh_start"] == nil,
                      steps["tap_end"] == nil, steps["callkit_start"] == nil,
                      steps["transport_permitted"] == nil, steps["voice_ready"] == nil else { return false }
            default: return false
            }
            let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            guard let start = try? format.parse(timestamp) else { return false }
            if !FileManager.default.fileExists(atPath: latest.path) { return true }
            guard let previous = snapshot(latest), let date = previous["started_at"] as? String,
                  let dial = try? format.parse(date) else { return false }
            return dial < start
        }
    }

    public func savePreparationRecovery(_ snapshot: Data) {
        queue.async { [self] in
            let directory = history.deletingLastPathComponent()
            try? CompanionStorage.prepare(directory)
            try? CompanionStorage.write(snapshot, to: directory.appendingPathComponent("preparation-recovery.json"))
        }
    }

    /// End a background assertion only after the final checkpoint was processed.
    public func afterPendingWrites(_ completion: @escaping @Sendable () -> Void) {
        queue.async(execute: completion)
    }

    func drain() { queue.sync {} }
}
