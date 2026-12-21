import Foundation
import Testing
@testable import DotCompanion

struct VoiceDiagnosticArchiveTests {
    @Test func onlyInterruptedUnconsumedPreparationsCanRequestRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = VoiceDiagnosticArchive(directory: directory), id = UUID()
        let steps = ["tap_prepare": 0, "edge_prepared": 200, "tap_end": 500]
        let row: [String: Any] = ["schema": 6, "phase": "stopping", "voice_route": "edge", "session_owner": "watch",
                                  "stop_outcome": "none", "active": false, "audio_released": true,
                                  "sent_rtp_packets": 0, "received_rtp_packets": 0,
                                  "started_at": "2026-01-01T12:00:12.100Z", "latency_milestones_ms": steps]
        func eligible(_ changes: [String: Any]) throws -> Bool {
            let data = try JSONSerialization.data(withJSONObject: row.merging(changes) { _, new in new })
            archive.savePreparation(data, for: id)
            return archive.interruptedUnusedPreparation()
        }
        #expect(!archive.interruptedUnusedPreparation())
        #expect(try eligible([:]))
        for key in ["tap_call", "edge_activate_start", "edge_bootstrap_sent", "server_stop_done", "waiting_refresh_start"] {
            var changed = steps; changed[key] = 300
            #expect(try !eligible(["latency_milestones_ms": changed]))
        }
        for invalid: [String: Any] in [["schema": 5], ["active": true], ["sent_rtp_packets": 1], ["received_rtp_packets": 1],
                                      ["session_owner": "phone"], ["phase": "idle"], ["stop_outcome": "acknowledged"],
                                      ["started_at": "invalid"], ["voice_route": "legacy"], ["audio_released": false]] {
            #expect(try !eligible(invalid))
        }
        for (second, expected) in [(11, true), (12, false), (13, false)] {
            let entry: [String: Any] = ["schema": 6, "started_at": "2026-01-01T12:00:\(second).100Z"]
            archive.save(try JSONSerialization.data(withJSONObject: entry), for: UUID())
            #expect(try eligible([:]) == expected)
        }
    }

    @Test func replacedWhileWaitingOnlyRecoversAnUntouchedTicket() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = VoiceDiagnosticArchive(directory: directory), id = UUID()
        let steps = ["tap_prepare": 0, "allocate_done": 195, "edge_prepared": 200, "preparation_dimmed": 500]
        let system = ["released": true, "call_open": false, "audio_active": false, "start_pending": false]
        let row: [String: Any] = [
            "schema": 6, "phase": "edge_prepared", "voice_route": "edge", "session_owner": "watch",
            "stop_outcome": "none", "active": false, "audio_released": true, "callkit": system,
            "sent_rtp_packets": 0, "received_rtp_packets": 0, "captured_frames": 0,
            "started_at": "2026-01-01T12:00:12.100Z", "latency_milestones_ms": steps,
            "end_source": "none", "waiting_renewal": "not_needed", "reservation_outcome": "waiting",
            "failure": NSNull(), "release_failure": NSNull(), "ticket_remaining_ms": 17_999_000,
            "edge_attachment_observed": false, "audio_startup_steps": [], "release_attempts": [],
            "transport": ["connection_state": "uninitialized"]
        ]
        func eligible(_ changes: [String: Any]) throws -> Bool {
            let snapshot = try JSONSerialization.data(withJSONObject: row.merging(changes) { _, new in new })
            archive.savePreparation(snapshot, for: id)
            return archive.interruptedUnusedPreparation()
        }
        #expect(try eligible([:]))
        for step in ["tap_call", "tap_end", "callkit_start", "edge_activate_start", "waiting_refresh_start",
                     "edge_bootstrap_sent", "voice_ready", "transport_permitted"] {
            var changed = steps; changed[step] = 510
            #expect(try !eligible(["latency_milestones_ms": changed]))
        }
        for invalid: [String: Any] in [
            ["phase": "stopping"], ["active": true], ["reservation_outcome": "dialed"], ["captured_frames": 1],
            ["waiting_renewal": "failed"], ["end_source": "system"], ["ticket_remaining_ms": NSNull()],
            ["callkit": system.merging(["start_pending": true]) { _, new in new }], ["audio_startup_steps": ["start"]],
            ["transport": ["connection_state": "connected"]], ["edge_attachment_observed": true],
            ["release_attempts": ["failed"]], ["session_owner": "phone"], ["failure": "failed"],
            ["sent_rtp_packets": 1], ["received_rtp_packets": 1]
        ] {
            #expect(try !eligible(invalid))
        }
        archive.save(try JSONSerialization.data(withJSONObject: ["schema": 6, "started_at": "2026-01-01T12:00:13.100Z"]), for: UUID())
        #expect(try !eligible([:]))
    }

    @Test func completionWaitsForTheLastReleaseSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = VoiceDiagnosticArchive(directory: directory), id = UUID()
        for phase in ["stopping", "idle"] {
            archive.savePreparation(try JSONSerialization.data(withJSONObject: ["schema": 6, "phase": phase]), for: id)
        }
        let written: Data? = await withCheckedContinuation { callback in
            archive.afterPendingWrites {
                let path = directory.appendingPathComponent("VoiceDiagnostics/preparation.json")
                callback.resume(returning: try? Data(contentsOf: path))
            }
        }
        let final = try JSONSerialization.jsonObject(with: #require(written)) as? [String: Any]
        #expect(final?["phase"] as? String == "idle")
    }

    @Test func preparationsRotateOncePerAttemptAcrossRestarts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var archive = VoiceDiagnosticArchive(directory: directory)
        for number in 1...14 {
            let id = UUID()
            for step in 1...4 {
                let data = try JSONSerialization.data(withJSONObject: ["schema": 6, "number": number, "step": step])
                archive.savePreparation(data, for: id)
            }
            if number == 10 { archive.drain(); archive = VoiceDiagnosticArchive(directory: directory) }
        }
        archive.drain()
        let path = directory.appendingPathComponent("VoiceDiagnostics/preparation-history.json")
        let entries = try JSONDecoder().decode([[String: Int]].self, from: Data(contentsOf: path))
        #expect(entries.compactMap { $0["number"] } == Array((5...13).reversed()))
        #expect(entries.allSatisfy { $0["step"] == 4 })
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("voice-diagnostics.json").path))
    }

    @Test func keepsTenCallsAcrossRestartsWithoutCountingRetriesOrCheckpoints() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let latest = directory.appendingPathComponent("voice-diagnostics.json")
        let history = directory.appendingPathComponent("VoiceDiagnostics/history.json")
        try Data(#"{"schema":5,"error_body":"legacy"}"#.utf8).write(to: latest)
        var archive = VoiceDiagnosticArchive(directory: directory)
        for number in 1...13 {
            let call = UUID()
            for step in 0...3 {
                archive.save(try JSONSerialization.data(withJSONObject: ["schema": 6, "number": number, "step": step]), for: call)
            }
            if number == 1 || number == 7 {
                archive.drain()
                if number == 1 { #expect(!FileManager.default.fileExists(atPath: history.path)) }
                archive = VoiceDiagnosticArchive(directory: directory)
            }
        }
        archive.drain()
        for number in 1...15 {
            archive.savePreparation(try JSONSerialization.data(withJSONObject: ["schema": 6, "number": number]))
        }
        archive.drain()
        let prep = history.deletingLastPathComponent().appendingPathComponent("preparation.json")
        let lastPrep = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: prep))
        #expect(lastPrep["number"] == 15)
        let last = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: latest))
        let older = try JSONDecoder().decode([[String: Int]].self, from: Data(contentsOf: history))
        let calls = [last] + older
        #expect(calls.compactMap { $0["number"] } == Array((4...13).reversed()))
        #expect(calls.allSatisfy { $0["step"] == 3 })
    }
}
