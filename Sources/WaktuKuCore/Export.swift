import Foundation

/// Time for use in other programs. It covers the same time as `Stats` with the same dates and filter.
public struct Export: Sendable {
    public enum Format: String, Sendable {
        case excel = "xlsx"
        case csv
    }

    public enum ExportError: Error, LocalizedError {
        case tooManyRows

        public var errorDescription: String? {
            "This is more than fits in an Excel sheet. Choose fewer dates, or leave out window titles."
        }
    }

    private struct Key: Hashable {
        var day: Int
        var project: String
        var app: String
        var activity: String
    }

    private struct Time {
        var active: TimeInterval = 0
        var machine: TimeInterval = 0

        static func + (a: Time, b: Time) -> Time { Time(active: a.active + b.active, machine: a.machine + b.machine) }

        var cells: [Cell] { [.hours(active), .hours(machine)] }
    }

    private enum Cell {
        case text(String), day(DateComponents), hours(TimeInterval)
    }

    private struct Sheet {
        var name: String
        var widths: [Int]
        var header: [String]
        var rows: [[Cell]]
    }

    private static let maxRows = 1_048_575
    private let sheets: [Sheet]

    /// - Parameter includesTitles: Names of time entries are always included, window titles only if this is true.
    public init(
        store: ActivityStore, interval: DateInterval, filter: StatsFilter = StatsFilter(), includesTitles: Bool,
        calendar: Calendar = .current
    ) throws {
        var days: [(end: Double, date: DateComponents)] = []
        var day = interval.start
        while day < interval.end {
            let next = calendar.date(byAdding: .day, value: 1, to: day)!
            days.append((next.timeIntervalSince1970, calendar.dateComponents([.year, .month, .day], from: day)))
            day = next
        }

        let projects = try store.projects()
        let classifier = ProjectClassifier(projects: projects)
        let paths = projects.map { projects.path(to: $0.id).map(\.name).joined(separator: " › ") }
        let words = filter.words
        let macNames = try store.deviceNames()
        var times: [Key: Time] = [:]
        var firstDay = 0
        // Oldest first, so the search for the first day never has to go back.
        try store.forEachSegment(in: interval) { row in
            guard filter.devices.isEmpty || filter.devices.contains(row.deviceName(macNames)) else { return }
            let usage = row.usage
            let project = classifier.position(of: usage)
            guard StatsFilter.matches(words, usage, project: project.map { projects[$0].name }) else { return }

            let ownName = usage.bundleID == ActivityStore.entryBundleID ? usage.title : usage.entry
            var key = Key(
                day: 0, project: project.map { paths[$0] } ?? "Unassigned", app: usage.appName,
                activity: includesTitles ? usage.name ?? "" : ownName
            )
            var start = max(row.start, interval.start.timeIntervalSince1970)
            let end = min(row.end, interval.end.timeIntervalSince1970)
            while days[firstDay].end <= start { firstDay += 1 }
            var index = firstDay
            let isMachine = row.kind == Kind.machine.rawValue
            while start < end {
                let part = min(end, days[index].end) - start
                key.day = index
                times[key, default: Time()] = times[key, default: Time()]
                    + Time(active: isMachine ? 0 : part, machine: isMachine ? part : 0)
                start = min(end, days[index].end)
                index += 1
            }
        }

        func longestFirst(_ a: Time, _ b: Time) -> Bool { (b.active, b.machine) < (a.active, a.machine) }
        var byProject: [String: Time] = [:]
        var byDay: [Int: [String: Time]] = [:]
        for (key, time) in times {
            byProject[key.project, default: Time()] = byProject[key.project, default: Time()] + time
            byDay[key.day, default: [:]][key.project, default: Time()] =
                byDay[key.day, default: [:]][key.project, default: Time()] + time
        }
        let total = times.values.reduce(Time(), +)
        sheets = [
            Sheet(
                name: "Projects", widths: [40, 14, 14], header: ["Project", "Active hours", "Machine hours"],
                rows: byProject.sorted { longestFirst($0.value, $1.value) }.map { [.text($0.key)] + $0.value.cells }
                    + [[.text("Total")] + total.cells]
            ),
            Sheet(
                name: "Days", widths: [12, 40, 14, 14], header: ["Date", "Project", "Active hours", "Machine hours"],
                rows: byDay.sorted { $0.key < $1.key }.flatMap { day, projects in
                    projects.sorted { longestFirst($0.value, $1.value) }
                        .map { [.day(days[day].date), .text($0.key)] + $0.value.cells }
                }
            ),
            Sheet(
                name: "Details", widths: [12, 40, 24, 60, 14, 14],
                header: ["Date", "Project", "App", "Activity", "Active hours", "Machine hours"],
                rows: times.sorted {
                    $0.key.day != $1.key.day ? $0.key.day < $1.key.day : longestFirst($0.value, $1.value)
                }.map { key, time in
                    [.day(days[key.day].date), .text(key.project), .text(key.app), .text(key.activity)] + time.cells
                }
            ),
        ]
    }

    /// Excel gets all sheets, and CSV only the details.
    public func data(as format: Format) throws -> Data {
        switch format {
        case .csv: return Self.csv(sheets[2])
        case .excel:
            guard sheets.allSatisfy({ $0.rows.count <= Self.maxRows }) else { throw ExportError.tooManyRows }
            return try Self.workbook(sheets)
        }
    }

    // MARK: CSV

    private static func csv(_ sheet: Sheet) -> Data {
        func quoted(_ text: String) -> String {
            // Spreadsheets would run a title that looks like a formula.
            let isFormula = text.first.map { "=+-@\t\r".contains($0) } ?? false
            return "\"" + (isFormula ? "'" : "") + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        // Without this mark, Excel does not read it as UTF-8.
        var text = "\u{FEFF}" + sheet.header.map(quoted).joined(separator: ",") + "\r\n"
        for row in sheet.rows {
            text += row.map {
                switch $0 {
                case .text(let text): quoted(text)
                case .day(let date): String(format: "%04d-%02d-%02d", date.year!, date.month!, date.day!)
                case .hours(let seconds): String(format: "%.4f", seconds / 3600)
                }
            }.joined(separator: ",") + "\r\n"
        }
        return Data(text.utf8)
    }

    // MARK: Excel

    private static func workbook(_ sheets: [Sheet]) throws -> Data {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let types = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        let relations = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let packageRelations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let numbers = 1...sheets.count
        let parts = numbers.map {
            #"<Override PartName="/xl/worksheets/sheet\#($0).xml" ContentType="\#(types).worksheet+xml"/>"#
        }.joined()
        let names = numbers.map { #"<sheet name="\#(sheets[$0 - 1].name)" sheetId="\#($0)" r:id="rId\#($0)"/>"# }.joined()
        let links = numbers.map {
            #"<Relationship Id="rId\#($0)" Type="\#(relations)/worksheet" Target="worksheets/sheet\#($0).xml"/>"#
        }.joined()

        var zip = ZipArchive()
        try zip.add("[Content_Types].xml", """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
            <Default Extension="xml" ContentType="application/xml"/>\
            <Override PartName="/xl/workbook.xml" ContentType="\(types).sheet.main+xml"/>\
            <Override PartName="/xl/styles.xml" ContentType="\(types).styles+xml"/>\(parts)</Types>
            """)
        try zip.add("_rels/.rels", """
            <Relationships xmlns="\(packageRelations)">\
            <Relationship Id="rId1" Type="\(relations)/officeDocument" Target="xl/workbook.xml"/></Relationships>
            """)
        try zip.add("xl/workbook.xml", """
            <workbook xmlns="\(main)" xmlns:r="\(relations)"><sheets>\(names)</sheets></workbook>
            """)
        try zip.add("xl/_rels/workbook.xml.rels", """
            <Relationships xmlns="\(packageRelations)">\(links)\
            <Relationship Id="rId\(sheets.count + 1)" Type="\(relations)/styles" Target="styles.xml"/></Relationships>
            """)
        // Styles: 0 plain, 1 bold, 2 date, 3 hours.
        try zip.add("xl/styles.xml", """
            <styleSheet xmlns="\(main)"><numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd"/></numFmts>\
            <fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>\
            <font><b/><sz val="11"/><name val="Calibri"/></font></fonts>\
            <fills count="2"><fill><patternFill patternType="none"/></fill>\
            <fill><patternFill patternType="gray125"/></fill></fills>\
            <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>\
            <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\
            <cellXfs count="4"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>\
            <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>\
            <xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>\
            <xf numFmtId="2" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>\
            <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
            """)
        for (index, sheet) in sheets.enumerated() {
            try zip.add("xl/worksheets/sheet\(index + 1).xml", worksheet(sheet, main))
        }
        return zip.finish()
    }

    private static func worksheet(_ sheet: Sheet, _ namespace: String) -> String {
        func string(_ text: String, style: Int = 0) -> String {
            #"<c s="\#(style)" t="inlineStr"><is><t xml:space="preserve">\#(escaped(text))</t></is></c>"#
        }
        var xml = """
            <worksheet xmlns="\(namespace)"><sheetViews><sheetView workbookViewId="0">\
            <pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><cols>
            """
        for (index, width) in sheet.widths.enumerated() {
            xml += #"<col min="\#(index + 1)" max="\#(index + 1)" width="\#(width)" customWidth="1"/>"#
        }
        xml += "</cols><sheetData><row>" + sheet.header.map { string($0, style: 1) }.joined() + "</row>"
        for row in sheet.rows {
            xml += "<row>"
            for cell in row {
                switch cell {
                case .text(let text): xml += string(text)
                case .day(let date): xml += #"<c s="2"><v>\#(serial(date))</v></c>"#
                case .hours(let seconds): xml += #"<c s="3"><v>\#(seconds / 3600)</v></c>"#
                }
            }
            xml += "</row>"
        }
        return xml + "</sheetData></worksheet>"
    }

    /// Excel counts days from the end of 1899.
    private static func serial(_ date: DateComponents) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return Int((calendar.date(from: date)!.timeIntervalSince1970 / 86400).rounded()) + 25569
    }

    /// Leaves out what XML does not allow, and what is longer than an Excel cell.
    private static func escaped(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(16_000) {
            switch scalar {
            case "&": result.append(contentsOf: "&amp;".unicodeScalars)
            case "<": result.append(contentsOf: "&lt;".unicodeScalars)
            case ">": result.append(contentsOf: "&gt;".unicodeScalars)
            case "\t", "\n": result.append(scalar)
            case _ where scalar.value < 32 || scalar.value == 0xFFFE || scalar.value == 0xFFFF: break
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}

/// Just enough of the ZIP format for an Excel file.
private struct ZipArchive {
    private static let crcTable: [UInt32] = (0..<256).map { byte in
        (0..<8).reduce(UInt32(byte)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    private var data = Data()
    private var directory = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ xml: String) throws {
        let content = Data((#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n" + xml).utf8)
        // Without a zlib header, which is what ZIP needs.
        let compressed = try (content as NSData).compressed(using: .zlib) as Data
        let table = Self.crcTable
        let crc = ~content.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
        let offset = UInt32(data.count)

        // Version, no flags, compressed, midnight on 1 January 1980.
        var info = Data()
        for value: UInt16 in [20, 0, 8, 0, 0x21] { info.append(little: value) }
        for value in [crc, UInt32(compressed.count), UInt32(content.count)] { info.append(little: value) }
        for value in [UInt16(name.utf8.count), 0] { info.append(little: value) }

        data.append(little: UInt32(0x0403_4B50))
        data += info + Data(name.utf8) + compressed

        directory.append(little: UInt32(0x0201_4B50))
        directory.append(little: UInt16(20))
        directory += info
        for value: UInt16 in [0, 0, 0] { directory.append(little: value) }
        for value: UInt32 in [0, offset] { directory.append(little: value) }
        directory += Data(name.utf8)
        count += 1
    }

    func finish() -> Data {
        var end = Data()
        end.append(little: UInt32(0x0605_4B50))
        for value: UInt16 in [0, 0, count, count] { end.append(little: value) }
        for value in [UInt32(directory.count), UInt32(data.count)] { end.append(little: value) }
        end.append(little: UInt16(0))
        return data + directory + end
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(little value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
