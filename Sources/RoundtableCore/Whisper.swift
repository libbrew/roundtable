import Foundation

/// Private messages: "@PrivateChat Rex what do you really think?" goes to Rex alone. The others are never sent it.
public enum Whisper: Equatable {
    /// An ordinary message.
    case none
    case to([UUID], String)
    /// Back to the whole group.
    case leave(String)
    /// Meant to be private, but it isn't clear for whom. It must not be sent.
    case unclear

    public static func read(_ text: String, _ agents: [Agent], spoken: Bool = false) -> Whisper {
        var rest: Substring
        if let m = text.firstMatch(of: #/^\s*@priv\w*(?:[ _-]chat)?(?:\s+with)?(?=\W|$)[\s:,]*/#.ignoresCase()) { rest = text[m.range.upperBound...] }
        else if spoken, let m = text.firstMatch(of: #/^\s*(?:(?:ok|okay|hey|so|now)[, ]+)?(?:(?:let's|let me|can i|i want to|start|have|do)\s+)*(?:a\s+)?(?:private(?:ly)?(?:\s+(?:chat|talk|message))?|(?:chat|talk|speak)\s+privately)(?:\s+(?:with|to))?(?=\W|$)[\s:,]*/#.ignoresCase()) { rest = text[m.range.upperBound...] }
        else if spoken, let m = text.firstMatch(of: #/^\s*(?:(?:ok|okay|hey|so|now)[, ]+)?(?:let's\s+)?(?:go\s+)?back to (?:everyone|everybody|the group|the team)(?=\W|$)[\s:,.!]*/#.ignoresCase()) { return .leave(String(text[m.range.upperBound...])) }
        else { return .none }
        if let m = rest.prefixMatch(of: #/(?:off|end|stop|everyone|everybody|group)(?=\W|$)[\s:,.!]*/#.ignoresCase()) { return .leave(String(rest[m.range.upperBound...])) }
        var ids: [UUID] = []
        // Longer names first, so "Nova Two" isn't taken for "Nova".
        let names = agents.sorted { $0.name.count > $1.name.count }
        while true {
            var next = rest
            if !ids.isEmpty {
                guard let m = next.prefixMatch(of: #/\s*(?:,\s*and\s|,|&|and\s)\s*/#.ignoresCase()) else { break }
                next = next[m.range.upperBound...]
            }
            if next.hasPrefix("@") { next = next.dropFirst() }
            guard let a = names.first(where: { a in
                guard let r = next.range(of: a.name, options: [.caseInsensitive, .anchored]) else { return false }
                return next[r.upperBound...].first.map { !$0.isLetter && !$0.isNumber } ?? true
            }), let r = next.range(of: a.name, options: [.caseInsensitive, .anchored]) else { break }
            if !ids.contains(a.id) { ids.append(a.id) }
            rest = next[r.upperBound...]
        }
        guard !ids.isEmpty else { return .unclear }
        return .to(ids, String(rest.drop { " ,:;.!?-\n".contains($0) }))
    }
}
