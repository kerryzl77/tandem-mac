import Foundation

struct Evidence: Equatable {
    var page: Bool
    var answer: Bool
    var matches: Bool
    var passed: Bool { page && answer && matches }

    static func web(_ spec: Spec, title: String, host: String, body: String, answer: String, heading: String? = nil) -> Self {
        let expected = spec.expected
        let text = normalized(body), reply = normalized(answer)
        func check(_ page: Bool, _ pattern: String) -> Self {
            Self(page: page && contains(text, pattern), answer: contains(reply, pattern),
                 matches: overlaps(text, reply, pattern: pattern))
        }
        switch spec.verifier {
        case "searchPage":
            return Self(page: normalized(title).contains(normalized(expected)) &&
                        contains(title,"search|搜索|DuckDuckGo|Bing|Google"),
                        answer: reply.contains(normalized(expected)), matches: true)
        case "heading":
            let loaded = [expected, "www." + expected].contains(host) && text.contains("documentation examples")
            let label = normalized(heading ?? "")
            let absent = contains(reply, #"\b(no|without|lacks|doesn.t have|does not (?:have|show|display)|isn.t|is not|don.t see|do not see)\b.{0,45}\b(heading|headline|header|h1)\b"#)
            return Self(page: loaded, answer: !reply.isEmpty,
                        matches: label.isEmpty ? absent : (!absent && reply.contains(label)))
        case "fareLookup", "rail":
            return check(text.contains(normalized(expected)), #"\$\s?\d+(?:\.\d\d)?"#)
        case "sunset":
            return check(text.contains(normalized(expected)), #"\b\d{1,2}:\d\d\b"#)
        case "article":
            return check(title.contains(expected) && title.contains("Wikipedia"), #"\b[1-9]\d{5}\b"#)
        case "weather":
            return check(body.localizedCaseInsensitiveContains(expected) && contains(body, #"\bsat(urday)?\b"#),
                         #"\b\d{1,3}°"#)
        case "retail":
            return check((host == "apple.com" || host.hasSuffix(".apple.com")) &&
                         body.contains(expected) && contains(body, #"13[ –-]?inch"#), #"\$\s?\d{3,4}\b"#)
        default:
            return Self(page:false,answer:false,matches:false)
        }
    }
}

func shoppingList(_ text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).map {
        normalized(String($0)).replacingOccurrences(of: #"^([•*–-]|\d+[.)])\s*"#, with:"", options:.regularExpression)
    }
}

func changedSecond(_ before: [String], _ after: [String], to expected: String) -> Bool {
    guard before.count == 4, after.count == 4, before[1] != expected, after[1] == expected else { return false }
    return [0,2,3].allSatisfy { !before[$0].isEmpty && before[$0] == after[$0] }
}

func mayDiscardEditor(title: String, preexisting: Bool, observed: Bool, beganEmpty: Bool,
                      content: String, expected: String, originalList: [String]) -> Bool {
    guard !preexisting, observed, title.hasPrefix("Untitled") else { return false }
    if content.isEmpty { return true }
    guard beganEmpty else { return false }
    if !originalList.isEmpty {
        let list = shoppingList(content)
        return originalList == list || changedSecond(originalList,list,to:expected)
    }
    let text = content.trimmingCharacters(in:.newlines)
    return text.caseInsensitiveCompare(expected) == .orderedSame || text == "Morning walk\nEvening walk"
}
