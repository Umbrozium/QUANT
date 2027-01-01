import Foundation

/// Exercise changes in the upstream file without writing a second catalog.
@main
enum CatalogContractTests {
    static func main() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "ui/en.json"))
        let items = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        func row(_ id: String) -> [String: Any] { items.first { $0["id"] as? String == id }! }
        func catalog(_ rows: [[String: Any]]) throws -> ToolCatalog {
            try ToolCatalog(data: JSONSerialization.data(withJSONObject: rows))
        }

        // A changed default and bound flow to the same descriptor used for
        // rendering and validation. Disabled tools never become routable.
        var size = row("resize"), video = row("ytvideo"), disabled = row("count")
        size["number"] = [20, 2000, 10]
        size["opt"] = "960"
        video["opt"] = "720"
        disabled["disabled"] = true
        let changed = try catalog([size, video, disabled])
        let field = changed.byID["resize"]!
        precondition(changed.tools.count == 2 && changed.byID["count"] == nil)
        precondition(field.opt == "960" && field.accepts("2000"))
        precondition(!["19", "999", "2010", "nan", "inf"].contains(where: field.accepts))
        precondition(changed.byID["ytvideo"]?.opt == "720")

        precondition(field.increment == 10 && field.nearestStep(985) == 990 && field.nearestStep(-3) == 20)
        let seek = try catalog([row("frame")]).tools[0]
        precondition(abs(seek.nearestStep(2.567) - 2.57) < 0.00001)
        var fractional = row("frame")
        fractional["number"] = [0.0, 7.0, 0.07]
        let endpoint = try catalog([fractional]).tools[0]
        precondition(endpoint.accepts("7") && endpoint.nearestStep(7) == 7)
        fractional["number"] = [0.0, 7.0, 0.0001]
        // A new upstream preset must not change this ordering fixture. Use
        // synthetic identifiers so an alphabetical sort cannot pass by chance.
        for id in ["speed", "tempo"] {
            var rate = row(id)
            for label in ["1.25×", "1,25×"] {
                rate["options"] = ["z": "0.5×", "b": "0.75×", "m": label,
                                   "d": "1.5×", "a": "2×"]
                rate["opt"] = "m"
                let fixture = try catalog([rate]).tools[0]
                precondition(fixture.keys == ["z", "b", "m", "d", "a"])
                precondition(fixture.accepts("m") && !fixture.accepts("other"))
            }
        }

        var rotate = row("rotate"), malformed = row("volume")
        rotate["options"] = ["right": "Clockwise"]
        malformed["number"] = [400, 1, 1]
        video["opt"] = "automatic"
        size["number"] = [20, 2000, 0]
        for rows in [[disabled], [rotate], [malformed], [video], [size], [fractional], [row("count"), row("count")]] {
            do {
                _ = try catalog(rows)
                fatalError("An incompatible catalog must fail validation")
            } catch is QError {}
        }
        let bundled = try ToolCatalog.bundled.get()
        let current = try ToolCatalog(data: data)
        precondition(bundled.tools == current.tools)
        print("Checked tool options, numeric bounds, disabled and duplicate IDs, and bundled catalog.")
    }
}
