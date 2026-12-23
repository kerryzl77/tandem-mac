import AppKit

private func fields(_ pattern: String, _ text: String, group: Int = 0) -> [String] {
    guard let regex = try? NSRegularExpression(pattern:pattern, options:.caseInsensitive) else { return [] }
    let s = text as NSString
    return regex.matches(in:text,range:NSRange(location:0,length:s.length)).compactMap {
        let range = $0.range(at:group)
        return range.location == NSNotFound ? nil : s.substring(with:range)
    }
}

struct FlightRow: Equatable, Hashable {
    let carrier: String
    let departure: String
    let arrival: String
    let stops: Int
    let price: Int

    static func times(_ text: String) -> [String] {
        fields(#"\b(?:1[0-2]|0?[1-9]):[0-5]\d\s*[ap]\.?m\.?"#, normalized(text)).map {
            let t = $0.replacingOccurrences(of:" ",with:"").replacingOccurrences(of:".",with:"")
            return t.hasPrefix("0") ? String(t.dropFirst()) : t
        }
    }

    static func prices(_ text: String) -> [Int] {
        fields(#"(?:\$\s*|usd\s*)\d+\b|\b\d+\s*(?:us dollars?|usd)\b"#,normalized(text))
            .compactMap { Int($0.filter(\.isNumber)) }
    }

    static func airline(_ text: String) -> String? {
        // Prefer the page's accessible flight description, then a standalone label.
        let s = normalized(text)
        let patterns = [
            #"(?:flight with|operated by|airline:)\s+([a-z][a-z &'-]{1,40}?)(?:\.| leaves| departs|$)"#,
            #"\b(united|alaska|american|delta|southwest|frontier|spirit|jetblue|hawaiian|sun country|breeze|allegiant|air canada)\b"#
        ]
        for pattern in patterns {
            if let airline = fields(pattern,s,group:1).first {
                return airline.replacingOccurrences(of:#"\s+(?:air lines|airlines|airways)$"#,with:"",options:.regularExpression)
            }
        }
        return nil
    }

    // A candidate is a single AX subtree. Never pool neighboring itineraries.
    init?(_ label: String) {
        let text = normalized(label)
        var times = [String]()
        for time in Self.times(text) where !times.contains(time) { times.append(time) }
        let prices = Set(Self.prices(text))
        guard times.count == 2, prices.count == 1, let price = prices.first,
              let carrier = Self.airline(label) else { return nil }
        let connections = fields(#"\b(\d+)\s+stops?\b"#,text,group:1).first.flatMap(Int.init)
        if contains(text,#"\bnon[ -]?stop\b"#), connections == nil { stops = 0 }
        else if let connections { stops = connections }
        else { return nil }
        self.carrier = carrier
        departure = times[0]
        arrival = times[1]
        self.price = price
    }

    var summary: String { "\(carrier) \(departure)–\(arrival) \(stops) stops $\(price)" }
}

extension AXUIElement {
    /// Extract the smallest complete groups, including single accessibility
    /// descriptions. Do not join two partial list entries to invent a fare.
    func flightRows() -> [FlightRow] {
        var remaining = 2600
        let deadline = ContinuousClock.now + .seconds(5)
        var rows = [FlightRow]()
        func walk(_ node: AXUIElement, depth: Int) -> String {
            guard remaining > 0, depth < 35, .now < deadline else { return "" }
            remaining -= 1
            let label = node.label
            if let row = FlightRow(label) { rows.append(row); return "" }
            let children = node.children
            guard !children.isEmpty else { return label }
            let start = rows.count
            let parts = children.map { walk($0, depth:depth+1) }
            let role = node.role
            guard start == rows.count, !["AXList","AXTable","AXWebArea"].contains(role) else { return "" }
            let block = ([label] + parts).joined(separator:" ")
            if let row = FlightRow(block) { rows.append(row); return "" }
            return ["AXListItem","AXRow"].contains(role) ? "" : block
        }
        _ = walk(self,depth:0)
        return rows.reduce(into:[]) { if !$0.contains($1) { $0.append($1) } }
    }
}

func verifyFlight(rows: [FlightRow], body: String, answer: String, date: Date,
                  priceOnly: Bool = false) -> (Evidence,String) {
    let text = normalized(body), reply = normalized(answer)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier:"en_US")
    let dateOK = ["MMM d","MMMM d"].contains { format in
        formatter.dateFormat = format
        return contains(text, "\\b" + formatter.string(from:date) + "\\b")
    }
    let routeOK = contains(text,#"\bsfo\b|san francisco"#) &&
        contains(text,priceOnly ? #"\bsea\b|seattle"# : #"\bmsy\b|new orleans"#)
    let nonstop = rows.filter { $0.stops == 0 }
    let minimum = nonstop.map(\.price).min()
    let cheapest = nonstop.filter { $0.price == minimum }
    let prices = FlightRow.prices(reply)
    let times = FlightRow.times(reply)
    let hasAnswer = !prices.isEmpty && (priceOnly || (!times.isEmpty && FlightRow.airline(reply) != nil))
    var errors = [String]()
    if !routeOK { errors.append("route") }
    if !dateOK { errors.append("date") }
    if rows.isEmpty { errors.append("no complete AX row") }
    if nonstop.isEmpty || contains(reply,#"\b[1-9]\d*\s+stops?\b"#) { errors.append("stops") }
    if prices.isEmpty || !prices.allSatisfy({ $0 == minimum }) { errors.append("lowest price") }
    if !priceOnly {
        let candidates = cheapest.filter { contains(reply,"\\b"+NSRegularExpression.escapedPattern(for:$0.carrier)+"\\b") }
        if candidates.isEmpty { errors.append("carrier") }
        if times.isEmpty || !times.count.isMultiple(of:2) { errors.append("time pair missing") }
        else {
            for i in stride(from:0,to:times.count,by:2) {
                let departing = candidates.filter { $0.departure == times[i] }
                if departing.isEmpty { errors.append("departure") }
                else if !departing.contains(where: { $0.arrival == times[i+1] }) { errors.append("arrival") }
            }
        }
    }
    let evidence = Evidence(page:dateOK && routeOK && !nonstop.isEmpty,answer:hasAnswer,matches:errors.isEmpty)
    return (evidence, errors.isEmpty ? "matched cheapest nonstop row" : errors.joined(separator:", "))
}
