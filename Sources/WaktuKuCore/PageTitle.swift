import Foundation

/// Window titles of browsers contain more than the name of the page, and part of that changes all the time.
public enum PageTitle {
    private static let browsers: Set<String> = [
        "arc", "brave", "chromium", "dia", "firefox", "google chrome", "microsoft edge", "mozilla firefox",
        "mozilla firefox private browsing", "opera", "safari", "vivaldi", "zen", "zen browser",
    ]
    private static let dashes = [" - ", " – ", " — "]

    /// Without a leading counter of unread messages, as in "(3) Home", and without the browser's own name at the end.
    public static func normalize(_ title: String) -> String {
        var text = title[...]
        if text.first == "(", let close = text.firstIndex(of: ")") {
            let counter = text[text.index(after: text.startIndex)..<close]
            if counter.contains(where: \.isNumber), counter.allSatisfy({ $0.isNumber || ".,+".contains($0) }) {
                let rest = text[text.index(after: close)...].drop(while: \.isWhitespace)
                if !rest.isEmpty { text = rest }
            }
        }
        // The browser's name can be followed by the name of a profile.
        var rest = text
        for _ in 0..<2 {
            guard let end = lastSeparator(in: rest, dashes) else { break }
            let isBrowser = browsers.contains(nameOnly(rest[end.upperBound...]))
            rest = rest[..<end.lowerBound]
            if isBrowser {
                text = rest
                break
            }
        }
        return text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The website, when the page has its name at the end, as in "Introduction to GIS - YouTube".
    public static func site(_ title: String) -> String? {
        let page = normalize(title)
        guard let separator = lastSeparator(in: page[...], dashes + [" | ", " · ", " • ", " / "]) else { return nil }
        let site = page[separator.upperBound...].trimmingCharacters(in: .whitespaces)
        return site.contains(where: \.isLetter) && site.count <= 40 ? site : nil
    }

    /// Whether the browser says at the end of the title that the window is private, as in "News - Brave (Private)" or,
    /// without its own name, "News — Private Browsing".
    public static func isPrivate(_ title: String) -> Bool {
        var rest = title[...]
        var ending = ""
        for _ in 0..<2 {
            let separator = lastSeparator(in: rest, dashes)
            let part = rest[(separator?.upperBound ?? rest.startIndex)...]
            ending = part.lowercased() + " " + ending
            if browsers.contains(nameOnly(part)) {
                return ["(private", "(incognito", "inprivate", "private browsing"].contains(where: ending.contains)
            }
            if ending.trimmingCharacters(in: CharacterSet(charactersIn: " ()")) == "private browsing" { return true }
            guard let separator else { return false }
            rest = rest[..<separator.lowerBound]
        }
        return false
    }

    static func key(_ title: String) -> String { ProjectClassifier.fold(normalize(title)) }

    /// "Brave (Private)" is "brave".
    private static func nameOnly(_ text: Substring) -> String {
        (text.range(of: " (").map { text[..<$0.lowerBound] } ?? text).lowercased()
    }

    private static func lastSeparator(in text: Substring, _ separators: [String]) -> Range<Substring.Index>? {
        separators.compactMap { text.range(of: $0, options: [.backwards, .literal]) }.max { $0.lowerBound < $1.lowerBound }
    }
}
