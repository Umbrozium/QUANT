import Foundation

struct SystemNetworkReport {
    let downloadMbps, uploadMbps, latencyMS, responsiveness: Double?
    let interface: String?

    private struct Output: Decodable {
        let dl_throughput, ul_throughput, base_rtt, responsiveness: Double?
        let interface_name, error_domain: String?
        let error_code: Int?
    }

    /// Keep the system tool and arguments fixed. Tests can supply an isolated
    /// runner without changing where the production speed test connects.
    static func measure(run: (String, [String]) async throws -> String = Q.run) async throws -> Self {
        try Task.checkCancellation()
        let output = try await run("/usr/bin/networkQuality", ["-M", "15", "-c"])
        try Task.checkCancellation()
        return try Self(json: output)
    }

    init(json: String) throws {
        guard let output = try? JSONDecoder().decode(Output.self, from: Data(json.utf8)) else {
            throw QError("macOS returned an unreadable network test result.")
        }
        if (output.error_code ?? 0) != 0 || (output.error_code == nil && output.error_domain != nil) {
            let detail = [output.error_domain ?? "networkQuality", output.error_code.map(String.init)]
                .compactMap { $0 }.joined(separator: " ")
            throw QError("The speed test failed (\(detail)). Check your connection and try again.")
        }
        func valid(_ measurement: Double?) -> Double? {
            measurement.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        // networkQuality -c reports decimal bits/s, idle round-trip time in ms and loaded RPM.
        downloadMbps = valid(output.dl_throughput).map { $0 / 1_000_000 }
        uploadMbps = valid(output.ul_throughput).map { $0 / 1_000_000 }
        latencyMS = valid(output.base_rtt)
        responsiveness = valid(output.responsiveness)
        interface = output.interface_name
        guard downloadMbps != nil || uploadMbps != nil || latencyMS != nil || responsiveness != nil else {
            throw QError("No measurements were available. Check your connection and try again.")
        }
    }

    static func format(_ value: Double?) -> String {
        guard let value else { return "—" }
        if value > 0, value < 0.001 { return "<" + 0.001.formatted(.number.precision(.fractionLength(3))) }
        return value.formatted(.number.precision(.fractionLength(0...(value < 1 ? 3 : 2))))
    }

    var summary: String {
        let rows = [("Download", downloadMbps, "Mbps"), ("Upload", uploadMbps, "Mbps"),
                    ("Idle latency", latencyMS, "ms"), ("Responsiveness", responsiveness, "RPM")]
        return rows.compactMap { name, value, unit in
            value.map { "\(QLanguage.label(name))  \(Self.format($0)) \(unit)" }
        }.joined(separator: "\n")
    }
}
